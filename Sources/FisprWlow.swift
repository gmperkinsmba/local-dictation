import AppKit
import AVFoundation
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import CryptoKit
import Darwin
import Speech

@MainActor
final class DictationCapture {
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var speechTask: SFSpeechRecognitionTask?
    private var converter: AVAudioConverter?
    private var outputFile: AVAudioFile?
    private var outputURL: URL?
    private var tapInstalled = false
    private var latestSpeech = ""
    private var speechDelivered = false
    private var speechFinalizationWork: DispatchWorkItem?
    private var generation = SessionGate()
    private var maxDurationWork: DispatchWorkItem?
    var onPartial: ((UInt64, String) -> Void)?
    var onSpeechResult: ((UInt64, Result<String, Error>) -> Void)?
    var onLimit: ((UInt64) -> Void)?
    private var sessionID: UInt64 = 0
    private var captureModel: SpeechModel = .apple

    func start(model: SpeechModel, sessionID: UInt64, live: PCMInbox? = nil,
               level: MicrophoneLevel, handsFree: Bool) throws {
        guard !engine.isRunning else { return }
        self.sessionID = sessionID
        self.captureModel = model
        let input = engine.inputNode
        let sourceFormat = input.outputFormat(forBus: 0)
        guard sourceFormat.sampleRate > 0 else { throw CaptureError.microphoneUnavailable }
        let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        if model != .apple {
            guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else { throw CaptureError.audioConversion }
            self.converter = converter
        } else {
            self.converter = nil
        }
        let captureID = generation.begin()
        outputURL = nil
        outputFile = nil
        if model != .apple && !model.live {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("local-dictation-\(UUID().uuidString).wav")
            outputURL = url
            outputFile = try AVAudioFile(forWriting: url, settings: targetFormat.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        }
        latestSpeech = ""
        speechDelivered = false
        speechFinalizationWork?.cancel()

        if model == .apple {
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")), recognizer.isAvailable else {
                throw CaptureError.appleSpeechUnavailable
            }
            guard recognizer.supportsOnDeviceRecognition else { throw CaptureError.onDeviceSpeechUnavailable }
            let speechRequest = SFSpeechAudioBufferRecognitionRequest()
            speechRequest.shouldReportPartialResults = true
            speechRequest.requiresOnDeviceRecognition = true
            request = speechRequest
            speechTask = recognizer.recognitionTask(with: speechRequest) { [weak self] result, error in
                Task { @MainActor in
                    guard let self, self.generation.accepts(captureID) else { return }
                    if let result {
                        self.latestSpeech = result.bestTranscription.formattedString
                        self.onPartial?(sessionID, self.latestSpeech)
                        if result.isFinal && !self.speechDelivered {
                            self.speechDelivered = true
                            self.speechFinalizationWork?.cancel()
                            self.onSpeechResult?(sessionID, .success(self.latestSpeech))
                            self.cleanupAudio()
                        }
                    } else if let error, !self.speechDelivered {
                        self.speechDelivered = true
                        self.onSpeechResult?(sessionID, .failure(error))
                    }
                }
            }
        }

        input.installTap(onBus: 0, bufferSize: 2_048, format: sourceFormat) { [weak self] buffer, _ in
            guard let self else { return }
            level.ingest(buffer)
            self.request?.append(buffer)
            if let converter = self.converter {
                let ratio = 16_000 / max(1, sourceFormat.sampleRate)
                let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
                guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(32, capacity)) else { return }
                var conversionError: NSError?
                var supplied = false
                converter.convert(to: converted, error: &conversionError) { _, status in
                    if supplied { status.pointee = .noDataNow; return nil }
                    supplied = true
                    status.pointee = .haveData
                    return buffer
                }
                if converted.frameLength > 0 {
                    if let live, let samples = converted.int16ChannelData?[0] {
                        live.append(samples, count: Int(converted.frameLength) * 2)
                    } else { try? self.outputFile?.write(from: converted) }
                }
            }
        }
        tapInstalled = true
        engine.prepare()
        try engine.start()
        // Live recognition keeps a rolling audio window. A latched session ends on the next tap.
        if model.live && handsFree { return }
        let work = DispatchWorkItem { [weak self] in
            self?.onLimit?(sessionID)
        }
        maxDurationWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 90, execute: work)
    }

    func stopAndTranscribe() {
        guard engine.isRunning else { return }
        maxDurationWork?.cancel()
        maxDurationWork = nil
        request?.endAudio()
        engine.stop()
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        outputFile = nil
        let inferenceID = generation.current
        let deliveredSession = sessionID
        let model = captureModel
        if model.live { cleanupAudio(); return }
        if model == .apple {
            let fallback = DispatchWorkItem { [weak self] in
                guard let self, self.generation.accepts(inferenceID), !self.speechDelivered else { return }
                self.speechDelivered = true
                if self.latestSpeech.isEmpty { self.onSpeechResult?(deliveredSession, .failure(CaptureError.noSpeech)) }
                else { self.onSpeechResult?(deliveredSession, .success(self.latestSpeech)) }
                self.cleanupAudio()
            }
            speechFinalizationWork = fallback
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: fallback)
            return
        }
        guard let audioURL = outputURL else { onSpeechResult?(deliveredSession, .failure(CaptureError.audioConversion)); return }
        onPartial?(deliveredSession, "Transcribing on this Mac…")
        let worker = Task.detached {
            let result = RuntimeBridge.transcribe(model: model, sessionID: deliveredSession, audioURL: audioURL)
            return result
        }
        Task { @MainActor [weak self] in
            guard let self, self.generation.accepts(inferenceID) else { return }
            let result = await worker.value
            guard self.generation.accepts(inferenceID) else {
                self.removeAudioFile(audioURL)
                return
            }
            self.cleanupAudio(expectedURL: audioURL)
            switch result {
            case .success(let text): self.onSpeechResult?(deliveredSession, .success(text))
            case .failure(let error): self.onSpeechResult?(deliveredSession, .failure(RuntimeError.processFailed(error.message)))
            }
        }
    }

    func cancel() {
        generation.invalidate()
        speechDelivered = true
        maxDurationWork?.cancel()
        maxDurationWork = nil
        speechFinalizationWork?.cancel()
        speechFinalizationWork = nil
        speechTask?.cancel()
        request?.endAudio()
        if engine.isRunning { engine.stop() }
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        cleanupAudio()
    }

    private func cleanupAudio(expectedURL: URL? = nil) {
        if let expectedURL {
            removeAudioFile(expectedURL)
            guard outputURL == expectedURL else { return }
        }
        outputFile = nil
        converter = nil
        request = nil
        speechTask = nil
        if let outputURL { try? FileManager.default.removeItem(at: outputURL) }
        outputURL = nil
    }

    private func removeAudioFile(_ url: URL) { try? FileManager.default.removeItem(at: url) }
}

enum CaptureError: LocalizedError {
    case microphoneUnavailable, audioConversion, appleSpeechUnavailable, onDeviceSpeechUnavailable, noSpeech
    var errorDescription: String? {
        switch self {
        case .microphoneUnavailable: "No microphone input is available."
        case .audioConversion: "The audio could not be prepared for local transcription."
        case .appleSpeechUnavailable: "Apple Speech is unavailable. Choose an installed Whisper model in Settings."
        case .onDeviceSpeechUnavailable: "Apple cannot recognize this language on-device. No audio was sent online. Choose an installed Whisper model."
        case .noSpeech: "No speech was recognized."
        }
    }
}

enum DictationAccess: Equatable {
    case insert, copy, blocked(String)

    static func resolve(model: SpeechModel, microphone: Bool, speech: Bool, accessibility: Bool) -> Self {
        guard microphone else { return .blocked("Allow Microphone for Local Dictation in System Settings.") }
        if model == .apple && !speech { return .blocked("Allow Speech Recognition for Local Dictation in System Settings.") }
        if accessibility { return .insert }
        // macOS can deliver Fn even when it denies permission to edit another app.
        if model.live { return .copy }
        return .blocked("Allow Accessibility for Local Dictation in System Settings.")
    }
}

struct FocusSignature: Equatable {
    let role: String
    let subrole: String
    let valueDigest: Data
    let selectedRange: NSRange

    var isSecure: Bool { role == "AXSecureTextField" || subrole == "AXSecureTextField" }
    var isEditable: Bool { ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) && !isSecure }

    func permitsTerminalPaste(bundleID: String?, secureInput: Bool) -> Bool {
        bundleID == "com.apple.Terminal" && role == "AXTextArea" && !isSecure &&
        !secureInput && selectedRange.length == 0
    }

    func accepts(_ current: FocusSignature, terminal: Bool) -> Bool {
        if !terminal { return self == current }
        // Terminal redraws its buffer, including the reported caret, on each output frame.
        return role == "AXTextArea" && !isSecure && role == current.role && subrole == current.subrole &&
            selectedRange.length == 0 && current.selectedRange.length == 0
    }
}

@MainActor
struct FocusedEditTarget {
    let processID: pid_t
    let element: AXUIElement
    private let terminalWindow: AXUIElement?
    var isTerminal: Bool { terminalWindow != nil }
    private(set) var signature: FocusSignature
    private(set) var draft: InlineDraft?
    private(set) var terminalDraft = TerminalDraft()
    private(set) var interrupted = false
    private var typing = false

    enum Revision { case inserted, unsupported, changed }

