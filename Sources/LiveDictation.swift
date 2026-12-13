import AppKit
import Foundation

/// The audio tap only copies PCM. The UI polls this mailbox and never waits for inference.
final class PCMInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ bytes: UnsafeRawPointer, count: Int) {
        lock.lock()
        defer { lock.unlock() }
        data.append(bytes.assumingMemoryBound(to: UInt8.self), count: count)
    }

    func take(minimum: Int) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard data.count >= minimum else { return nil }
        let result = data
        data = Data()
        return result
    }
}

struct SpeechReply: Decodable {
    let ready: Bool?
    let session: String?
    let text: String?
    let final: Bool?
    let heard: Bool?
    let error: Bool?
}

@MainActor
final class LiveWorker {
    private let io = DispatchQueue(label: "localdictation.audio")
    private var process: Process?
    private var input: FileHandle?
    private var timer: Timer?
    private var watchdog: DispatchWorkItem?
    private var session: UInt64?
    private var inbox: PCMInbox?
    private var ending = false
    private var pending = false
    private(set) var ready = false
    var onUpdate: ((UInt64, String, Bool, Bool) -> Void)?
    var onFailure: ((String) -> Void)?
    var onReady: (() -> Void)?

    func load(_ model: SpeechModel) {
        stop()
        guard model.live else { return }
        guard let script = Bundle.main.url(forResource: "LiveSpeech", withExtension: "py") else {
            onFailure?("Live speech files are missing.")
            return
        }
        let task = Process()
        task.executableURL = RuntimeBridge.support.appendingPathComponent("live/.venv/bin/python")
        task.arguments = ["-B", "-u", script.path, model.rawValue, RuntimeBridge.modelRoot.path]
        task.environment = ["PATH": "/usr/bin:/bin:/opt/homebrew/bin", "HOME": NSHomeDirectory(),
                            "PYTHONNOUSERSITE": "1", "HF_HUB_OFFLINE": "1", "LANG": "en_US.UTF-8"]
        let incoming = Pipe(), outgoing = Pipe()
        task.standardInput = incoming
        task.standardOutput = outgoing
        task.standardError = FileHandle.nullDevice
        task.terminationHandler = { [weak self] task in
            Task { @MainActor in
                guard let self, self.process === task else { return }
                self.fail()
            }
        }
        do { try task.run() } catch { onFailure?("Install the live speech runtime in Settings."); return }
        process = task
        input = incoming.fileHandleForWriting
        setTimeout(90)
        let reader = outgoing.fileHandleForReading
        Task { [weak self] in
            do {
                for try await line in reader.bytes.lines {
                    guard let self, self.process === task else { break }
                    let response = try JSONDecoder().decode(SpeechReply.self, from: Data(line.utf8))
                    self.reply(response)
                }
            } catch {
                if self?.process === task { self?.fail() }
            }
        }
    }

    private func setTimeout(_ seconds: Double) {
        watchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.fail() }
        watchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func fail() {
        stop()
        onFailure?("Live speech stopped. Reinstall the selected model in Settings or retry.")
    }

    func stop() {
        cancel()
        watchdog?.cancel()
        ready = false
        let task = process
        process = nil
        input = nil
        if let task, task.isRunning { task.terminate() }
    }

