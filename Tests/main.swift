import AppKit
import AVFoundation
import Foundation

// Exercise the real review window without changing the user's clipboard.
@MainActor
private final class TestEditor: NSTextView {
    var copied = ""
    override func copy(_ sender: Any?) {
        copied = (string as NSString).substring(with: selectedRange())
    }
    override func paste(_ sender: Any?) { insertText(copied, replacementRange: selectedRange()) }
}

@main
enum TestMain {
    private static let line = "10/22/$1/@2/%3/44/2/9/codex/00000111111"

    private static func checkTerminalDrafts(_ check: (String, Bool) -> Void) {
        let other = line.replacingOccurrences(of: "%3", with: "%4")
        let prompt = CodexPrompt(clients: line)!
        check("one focused client can dictate among background windows",
              CodexPrompt(clients: other.dropLast() + "0\n" + line)?.pane == "%3")
        check("two focused clients are ambiguous", CodexPrompt(clients: line + "\n" + other) == nil)
        check("an inactive client cannot receive speech", CodexPrompt(clients: line.dropLast() + "0") == nil)
        check("a shell cannot receive Codex editing keys",
              CodexPrompt(clients: line.replacingOccurrences(of: "codex", with: "zsh")) == nil)
        check("reject command syntax in pane IDs",
              CodexPrompt(clients: line.replacingOccurrences(of: "%3", with: "%3;")) == nil)
        for i in 0..<11 {
            var unsafe = line
            let at = unsafe.index(unsafe.endIndex, offsetBy: i - 11)
            unsafe.replaceSubrange(at...at, with: unsafe[at] == "0" ? "1" : "0")
            check("require safe tmux state flag \(i)", CodexPrompt(clients: unsafe) == nil)
        }
        check("placeholder after an empty prompt is not user input",
              prompt.beforeCursor("› Ask a question\n", continuing: false) == "")
        check("a cursor wrapped to an empty row adds no phantom space",
              prompt.beforeCursor("› Meet on Tuesday \n                 \n", continuing: true) == "Meet on Tuesday")
        check("do not type into an unrelated terminal row",
              prompt.beforeCursor("  Other text\n", continuing: false) == nil)
        let row = CodexPrompt(clients: line.replacingOccurrences(of: "/2/9/", with: "/5/9/"))!
        check("check the wrapped text only up to the cursor",
              row.beforeCursor("› Meet on    \n  Tue afternoon\n", continuing: false) == "Meet on Tue")
        check("respect wide characters at the cursor",
              row.beforeCursor("› 庭a after\n", continuing: false) == "庭a")
        var draft = TerminalDraft()
        check("start after existing user input",
              draft.plan("Meet on Tuesday", at: prompt, before: "Notes") ==
              .init(move: 0, delete: 0, insert: " Meet on Tuesday"))
        check("do not edit text at another cursor",
              draft.plan("Meet on Wednesday", at: prompt, before: "Notes Meet on Friday") == nil)
        check("do not follow a changed tmux pane",
              draft.plan("Meet on Wednesday", at: CodexPrompt(clients: other)!, before: "Notes Meet on Tuesday") == nil)
        check("correct only the changed suffix",
              draft.plan("Meet on Wednesday", at: prompt, before: "Notes Meet on Tuesday") ==
              .init(move: 0, delete: 7, insert: "Wednesday"))
        draft.noteTyping(" xyz")
        check("avoid backspacing over unverified typing",
              draft.plan("Meet on Wednesday.", at: prompt, before: "Notes Meet on Wednesday abc") == nil)
        check("add punctuation before typed notes",
              draft.plan("Meet on Wednesday.", at: prompt, before: "Notes Meet on Wednesday xyz") ==
              .init(move: 4, delete: 0, insert: "."))
        check("identical final does not repeat a partial",
              draft.plan("Meet on Wednesday.", at: prompt, before: "Notes Meet on Wednesday. xyz") ==
              .init(move: 4, delete: 0, insert: ""))
        check("cancel removes just speech and its leading space",
              draft.plan("", at: prompt, before: "Notes Meet on Wednesday. xyz") ==
              .init(move: 4, delete: " Meet on Wednesday.".count, insert: ""))
        var long = TerminalDraft()
        let paragraph = String(repeating: "Words ", count: 100)
        _ = long.plan(paragraph, at: prompt, before: "")
        check("cannot erase a draft beyond the verified rows",
              long.plan("", at: prompt, before: String(paragraph.suffix(70))) == nil)
        check("a long draft can extend beyond the viewport",
              long.plan(paragraph + "end.", at: prompt, before: String(paragraph.suffix(70))) ==
              .init(move: 0, delete: 0, insert: "end."))
    }