    #if FISPR_TEST
    static func fixture(element: AXUIElement, window: AXUIElement?, draft: InlineDraft? = nil,
                        terminalDraft: TerminalDraft = TerminalDraft()) -> FocusedEditTarget {
        let signature = FocusSignature(role: "AXTextArea", subrole: "", valueDigest: Data(),
                                       selectedRange: NSRange(location: 0, length: 0))
        return FocusedEditTarget(processID: 123, element: element, terminalWindow: window,
                                 signature: signature, draft: draft, terminalDraft: terminalDraft)
    }
    #endif

    mutating func interruptTerminal(unlessActivated pid: pid_t? = nil) {
        if isTerminal, pid != processID { interrupted = true }
    }

    static func isTyping(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.modifierFlags.intersection([.command, .control]).isEmpty,
              let characters = event.characters, !characters.isEmpty else { return false }
        return characters.unicodeScalars.allSatisfy {
            !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value)
        }
    }

    mutating func noteKey(_ event: NSEvent) {
        if Self.isTyping(event) {
            typing = true
            if isTerminal, let characters = event.characters { terminalDraft.noteTyping(characters) }
        } else {
            typing = false
            interruptTerminal()
        }
    }

    private mutating func acceptTypedInsertion() -> Bool {
        guard typing, !isTerminal, !interrupted, var current = draft,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == processID,
              let focused = Self.focusedElement(in: AXUIElementCreateApplication(processID)),
              CFEqual(focused, element), let actual = Self.signature(of: element, terminal: false),
              actual.role == signature.role, actual.subrole == signature.subrole,
              let value = Self.stringAttribute(element, kAXValueAttribute as CFString),
              actual.valueDigest == Data(SHA256.hash(data: Data(value.utf8))),
              current.acceptTyping(value: value, selection: actual.selectedRange) else { return false }
        // Text entered before the first partial belongs to the original field.
        draft = current.rendered.isEmpty ? InlineDraft(value: value, selection: actual.selectedRange) : current
        signature = actual
        typing = false
        return isStillFocused()
    }

    private mutating func select(_ selection: NSRange) -> Bool {
        if selection == signature.selectedRange { return true }
        var range = CFRange(location: selection.location, length: selection.length)
        guard let axRange = AXValueCreate(.cfRange, &range),
              AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, axRange) == .success else {
            return false
        }
        signature = FocusSignature(role: signature.role, subrole: signature.subrole,
                                   valueDigest: signature.valueDigest, selectedRange: selection)
        return true
    }

    nonisolated static func terminalLine(_ text: String) -> String {
        // Newlines could execute a command in a shell without bracketed paste.
        text.components(separatedBy: CharacterSet.controlCharacters.union(.newlines))
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    mutating func revise(_ text: String) -> Revision {
        guard !interrupted, isStillFocused() || acceptTypedInsertion() else { interrupted = true; return .changed }
        if isTerminal {
            let target = self
            if terminalDraft.update(Self.terminalLine(text), terminal: processID,
                                    stillFocused: { target.isStillFocused() }) { return .inserted }
            // A final whole-transcript paste is safe only before the first live edit.
            return terminalDraft.started ? .changed : .unsupported
        }
        var editable = DarwinBoolean(false)
        for name in [kAXSelectedTextAttribute, kAXSelectedTextRangeAttribute] {
            guard AXUIElementIsAttributeSettable(element, name as CFString, &editable) == .success,
                  editable.boolValue else { return draft?.rendered.isEmpty != false ? .unsupported : .changed }
        }
        if draft == nil, let value = Self.stringAttribute(element, kAXValueAttribute as CFString) {
            draft = InlineDraft(value: value, selection: signature.selectedRange)
        }
        guard var next = draft else { return .unsupported }
        let edit = next.revise(text)
        guard edit.range.length > 0 || !edit.replacement.isEmpty else { return .inserted }
        guard isStillFocused(), select(edit.range) else { interrupted = true; return .changed }
        // Revalidate the digest and range immediately before each selected-text edit.
        guard insertWithAccessibility(edit.replacement) else { interrupted = true; return .changed }
        draft = next
        signature = FocusSignature(role: signature.role, subrole: signature.subrole,
                                   valueDigest: Data(SHA256.hash(data: Data(next.value.utf8))),
                                   selectedRange: next.editEnd)
        guard isStillFocused() else { interrupted = true; return .changed }
        if !next.typed.isEmpty {
            guard select(next.caret), isStillFocused() else { interrupted = true; return .changed }
        }
        return .inserted
    }

    static func terminalArea(at point: CGPoint) -> AXUIElement? {
        guard AXIsProcessTrusted() else { return nil }
        func hit(in root: AXUIElement) -> AXUIElement? {
            var element: AXUIElement?
            guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &element) == .success else { return nil }
            return element
        }
        guard var area = hit(in: AXUIElementCreateSystemWide()) else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(area, &pid) == .success else { return nil }
        // The notice and meter ignore mouse events, but Accessibility may hit them.
        if pid == getpid(), let primary = NSScreen.screens.first,
           NSApp.windows.contains(where: {
               $0.isVisible && $0.ignoresMouseEvents &&
               $0.frame.contains(CGPoint(x: point.x, y: primary.frame.maxY - point.y))
           }), let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier == "com.apple.Terminal",
           let underneath = hit(in: AXUIElementCreateApplication(front.processIdentifier)) {
            area = underneath
            guard AXUIElementGetPid(area, &pid) == .success else { return nil }
        }
        guard NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.Terminal" else { return nil }
        // A link in the buffer can be a child of the text area.
        for _ in 0..<4 {
            if stringAttribute(area, kAXRoleAttribute as CFString) == "AXTextArea" { return area }
            guard let parent = copyAttribute(area, kAXParentAttribute as CFString),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            area = parent as! AXUIElement
        }
        return nil
    }

    static func captureTerminal() -> FocusedEditTarget? {
        guard let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == "com.apple.Terminal" else { return nil }
        return capture(processID: front.processIdentifier, live: true)
    }

    // Exercise the actual click handler without posting events or touching the clipboard.
    static func checkTerminal() -> String {
        guard AXIsProcessTrusted() else { return "Accessibility access is off." }
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.Terminal" else {
            return "Bring Apple Terminal to the front."
        }
        guard let target = captureTerminal(), let window = target.terminalWindow,
              let bounds = DictationPlacement.accessibilityFrame(window) else {
            return "No eligible Terminal prompt. Check the selection and Secure Keyboard Entry."
        }
        guard let primary = NSScreen.screens.first else { return "No active display." }
        let center = CGPoint(x: bounds.midX, y: primary.frame.maxY - bounds.midY)
        var click = TerminalClick()
        var selected: FocusedEditTarget?
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: center, modifierFlags: [.function],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1) else { return "Could not check the click location." }
            _ = click.handle(event, recording: true, target: &selected)
        }
        click.finish(target: &selected)
        guard let selected, CFEqual(selected.element, target.element), selected.isStillFocused() else {
            return "The center of the window does not match the focused Terminal text area."
        }
        let tmux = Tmux()
        if let prompt = tmux.frontPrompt(terminal: target.processID),
           tmux.beforeCursor(prompt, continuing: false) != nil, tmux.matches(prompt) {
            return "Terminal hit test and live Codex prompt match."
        }
        return "Terminal hit test and paste destination match."
    }

    static func capture(processID: pid_t, live: Bool) -> FocusedEditTarget? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(processID)
        let bundleID = NSRunningApplication(processIdentifier: processID)?.bundleIdentifier
        guard let element = focusedElement(in: app) else { return nil }
        let terminal = live && bundleID == "com.apple.Terminal" &&
            stringAttribute(element, kAXRoleAttribute as CFString) == "AXTextArea"
        guard let signature = signature(of: element, terminal: terminal), signature.isEditable else { return nil }
        var window: AXUIElement?
        if terminal {
            guard signature.permitsTerminalPaste(bundleID: bundleID, secureInput: IsSecureEventInputEnabled()),
                  let focused = focusedWindow(in: app) else { return nil }
            window = focused
        }
        var target = FocusedEditTarget(processID: processID, element: element, terminalWindow: window, signature: signature)
        if live, !terminal, let value = stringAttribute(element, kAXValueAttribute as CFString),
           signature.valueDigest == Data(SHA256.hash(data: Data(value.utf8))) {
            target.draft = InlineDraft(value: value, selection: signature.selectedRange)
        }
        return target
    }

    func isStillFocused() -> Bool {
        guard !interrupted, let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == processID else { return false }
        let app = AXUIElementCreateApplication(processID)
        if let terminalWindow {
            guard signature.permitsTerminalPaste(bundleID: front.bundleIdentifier, secureInput: IsSecureEventInputEnabled()),
                  let currentWindow = Self.focusedWindow(in: app), CFEqual(terminalWindow, currentWindow) else { return false }
        }
        guard let current = Self.focusedElement(in: app), CFEqual(current, element),
              let currentSignature = Self.signature(of: current, terminal: isTerminal) else { return false }
        return signature.accepts(currentSignature, terminal: isTerminal)
    }

    func insertWithAccessibility(_ text: String) -> Bool {
        var settable = DarwinBoolean(false)
        guard !isTerminal, isStillFocused(), AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success, settable.boolValue else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success
    }

    private static func focusedElement(in app: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value else { return nil }
        return (value as! AXUIElement)
    }

    static func focusedWindow(in app: AXUIElement) -> AXUIElement? {
        guard let window = copyAttribute(app, kAXFocusedWindowAttribute as CFString),
              CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        return (window as! AXUIElement)
    }

    private static func signature(of element: AXUIElement, terminal: Bool) -> FocusSignature? {
        guard let role = stringAttribute(element, kAXRoleAttribute as CFString) else { return nil }
        let subrole = stringAttribute(element, kAXSubroleAttribute as CFString) ?? ""
        guard role != "AXSecureTextField", subrole != "AXSecureTextField",
              let rawRange = copyAttribute(element, kAXSelectedTextRangeAttribute as CFString) else { return nil }
        guard CFGetTypeID(rawRange) == AXValueGetTypeID() else { return nil }
        let rangeValue = rawRange as! AXValue
        var cfRange = CFRange()
        guard AXValueGetValue(rangeValue, .cfRange, &cfRange), cfRange.location >= 0, cfRange.length >= 0 else { return nil }
        if terminal {
            // Do not read the terminal scrollback. Its contents are not an editable document.
            return FocusSignature(role: role, subrole: subrole, valueDigest: Data(),
                                  selectedRange: NSRange(location: cfRange.location, length: cfRange.length))
        }
        guard let value = stringAttribute(element, kAXValueAttribute as CFString),
              cfRange.location <= value.utf16.count, cfRange.length <= value.utf16.count - cfRange.location else { return nil }
        let digest = Data(SHA256.hash(data: Data(value.utf8)))
        return FocusSignature(role: role, subrole: subrole, valueDigest: digest,
                              selectedRange: NSRange(location: cfRange.location, length: cfRange.length))
    }

    private static func stringAttribute(_ element: AXUIElement, _ name: CFString) -> String? {
        copyAttribute(element, name) as? String
    }

    private static func copyAttribute(_ element: AXUIElement, _ name: CFString) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name, &value) == .success else { return nil }
        return value
    }
}