    func begin(_ id: UInt64) -> PCMInbox {
        cancel()
        session = id
        let audio = PCMInbox()
        inbox = audio
        timer = Timer.scheduledTimer(withTimeInterval: 0.055, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.flush() }
        }
        return audio
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        if let session {
            watchdog?.cancel()
            send(["session": String(session), "cancel": true])
        }
        session = nil
        inbox = nil
        ending = false
        pending = false
    }

    func finish() {
        timer?.invalidate()
        timer = nil
        ending = true
        flush()
    }

    private func flush() {
        // At most one partial in flight. Release jumps ahead of any unprocessed partials.
        guard ready, let session, !pending,
              let pcm = inbox?.take(minimum: ending ? 0 : 9600) else { return }
        pending = true
        setTimeout(20)
        send(["session": String(session), "pcm": pcm.base64EncodedString(), "final": ending])
    }

    private func send(_ message: [String: Any]) {
        guard let input, let task = process, var line = try? JSONSerialization.data(withJSONObject: message) else { return }
        line.append(10)
        let packet = line
        io.async { [weak self] in
            do { try input.write(contentsOf: packet) }
            catch {
                Task { @MainActor in if self?.process === task { self?.fail() } }
            }
        }
    }

    private func reply(_ message: SpeechReply) {
        if message.ready == true {
            watchdog?.cancel()
            ready = true
            onReady?()
            return
        }
        guard let id = session, message.session == String(id) else { return }
        watchdog?.cancel()
        guard message.error != true, let text = message.text, let final = message.final else { fail(); return }
        pending = false
        if final {
            session = nil
            inbox = nil
        }
        onUpdate?(id, text, final, message.heard == true)
        if !final { flush() }
    }
}

/// Indices exposed by Accessibility are UTF-16 offsets. Replace only the changed tail.
struct InlineDraft {
    let prefix: String
    let suffix: String
    private(set) var typed = ""
    private(set) var rendered = ""

    init?(value: String, selection: NSRange) {
        guard selection.length == 0, let range = Range(selection, in: value) else { return nil }
        prefix = String(value[..<range.lowerBound])
        suffix = String(value[range.upperBound...])
    }

    var value: String { prefix + rendered + typed + suffix }
    var editEnd: NSRange { NSRange(location: prefix.utf16.count + rendered.utf16.count, length: 0) }
    var caret: NSRange { NSRange(location: editEnd.location + typed.utf16.count, length: 0) }

    // Only accept an insertion at our last caret. Keep typed text outside all speech edits.
    mutating func acceptTyping(value current: String, selection: NSRange) -> Bool {
        guard selection.length == 0, selection.location > caret.location,
              let range = Range(NSRange(location: caret.location, length: selection.location - caret.location), in: current),
              current[..<range.lowerBound].utf8.elementsEqual((prefix + rendered + typed).utf8),
              current[range.upperBound...].utf8.elementsEqual(suffix.utf8) else { return false }
        typed += current[range]
        return true
    }

    mutating func revise(_ text: String) -> (range: NSRange, replacement: String) {
        let left = prefix.last, right = typed.first ?? suffix.first
        let leading = left.map { !$0.isWhitespace && !"([{/“‘".contains($0) } ?? false
        let trailing = right.map { $0.isLetter || $0.isNumber } ?? false
        let new = text.isEmpty ? "" : (leading ? " " : "") + text + (trailing ? " " : "")
        var common = 0
        for (a, b) in zip(rendered, new) {
            if a != b || a.utf16.count != b.utf16.count { break }
            common += a.utf16.count
        }
        let range = NSRange(location: prefix.utf16.count + common, length: rendered.utf16.count - common)
        rendered = new
        return (range, (new as NSString).substring(from: common))
    }
}

@MainActor
final class LivePreview {
    var placement: DictationPlacement?
    private var hideWork: DispatchWorkItem?
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 450, height: 94),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private let label = NSTextField(wrappingLabelWithString: "")

    init() {
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let background = NSVisualEffectView(frame: panel.contentView!.bounds)
        background.wantsLayer = true
        background.layer?.cornerRadius = 14
        background.state = .active
        background.material = .hudWindow
        label.frame = NSRect(x: 18, y: 12, width: 414, height: 68)
        label.maximumNumberOfLines = 4
        label.font = .systemFont(ofSize: 14, weight: .medium)
        background.addSubview(label)
        panel.contentView = background
    }

    func show(_ text: String) {
        hideWork?.cancel()
        guard let placement else { return }
        label.stringValue = String(text.suffix(170))
        panel.setFrameOrigin(placement.origin(width: panel.frame.width, bottom: 64))
        panel.orderFrontRegardless()
    }

    func notice(_ text: String) {
        show(text)
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    func hide() {
        hideWork?.cancel()
        hideWork = nil
        label.stringValue = ""
        panel.orderOut(nil)
    }
}