    @MainActor private static func checkTerminalClicks(_ check: (String, Bool) -> Void) {
        // Use distinct AX identities without inspecting a real window or sending input.
        let first = FocusedEditTarget.fixture(element: AXUIElementCreateApplication(101), window: AXUIElementCreateApplication(102))
        let second = FocusedEditTarget.fixture(element: AXUIElementCreateApplication(201), window: AXUIElementCreateApplication(202))
        var target: FocusedEditTarget? = first
        var click = TerminalClick()
        @discardableResult
        func mouse(_ type: NSEvent.EventType, over area: AXUIElement?, focus: FocusedEditTarget? = nil,
                   recording: Bool = true, flags: NSEvent.ModifierFlags = [.function], count: Int = 1, dx: CGFloat = 0) -> Bool {
            let event = NSEvent.mouseEvent(with: type, location: CGPoint(x: 30 + dx, y: 50), modifierFlags: flags,
                                          timestamp: 1, windowNumber: 0, context: nil, eventNumber: 1,
                                          clickCount: count, pressure: 1)!
            return click.handle(event, recording: recording, target: &target,
                                hitTest: { _ in area }, capture: { focus })
        }
        mouse(.leftMouseDown, over: first.element)
        check("Fn-clicking the original prompt keeps Terminal paste enabled",
              mouse(.leftMouseUp, over: first.element, focus: first) && target?.interrupted == false)
        mouse(.leftMouseDown, over: second.element, flags: [])
        check("a click in progress cannot paste into the old window", target == nil)
        check("a hands-free click selects the other Terminal window in the same process",
              mouse(.leftMouseUp, over: second.element, focus: second, flags: []) &&
              target.map { CFEqual($0.element, second.element) } == true)
        target?.interruptTerminal(unlessActivated: second.processID)
        check("a delayed Terminal activation preserves the click", target?.interrupted == false)
        target?.interruptTerminal(unlessActivated: second.processID + 1)
        check("activating another app still blocks paste", target?.interrupted == true)
        target = nil
        mouse(.leftMouseDown, over: second.element)
        check("recording can start with no field and acquire a Terminal prompt",
              mouse(.leftMouseUp, over: second.element, focus: second))
        mouse(.leftMouseDown, over: first.element)
        check("focus must match the clicked text area",
              !mouse(.leftMouseUp, over: first.element, focus: second) && target == nil)
        click.finish(target: &target, buttonDown: false, capture: { first })
        check("a window that finishes activating before Fn release gets the paste",
              target.map { CFEqual($0.element, first.element) } == true)
        mouse(.leftMouseDown, over: first.element)
        mouse(.leftMouseUp, over: first.element, focus: nil)
        click.finish(target: &target, buttonDown: false, capture: { second })
        check("Fn release cannot substitute the wrong Terminal window", target == nil)
        click.finish(target: &target, buttonDown: false, capture: { first })
        check("a stale click cannot survive into another recording", target == nil)
        mouse(.leftMouseDown, over: first.element)
        mouse(.leftMouseUp, over: first.element, focus: nil)
        click.cancel()
        click.finish(target: &target, buttonDown: false, capture: { first })
        check("an interruption cancels a pending Terminal click", target == nil)
        mouse(.leftMouseDown, over: first.element)
        click.finish(target: &target, buttonDown: true, hitTest: { _ in first.element }, capture: { first })
        check("Fn release with the mouse still held cannot choose a window", target == nil)
        mouse(.leftMouseDown, over: first.element)
        click.finish(target: &target, buttonDown: false, hitTest: { _ in second.element }, capture: { first })
        check("a missing mouse-up cannot accept a different area under the pointer", target == nil)
        mouse(.leftMouseDown, over: second.element)
        click.finish(target: &target, buttonDown: false, hitTest: { _ in second.element }, capture: { second })
        check("a consumed mouse-up can recover the same verified Terminal",
              target.map { CFEqual($0.element, second.element) } == true)
        mouse(.leftMouseDown, over: first.element)
        check("a release in another text area is rejected",
              !mouse(.leftMouseUp, over: second.element, focus: second))
        mouse(.leftMouseDown, over: first.element)
        mouse(.leftMouseDragged, over: first.element, dx: 30)
        check("a drag cannot select a paste destination", !mouse(.leftMouseUp, over: first.element, focus: first))
        mouse(.leftMouseDown, over: first.element)
        mouse(.leftMouseDragged, over: first.element, dx: 1)
        check("one point of pointer movement still counts as a click",
              mouse(.leftMouseUp, over: first.element, focus: first, dx: 1))
        mouse(.leftMouseDown, over: second.element)
        check("a release with no click count still completes the original single click",
              mouse(.leftMouseUp, over: second.element, focus: second, count: 0))
        mouse(.leftMouseDown, over: first.element)
        check("a click after recording cannot redirect a pending result",
              !mouse(.leftMouseUp, over: first.element, focus: first, recording: false))
        mouse(.leftMouseDown, over: first.element, flags: [.control])
        check("a Control-click cannot select a prompt", !mouse(.leftMouseUp, over: first.element, focus: first))
        mouse(.leftMouseDown, over: first.element, count: 2)
        check("a double click cannot select a prompt", !mouse(.leftMouseUp, over: first.element, focus: first))
        target = first
        mouse(.leftMouseDown, over: nil)
        check("clicking outside the text area blocks the old paste",
              !mouse(.leftMouseUp, over: nil, focus: first) && target?.interrupted == true)
        mouse(.leftMouseDown, over: first.element)
        check("a failed safety check leaves no destination",
              !mouse(.leftMouseUp, over: first.element, focus: nil) && target == nil)
        click.finish(target: &target, buttonDown: false, capture: { nil })
        check("a selection or secure input at release still blocks the paste", target == nil)
        var draft = InlineDraft(value: "", selection: NSRange(location: 0, length: 0))!
        _ = draft.revise("Already inserted")
        target = .fixture(element: first.element, window: nil, draft: draft)
        mouse(.leftMouseDown, over: second.element)
        check("a live draft in another field cannot be duplicated into Terminal",
              !mouse(.leftMouseUp, over: second.element, focus: second) && target?.draft?.rendered == "Already inserted")
        var speech = TerminalDraft()
        _ = speech.plan("A draft", at: CodexPrompt(clients: line)!, before: "")
        target = .fixture(element: first.element, window: AXUIElementCreateApplication(102), terminalDraft: speech)
        mouse(.leftMouseDown, over: first.element)
        mouse(.leftMouseUp, over: first.element, focus: first)
        check("a click back on the same Terminal keeps the draft",
              target?.terminalDraft.started == true && target?.interrupted == false)
        mouse(.leftMouseDown, over: second.element)
        mouse(.leftMouseUp, over: second.element, focus: second)
        check("clicking another window after live typing never duplicates a prompt",
              target?.terminalDraft.started == true && target?.interrupted == true)
        target = nil
        mouse(.leftMouseDown, over: second.element)
        mouse(.leftMouseUp, over: second.element)
        click.finish(target: &target, final: false, buttonDown: false, capture: { first })
        click.finish(target: &target, final: false, buttonDown: false, capture: { second })
        check("a delayed activation can start live edits before release",
              target.map { CFEqual($0.element, second.element) } == true)
    }

