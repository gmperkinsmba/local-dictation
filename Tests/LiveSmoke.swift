import AppKit
import Foundation

/// Exercise the actual worker with generated speech and a real text view. No microphone or global key presses.
@main
enum LiveSmoke {
    @MainActor static func main() async throws {
        let worker = LiveWorker()
        let audio = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.string = "Left 🌿  Right"
        let selection = NSRange(location: "Left 🌿 ".utf16.count, length: 0)
        view.setSelectedRange(selection)
        var draft = InlineDraft(value: view.string, selection: selection)!
        var done = false
        var partials = 0
        var release = Date()
        var began = Date()
        worker.onFailure = { issue in print(issue); exit(2) }
        worker.onUpdate = { _, text, final, _ in
            guard !text.isEmpty || final else { return }
            let edit = draft.revise(text)
            if edit.range.length > 0 || !edit.replacement.isEmpty {
                view.setSelectedRange(edit.range)
                view.insertText(edit.replacement, replacementRange: edit.range)
            }
            guard view.string == draft.value, view.selectedRange() == draft.caret else {
                print("Text or cursor drifted.")
                exit(3)
            }
            if final {
                print("Final update after release in \(Int(Date().timeIntervalSince(release)*1000)) ms")
                done = true
            } else {
                if partials == 0 { print("First text in \(Int(Date().timeIntervalSince(began)*1000)) ms") }
                partials += 1
            }
        }
        worker.load(.full)
        while !worker.ready && Date().timeIntervalSince(began) < 60 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard worker.ready else { print("Model failed to load."); exit(4) }
        let inbox = worker.begin(1)
        began = Date()
        for offset in stride(from: 0, to: audio.count, by: 1600) {
            let chunk = audio.subdata(in: offset..<min(offset+1600, audio.count))
            chunk.withUnsafeBytes { inbox.append($0.baseAddress!, count: $0.count) }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        release = Date()
        worker.finish()
        while !done && Date().timeIntervalSince(release) < 20 {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        worker.stop()
        let normalized = view.string.replacingOccurrences(of: ".", with: "").lowercased()
        guard done, partials > 0, normalized == "left 🌿 1 bam\n2 bam\n3 bam right" else {
            print("Live list or original surrounding text did not match.")
            exit(5)
        }
        print("Live list passed with \(partials) partials.")
    }
}
