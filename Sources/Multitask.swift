import AppKit

/// Several jobs at once, and words said while Ollie works (Dec 18 multitasking audit).
///
/// What history.jsonl and Ollie.log showed (Dec 16–18, after steering landed): 94 utterances were steered into a
/// running task; 79 reached the model, median 1.6 s; the other 15 (16%) waited 8 s behind a long step and were sent
/// as a cut-in, which **killed the step**: a /post video upload ("get X to load though"), a /claude/send ("and pull up
/// the Nvidia stock price"), a 514 s face-greeter build ("his name is Jamie, by the way"), a 30 s game being written
/// ("open calculator"). Only 3 of the 15 were corrections that needed the step stopped ("click allow", "hit allow").
/// About 1 in 8 mid-task utterances was an independent ask; the instant ones (time, media keys, pull up an app/site,
/// stock windows) never needed the brain at all but waited behind the task.
///
/// So: (1) a steer only cuts in quickly when it corrects or cancels (`urgent`); additions and remarks wait for the
/// running step (`shouldCutIn`); (2) instant asks run beside the task (`sideAction`, `Ollie.quick(beside:)`);
/// (3) "what's running?" lists every job (`report`); (4) single jobs stop on their own (`Ollie.stopOne`).
enum Multitask {

    // MARK: steering patience