/// A click selects a Terminal destination only while recording. Never follow focus alone.
@MainActor
struct TerminalClick {
    private var pressed: (area: AXUIElement, point: CGPoint)?
    private var waitingForFocus: AXUIElement?

    mutating func cancel() {
        pressed = nil
        waitingForFocus = nil
    }

    // A background Terminal window can still be activating at mouse-up. Only
    // the area actually clicked may take the next live update or final paste.
    mutating func finish(target: inout FocusedEditTarget?, final: Bool = true,
                         buttonDown: Bool = NSEvent.pressedMouseButtons & 1 != 0,
                         hitTest: @MainActor (CGPoint) -> AXUIElement? = FocusedEditTarget.terminalArea,
                         capture: @MainActor () -> FocusedEditTarget? = FocusedEditTarget.captureTerminal) {
        defer { if final || target != nil { cancel() } }
        guard target == nil, !buttonDown else { return }
        // A window activation can consume mouse-up. Require the same hit and
        // a released button before accepting a press without its paired event.
        let expected: AXUIElement
        if let waitingForFocus { expected = waitingForFocus }
        else if let pressed, let area = hitTest(pressed.point), CFEqual(pressed.area, area) { expected = area }
        else { return }
        guard let current = capture(), current.isTerminal, CFEqual(current.element, expected) else { return }
        target = current
    }

    mutating func handle(_ event: NSEvent, recording: Bool, target: inout FocusedEditTarget?,
                         hitTest: @MainActor (CGPoint) -> AXUIElement? = FocusedEditTarget.terminalArea,
                         capture: @MainActor () -> FocusedEditTarget? = FocusedEditTarget.captureTerminal) -> Bool {
        let down = pressed
        cancel()
        // Once the prompt contains speech, never send the same words to a
        // second window. A click back on this composer must still pass the
        // pane and cursor checks on the next update.
        if let current = target, current.terminalDraft.started {
            guard recording, [.leftMouseDown, .leftMouseUp].contains(event.type),
                  event.clickCount <= 1, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  let point = event.cgEvent?.location, let area = hitTest(point), CFEqual(area, current.element)
            else { target?.interruptTerminal(); return false }
            return false
        }
        if event.type != .leftMouseUp { target?.interruptTerminal() }
        guard recording, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              target?.draft?.rendered.isEmpty != false, let point = event.cgEvent?.location else { return false }
        if event.type == .leftMouseDown {
            guard event.clickCount <= 1, let area = hitTest(point) else { return false }
            pressed = (area, point)
            // Don't write a new partial in the old field during the focus change.
            target = nil
            return false
        }
        guard let down, hypot(point.x - down.point.x, point.y - down.point.y) <= 4 else { return false }
        if event.type == .leftMouseDragged {
            pressed = down
            return false
        }
        guard event.type == .leftMouseUp, let up = hitTest(point), CFEqual(down.area, up) else { return false }
        guard let current = capture(), current.isTerminal, CFEqual(current.element, up) else {
            waitingForFocus = up
            return false
        }
        target = current
        return true
    }
}

enum TranscriptClipboard {
    // A recovery copy belongs to the user. Only an automatic paste restores the old clipboard.
    static func copy(_ text: String, to board: NSPasteboard) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        board.clearContents()
        return board.setString(text, forType: .string)
    }
}

private struct PasteboardFlavor {
    let type: NSPasteboard.PasteboardType
    let data: Data
}

private struct PasteboardSnapshot {
    let changeCount: Int
    let items: [[PasteboardFlavor]]

    static func capture(_ pasteboard: NSPasteboard) -> PasteboardSnapshot? {
        let items = pasteboard.pasteboardItems ?? []
        var saved: [[PasteboardFlavor]] = []
        for item in items {
            var flavors: [PasteboardFlavor] = []
            for type in item.types {
                guard let data = item.data(forType: type) else { return nil }
                flavors.append(PasteboardFlavor(type: type, data: data))
            }
            guard !flavors.isEmpty else { return nil }
            saved.append(flavors)
        }
        return PasteboardSnapshot(changeCount: pasteboard.changeCount, items: saved)
    }

    func restore(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        guard !items.isEmpty else { return true }
        let copiedItems = items.map { flavors -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for flavor in flavors { item.setData(flavor.data, forType: flavor.type) }
            return item
        }
        return pasteboard.writeObjects(copiedItems)
    }
}

