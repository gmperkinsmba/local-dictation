import Darwin
import Foundation

/// Only the foreground Codex composer exposes enough information to revise a
/// Terminal draft. Never infer a shell's input buffer from its scrollback.
struct CodexPrompt {
    static let format = "#{pid}/#{client_pid}/#{session_id}/#{window_id}/#{pane_id}/#{pane_pid}/" +
        "#{cursor_x}/#{cursor_y}/#{pane_current_command}/" +
        "#{client_prefix}#{client_readonly}#{pane_in_mode}#{pane_input_off}#{pane_synchronized}" +
        "#{window_active}#{pane_active}#{cursor_flag}#{bracket_paste_flag}#{focus-events}#{m:*focused*,#{client_flags}}"
    let snapshot: String
    let destination: String
    let client: pid_t
    let pane: String
    let x: Int
    let y: Int

    // if-shell normally uses the most recently active client, which may be
    // another window. Match the focused client against the targeted session.
    // Multiple focused clients concatenate their results and fail the equality.
    var condition: String {
        let match = "#{?#{==:#{client_session},#{session_name}},\(Self.format),other}"
        let focused = "#{L:#{?#{m:*focused*,#{client_flags}},\(match),}}"
        return "#{==:\(focused),\(snapshot)}"
    }

    init?(clients: String) {
        let focused = clients.split(separator: "\n").filter { $0.last == "1" }
        guard focused.count == 1, let line = focused.first else { return nil }
        let fields = line.split(separator: "/", omittingEmptySubsequences: false)
        // Only validated identifiers and numbers may enter a tmux command.
        guard fields.count == 10, fields[8] == "codex", fields[9] == "00000111111",
              fields[2].first == "$", fields[3].first == "@", fields[4].first == "%",
              fields.prefix(8).enumerated().allSatisfy({ i, field in
                  let digits = field.dropFirst((2...4).contains(i) ? 1 : 0)
                  return !digits.isEmpty && digits.utf8.allSatisfy { (48...57).contains($0) }
              }),
              let client = pid_t(fields[1]), client > 1,
              let x = Int(fields[6]), let y = Int(fields[7]), (2...4096).contains(x), (0...4096).contains(y)
        else { return nil }
        snapshot = String(line)
        destination = fields.prefix(6).joined(separator: "/")
        pane = String(fields[4])
        self.client = client
        self.x = x
        self.y = y
    }

    func belongs(to terminal: pid_t) -> Bool {
        // Follow the client through the shell and login, not the detached server.
        var pid = client
        for _ in 0..<16 {
            var info = kinfo_proc()
            var size = MemoryLayout.size(ofValue: info)
            var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return false }
            pid = info.kp_eproc.e_ppid
            if pid == terminal { return true }
            if pid <= 1 { break }
        }
        return false
    }

    // tmux reports screen columns. Ignore the placeholder or text to the right
    // of the cursor. Codex indents wrapped lines by two cells.
    func beforeCursor(_ rows: String, continuing: Bool) -> String? {
        var lines = rows.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.last == "" { lines.removeLast() }
        guard let row = lines.popLast() else { return nil }
        var column = 0
        var left = ""
        for character in row {
            if column >= x { break }
            guard let scalar = character.unicodeScalars.first else { return nil }
            let width = wcwidth(Int32(scalar.value))
            guard width > 0 else { return nil }
            column += Int(width)
            left.append(character)
        }
        guard column == x else { return nil }
        var result = String(left.dropFirst(2))
        if left.hasPrefix("› ") { return result }
        guard left.hasPrefix("  ") else { return nil }
        for line in lines.reversed() {
            guard line.hasPrefix("  ") || line.hasPrefix("› ") else { return nil }
            let body = line.dropFirst(2).drop(while: { $0 == " " })
            guard let last = body.lastIndex(where: { $0 != " " }) else { return nil }
            // When the last word fills the row, Codex moves its cursor to
            // column two on a blank line. That soft wrap adds no input.
            result = String(body[...last]) + (result.isEmpty ? "" : " " + result)
            if line.hasPrefix("› ") { return result }
        }
        return continuing ? result : nil
    }
}

struct TerminalDraft {
    private(set) var destination: String?
    private(set) var rendered = ""
    private(set) var typed = ""
    private(set) var uncertain = false
    var started: Bool { !rendered.isEmpty || uncertain }

    mutating func noteTyping(_ characters: String) {
        if started { typed += characters }
    }

    struct Edit: Equatable {
        let move: Int
        let delete: Int
        let insert: String
    }

    // Validate every character we will cross or erase, plus some preceding
    // context. Long hands-free drafts can extend beyond the visible pane.
    mutating func plan(_ text: String, at prompt: CodexPrompt, before: String) -> Edit? {
        guard !uncertain, destination == nil || destination == prompt.destination else { return nil }
        let last = rendered.isEmpty ? before.last : nil
        let space = rendered.isEmpty
            ? (last.map { !$0.isWhitespace && !"([{/“‘".contains($0) } ?? false)
            : rendered.hasPrefix(" ")
        let next = text.isEmpty ? "" : (space ? " " : "") + text
        let common = zip(rendered, next).prefix(while: { $0 == $1 }).count
        let remove = rendered.count - common
        let expected = String(rendered.suffix(max(32, remove))) + typed
        guard before.hasSuffix(expected) else { return nil }
        destination = prompt.destination
        rendered = next
        return Edit(move: typed.count, delete: remove, insert: String(next.dropFirst(common)))
    }

