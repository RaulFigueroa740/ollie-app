import Foundation

/// The user's rule (Dec 16): Ollie never shuts down, restarts, sleeps, locks or logs out the Mac on its own, and closes
/// apps, windows and tabs only when asked. The persona says so (SAFETY); `Resources/power_guard.py` makes it hold:
/// it runs before the brain's Bash, Write/Edit and key/menu/quit cua-driver calls (a Claude Code PreToolUse hook passed
/// with `--settings`; Ollie Local calls `check` before its own tools) and denies a power action unless the user's own
/// words ask for it ("turn off my computer", "restart my Mac", "lock my screen"), and a close or quit unless they said
/// something like close/quit/get rid of, or it's an app Ollie launched itself (`guard/opened.txt`).
///
/// The user's words reach it only through `said.txt` here, written from `Ollie.send` (never a web page, email or
/// memory note). Blocked calls are logged to ~/Library/Logs/Ollie-guard.log. `power_guard.py --test` checks it.
enum PowerGuard {
    static var dir: String { Variant.dataDir + "/guard" }
    static var saidPath: String { dir + "/said.txt" }
    static var script: String { (Bundle.main.resourcePath ?? "") + "/power_guard.py" }
    private static let lock = NSLock()

    /// A new task: these words are the task's own; earlier asks from the last 5 minutes stay as context
    /// (a follow-up like "do it" or "even the terminal windows").
    static func newTask(_ words: String) { write(words, newTask: true) }

    /// Words said while the task runs (steered into it, or the ask after a cut-in).
    static func said(_ words: String) { write(words, newTask: false) }

    private static func write(_ words: String, newTask: Bool) {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let now = Date().timeIntervalSince1970
        var lines: [String] = []
        for line in ((try? String(contentsOfFile: saidPath, encoding: .utf8)) ?? "").split(separator: "\n") {
            let p = line.split(separator: "\t", maxSplits: 2).map(String.init)
            guard p.count == 3, let t = Double(p[0]) else { continue }
            if newTask { if now - t <= 300 { lines.append("\(p[0])\tP\t\(p[2])") } }
            else if p[1] == "C" || now - t <= 300 { lines.append(String(line)) }
        }
        let clean = words.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ").trimmed
        if !clean.isEmpty { lines.append("\(now)\tC\t\(clean)") }
        try? (lines.suffix(20).joined(separator: "\n") + "\n").write(toFile: saidPath, atomically: true, encoding: .utf8)
    }

    private static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// `--settings` JSON for the brain: the guard as a PreToolUse hook. nil if the script isn't in the bundle.
    static var hookSettings: String? {
        guard FileManager.default.fileExists(atPath: script) else { return nil }
        let hook: [String: Any] = [
            "matcher": "Bash|Write|Edit|MultiEdit|mcp__cua-driver__(hotkey|press_key|invoke_menu|run_steps|run_script|kill_app|launch_app)",
            "hooks": [["type": "command", "timeout": 10,
                       "command": "/usr/bin/python3 -I -S \(quote(script)) \(quote(saidPath))"]],
        ]
        guard let d = try? JSONSerialization.data(withJSONObject: ["hooks": ["PreToolUse": [hook]]]) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// For Ollie Local, which runs its tools itself: the same check. `tool`/`input` are Claude Code's names
    /// (`LocalBridge.asClaudeTool`). nil = allowed, else why it's blocked.
    /// `strict`: a guard that can't run refuses (power items in menus), instead of letting the call through.
    static func check(tool: String, input: [String: Any], strict: Bool = false) -> String? {
        let broken: String? = strict ? "Ollie's power guard couldn't run, so this isn't done." : nil
        guard FileManager.default.fileExists(atPath: script),
              let body = try? JSONSerialization.data(withJSONObject: ["tool_name": tool, "tool_input": input]) else { return broken }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-I", "-S", script, saidPath]
        let inp = Pipe(), out = Pipe()
        p.standardInput = inp
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return broken }
        inp.fileHandleForWriting.write(body)
        try? inp.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if p.terminationStatus != 0, let broken { return broken }
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let h = o["hookSpecificOutput"] as? [String: Any], h["permissionDecision"] as? String == "deny" else { return nil }
        return h["permissionDecisionReason"] as? String ?? "Blocked by Ollie's guard."
    }

    /// Key presses Ollie itself never sends (its /input and /play): ⌃⌘Q locks the Mac, ⇧⌘Q logs out.
    static func refusesKeys(_ key: String, command: Bool, control: Bool, shift: Bool) -> Bool {
        key.lowercased() == "q" && command && (control || shift)
    }
}