enum RuntimeBridge {
    private static let processLock = NSLock()
    private struct OwnedProcess {
        let process: Process
        let sessionID: UInt64?
        let installationID: UUID?
    }
    private static var ownedProcesses: [UUID: OwnedProcess] = [:]
    private static var helperGate = HelperStartGate()
    static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Fispr Wlow", isDirectory: true)
    }
    static var modelRoot: URL { support.appendingPathComponent("models", isDirectory: true) }
    private static var runner: URL? { Bundle.main.url(forResource: "LocalModelRunner", withExtension: "py") }
    private static var runtime: URL { support.appendingPathComponent("runtime", isDirectory: true) }
    private static var runtimePython: URL { runtime.appendingPathComponent(".venv/bin/python") }

    static func isInstalled(_ model: SpeechModel) -> Bool { ModelCatalog.installed(model, at: modelRoot) }
    static func isInstalled(_ model: CleanupModel) -> Bool { ModelCatalog.installed(model, at: modelRoot) }

    static func cancelInstall() {
        processLock.lock()
        guard let installationID = helperGate.activeInstallationID else { processLock.unlock(); return }
        helperGate.cancelInstallation(installationID)
        let processes = ownedProcesses.values.filter { $0.installationID == installationID }.map(\.process)
        processLock.unlock()
        processes.forEach { if $0.isRunning { $0.terminate() } }
    }

    static func activateSession(_ sessionID: UInt64) {
        processLock.lock()
        helperGate.activateSession(sessionID)
        processLock.unlock()
    }

    static func cancelSession(_ sessionID: UInt64) {
        processLock.lock()
        helperGate.cancelSession(sessionID)
        let processes = ownedProcesses.values.filter { $0.sessionID == sessionID }.map(\.process)
        processLock.unlock()
        processes.forEach { if $0.isRunning { $0.terminate() } }
    }

    static func terminateActiveProcessAndWait() {
        processLock.lock()
        helperGate.shutDown()
        let processes = ownedProcesses.values.map(\.process)
        processLock.unlock()
        processes.forEach { if $0.isRunning { $0.terminate() } }
        waitForExit(processes, seconds: 2)
        let remaining = processes.filter(\.isRunning)
        remaining.forEach { _ = kill($0.processIdentifier, SIGKILL) }
        waitForExit(remaining, seconds: 1)
    }

    private static func waitForExit(_ processes: [Process], seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while processes.contains(where: \.isRunning) && Date() < deadline { usleep(20_000) }
    }

    static func install(speech: SpeechModel?, cleanup: CleanupModel?, progress: @escaping @Sendable (String) -> Void, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        guard let runner else { completion(.failure(RuntimeError.missingRunner)); return }
        let installationID = UUID()
        processLock.lock()
        let accepted = helperGate.beginInstallation(installationID)
        processLock.unlock()
        guard accepted else { completion(.failure(RuntimeError.installationAlreadyRunning)); return }
        DispatchQueue.global(qos: .utility).async {
            defer {
                processLock.lock()
                helperGate.finishInstallation(installationID)
                processLock.unlock()
            }
            do {
                try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
                let live = speech?.live == true
                let speechRuntime = live ? support.appendingPathComponent("live") : runtime
                let speechPython = speechRuntime.appendingPathComponent(".venv/bin/python")
                if (speech != nil && speech != .apple) || (cleanup != nil && cleanup != .off) {
                    progress("Setting up the private local runtime…")
                    var setupArguments = ["/usr/bin/env", "python3.12", runner.path, "setup", "--runtime", speechRuntime.path, "--root", modelRoot.path]
                    if let speech, speech != .apple { setupArguments.append(live ? "--live" : "--speech") }
                    if let cleanup, cleanup != .off, !live { setupArguments.append("--cleanup") }
                    try run(setupArguments, input: nil, installationID: installationID, output: progress)
                }
                if let speech, speech != .apple {
                    guard let id = speech.repo.map({ _ in speech.rawValue }) else { throw RuntimeError.unknownModel }
                    progress("Installing \(speech.name)…")
                    try run([speechPython.path, runner.path, "install", "--runtime", speechRuntime.path, "--root", modelRoot.path, "--model", id], input: nil, installationID: installationID, output: progress)
                }
                if let cleanup, cleanup != .off, !live {
                    progress("Installing \(cleanup.name)…")
                    try run([runtimePython.path, runner.path, "install", "--runtime", runtime.path, "--root", modelRoot.path, "--model", cleanup.rawValue], input: nil, installationID: installationID, output: progress)
                }
                completion(.success(()))
            } catch { completion(.failure(error)) }
        }
    }

    static func transcribe(model: SpeechModel, sessionID: UInt64, audioURL: URL) -> Result<String, BackgroundFailure> {
        guard let runner else { return .failure(BackgroundFailure(message: RuntimeError.missingRunner.localizedDescription)) }
        do {
            let output = try run([runtimePython.path, runner.path, "transcribe", "--runtime", runtime.path, "--root", modelRoot.path, "--model", model.rawValue, "--audio", audioURL.path], input: nil, sessionID: sessionID, output: { _ in })
            guard let text = responseText(output), !text.isEmpty else { throw RuntimeError.emptyResult }
            return .success(text)
        } catch { return .failure(BackgroundFailure(message: error.localizedDescription)) }
    }

    static func clean(_ text: String, model: CleanupModel, sessionID: UInt64, completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        guard let runner else { completion(.failure(RuntimeError.missingRunner)); return }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let request = try JSONSerialization.data(withJSONObject: ["text": text])
                let output = try run([runtimePython.path, runner.path, "cleanup", "--runtime", runtime.path, "--root", modelRoot.path, "--model", model.rawValue], input: request, sessionID: sessionID, output: { _ in })
                guard let cleaned = responseText(output), !cleaned.isEmpty else { throw RuntimeError.emptyResult }
                completion(.success(cleaned))
            } catch { completion(.failure(error)) }
        }
    }

    static func responseText(_ output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline).reversed() {
            guard let data = String(line).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                  let text = object["text"] else { continue }
            return text
        }
        return nil
    }

    @discardableResult
    private static func run(_ arguments: [String], input: Data?, sessionID: UInt64? = nil, installationID: UUID? = nil, output: @escaping @Sendable (String) -> Void) throws -> String {
        guard let executable = arguments.first else { throw RuntimeError.missingRunner }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = Array(arguments.dropFirst())
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.localizedCaseInsensitiveContains("token") || key.localizedCaseInsensitiveContains("secret") || key.localizedCaseInsensitiveContains("password") || key.localizedCaseInsensitiveContains("api_key") {
            environment.removeValue(forKey: key)
        }
        environment["PATH"] = "/usr/bin:/bin:/opt/homebrew/bin"
        environment["PYTHONNOUSERSITE"] = "1"
        environment["HF_HUB_DISABLE_IMPLICIT_TOKEN"] = "1"
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let inputPipe = Pipe()
        if input != nil { process.standardInput = inputPipe }
        let processID = UUID()
        processLock.lock()
        guard helperGate.canStart(sessionID: sessionID, installationID: installationID) else {
            processLock.unlock()
            throw RuntimeError.cancelled
        }
        do {
            try process.run()
            ownedProcesses[processID] = OwnedProcess(process: process, sessionID: sessionID, installationID: installationID)
        } catch {
            processLock.unlock()
            throw error
        }
        processLock.unlock()
        defer {
            processLock.lock()
            ownedProcesses.removeValue(forKey: processID)
            processLock.unlock()
        }
        let captured = SynchronizedData()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { handle.readabilityHandler = nil; return }
            captured.append(chunk)
            if let text = String(data: chunk, encoding: .utf8) { output(text) }
        }
        if let input {
            inputPipe.fileHandleForWriting.write(input)
            try? inputPipe.fileHandleForWriting.close()
        }
        process.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil
        let remainder = pipe.fileHandleForReading.readDataToEndOfFile()
        captured.append(remainder)
        let text = String(data: captured.snapshot(), encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else { throw RuntimeError.processFailed(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return text
    }
}

private final class SynchronizedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ chunk: Data) { lock.lock(); data.append(chunk); lock.unlock() }
    func snapshot() -> Data { lock.lock(); defer { lock.unlock() }; return data }
}

struct BackgroundFailure: Error, Sendable {
    let message: String
}

enum RuntimeError: LocalizedError {
    case missingRunner, unknownModel, emptyResult, processFailed(String), installationAlreadyRunning, cancelled
    var errorDescription: String? {
        switch self {
        case .missingRunner: "The local model helper is missing. Rebuild the app from this repository."
        case .unknownModel: "That model choice is not supported."
        case .emptyResult: "The local model returned no text. Try again or use another model."
        case .processFailed(let detail): detail.isEmpty ? "The local model process failed." : detail
        case .installationAlreadyRunning: "A model setup is already running. Wait for it to finish or cancel it before starting another."
        case .cancelled: "The local model task was cancelled before it started."
        }
    }
}

struct HotkeyState: Codable {
    var keyCode: UInt16 = 49
    var control = true
    var shift = true
    var option = false
    var command = false
    static let globe = HotkeyState(keyCode: 63, control: false, shift: false)
    var label: String { keyCode == 63 ? "Globe / Fn" : keyCode == 54 && command ? "Right Command" : "\(control ? "Control + " : "")\(shift ? "Shift + " : "")\(option ? "Option + " : "")\(command ? "Command + " : "")Space" }
    func matches(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.control, .shift, .option, .command])
        var expected: NSEvent.ModifierFlags = []
        if control { expected.insert(.control) }
        if shift { expected.insert(.shift) }
        if option { expected.insert(.option) }
        if command { expected.insert(.command) }
        return event.keyCode == keyCode && flags == expected
    }
}