    mutating func update(_ text: String, terminal: pid_t, tmux: Tmux = Tmux(),
                         stillFocused: () -> Bool) -> Bool {
        guard !uncertain, let prompt = tmux.frontPrompt(terminal: terminal),
              destination == nil || destination == prompt.destination,
              let before = tmux.beforeCursor(prompt, continuing: started) else { return false }
        var next = self
        guard let edit = next.plan(text, at: prompt, before: before), stillFocused() else { return false }
        if edit.delete == 0 && edit.insert.isEmpty { return true }
        switch tmux.apply(edit, at: prompt) {
        case .sent: self = next; return true
        case .skipped: return false
        case .unknown: uncertain = true; return false
        }
    }
}

struct Tmux {
    private let executable = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"].first {
        FileManager.default.isExecutableFile(atPath: $0)
    }
    #if FISPR_TEST
    var socket: String?
    #endif

    func frontPrompt(terminal: pid_t) -> CodexPrompt? {
        guard let clients = run(["list-clients", "-F", CodexPrompt.format]),
              let prompt = CodexPrompt(clients: clients), prompt.belongs(to: terminal) else { return nil }
        return prompt
    }

    func beforeCursor(_ prompt: CodexPrompt, continuing: Bool) -> String? {
        // Read only visible rows ending at the cursor. Never log pane contents.
        func read(_ start: Int) -> String? {
            run(["capture-pane", "-pN", "-t", prompt.pane, "-S", String(start), "-E", String(prompt.y)])
        }
        guard let row = read(prompt.y) else { return nil }
        if row.hasPrefix("› ") { return prompt.beforeCursor(row, continuing: continuing) }
        guard row.hasPrefix("  "), let rows = read(max(0, prompt.y - 10)) else { return nil }
        return prompt.beforeCursor(rows, continuing: continuing)
    }

    func matches(_ prompt: CodexPrompt) -> Bool {
        run(["if-shell", "-F", "-t", prompt.pane, prompt.condition, "display-message -p yes"]) == "yes\n"
    }

    enum Outcome { case sent, skipped, unknown }

    func apply(_ edit: TerminalDraft.Edit, at prompt: CodexPrompt) -> Outcome {
        guard edit.insert.utf8.count <= 4096, edit.delete <= 1024, edit.move <= 1024,
              !edit.insert.unicodeScalars.contains(where: { CharacterSet.controlCharacters.union(.newlines).contains($0) })
        else { return .skipped }
        let pane = prompt.pane
        let buffer = "ld-" + UUID().uuidString
        let paste = !edit.insert.isEmpty
        var commands = [String]()
        func keys(_ count: Int, _ key: String) {
            if count > 0 { commands.append("send-keys -t \(pane) -N \(count) \(key)") }
        }
        keys(edit.move, "Left")
        keys(edit.delete, "BSpace")
        if paste { commands.append("paste-buffer -dpr -t \(pane) -b \(buffer)") }
        keys(edit.move, "Right")
        commands.append("display-message -p sent")
        // Pass speech only via stdin. Never put it in argv, a shell command,
        // the macOS clipboard or a persistent tmux buffer. Recheck in-server.
        let cleanup = "delete-buffer -b \(buffer)"
        let args = (paste ? ["load-buffer", "-b", buffer, "-", ";"] : []) + [
            "if-shell", "-F", "-t", pane, prompt.condition,
            commands.joined(separator: " ; "), (paste ? cleanup + " ; " : "") + "display-message -p skipped"
        ]
        switch run(args, input: edit.insert) {
        case "sent\n": return .sent
        case "skipped\n": return .skipped
        default:
            if paste { _ = run(["delete-buffer", "-b", buffer]) }
            return .unknown
        }
    }

    private func run(_ arguments: [String], input: String = "") -> String? {
        guard let executable else { return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "LANG": "en_US.UTF-8"]
        var options = ["-N", "-u"]
        #if FISPR_TEST
        guard let socket else { return nil } // Tests must never contact a user's tmux server.
        options += ["-L", socket]
        #endif
        task.arguments = options + arguments
        let output = Pipe(), pipe = Pipe()
        task.standardInput = input.isEmpty ? FileHandle.nullDevice : pipe
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        // Write the bounded input before launch so a failed child cannot signal SIGPIPE.
        if !input.isEmpty {
            pipe.fileHandleForWriting.write(Data(input.utf8))
            pipe.fileHandleForWriting.closeFile()
        }
        let finished = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in finished.signal() }
        do { try task.run() } catch { return nil }
        let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.35, execute: timeout)
        defer { timeout.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        guard finished.wait(timeout: .now() + 0.1) == .success, task.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