    @MainActor static func main() {
        setlocale(LC_CTYPE, "en_US.UTF-8")
        var failures = 0
        func check(_ name: String, _ condition: Bool) {
            if condition { print("ok  \(name)") }
            else { failures += 1; print("FAIL  \(name)") }
        }
        _ = NSApplication.shared
        checkTerminalDrafts(check)
        checkTerminalClicks(check)
        check("a delivered Fn shortcut still starts live speech without Accessibility",
              DictationAccess.resolve(model: .full, microphone: true, speech: false, accessibility: false) == .copy)
        check("with Accessibility the same shortcut uses automatic insertion",
              DictationAccess.resolve(model: .full, microphone: true, speech: false, accessibility: true) == .insert)
        if case .blocked(let message) = DictationAccess.resolve(model: .nano, microphone: false, speech: true, accessibility: true) {
            check("denied microphone access names the missing permission", message.contains("Microphone"))
        } else { check("denied microphone access blocks capture", false) }
        if case .blocked(let message) = DictationAccess.resolve(model: .apple, microphone: true, speech: false, accessibility: true) {
            check("Apple Speech still requires Speech Recognition", message.contains("Speech Recognition"))
        } else { check("denied Speech Recognition blocks Apple Speech", false) }
        let review = ResultWindow(rawText: "Blue apples", cleanedText: nil)
        let window = review.window!
        let board = NSPasteboard.withUniqueName()
        let speech = window.initialFirstResponder as? NSTextView
        speech?.string = "Green apples"
        speech?.setSelectedRange(NSRange(location: 6, length: 6))
        check("Copy speech result includes edits and ignores the selection",
              review.copySpeechResult(to: board) && board.string(forType: .string) == "Green apples")
        speech?.string = ""
        check("an empty result leaves the clipboard intact",
              !review.copySpeechResult(to: board) && board.string(forType: .string) == "Green apples")
        let transcript = "1. Blue apples\n2. Green pears 🌿\n" + String(repeating: "More words. ", count: 40)
        check("recovery copies the full transcript with list breaks beyond the preview limit",
              TranscriptClipboard.copy(transcript, to: board) && board.string(forType: .string) == transcript)
        let copiedAt = board.changeCount
        check("blank speech does not replace clipboard contents",
              !TranscriptClipboard.copy(" \n\t ", to: board) && board.changeCount == copiedAt)
        check("the recovery notice lasts five seconds", LivePreview.recoveryDuration == 5)
        board.releaseGlobally()
        let editor = TestEditor(frame: NSRect(x: 0, y: 0, width: 220, height: 80))
        editor.string = "Blue apples"
        window.contentView!.addSubview(editor)
        window.makeFirstResponder(editor)
        func press(_ key: String, _ code: UInt16, flags: NSEvent.ModifierFlags = .command) -> Bool {
            window.performKeyEquivalent(with: NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!)
        }
        editor.setSelectedRange(NSRange(location: 5, length: 6))
        check("Review copies only selected text", press("c", 8) && editor.copied == "apples")
        check("Review selects all in the focused editor", press("a", 0) && editor.selectedRange().length == 11)
        check("Review pastes over the selection", press("v", 9) && editor.string == "apples")
        check("Review leaves Control-C alone", !press("c", 8, flags: .control))
        check("speech model catalog has six choices", SpeechModel.allCases.count == 6)
        check("cleanup catalog has three choices", CleanupModel.allCases.count == 3)
        check("Apple Speech needs no downloaded model", SpeechModel.apple.repo == nil)
        check("cleanup off needs no downloaded model", CleanupModel.off.repo == nil)
        check("no MLX worker before first-run confirmation", DictationPreferences().speechModel == .apple)
        let firstRun = MainWindow(preferences: DictationPreferences(), binding: HotkeyState(), onboarding: true)
        let choices = firstRun.savedValues()
        #if arch(arm64)
        check("first launch offers the full live model with Globe",
              choices.0.speechModel == .full && choices.1.label == "Globe / Fn")
        #else
        check("Intel Macs retain Apple Speech", choices.0.speechModel == .apple)
        #endif
        check("first launch leaves history and separate cleanup off",
              !choices.0.keepHistory && choices.0.cleanupModel == .off)
        let existing = DictationPreferences(speechModel: .whisperBase, cleanupModel: .qwenSmall, keepHistory: true)
        let saved = MainWindow(preferences: existing, binding: HotkeyState(), onboarding: false).savedValues()
        check("opening settings preserves existing choices",
              saved.0 == existing && saved.1.label == "Control + Shift + Space")
        check("default cleanup is off", DictationPreferences().cleanupModel == .off)
        var sessions = SessionGate()
        let firstSession = sessions.begin()
        let secondSession = sessions.begin()
        check("a new dictation session rejects stale completion", sessions.accepts(secondSession) && !sessions.accepts(firstSession))
        sessions.invalidate()
        check("settings or cancellation invalidates current completion", !sessions.accepts(secondSession))
        var helpers = HelperStartGate()
        helpers.activateSession(10)
        check("active session may launch a helper", helpers.canStart(sessionID: 10, installationID: nil))
        helpers.cancelSession(10)
        check("cancel blocks a delayed session helper before launch", !helpers.canStart(sessionID: 10, installationID: nil))
        let queuedGateLock = NSLock()
        var queuedGate = HelperStartGate()
        queuedGate.activateSession(20)
        let queuedStarted = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            usleep(50_000)
            queuedGateLock.lock()
            let mayLaunch = queuedGate.canStart(sessionID: 20, installationID: nil)
            queuedGateLock.unlock()
            if mayLaunch { queuedStarted.signal() }
        }
        queuedGateLock.lock()
        queuedGate.cancelSession(20)
        queuedGateLock.unlock()
        check("queued delayed helper never starts after cancellation", queuedStarted.wait(timeout: .now() + 0.1) == .timedOut)
        helpers.activateSession(11)
        check("next session may launch after prior cancellation", helpers.canStart(sessionID: 11, installationID: nil))
        let installID = UUID()
        check("one installation can claim the helper gate", helpers.beginInstallation(installID))
        check("installation helper may launch while active", helpers.canStart(sessionID: nil, installationID: installID))
        helpers.cancelInstallation(installID)
        check("cancel blocks a delayed installation helper before launch", !helpers.canStart(sessionID: nil, installationID: installID))
        helpers.finishInstallation(installID)
        let retryID = UUID()
        check("installation can retry after cancellation", helpers.beginInstallation(retryID) && helpers.canStart(sessionID: nil, installationID: retryID))
        helpers.shutDown()
        check("shutdown blocks active-session and installation launches", !helpers.canStart(sessionID: 11, installationID: nil) && !helpers.canStart(sessionID: nil, installationID: retryID))
        var captureGeneration = SessionGate()
        let transcribingGeneration = captureGeneration.begin()
        let replacementGeneration = captureGeneration.begin()
        check("new capture rejects transcription finishing after await", !captureGeneration.accepts(transcribingGeneration) && captureGeneration.accepts(replacementGeneration))
        check("default shortcut is Control Shift Space", HotkeyState().label == "Control + Shift + Space")
        check("Right Command shortcut displays its key", HotkeyState(keyCode: 54, control: false, shift: false, option: false, command: true).label == "Right Command")
        let correct = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .shift], timestamp: 0, windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)!
        let wrong = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .option], timestamp: 0, windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)!
        check("shortcut matches exact modifiers", HotkeyState().matches(correct))
        check("shortcut rejects different modifiers", !HotkeyState().matches(wrong))
        let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function], timestamp: 0, windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)!
        check("a space during dictation is text", FocusedEditTarget.isTyping(space))
        check("a shortcut is not printable text", !FocusedEditTarget.isTyping(correct))
        check("numeric tokens are protected", FactsPreserver.protectedTokens("Pay $125 on 2026-10-31") == FactsPreserver.protectedTokens("Pay $125 on 2026-10-31."))
        check("name and amount changes are detected", FactsPreserver.protectedTokens("Tell Grant it is $125") != FactsPreserver.protectedTokens("Tell Grant it is $150"))
        check("filler removal does not block punctuation cleanup", FactsPreserver.protectedTokens("uh, we met Grant at 10:30") == FactsPreserver.protectedTokens("We met Grant at 10:30."))
        check("local inference response parses after progress output", RuntimeBridge.responseText("Detected language: English\n100% complete\n{\"text\": \"test words\"}\n") == "test words")
        check("local inference response rejects missing JSON", RuntimeBridge.responseText("model loader error\n") == nil)
        let focus = FocusSignature(role: "AXTextArea", subrole: "", valueDigest: Data("draft".utf8), selectedRange: NSRange(location: 3, length: 0))
        let sameFocus = FocusSignature(role: "AXTextArea", subrole: "", valueDigest: Data("draft".utf8), selectedRange: NSRange(location: 3, length: 0))
        let movedSelection = FocusSignature(role: "AXTextArea", subrole: "", valueDigest: Data("draft".utf8), selectedRange: NSRange(location: 4, length: 0))
        let changedValue = FocusSignature(role: "AXTextArea", subrole: "", valueDigest: Data("changed".utf8), selectedRange: NSRange(location: 3, length: 0))
        let secureFocus = FocusSignature(role: "AXSecureTextField", subrole: "AXSecureTextField", valueDigest: Data(), selectedRange: NSRange(location: 0, length: 0))
        check("same focused field and selection match", focus == sameFocus)
        check("changed field selection is rejected", focus != movedSelection)
        check("changed field contents are rejected", focus != changedValue)
        check("secure text fields are rejected", secureFocus.isSecure && !secureFocus.isEditable)
        let terminal = "com.apple.Terminal"
        let refreshed = FocusSignature(role: "AXTextArea", subrole: "", valueDigest: Data("next frame".utf8), selectedRange: NSRange(location: 10, length: 0))
        let highlight = FocusSignature(role: "AXTextArea", subrole: "", valueDigest: Data(), selectedRange: NSRange(location: 0, length: 1))
        check("only Terminal text areas use the live Terminal policy",
              focus.permitsTerminalPaste(bundleID: terminal, secureInput: false) &&
              !focus.permitsTerminalPaste(bundleID: "com.apple.TextEdit", secureInput: false))
        check("terminal repaint preserves the destination", focus.accepts(refreshed, terminal: true))
        check("ordinary field changes still stop dictation", !focus.accepts(refreshed, terminal: false))
        check("Terminal rejects a selection, a secure field and secure keyboard entry",
              !focus.accepts(highlight, terminal: true) && !focus.accepts(secureFocus, terminal: true) &&
              !highlight.permitsTerminalPaste(bundleID: terminal, secureInput: false) &&
              !focus.permitsTerminalPaste(bundleID: terminal, secureInput: true))
        check("Terminal paste never contains a command separator or control key",
              FocusedEditTarget.terminalLine("1. Blue\r\n2. Green\tThree\u{1b}\u{2028}Four") == "1. Blue 2. Green Three Four")
        let topWindow = CGRect(x: -710, y: -1100, width: 1020, height: 800)
        check("AX window above primary display maps to AppKit coordinates",
              DictationPlacement.appKitFrame(topWindow, primaryTop: 982) == CGRect(x: -710, y: 1282, width: 1020, height: 800))
        var fn = GlobeGesture()
        check("Fn press prepares a hold", fn.transition(down: true, time: 1) == .prepareHold)
        check("typing does not cancel a recording in progress", fn.interrupt(recording: true) == .none)
        check("duplicate key-down cannot latch", fn.transition(down: true, time: 1.05) == .none)
        check("holding then releasing stops", fn.transition(down: false, time: 1.8) == .finish && !fn.latched)
        _ = fn.transition(down: true, time: 1.9)
        check("a single tap discards audio", fn.transition(down: false, time: 2) == .discardTap)
        check("second tap starts hands-free", fn.transition(down: true, time: 2.2) == .latch && fn.latched)
        check("hands-free survives second release", fn.transition(down: false, time: 2.25) == .none && fn.latched)
        check("normal typing will not imitate a stop tap", fn.interrupt() == .none && fn.latched)
        check("next tap stops once", fn.transition(down: true, time: 97) == .finish && !fn.latched &&
              fn.transition(down: false, time: 97.1) == .none)
        check("another hold works immediately", fn.transition(down: true, time: 97.2) == .prepareHold)
        check("Fn combination before recording cancels a pending shortcut", fn.interrupt() == .cancel && fn.transition(down: false, time: 97.35) == .none)
        _ = fn.transition(down: true, time: 98)
        _ = fn.transition(down: false, time: 98.1)
        check("two separated taps do not latch", fn.transition(down: true, time: 98.9) == .prepareHold)
        _ = fn.transition(down: false, time: 99)
        _ = fn.interrupt()
        check("a key between taps breaks the pair", fn.transition(down: true, time: 99.1) == .prepareHold)
        let gauge = MicrophoneLevel()
        let quiet = MicrophoneLevel.normalized(0.003)
        check("whisper visible above silence", MicrophoneLevel.normalized(0) == 0 && quiet > 0 && quiet < MicrophoneLevel.normalized(0.04))
        check("meter bounds loud inputs", MicrophoneLevel.normalized(1) == 1)
        var meter = MeterResponse()
        meter.update(1)
        check("a sudden loud input changes the meter by at most one point", meter.level > 0 && meter.level * 10 <= 1)
        check("the meter moves at most five times a second", MeterResponse.interval >= 0.2)
        for _ in 0..<18 { meter.update(1) }
        let loud = meter.level
        meter.update(0)
        check("the meter eases down after speech", loud > 0.8 && meter.level >= loud - 0.1)
        check("bars stay in place", meter.height(at: 3) == meter.height(at: 11) && meter.height(at: 7) <= 14)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let waveform = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
        waveform.frameLength = 480
        for i in 0..<480 { waveform.floatChannelData![0][i] = i % 2 == 0 ? 0.003 : -0.003 }
        gauge.ingest(waveform)
        check("microphone buffer produces a real peak then clears", abs(gauge.take() - quiet) < 0.001 && gauge.take() == 0)
        check("Globe uses Fn key code and label", HotkeyState.globe.keyCode == 63 && HotkeyState.globe.label == "Globe / Fn")
        check("only streaming choices enable live mode", SpeechModel.allCases.filter(\.live) == [.nano, .full])
        check("no partial replacement of highlighted text", InlineDraft(value: "abc", selection: NSRange(location: 0, length: 1)) == nil)
        check("invalid cursor is rejected", InlineDraft(value: "abc", selection: NSRange(location: 9, length: 0)) == nil)
        var draft = InlineDraft(value: "🌿right", selection: NSRange(location: 2, length: 0))!
        let inserted = draft.revise("Go now")
        check("insert into a UTF-16 range between existing characters", inserted.range == NSRange(location: 2, length: 0) && draft.value == "🌿 Go now right")
        let replaced = draft.revise("Go tomorrow.")
        check("replace just the changed suffix", replaced.range == NSRange(location: 6, length: 4) && draft.value == "🌿 Go tomorrow. right")
        _ = draft.revise("")
        check("cancel restores text around the original cursor", draft.value == "🌿right" && draft.caret.location == 2)
        var mixed = InlineDraft(value: "Left  Right", selection: NSRange(location: 5, length: 0))!
        _ = mixed.revise("Blue")
        check("a typed space is outside the dictated range",
              mixed.acceptTyping(value: "Left Blue  Right", selection: NSRange(location: 10, length: 0)))
        check("preserve typed notes after the draft",
              mixed.acceptTyping(value: "Left Blue 🌿 Right", selection: NSRange(location: 12, length: 0)))
        let edit = mixed.revise("Blue apples")
        check("more speech leaves the manual input untouched", edit.range == NSRange(location: 9, length: 0) &&
              mixed.value == "Left Blue apples 🌿 Right" && mixed.caret.location == 19)
        check("an edit elsewhere cannot be mistaken for typing",
              !mixed.acceptTyping(value: "Lost Blue apples 🌿! Right", selection: NSRange(location: 20, length: 0)))
        check("moving only the caret is not typing", !mixed.acceptTyping(value: mixed.value, selection: NSRange(location: 20, length: 0)))
        _ = mixed.revise("")
        check("Escape preserves manual typing", mixed.value == "Left  🌿 Right")
        let inbox = PCMInbox()
        Data([1,2,3,4]).withUnsafeBytes { inbox.append($0.baseAddress!, count: 4) }
        check("incomplete frames wait for more audio", inbox.take(minimum: 5) == nil)
        check("audio flushes exactly once", inbox.take(minimum: 0) == Data([1,2,3,4]) && inbox.take(minimum: 0) == Data())
        let revisions = SpeechModel.allCases.compactMap(\.revision) + CleanupModel.allCases.compactMap(\.revision)
        check("model revisions are full commit IDs", revisions.count == 7 && revisions.allSatisfy { $0.count == 40 })
        print("\(failures == 0 ? "All checks passed" : "\(failures) checks failed")")
        if failures > 0 { exit(1) }
    }
}