@MainActor
final class MainWindow: NSWindowController {
    var onSave: ((DictationPreferences, HotkeyState) -> Void)?
    var onInstall: (() -> Void)?
    var onPermissions: (() -> Void)?
    private let speech = NSPopUpButton()
    private let cleanup = NSPopUpButton()
    private let speechDetails = NSTextField(wrappingLabelWithString: "")
    private let cleanupDetails = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "Choose local speech and cleanup models. Install only the ones you want.")
    private let hotkey = NSTextField(labelWithString: "Control + Shift + Space")
    private let history = NSButton(checkboxWithTitle: "Keep a local transcript history", target: nil, action: nil)
    private var preferences = DictationPreferences()
    private var binding = HotkeyState()
    private let installButton = NSButton(title: "Select, Install, and Use", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private var changeKeyButton: NSButton!
    private var permissionButton: NSButton!
    private let onboarding: Bool

    init(preferences: DictationPreferences, binding: HotkeyState, onboarding: Bool) {
        // Preselect the live setup only in the first-run form. Do not start a
        // worker or download a model until the user confirms the selection.
        #if arch(arm64)
        let preferences = onboarding ? DictationPreferences(speechModel: .full) : preferences
        let binding = onboarding ? HotkeyState.globe : binding
        #endif
        self.preferences = preferences
        self.binding = binding
        self.onboarding = onboarding
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 560, height: 600))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(calibratedWhite: 0.075, alpha: 1).cgColor
        let title = NSTextField(labelWithString: "Local Dictation")
        title.font = .systemFont(ofSize: 30, weight: .semibold)
        title.textColor = .white
        title.frame = NSRect(x: 28, y: 544, width: 500, height: 38)
        root.addSubview(title)
        let subtitle = NSTextField(wrappingLabelWithString: "Dictate into the app you choose. Speech and cleanup stay on this Mac.")
        subtitle.textColor = .secondaryLabelColor
        subtitle.frame = NSRect(x: 30, y: 507, width: 500, height: 30)
        root.addSubview(subtitle)

        Self.addLabel("Speech model", y: 468, to: root)
        for model in SpeechModel.allCases { speech.addItem(withTitle: model.name); speech.lastItem?.representedObject = model.rawValue }
        speech.selectItem(at: SpeechModel.allCases.firstIndex(of: preferences.speechModel) ?? 0)
        speech.frame = NSRect(x: 28, y: 424, width: 504, height: 30)
        root.addSubview(speech)
        speechDetails.textColor = .secondaryLabelColor
        speechDetails.font = .systemFont(ofSize: 12.5)
        speechDetails.frame = NSRect(x: 30, y: 389, width: 500, height: 30)
        root.addSubview(speechDetails)

        Self.addLabel("Cleanup model", y: 354, to: root)
        for model in CleanupModel.allCases { cleanup.addItem(withTitle: model.name); cleanup.lastItem?.representedObject = model.rawValue }
        cleanup.selectItem(at: CleanupModel.allCases.firstIndex(of: preferences.cleanupModel) ?? 0)
        cleanup.frame = NSRect(x: 28, y: 310, width: 504, height: 30)
        root.addSubview(cleanup)
        cleanupDetails.textColor = .secondaryLabelColor
        cleanupDetails.font = .systemFont(ofSize: 12.5)
        cleanupDetails.frame = NSRect(x: 30, y: 275, width: 500, height: 30)
        root.addSubview(cleanupDetails)

        Self.addLabel("Hold-to-talk shortcut", y: 234, to: root)
        hotkey.stringValue = binding.label
        hotkey.frame = NSRect(x: 30, y: 200, width: 300, height: 25)
        root.addSubview(hotkey)
        changeKeyButton = NSButton(title: "Change shortcut…", target: nil, action: nil)
        changeKeyButton.frame = NSRect(x: 355, y: 196, width: 176, height: 30)
        root.addSubview(changeKeyButton)
        history.state = preferences.keepHistory ? .on : .off
        history.frame = NSRect(x: 28, y: 160, width: 500, height: 25)
        root.addSubview(history)
        status.textColor = .secondaryLabelColor
        status.frame = NSRect(x: 30, y: 98, width: 500, height: 52)
        root.addSubview(status)
        installButton.frame = NSRect(x: 28, y: 54, width: 388, height: 38)
        installButton.bezelStyle = .rounded
        installButton.keyEquivalent = "\r"
        root.addSubview(installButton)
        cancelButton.frame = NSRect(x: 424, y: 54, width: 108, height: 38)
        cancelButton.bezelStyle = .rounded
        cancelButton.isEnabled = false
        root.addSubview(cancelButton)
        permissionButton = NSButton(title: "Microphone and shortcut permissions…", target: nil, action: nil)
        permissionButton.frame = NSRect(x: 28, y: 14, width: 504, height: 28)
        root.addSubview(permissionButton)
        let window = NSWindow(contentRect: root.bounds, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Local Dictation"
        window.appearance = NSAppearance(named: .darkAqua)
        window.center()
        window.contentView = root
        super.init(window: window)
        speech.target = self; speech.action = #selector(selectionChanged)
        cleanup.target = self; cleanup.action = #selector(selectionChanged)
        changeKeyButton.target = self; changeKeyButton.action = #selector(changeShortcut)
        installButton.target = self; installButton.action = #selector(installSelected)
        cancelButton.target = self; cancelButton.action = #selector(cancelInstall)
        permissionButton.target = self; permissionButton.action = #selector(openPermissions)
        selectionChanged()
    }

    required init?(coder: NSCoder) { nil }

    private static func addLabel(_ text: String, y: CGFloat, to view: NSView) {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.textColor = .white
        label.frame = NSRect(x: 30, y: y, width: 500, height: 23)
        view.addSubview(label)
    }

    @objc private func selectionChanged() {
        guard let s = speech.selectedItem?.representedObject as? String, let speechModel = SpeechModel(rawValue: s),
              let c = cleanup.selectedItem?.representedObject as? String, let cleanupModel = CleanupModel(rawValue: c) else { return }
        cleanup.isEnabled = !speechModel.live
        if speechModel.live { cleanup.selectItem(at: 0) }
        preferences.speechModel = speechModel
        preferences.cleanupModel = speechModel.live ? .off : cleanupModel
        speechDetails.stringValue = speechModel.detail
        cleanupDetails.stringValue = speechModel.live ? "Semi-formal English, lists, and sentence corrections run with live speech." : cleanupModel.detail
        let installedSpeech = RuntimeBridge.isInstalled(speechModel)
        let installedCleanup = RuntimeBridge.isInstalled(cleanupModel)
        installButton.title = onboarding || !installedSpeech || !installedCleanup ? "Select, Install, and Use" : "Use These Models"
        if speechModel.live {
            status.stringValue = "Say “what I really mean is” to replace the last dictated sentence. Start with “numbered list” or “bullet points” for lists."
        } else if speechModel == .apple {
            status.stringValue = "Apple Speech will run only when macOS says on-device recognition is available. It will never switch to network speech."
        } else if installedSpeech && installedCleanup {
            status.stringValue = "Selected models are installed. Their files stay in this account's Application Support folder."
        } else {
            status.stringValue = "Model files download only after you select this action. No Hugging Face account or token is used."
        }
    }

    @objc private func changeShortcut() {
        let alert = NSAlert()
        alert.messageText = "Choose a hold-to-talk shortcut"
        alert.informativeText = "Hold Globe / Fn to speak. Other shortcuts are available when another app uses Globe."
        alert.addButton(withTitle: "Control + Shift + Space")
        alert.addButton(withTitle: "Control + Option + Space")
        alert.addButton(withTitle: "Right Command")
        alert.addButton(withTitle: "Globe / Fn")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: binding = HotkeyState(keyCode: 49, control: true, shift: true, option: false, command: false)
        case .alertSecondButtonReturn: binding = HotkeyState(keyCode: 49, control: true, shift: false, option: true, command: false)
        case .alertThirdButtonReturn: binding = HotkeyState(keyCode: 54, control: false, shift: false, option: false, command: true)
        case NSApplication.ModalResponse(rawValue: 1003): binding = .globe
        default: return
        }
        hotkey.stringValue = binding.label
    }

    @objc private func installSelected() {
        guard let s = speech.selectedItem?.representedObject as? String, let speechModel = SpeechModel(rawValue: s),
              let c = cleanup.selectedItem?.representedObject as? String, let cleanupModel = CleanupModel(rawValue: c) else { return }
        preferences.speechModel = speechModel
        preferences.cleanupModel = cleanupModel
        preferences.keepHistory = history.state == .on
        if speechModel.live && RuntimeBridge.isInstalled(speechModel) &&
            FileManager.default.isExecutableFile(atPath: RuntimeBridge.support.appendingPathComponent("live/.venv/bin/python").path) {
            onSave?(preferences, binding)
            status.stringValue = "Saved. Loading speech on this Mac…"
            return
        }
        status.stringValue = "Preparing selected models…"
        installButton.isEnabled = false
        cancelButton.isEnabled = true
        RuntimeBridge.install(speech: speechModel, cleanup: cleanupModel, progress: { [weak self] line in
            Task { @MainActor in self?.status.stringValue = line }
        }) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.installButton.isEnabled = true
                self.cancelButton.isEnabled = false
                switch result {
                case .success:
                    self.status.stringValue = "Ready. Audio and text stay on this Mac. Hold \(self.binding.label) in any app to dictate."
                    self.onSave?(self.preferences, self.binding)
                case .failure(let error):
                    self.status.stringValue = "\(error.localizedDescription) You can retry or choose another model."
                }
                self.selectionChangedAfterInstall()
            }
        }
    }

    @objc private func cancelInstall() {
        status.stringValue = "Cancelling. You can retry; completed downloads stay available."
        cancelButton.isEnabled = false
        RuntimeBridge.cancelInstall()
    }

    private func selectionChangedAfterInstall() {
        let prior = status.stringValue
        selectionChanged()
        status.stringValue = prior
    }

    @objc private func openPermissions() { onPermissions?() }

    func showStatus(_ text: String) { status.stringValue = text }

    func savedValues() -> (DictationPreferences, HotkeyState) {
        preferences.keepHistory = history.state == .on
        return (preferences, binding)
    }
}

// This menu-bar app has no Edit menu to dispatch key equivalents.
@MainActor
private final class ReviewWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              let editor = firstResponder as? NSTextView else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "a": editor.selectAll(nil)
        case "c": editor.copy(nil)
        case "v" where editor.isEditable: editor.paste(nil)
        case "x" where editor.isEditable: editor.cut(nil)
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
}

@MainActor
final class ResultWindow: NSWindowController {
    private let onInsert: ((String) -> Void)?
    private let raw = NSTextView(frame: NSRect(x: 0, y: 0, width: 288, height: 288))
    private let cleaned = NSTextView(frame: NSRect(x: 0, y: 0, width: 288, height: 288))
    private let status = NSTextField(wrappingLabelWithString: "Review the words before inserting them.")
    private let insertClean = NSButton(title: "Insert cleaned text", target: nil, action: nil)
    init(rawText: String, cleanedText: String?, warning: String? = nil, onInsert: ((String) -> Void)? = nil) {
        self.onInsert = onInsert
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 490))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 1).cgColor
        let title = NSTextField(labelWithString: "Review dictation")
        title.font = .systemFont(ofSize: 22, weight: .semibold)
        title.textColor = .white
        title.frame = NSRect(x: 24, y: 448, width: 590, height: 30)
        root.addSubview(title)
        let rawTitle = NSTextField(labelWithString: "Speech result")
        rawTitle.frame = NSRect(x: 24, y: 414, width: 280, height: 20)
        root.addSubview(rawTitle)
        let cleanTitle = NSTextField(labelWithString: "Cleaned text")
        cleanTitle.frame = NSRect(x: 326, y: 414, width: 280, height: 20)
        root.addSubview(cleanTitle)
        raw.string = rawText; raw.isEditable = true; raw.font = .systemFont(ofSize: 14)
        cleaned.string = cleanedText ?? "Cleanup is off or did not finish. Use the speech result on the left."; cleaned.isEditable = true; cleaned.font = .systemFont(ofSize: 14)
        Self.addScroll(raw, frame: NSRect(x: 24, y: 116, width: 288, height: 288), to: root)
        Self.addScroll(cleaned, frame: NSRect(x: 326, y: 116, width: 288, height: 288), to: root)
        status.stringValue = warning ?? "Check names and numbers. Nothing is inserted until you choose a button."
        status.textColor = warning == nil ? .secondaryLabelColor : .systemOrange
        status.frame = NSRect(x: 26, y: 68, width: 590, height: 38)
        root.addSubview(status)
        let insertRaw = NSButton(title: onInsert == nil ? "Copy speech result" : "Insert speech result", target: nil, action: nil)
        insertRaw.frame = NSRect(x: 24, y: 20, width: 278, height: 36)
        root.addSubview(insertRaw)
        insertClean.frame = NSRect(x: 326, y: 20, width: 288, height: 36)
        insertClean.isEnabled = cleanedText != nil && onInsert != nil
        root.addSubview(insertClean)
        let window = ReviewWindow(contentRect: root.bounds, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Local Dictation"
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = root
        window.initialFirstResponder = raw
        window.center()
        super.init(window: window)
        insertRaw.target = self; insertRaw.action = #selector(useOriginal)
        insertClean.target = self; insertClean.action = #selector(insertFormatted)
    }

    required init?(coder: NSCoder) { nil }

    private static func addScroll(_ text: NSTextView, frame: NSRect, to view: NSView) {
        let scroll = NSScrollView(frame: frame)
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = text
        text.isRichText = false
        text.allowsUndo = true
        text.backgroundColor = NSColor(calibratedWhite: 0.13, alpha: 1)
        text.textColor = .white
        view.addSubview(scroll)
    }

    func copySpeechResult(to board: NSPasteboard) -> Bool {
        TranscriptClipboard.copy(raw.string, to: board)
    }

    @objc private func useOriginal() {
        if let onInsert { onInsert(raw.string); return }
        showNotice(copySpeechResult(to: .general) ? "Speech result copied. Paste it with ⌘V." : "Could not copy the speech result.")
    }
    @objc private func insertFormatted() { onInsert?(cleaned.string) }
    func showNotice(_ text: String) { status.stringValue = text }
}