    /// Words that change or cancel what the running step is doing: worth stopping that step for.
    static func urgent(_ text: String) -> Bool {
        let w = Ollie.spokenWords(text).map { $0.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "") }
        let lead: Set<String> = ["ollie", "olly", "oli", "hey", "yo", "so", "um", "uh", "okay", "ok", "and", "but", "oh"]
        let core = Array(w.drop { lead.contains($0) })
        let s = " " + core.joined(separator: " ") + " "
        let words: Set<String> = ["no", "nope", "dont", "stop", "wrong", "instead", "forget", "cancel", "scratch", "undo",
                                  "incorrect", "allow", "deny", "wait", "nevermind", "abort", "quit"]
        if core.contains(where: words.contains) { return true }
        let phrases = [" never mind ", " hold on ", " not that ", " not this ", " not the ", " thats not ", " that is not ",
                       " i said ", " you did it wrong ", " youre doing it wrong ", " go back "]
        if phrases.contains(where: s.contains) { return true }
        return core.first == "actually"
    }

    /// A steer the model hasn't taken yet: is it time to stop the task and send it as a cut-in instead?
    /// Corrections: as before (8 s behind a running tool, 25 s behind a slow model). Anything else waits for the
    /// running step to finish (60 s), and for a model that's still writing (a big file) up to 2 min.
    static func shouldCutIn(waited: TimeInterval, toolRunning: Bool, modelStreaming: Bool, urgent: Bool) -> Bool {
        if urgent { return (toolRunning && waited > 8) || waited > 25 }
        if waited > 120 { return true }
        if toolRunning { return waited > 60 }
        return !modelStreaming && waited > 60
    }

    // MARK: instant asks beside a running task

    /// An instant action that can run while a task is in flight without touching it: the time/date, media keys,
    /// volume, and pulling up an app or site. Closing/quitting, full screen and games stay with the task (they're
    /// usually about what it's doing: "close it", "full screen it"). Right after a steer that hasn't reached the
    /// model, "pull up X" is likely part of it ("open X in Chrome from now" … "pull up X"), so it's steered too.
    static func sideAction(_ text: String, steerPending: Bool) -> Quick.Action? {
        guard let a = Quick.match(text) else { return nil }
        let l = a.log
        if l.hasPrefix("told the") || l.hasPrefix("pressed ") || l.hasPrefix("volume ") { return a }
        if l.hasPrefix("opened "), !l.contains("full screen"), !steerPending { return a }
        return nil
    }

    // MARK: "what's running?"

    /// Asked any time: list every job. ("What are you doing?" while a task runs is a check-in; idle, it's small talk
    /// unless something is running in the background.)
    static func isJobsAsk(_ words: [String], idleSmallTalkOK: @autoclosure () -> Bool) -> Bool {
        let lead: Set<String> = ["ollie", "olly", "oli", "hey", "yo", "so", "um", "uh", "okay", "ok", "and", "hello", "wait"]
        let w = Array(words.map { $0.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "") }
            .drop { lead.contains($0) })
        guard !w.isEmpty, w.count <= 10 else { return false }
        var s = w.joined(separator: " ")
        for tail in [" right now", " now", " at the moment", " currently", " for me", " ollie"] where s.hasSuffix(tail) {
            s = String(s.dropLast(tail.count))
        }
        let asks: Set<String> = [
            "whats running", "what is running", "what are you running", "whats still running", "anything running",
            "is anything running", "is anything still running", "what jobs are running", "what jobs", "what jobs do you have",
            "list your jobs", "list the jobs", "what tasks are running", "what tasks", "what are all your tasks",
            "whats going on in the background", "what are you doing in the background", "whats in the background",
            "whats happening in the background", "what do you have running", "what have you got running", "what you got running",
            "show me whats running", "what are you working on", "what all are you doing", "what else are you doing",
            "what else is running", "what are you watching", "what are you keeping an eye on", "whats on your plate",
            "what are you up to in the background", "how many things are you doing", "everything youre doing",
            "tell me everything youre doing", "what are all the things youre doing",
        ]
        if asks.contains(s) { return true }
        if ["what are you doing", "what you doing", "whatcha doing", "what are you up to"].contains(s), idleSmallTalkOK() { return true }
        return false
    }

    struct Job {
        let spoken: String     // a few words, said in a list
        let card: String       // one line on the card
    }

    /// Everything running besides the brain's task in flight. Main thread.
    static func backgroundJobs() -> [Job] {
        var out: [Job] = []
        let cap = { (s: String, n: Int) -> String in
            let w = s.split(separator: " ")
            return w.prefix(n).joined(separator: " ") + (w.count > n ? "…" : "")
        }
        if let s = LongJob.read(), !s.finished, !s.open.isEmpty, Date().timeIntervalSince(s.modified) < 12 * 3600,
           !Ollie.shared.agent.isRunning {
            let goal = s.goal.isEmpty ? "a big job" : s.goal
            out.append(Job(spoken: "a big job on pause, \(cap(goal, 5))",
                           card: "⏸ Big job (paused): \(goal) · \(s.done) done, \(s.open.count) to go · say \"keep going\""))
        }
        for q in Questions.shared.open {
            let w = q.q.split(separator: " ")
            let short = w.prefix(6).joined(separator: " ") + (w.count > 6 ? "…" : "")
            out.append(Job(spoken: "waiting on your answer: \(short)", card: "❓ Waiting on you: \(q.q)"))
        }
        for n in Watchers.shared.names {
            out.append(Job(spoken: "watching \(cap(n, 5))", card: "👁 Watcher: \(n)"))
        }
        for j in ClaudeJobs.shared.jobs where !j.finished {
            let name = j.name.trimmingCharacters(in: CharacterSet(charactersIn: "“”"))
            switch j.state {
            case .permission, .asking:
                out.append(Job(spoken: "Claude on \(cap(name, 4)), it needs you", card: "✋ Claude: \(name), needs you"))
            default:
                out.append(Job(spoken: "Claude on \(cap(name, 4))", card: "⏳ Claude: \(name)"))
            }
        }
        if #available(macOS 15.0, *), ScreenRecorder.shared.status.hasPrefix("recording") {
            out.append(Job(spoken: "a screen recording", card: "⏺ " + ScreenRecorder.shared.status.components(separatedBy: ". Stop").first!))
        }
        if Play.shared.isRunning {
            out.append(Job(spoken: "a game bot", card: "🎮 " + (Play.shared.status().components(separatedBy: ":").first ?? "playing")))
        }
        let n = reminders()
        if n > 0 { out.append(Job(spoken: n == 1 ? "a reminder" : "\(n) reminders", card: "⏰ \(n) reminder\(n == 1 ? "" : "s") set")) }
        return out
    }

    /// Modes that are on: on the card only (not spoken).
    static func modes() -> [String] {
        var m: [String] = []
        if Eyes.shared.isOn { m.append(Eyes.shared.xMode ? "𝕏 mode" : "Eyes on") }
        if AlwaysListen.shared.isOn { m.append("Always listening") }
        if WhisperMode.shared.isOn { m.append("Whisper mode") }
        if GameOverlay.shared.loaded { m.append("Game on screen" + (GameOverlay.shared.title.isEmpty ? "" : ": \(GameOverlay.shared.title)")) }
        return m
    }

    /// Reminders the brain left running (`nohup … curl …/say …`): counted from the process list.
    static func reminders() -> Int {
        guard let out = shellOut("/bin/ps", ["-axo", "command="]) else { return 0 }
        let port = "\(Variant.port)/say"
        return out.split(separator: "\n").filter { $0.contains(port) && ($0.contains("sleep") || $0.contains("nohup")) && !$0.hasPrefix("/bin/ps") }.count
    }

    /// The spoken line and the card for "what's running?". `brain`: the task in flight (its ask and step), if any.
    static func report(brainAsk: String?, step: String?, minutes: Int) -> (line: String, card: [String]) {
        let others = backgroundJobs()
        var card: [String] = []
        var line = ""
        let ask = brainAsk.map { a -> String in
            let w = a.trimmed.split(separator: " ")
            return w.prefix(6).joined(separator: " ") + (w.count > 6 ? "…" : "")
        }
        if let ask {
            let s = step.map { ($0.prefix(1).lowercased() + $0.dropFirst()).trimmed } ?? ""
            line = "I'm on “\(ask)”" + (s.isEmpty ? "." : ", \(s).")
            card.append("▶︎ \(brainAsk!.trimmed.prefix(80))" + (minutes > 0 ? " · \(minutes) min" : "") + (s.isEmpty ? "" : " · \(s)"))
        }
        card += others.map(\.card)
        if others.isEmpty {
            if ask == nil { line = "Nothing's running right now." }
        } else {
            let names = others.prefix(3).map(\.spoken)
            let more = others.count > 3 ? ", and \(others.count - 3) more" : ""
            let list = names.count == 1 ? names[0]
                : names.dropLast().joined(separator: ", ") + (more.isEmpty ? " and " : ", ") + names.last! + more
            line += (ask == nil ? "Running: " : " Also ") + list + "."
        }
        card += modes().map { "· \($0)" }
        return (line.trimmed, card)
    }

    private static func shellOut(_ path: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }

    // MARK: stopping one job

    enum Stop {
        case claude            // "stop Claude": Claude's running chat, not Ollie's task
        case play              // "stop playing": the /play reflex loop
        case brainKeepRest     // "stop, but keep watching": Ollie's task only (it never touches the rest anyway)
    }

    static func stopOne(_ words: [String]) -> Stop? {
        let w = words.map { $0.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "") }
            .filter { !["ollie", "olly", "oli", "hey", "okay", "ok", "please", "now", "just", "yo"].contains($0) }
        guard !w.isEmpty, w.count <= 10 else { return nil }
        let s = w.joined(separator: " ")
        let claude: Set<String> = ["claude", "claudes", "cloud", "clawed", "claud", "clod", "clawd"]
        if w.count <= 6, w.contains(where: claude.contains), !w.contains("mode"), !w.contains("moon"),
           ["stop claude", "stop the claude", "tell claude to stop", "cancel claude", "cancel the claude", "claude stop",
            "make claude stop", "stop what claude", "halt claude", "pause claude"].contains(where: s.hasPrefix) { return .claude }
        if ["stop playing", "stop the bot", "stop the game bot", "stop the autoplay", "stop auto playing", "stop autoplaying",
            "quit playing", "stop playing the game"].contains(s) { return .play }
        // "stop, but keep the watcher", "stop that and leave Claude going"
        if ["stop", "cancel", "stop that", "stop it", "cancel that", "stop the task", "stop what youre doing"].contains(where: { s.hasPrefix($0 + " ") }),
           let keep = ["but keep", "and keep", "but leave", "and leave", "keep the", "leave the", "but dont stop", "but not the"].first(where: s.contains) {
            let rest = s.components(separatedBy: keep).last ?? ""
            if ["watch", "claude", "cloud", "record", "remind", "going", "running", "music", "game", "others", "rest", "job"].contains(where: rest.contains) {
                return .brainKeepRest
            }
        }
        return nil
    }

    // MARK: self-test (`Ollie --multitask-test`: matching only, nothing is run)

    static func selfTest() -> Bool {
        var bad = 0
        func check(_ ok: Bool, _ what: String) { if !ok { bad += 1; print("FAIL: \(what)") } }
        // Corrections cut in fast; additions wait (real mid-task words from history.jsonl / Ollie.log).
        for t in ["Ollie, click allow.", "Hit don't allow or hit allow.", "No, no, no, close that. You write it.",
                  "Not that. Take that off the screen.", "Alright, just cancel that. Close all the apps on my computer.",
                  "I said get me to the login screen of CMUCS Academy.", "actually forget that, just tell me what day it is",
                  "Wait, use Chrome.", "It makes perfect sense. Okay, scratch the battery out there.", "Don't mark everything as read.",
                  "That's incorrect. We just look alike. Get on it.", "Alright, whatever, stop DXing."] {
            check(urgent(t), "urgent: \(t)")
        }
        for t in ["Get X to load though. Like it always does.", "His name is Jamie, by the way.", "And pull up the Nvidia stock price.",
                  "Put flappy basketball on my screen. Make it.", "also tell me what month it is", "also do Pictures",
                  "And once you close out of her story and you're in the chat with her, make it 10,000 texts that say hello.",
                  "With live captions as well.", "Make it so that it draws at the tip of your index finger.",
                  "And make him more faster and agile.", "And what model am I running you on right now?"] {
            check(!urgent(t), "not urgent: \(t)")
        }
        check(!shouldCutIn(waited: 10, toolRunning: true, modelStreaming: false, urgent: false), "addition waits behind a 10 s step")
        check(shouldCutIn(waited: 9, toolRunning: true, modelStreaming: false, urgent: true), "correction cuts in after 8 s")
        check(shouldCutIn(waited: 61, toolRunning: true, modelStreaming: false, urgent: false), "addition cuts in after 60 s")
        check(!shouldCutIn(waited: 30, toolRunning: false, modelStreaming: false, urgent: false), "slow model, 30 s: wait")
        check(!shouldCutIn(waited: 90, toolRunning: false, modelStreaming: true, urgent: false), "model writing a file: wait")
        check(shouldCutIn(waited: 70, toolRunning: false, modelStreaming: false, urgent: false), "stuck model, 70 s: cut in")
        check(shouldCutIn(waited: 121, toolRunning: false, modelStreaming: true, urgent: false), "2 min: cut in")
        check(shouldCutIn(waited: 26, toolRunning: false, modelStreaming: true, urgent: true), "correction, 25 s")
        // Beside a running task: instant, harmless asks only.
        for t in ["what time is it", "Ollie, what's the date?", "pause", "volume up", "next song"] {
            check(sideAction(t, steerPending: false) != nil, "beside: \(t)")
        }
        check(sideAction("pull up YouTube", steerPending: false) != nil, "beside: pull up YouTube")
        check(sideAction("pull up YouTube", steerPending: true) == nil, "pull up right after a steer goes to the task")
        for t in ["close Chrome", "quit Safari", "full screen it", "pull up YouTube and make a post", "close it", "make it full screen"] {
            check(sideAction(t, steerPending: false) == nil, "not beside: \(t)")
        }
        // "What's running?"
        for t in ["What's running?", "Ollie, what are you working on right now?", "what jobs are running", "is anything running",
                  "what's going on in the background", "what are you watching"] {
            check(isJobsAsk(Ollie.spokenWords(t), idleSmallTalkOK: false), "jobs ask: \(t)")
        }
        check(isJobsAsk(Ollie.spokenWords("What are you doing right now?"), idleSmallTalkOK: true), "what are you doing, jobs running")
        check(!isJobsAsk(Ollie.spokenWords("What are you doing right now?"), idleSmallTalkOK: false), "what are you doing, nothing running")
        for t in ["what's running on my Mac's activity monitor", "open what's running", "pull up X"] {
            check(!isJobsAsk(Ollie.spokenWords(t), idleSmallTalkOK: true), "not a jobs ask: \(t)")
        }
        // Stopping one job.
        let one = { (t: String) in stopOne(Ollie.spokenWords(t)) }
        check(one("stop Claude") == .claude, "stop Claude")
        check(one("Ollie, tell Claude to stop.") == .claude, "tell Claude to stop")
        check(one("stop Claude mode") == nil, "stop Claude mode isn't Claude's chat")
        check(one("stop playing") == .play, "stop playing")
        check(one("stop, but keep the watcher going") == .brainKeepRest, "stop but keep the watcher")
        check(one("Stop that and leave Claude running.") == .brainKeepRest, "stop and leave Claude")
        for t in ["stop", "stop the music", "stop it", "stop and keep it simple", "stop watching"] {
            check(one(t) == nil, "not one job: \(t)")
        }
        check(Watchers.dropKeepGoing("but keep going") == "", "watcher tail: but keep going")
        check(Watchers.dropKeepGoing("for mom but keep going") == "for mom", "watcher tail keeps the name")
        check(Watchers.dropKeepGoing("downloads") == "downloads", "watcher name untouched")
        print(bad == 0 ? "multitask: all passed" : "multitask: \(bad) failed")
        return bad == 0
    }
}