@MainActor
final class FisprApp: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var settingsWindow: MainWindow?
    private var resultWindow: ResultWindow?
    private var uncopiedText: String?
    private let capture = DictationCapture()
    private let live = LiveWorker()
    private let preview = LivePreview()
    private var terminalStart = Date.distantPast
    private var cancelKey: DictationEscape?
    private var globeBusy: Bool {
        binding.keyCode == 63 && !NSRunningApplication.runningApplications(withBundleIdentifier: "com.electron.wispr-flow").isEmpty
    }
    private var activeBinding: HotkeyState { globeBusy ? HotkeyState() : binding }
    private var gesture = GlobeGesture()
    private let indicator = RecordingIndicator()
    private var globeStart: DispatchWorkItem?
    private var authorizationCheck: Timer?
    private var preferences = DictationPreferences()
    private var binding = HotkeyState()
    private var monitors: [Any] = []
    private var held = false
    private var captureActive = false
    private var focusedTarget: FocusedEditTarget?
    private var terminalClick = TerminalClick()
    private var insertionStatus = "idle"
    private var latestPartial = ""
    private var sessions = SessionGate()
    private var activeSessionID: UInt64?
    private var captureSpeechModel: SpeechModel = .apple
    private var captureCleanupModel: CleanupModel = .off

    func applicationDidFinishLaunching(_ notification: Notification) {
        loadPreferences()
        NSApp.setActivationPolicy(.accessory)
        capture.onPartial = { [weak self] sessionID, text in
            Task { @MainActor in
                guard let self, self.isCurrentSession(sessionID) else { return }
                self.latestPartial = text
                self.statusItem.button?.toolTip = text
            }
        }
        capture.onLimit = { [weak self] sessionID in
            Task { @MainActor in
                guard let self, self.isCurrentSession(sessionID) else { return }
                self.endHolding()
                self.statusItem.button?.toolTip = "90 second limit reached"
            }
        }
        capture.onSpeechResult = { [weak self] sessionID, result in
            Task { @MainActor in self?.receivedSpeech(result, sessionID: sessionID) }
        }
        buildMenu()
        live.onReady = { [weak self] in self?.readyForDictation() }
        live.onUpdate = { [weak self] id, text, final, heard in
            self?.receivedLive(id, text: text, final: final, heard: heard)
        }
        live.onFailure = { [weak self] issue in
            guard let self else { return }
            let last = self.latestPartial
            let session = self.activeSessionID
            self.invalidateSession()
            self.refreshStatus()
            self.statusItem.button?.title = "!"
            self.statusItem.button?.toolTip = issue
            if session != nil, !last.isEmpty { self.recover(last, partial: true) }
        }
        live.load(preferences.speechModel)
        refreshStatus()
        installMonitors()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(frontAppChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        for notification in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(workspaceChanged(_:)), name: notification, object: nil)
        }
        for notification in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                             NSWorkspace.screensDidSleepNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(stopForSleep), name: notification, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(stopForSleep),
                                                             name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        if CommandLine.arguments.contains("--permissions") { requestPermissions() }
        if !UserDefaults.standard.bool(forKey: "configured") { openSettings(onboarding: true) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitors.forEach(NSEvent.removeMonitor)
        invalidateSession()
        live.stop()
        RuntimeBridge.terminateActiveProcessAndWait()
    }

    private func loadPreferences() {
        if let data = UserDefaults.standard.data(forKey: "preferences"), let stored = try? JSONDecoder().decode(DictationPreferences.self, from: data) { preferences = stored }
        if let data = UserDefaults.standard.data(forKey: "hotkey"), let stored = try? JSONDecoder().decode(HotkeyState.self, from: data) { binding = stored }
    }

    private func savePreferences(_ values: DictationPreferences, _ key: HotkeyState) {
        invalidateSession()
        preferences = values
        binding = key
        if !values.keepHistory { UserDefaults.standard.removeObject(forKey: "history") }
        UserDefaults.standard.set(try? JSONEncoder().encode(values), forKey: "preferences")
        UserDefaults.standard.set(try? JSONEncoder().encode(key), forKey: "hotkey")
        UserDefaults.standard.set(true, forKey: "configured")
        live.load(values.speechModel)
        rebuildMenu()
    }

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.title = "LD"
        statusItem.button?.toolTip = "Local Dictation"
        rebuildMenu()
    }

    private func rebuildMenu() {
        guard let statusItem else { return }
        let menu = NSMenu()
        let tip = NSMenuItem(title: activeBinding.keyCode == 63 ? "Hold Fn to talk or double-tap for hands-free" :
                                "Hold \(activeBinding.label) to dictate", action: nil, keyEquivalent: "")
        tip.isEnabled = false
        menu.addItem(tip)
        if uncopiedText != nil {
            let recover = NSMenuItem(title: "Recover dictation…", action: #selector(openUncopiedText), keyEquivalent: "")
            recover.target = self
            menu.addItem(recover)
        }
        if gesture.latched {
            let stop = NSMenuItem(title: "Finish hands-free dictation", action: #selector(finishHandsFree), keyEquivalent: "")
            stop.target = self
            menu.addItem(stop)
        }
        if globeBusy {
            let use = NSMenuItem(title: "Use Globe / Fn and quit Wispr Flow", action: #selector(takeGlobe), keyEquivalent: "")
            use.target = self
            menu.addItem(use)
        }
        if preferences.speechModel.live {
            for (title, action) in [("Learn a correction…", #selector(learn)), ("Check permissions…", #selector(requestPermissions)), ("Reload speech model", #selector(reload))] {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettingsMenu), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        let quit = NSMenuItem(title: "Quit Local Dictation", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        statusItem.menu = menu
    }

    private func installMonitors() {
        let events: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp,
                                            .leftMouseDragged, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] event in
            Task { @MainActor in self?.handleHotkey(event) }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
            Task { @MainActor in self?.handleHotkey(event) }
            return event
        }) { monitors.append(local) }
    }

    @objc private func frontAppChanged(_ notification: Notification) {
        // Activation for the clicked Terminal may arrive after mouse-up.
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if app?.bundleIdentifier != "com.apple.Terminal" { terminalClick.cancel() }
        focusedTarget?.interruptTerminal(unlessActivated: app?.processIdentifier)
    }

    private func handleHotkey(_ event: NSEvent) {
        if [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .otherMouseDown].contains(event.type) {
            if terminalClick.handle(event, recording: captureActive && held && captureSpeechModel.live, target: &focusedTarget) {
                terminalStart = .distantPast
                preview.placement = DictationPlacement.capture(focusedTarget?.processID)
                indicator.move(to: preview.placement)
            }
            return
        }
        if event.type == .keyDown, event.keyCode == 53, preview.showingRecovery,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            // Fallback if another application already reserved Escape.
            preview.hide()
            return
        }
        if event.type == .keyDown, event.keyCode == 53, activeSessionID != nil {
            cancelRecording()
            return
        }
        if event.type == .keyDown {
            if !FocusedEditTarget.isTyping(event) { terminalClick.cancel() }
            focusedTarget?.noteKey(event)
        }
        if binding.keyCode == 63 {
            if event.keyCode == 63 && event.type == .flagsChanged && !globeBusy {
                let down = event.modifierFlags.contains(.function)
                let modifiers = event.modifierFlags.intersection([.command, .option, .shift, .control])
                if down && !modifiers.isEmpty && !gesture.latched { handleGlobe(gesture.interrupt(recording: held)); return }
                handleGlobe(gesture.transition(down: down, time: event.timestamp))
                return
            }
            // A key breaks a pending shortcut, but cannot end an active recording.
            if event.type == .keyDown || event.type == .flagsChanged {
                handleGlobe(gesture.interrupt(recording: held))
            }
            if event.keyCode != 49 || !globeBusy { return }
        }
        let binding = activeBinding
        if binding.keyCode == 54 {
            guard event.type == .flagsChanged && event.keyCode == 54 else { return }
            if event.modifierFlags.contains(.command) { startHolding() }
            else { endHolding() }
            return
        }
        if event.type == .keyUp && event.keyCode == binding.keyCode {
            endHolding()
            return
        }
        guard binding.matches(event) else { return }
        if event.type == .keyDown {
            guard !event.isARepeat else { return }
            startHolding()
        }
    }

    private func cancelRecording() {
        guard activeSessionID != nil else { return }
        if captureSpeechModel.live { _ = focusedTarget?.revise("") }
        insertionStatus = "cancelled"
        invalidateSession()
    }

    private func handleGlobe(_ action: GlobeGesture.Action) {
        switch action {
        case .none: break
        case .prepareHold:
            globeStart?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.startHolding() }
            globeStart = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.09, execute: work)
        case .discardTap, .cancel:
            globeStart?.cancel()
            if held {
                if captureSpeechModel.live { _ = focusedTarget?.revise("") }
                invalidateSession(resetGesture: action == .cancel)
            }
        case .latch:
            globeStart?.cancel()
            startHolding()
            if held { rebuildMenu() } else { gesture = GlobeGesture() }
        case .finish:
            globeStart?.cancel()
            endHolding()
        }
    }

    @objc private func stopForSleep() {
        if held { endHolding() }
        globeStart?.cancel()
        gesture = GlobeGesture()
    }

    @objc private func finishHandsFree() { endHolding() }

    private func startHolding() {
        guard !held else { return }
        preview.hide()
        preview.placement = DictationPlacement.capture(NSWorkspace.shared.frontmostApplication?.processIdentifier)
        if preferences.speechModel.live {
            guard live.ready else {
                statusItem.button?.toolTip = "Loading speech. If this persists, reload the model."
                preview.notice("Local Dictation is loading. Try again when LD appears.")
                return
            }
            guard activeSessionID == nil else { return }
        }
        latestPartial = ""
        terminalStart = .distantPast
        terminalClick.cancel()
        if let previous = activeSessionID { RuntimeBridge.cancelSession(previous) }
        if captureActive { captureActive = false; capture.cancel() }
        focusedTarget = nil
        let sessionID = sessions.begin()
        activeSessionID = sessionID
        RuntimeBridge.activateSession(sessionID)
        captureSpeechModel = preferences.speechModel
        captureCleanupModel = preferences.cleanupModel
        held = true
        beginWhenAuthorized(sessionID: sessionID, model: captureSpeechModel)
    }

    private func endHolding() {
        guard held else { return }
        held = false
        gesture = GlobeGesture()
        indicator.hide()
        rebuildMenu()
        refreshStatus()
        if captureActive {
            captureActive = false
            statusItem.button?.title = "LD"
            capture.stopAndTranscribe()
            if captureSpeechModel.live {
                terminalClick.finish(target: &focusedTarget)
                live.finish()
            }
        } else if let sessionID = activeSessionID {
            invalidateSession(matching: sessionID)
        }
    }

    private func beginWhenAuthorized(sessionID: UInt64, model: SpeechModel) {
        guard !captureActive else { return }
        let speechStatus: SFSpeechRecognizerAuthorizationStatus = model == .apple ? SFSpeechRecognizer.authorizationStatus() : .authorized
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let continueCapture = { [weak self] in
            Task { @MainActor in
                guard let self, self.held, self.isCurrentSession(sessionID) else { return }
                let access = DictationAccess.resolve(model: model,
                    microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                    speech: model != .apple || SFSpeechRecognizer.authorizationStatus() == .authorized,
                    accessibility: AXIsProcessTrusted())
                if case .blocked(let message) = access {
                    self.invalidateSession(matching: sessionID)
                    self.statusItem.button?.toolTip = message
                    self.preview.notice(message)
                    return
                }
                do {
                    if access == .insert, let processID = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                        self.focusedTarget = FocusedEditTarget.capture(processID: processID, live: model.live)
                    } else { self.focusedTarget = nil }
                    // Give the user time to click the intended Terminal window
                    // before committing any words to the original prompt.
                    self.terminalStart = Date(timeIntervalSinceNow: 0.9)
                    let audio = model.live ? self.live.begin(sessionID) : nil
                    let level = MicrophoneLevel()
                    let handsFree = self.gesture.latched
                    try self.capture.start(model: model, sessionID: sessionID, live: audio, level: level, handsFree: handsFree)
                    self.indicator.show(level: level, handsFree: handsFree, placement: self.preview.placement)
                    self.refreshStatus()
                    self.captureActive = true
                    self.statusItem.button?.title = "●"
                    self.statusItem.button?.toolTip = handsFree ? "Hands-free. Tap Fn to finish." :
                        "Listening on this Mac. Release the shortcut to finish."
                } catch {
                    self.capture.cancel()
                    self.invalidateSession(matching: sessionID)
                    self.settingsWindow?.showStatus(error.localizedDescription)
                    self.statusItem.button?.toolTip = error.localizedDescription
                    self.preview.notice(error.localizedDescription)
                }
            }
        }
        func requestMic() {
            if micStatus == .notDetermined { AVCaptureDevice.requestAccess(for: .audio) { _ in _ = continueCapture() } }
            else { _ = continueCapture() }
        }
        if model == .apple && speechStatus == .notDetermined {
            SFSpeechRecognizer.requestAuthorization { _ in requestMic() }
        } else { requestMic() }
    }

    private func isCurrentSession(_ sessionID: UInt64) -> Bool {
        sessions.accepts(sessionID) && activeSessionID == sessionID
    }

    private func invalidateSession(matching sessionID: UInt64? = nil, resetGesture: Bool = true) {
        if let sessionID, activeSessionID != sessionID { return }
        globeStart?.cancel()
        let wasLatched = gesture.latched
        if resetGesture { gesture = GlobeGesture() }
        indicator.hide()
        if wasLatched { rebuildMenu() }
        live.cancel()
        cancelKey = nil
        preview.hide()
        let oldSession = activeSessionID
        sessions.invalidate()
        activeSessionID = nil
        held = false
        refreshStatus()
        focusedTarget = nil
        if captureActive { captureActive = false }
        capture.cancel()
        if let oldSession { RuntimeBridge.cancelSession(oldSession) }
        statusItem?.button?.title = "LD"
    }

    @objc private func workspaceChanged(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == "com.electron.wispr-flow" else { return }
        globeStart?.cancel()
        gesture = GlobeGesture()
        if held { endHolding() }
        rebuildMenu()
        readyForDictation()
    }

    private func refreshStatus() {
        // Expose setup state without any microphone data, focused text or transcript.
        let status: [String: Any] = [
            "insertion": insertionStatus,
            "mode": held ? (gesture.latched ? "hands-free" : "hold") : "idle",
            "model": preferences.speechModel.rawValue,
            "loaded": live.ready,
            "shortcut": activeBinding.label,
            "microphone": AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            "accessibility": AXIsProcessTrusted()
        ]
        UserDefaults.standard.set(status, forKey: "setupStatus")
    }

    private func readyForDictation() {
        refreshStatus()
        statusItem.button?.title = "LD"
        statusItem.button?.toolTip = "Hold \(activeBinding.label) to dictate"
    }

    @objc private func reload() {
        invalidateSession()
        live.load(preferences.speechModel)
    }

    @objc private func takeGlobe() {
        guard AXIsProcessTrusted(), AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            requestPermissions()
            return
        }
        guard !preferences.speechModel.live || live.ready else { return }
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: "com.electron.wispr-flow") {
            app.terminate()
        }
    }

    @objc private func requestPermissions() {
        refreshStatus()
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                if granted { Task { @MainActor in self?.requestPermissions() } }
            }
        case .authorized:
            if !AXIsProcessTrusted() {
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
                authorizationCheck?.invalidate()
                authorizationCheck = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
                    guard AXIsProcessTrusted() else { return }
                    timer.invalidate()
                    Task { @MainActor in
                        self?.readyForDictation()
                        self?.monitors.forEach(NSEvent.removeMonitor)
                        self?.monitors.removeAll()
                        self?.installMonitors()
                    }
                }
            } else { readyForDictation() }
        default:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
        }
    }

    @objc private func learn() {
        let alert = NSAlert()
        alert.messageText = "Learn a correction"
        alert.informativeText = "Enter a recurring mishearing and its spelling. Leave the second field blank to forget an entry. Changes apply from the next dictation."
        let fields = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 70))
        let heard = NSTextField(frame: NSRect(x: 0, y: 38, width: 320, height: 26))
        let written = NSTextField(frame: NSRect(x: 0, y: 4, width: 320, height: 26))
        heard.placeholderString = "What you saw"
        written.placeholderString = "What to write"
        fields.addSubview(heard)
        fields.addSubview(written)
        heard.nextKeyView = written
        alert.accessoryView = fields
        alert.window.initialFirstResponder = heard
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let key = heard.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let value = written.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.count <= 100, value.count <= 160 else { NSSound.beep(); return }
        do {
            let url = RuntimeBridge.support.appendingPathComponent("vocabulary.json")
            var terms: [String: String] = [:]
            if FileManager.default.fileExists(atPath: url.path) {
                terms = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
            }
            terms[key] = value.isEmpty ? nil : value
            let encoded = try JSONEncoder().encode(terms)
            guard terms.count <= 256, encoded.count <= 65536 else { NSSound.beep(); return }
            try encoded.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { NSAlert(error: error).runModal() }
    }

    private func recover(_ text: String, partial: Bool = false) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let copied = TranscriptClipboard.copy(text, to: .general)
        if !copied {
            uncopiedText = text
            rebuildMenu()
        }
        preview.recoveryNotice(copied: copied, partial: partial)
    }

    @objc private func openUncopiedText() {
        guard let text = uncopiedText else { return }
        uncopiedText = nil
        rebuildMenu()
        preview.hide()
        let window = ResultWindow(rawText: text, cleanedText: nil, warning: "The clipboard was unavailable. Try copying again.")
        resultWindow = window
        window.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func receivedLive(_ id: UInt64, text: String, final: Bool, heard: Bool, retry: Bool = true) {
        guard isCurrentSession(id) else { return }
        latestPartial = text
        if !final {
            guard held, !text.isEmpty else { return }
            terminalClick.finish(target: &focusedTarget, final: false)
            if focusedTarget?.isTerminal == true && Date() < terminalStart { return }
        }
        let state = focusedTarget?.revise(text) ?? .unsupported
        if !final {
            if focusedTarget?.terminalDraft.started == true, cancelKey == nil {
                // Consume Escape before Codex can treat it as a request to stop its agent.
                cancelKey = DictationEscape { [weak self] in self?.cancelRecording() }
                insertionStatus = "live Terminal draft"
                refreshStatus()
            }
            return
        }
        // Fn can be released before Codex has drawn the last partial. Recheck
        // once, without replaying an edit that might already have been sent.
        if retry, state == .changed, let target = focusedTarget, !target.interrupted,
           target.terminalDraft.started, !target.terminalDraft.uncertain {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                self?.receivedLive(id, text: text, final: true, heard: heard, retry: false)
            }
            return
        }
        defer { refreshStatus() }
        cancelKey = nil
        preview.hide()
        sessions.invalidate()
        activeSessionID = nil
        RuntimeBridge.cancelSession(id)
        readyForDictation()
        let target = focusedTarget
        focusedTarget = nil
        latestPartial = ""
        guard heard else {
            insertionStatus = "no speech"
            preview.notice("Local Dictation heard no speech. Check the microphone input in Sound settings.")
            return
        }
        guard !text.isEmpty else { insertionStatus = "empty"; return }
        if preferences.keepHistory { saveHistory(text) }
        switch state {
        case .inserted: insertionStatus = target?.isTerminal == true ? "inserted in Terminal" : "inserted"
        case .unsupported:
            guard let target, target.isStillFocused() else {
                if let target { insertionStatus = target.interrupted ? "interrupted" : "focus changed" }
                else { insertionStatus = "no eligible destination" }
                recover(text)
                return
            }
            if target.insertWithAccessibility(text) {
                insertionStatus = "inserted"
            } else {
                paste(text, into: target) { [weak self] warning in
                    self?.insertionStatus = warning ?? "paste shortcut posted"
                    if warning != nil { self?.recover(text) }
                }
            }
        case .changed:
            insertionStatus = "draft changed"
            recover(text)
        }
    }


    private func receivedSpeech(_ result: Result<String, Error>, sessionID: UInt64) {
        guard isCurrentSession(sessionID) else { return }
        if held { endHolding() }
        switch result {
        case .failure(let error):
            invalidateSession(matching: sessionID)
            statusItem.button?.toolTip = error.localizedDescription
        case .success(let transcript):
            let raw = String(transcript.prefix(12_000)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else {
                invalidateSession(matching: sessionID)
                statusItem.button?.toolTip = CaptureError.noSpeech.localizedDescription
                return
            }
            guard captureCleanupModel != .off, RuntimeBridge.isInstalled(captureCleanupModel) else {
                showReview(raw: raw, cleaned: nil, sessionID: sessionID)
                return
            }
            statusItem.button?.toolTip = "Cleaning text locally…"
            RuntimeBridge.clean(raw, model: captureCleanupModel, sessionID: sessionID) { [weak self] result in
                Task { @MainActor in
                    guard let self, self.isCurrentSession(sessionID) else { return }
                    switch result {
                    case .failure(let error):
                        self.showReview(raw: raw, cleaned: nil, warning: "Cleanup failed: \(error.localizedDescription) The speech result is unchanged.", sessionID: sessionID)
                    case .success(let clean):
                        if FactsPreserver.protectedTokens(raw) == FactsPreserver.protectedTokens(clean) {
                            self.showReview(raw: raw, cleaned: clean, sessionID: sessionID)
                        } else {
                            self.showReview(raw: raw, cleaned: nil, warning: "Cleanup changed a name or number. The speech result is shown unchanged.", sessionID: sessionID)
                        }
                    }
                }
            }
        }
    }

    private func showReview(raw: String, cleaned: String?, warning: String? = nil, sessionID: UInt64) {
        guard isCurrentSession(sessionID) else { return }
        sessions.invalidate()
        activeSessionID = nil
        let window = ResultWindow(rawText: raw, cleanedText: cleaned, warning: warning) { [weak self] text in
            self?.insert(text)
        }
        resultWindow = window
        window.showWindow(nil)
        if preferences.keepHistory { saveHistory(raw) }
        statusItem.button?.toolTip = "Dictation is ready for review."
    }

    private func insert(_ text: String) {
        guard let target = focusedTarget, let app = NSRunningApplication(processIdentifier: target.processID), !text.isEmpty else {
            resultWindow?.showNotice("No safe text field was focused when dictation started. Select and copy text from Review instead.")
            return
        }
        app.activate(options: [.activateAllWindows])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard target.isStillFocused() else {
                self?.resultWindow?.showNotice("The original text field or selection changed. Text was not inserted.")
                return
            }
            if target.insertWithAccessibility(text) {
                self?.resultWindow?.close()
                return
            }
            self?.paste(text, into: target) { [weak self] warning in
                if let warning { self?.resultWindow?.showNotice(warning) }
                else { self?.resultWindow?.close() }
            }
        }
    }

    private func paste(_ text: String, into target: FocusedEditTarget, completion: @escaping (String?) -> Void) {
        let pasteText = target.isTerminal ? FocusedEditTarget.terminalLine(text) : text
        let pasteboard = NSPasteboard.general
        guard !pasteText.isEmpty, target.isStillFocused(), let snapshot = PasteboardSnapshot.capture(pasteboard) else {
            completion("The original text field changed or the clipboard could not be preserved. Text was not inserted.")
            return
        }
        guard pasteboard.changeCount == snapshot.changeCount else {
            completion("The clipboard changed. Text was not inserted.")
            return
        }
        pasteboard.clearContents()
        guard pasteboard.setString(pasteText, forType: .string) else {
            _ = snapshot.restore(pasteboard)
            completion("The clipboard could not be prepared. Text was not inserted.")
            return
        }
        let insertedClipboardChange = pasteboard.changeCount
        guard target.isStillFocused(), pasteboard.changeCount == insertedClipboardChange else {
            if pasteboard.changeCount == insertedClipboardChange { _ = snapshot.restore(pasteboard) }
            completion("The original text field or clipboard changed. Text was not inserted.")
            return
        }
        let source = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
        guard let down, let up else {
            if pasteboard.changeCount == insertedClipboardChange { _ = snapshot.restore(pasteboard) }
            completion("The paste shortcut could not be sent. Text was not inserted.")
            return
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(target.processID)
        up.postToPid(target.processID)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            guard pasteboard.changeCount == insertedClipboardChange else { return }
            _ = snapshot.restore(pasteboard)
        }
        completion(nil)
    }

    private func saveHistory(_ text: String) {
        var history = UserDefaults.standard.stringArray(forKey: "history") ?? []
        history.append(text)
        UserDefaults.standard.set(Array(history.suffix(100)), forKey: "history")
    }

    @objc private func openSettingsMenu() { openSettings(onboarding: false) }

    private func openSettings(onboarding: Bool) {
        invalidateSession()
        let values = settingsWindow?.savedValues() ?? (preferences, binding)
        let window = MainWindow(preferences: values.0, binding: values.1, onboarding: onboarding)
        window.onSave = { [weak self] preferences, key in self?.savePreferences(preferences, key) }
        window.onPermissions = { [weak self] in self?.openPrivacySettings() }
        settingsWindow = window
        window.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openPrivacySettings() {
        if preferences.speechModel.live { requestPermissions(); return }
        if !AXIsProcessTrusted() {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            return
        }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }
}

enum FactsPreserver {
    static func protectedTokens(_ text: String) -> [String] {
        let pattern = #"\b[\p{L}\p{N}]+(?:['’\-][\p{L}\p{N}]+)*\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var protected: [String] = []
        var previousEnd = text.startIndex
        var sentenceStart = true
        for match in regex.matches(in: text, range: range) {
            guard let tokenRange = Range(match.range, in: text) else { continue }
            let gap = text[previousEnd..<tokenRange.lowerBound]
            if gap.contains(where: { ".!?\n".contains($0) }) { sentenceStart = true }
            let token = String(text[tokenRange])
            let containsNumber = token.contains(where: { $0.isNumber })
            let letters = token.filter(\.isLetter)
            let uppercase = letters.allSatisfy(\.isUppercase) && letters.count > 1
            let capitalizedName = letters.first?.isUppercase == true && !sentenceStart
            if containsNumber || uppercase || capitalizedName { protected.append(token.lowercased()) }
            sentenceStart = false
            previousEnd = tokenRange.upperBound
        }
        return protected.sorted()
    }
}

#if !FISPR_TEST
@main
enum FisprWlowMain {
    @MainActor static func main() {
        setlocale(LC_CTYPE, "en_US.UTF-8") // wcwidth uses the terminal's UTF-8 character widths.
        let app = NSApplication.shared
        if CommandLine.arguments.contains("--check-terminal") {
            print(FocusedEditTarget.checkTerminal())
            return
        }
        let delegate = FisprApp()
        app.delegate = delegate
        app.run()
    }
}
#endif
