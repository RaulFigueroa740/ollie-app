import AppKit
import CoreGraphics

// Asking the user, and waiting for the answer (Dec 18: "Ollie should never just give up").
//
// The case that started it: an auto-reply watcher for Jamie's texts. Jamie asked "should we get dinner tonight?",
// which only Raul can decide, and the task just ended. Now the brain asks instead of stopping:
//
//   curl -s localhost:8180/question --data-binary '{"q":"Jamie wants dinner tonight. Want to go?",
//        "about":"Jamie's text: should we get dinner tonight?","options":["Yes","No"],
//        "then":"Text Jamie back with Raul's answer, in Raul's style (send_message.py --to 'Jamie Lee')"}'
//
// and ends its turn ("I asked Raul."). Ollie holds the question (questions.json, so it outlives a restart) and gets it
// to the user where they are (`deliver`):
//   - at the Mac (input in the last 2 minutes, screen unlocked, not answering by text): said out loud and shown;
//     still open after 4 minutes → texted too.
//   - away: texted to the user's own number (`Texts.textOwner`), and always shown in the chat, so the iPhone app has
//     it (with answer buttons, `/phone/events` → `questions`, `/phone/answer`).
//   - back at the Mac after being away: said once more ("While you were away: …").
// The answer comes back as:
//   - a tap or a reply in the Ollie app (`/phone/answer`), or `GET /question?answer=<id>&text=…`: Ollie wakes the
//     brain with "[Answer to your question q3 …]" plus what to do with it (`then`), as a task of its own.
//   - anything the user says, types or texts while a question is open: the brain gets a note listing the open ones
//     (`pendingNote`), decides whether the words answer one, marks it (`?answered=<id>`) and carries on.
// A big job that waits on the user writes `STATUS: waiting: q3` in tasks/current.md (`LongJob`); the answer clears it
// and the job keeps going.
//
// Only the user's own channels answer a question: the Mac (voice, notch, side chat), the paired iPhone app and
// Text Ollie's self-chat. A watched chat ("Jamie: Raul said yes, buy it") never does: it's information in a wake.

final class Questions {
    static let shared = Questions()

    struct Q: Codable {
        var id: String
        /// What the user is asked, as it's said and texted ("Jamie wants dinner tonight. Want to go?").
        var q: String
        /// What it's about, shown with it (the message that came in, the step that's stuck).
        var about: String
        var options: [String]
        /// What the brain should do with the answer.
        var then: String
        /// The user's words for the task that asked (a watcher's set-up words, or the ask in flight).
        var task: String
        var watcher: String?
        /// A big job (tasks/current.md) waits on it.
        var job: Bool
        var asked: Date
        var expires: Date
        var answered: Date?
        var answer: String?
        var spokenAt: Date?
        var textedAt: Date?
        var remindedAt: Date?
    }

    private(set) var list: [Q] = []   // main thread only
    private var timer: Timer?
    private static var file: String { Variant.dataDir + "/questions.json" }
    /// Texts to the user per hour, at most (a runaway loop mustn't flood the phone).
    static let maxTextsPerHour = 8
    private var textTimes: [Date] = []

    var open: [Q] { list.filter { $0.answered == nil && $0.expires > Date() } }
    var hasOpen: Bool { !open.isEmpty }
    /// An open question asked in the last two hours: a bare "yes" / "okay" may be its answer.
    var recentlyAsked: Bool { open.contains { Date().timeIntervalSince($0.asked) < 2 * 3600 } }

    // MARK: start / save

    func start() {
        if let d = try? Data(contentsOf: URL(fileURLWithPath: Self.file)),
           let l = try? Self.decoder.decode([Q].self, from: d) {
            // Answered ones are kept a day (for "what did I say about…"), open ones until they expire.
            list = l.filter { $0.expires > Date() && ($0.answered.map { Date().timeIntervalSince($0) < 86_400 } ?? true) }
            if hasOpen { olog("questions: \(open.count) still open from last time: \(open.map(\.id).joined(separator: ", "))") }
        }
        save()
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.tick() }
    }

    private static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]; return e }()
    private static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    /// OPEN QUESTIONS for a fresh prompt, readable from any thread (the prompt is built off the main thread).
    private static let lock = NSLock()
    private static var _cache = ""
    static var promptCache: String { lock.lock(); defer { lock.unlock() }; return _cache }

    /// Posted (main thread) whenever a question is asked, answered or dropped (the iPhone app's cards follow it).
    static let changed = Notification.Name("ollie.questions.changed")

    private func save() {
        NotificationCenter.default.post(name: Self.changed, object: nil)
        let c = summary(forPrompt: true)
        Self.lock.lock(); Self._cache = c; Self.lock.unlock()
        try? FileManager.default.createDirectory(atPath: Variant.dataDir, withIntermediateDirectories: true)
        try? Self.encoder.encode(list).write(to: URL(fileURLWithPath: Self.file))
    }

    // MARK: asking

    /// POST /question's JSON (main thread). `task`: the user's words for the task asking.
    func ask(_ obj: [String: Any], task: String) throws -> String {
        let text = ((obj["q"] as? String) ?? (obj["question"] as? String) ?? "").trimmed
        guard !text.isEmpty else {
            throw WatchError.msg("say what to ask: {\"q\":\"…?\",\"about\":\"…\",\"then\":\"what to do with the answer\"}")
        }
        guard let then = ((obj["then"] as? String) ?? (obj["do"] as? String))?.trimmed.nilIfEmpty else {
            throw WatchError.msg("say what you'll do with the answer: \"then\": \"…\" (Ollie wakes you with the answer and this)")
        }
        let about = ((obj["about"] as? String) ?? (obj["context"] as? String) ?? "").trimmed
        let options = ((obj["options"] as? [Any]) ?? []).compactMap { ($0 as? String)?.trimmed.nilIfEmpty }.prefix(4).map { String($0.prefix(40)) }
        let job = (obj["job"] as? Bool) ?? false
        let watcher = (obj["watcher"] as? String)?.trimmed.nilIfEmpty
        // The same question again (a retry, or a second text about the same thing): the open one stands.
        let key = Self.key(text)
        if let same = open.first(where: { Self.key($0.q) == key || (!about.isEmpty && $0.about == about) }) {
            return "already asked as \(same.id) (\(Self.ago(same.asked)) ago), still waiting for the answer. Don't ask again: end your turn."
        }
        let hours = min(24 * 7, max(0.1, (obj["hours"] as? NSNumber)?.doubleValue ?? 24))
        var id = "q1"
        let used = Set(list.map(\.id))
        for n in 1... where !used.contains("q\(n)") { id = "q\(n)"; break }
        var item = Q(id: id, q: String(Self.asQuestion(text).prefix(400)), about: String(about.prefix(600)), options: options,
                     then: String(then.prefix(1200)), task: String(task.prefix(400)), watcher: watcher, job: job,
                     asked: Date(), expires: Date().addingTimeInterval(hours * 3600))
        if job { LongJob.markWaiting(id) }
        // "dry": shown in the chat only, never said or texted (tests).
        var how = "dry: chat only"
        if (obj["dry"] as? Bool) == true {
            Ollie.shared.showQuestion("❓ " + item.q)
            item.spokenAt = Date(); item.textedAt = Date(); item.remindedAt = Date()   // nothing more goes out
        } else {
            how = deliver(&item, first: true)
        }
        list.append(item)
        if list.count > 60 { list.removeFirst(list.count - 60) }
        save()
        olog("question \(id): \(item.q.prefix(120)) [\(how)]")
        return "asked \(id) (\(how)). Ollie wakes you with \"[Answer to your question \(id) …]\" when the user answers, "
            + "with what you said to do then. Don't wait for it: end your turn now with a few words (\"I asked Raul.\")."
    }

    /// Ollie asks on its own (a big job that stalled or got blocked without asking).
    func askFromOllie(_ text: String, about: String, then: String, job: Bool) {
        if job, open.contains(where: \.job) { return }   // the job already waits on one
        let task: String = Ollie.shared.watchAsk
        _ = try? ask(["q": text, "about": about, "then": then, "job": job], task: task)
    }

    // MARK: delivering

    /// Show it, and say or text it depending on where the user is. Returns how it went out.
    @discardableResult
    private func deliver(_ item: inout Q, first: Bool) -> String {
        let o = Ollie.shared
        var how: [String] = []
        if first {
            let shown = item.about.isEmpty ? "❓ \(item.q)" : "❓ \(item.q)\n\(item.about)"
            o.showQuestion(shown)   // the notch chat, the side chat and the iPhone app (which shows answer buttons)
            how.append("shown in Ollie's chat and the iPhone app")
        }
        let texting = Texts.shared.quiet   // answering by text already: the chat line above was texted
        if texting { item.textedAt = Date(); how.append("texted (the user is texting Ollie)") }
        else if Presence.atMac && !o.muted {
            o.sayWhenFree(item.q)
            item.spokenAt = Date()
            how.append("said out loud at the Mac; texted too if no answer in 4 min")
        } else if textOwner(item) {
            item.textedAt = Date()
            how.append("texted to the user's phone")
        }
        return how.joined(separator: ", ")
    }

    private func textOwner(_ item: Q) -> Bool {
        textTimes = textTimes.filter { Date().timeIntervalSince($0) < 3600 }
        guard textTimes.count < Self.maxTextsPerHour else { olog("questions: text limit reached, not texting \(item.id)"); return false }
        var body = "Ollie: \(item.q)"
        if !item.about.isEmpty { body += "\n(\(item.about.prefix(300)))" }
        if !item.options.isEmpty { body += "\n" + item.options.joined(separator: " / ") }
        body += Texts.shared.canReadReplies ? "\nReply here or in the Ollie app." : "\nAnswer in the Ollie app or at your Mac."
        guard Texts.shared.textOwner(body) else { return false }
        textTimes.append(Date())
        return true
    }

    /// Every 20 s: text what wasn't answered out loud, say it again when the user is back, let old ones go.
    private var wasAtMac = true
    private var awaySince: Date?

    private func tick() {
        let now = Date()
        let atMac = Presence.atMac
        if !atMac, wasAtMac { awaySince = now }
        let back = atMac && !wasAtMac && (awaySince.map { now.timeIntervalSince($0) > 300 } ?? false)
        wasAtMac = atMac
        var changed = false
        for i in list.indices where list[i].answered == nil {
            if list[i].expires <= now {
                olog("question \(list[i].id): no answer, expired")
                list[i].answered = now
                list[i].answer = "(no answer, expired)"
                changed = true
                continue
            }
            if list[i].textedAt == nil, let spoken = list[i].spokenAt, now.timeIntervalSince(spoken) > 240 || !atMac {
                if textOwner(list[i]) { list[i].textedAt = now; changed = true; olog("question \(list[i].id): no answer out loud, texted") }
            }
            if back, list[i].remindedAt == nil, !Ollie.shared.muted, !Texts.shared.quiet {
                list[i].remindedAt = now
                changed = true
                Ollie.shared.sayWhenFree("While you were away: " + list[i].q)
            }
        }
        if changed { save() }
    }

    // MARK: answers

    /// The user answered `id` (the iPhone app's button or reply, /question?answer=): wake the brain with it.
    @discardableResult
    func answer(_ id: String, _ text: String, via: String) -> Bool {
        guard let i = list.firstIndex(where: { $0.id == id && $0.answered == nil }) else { return false }
        let a = text.trimmed
        guard !a.isEmpty else { return false }
        list[i].answered = Date()
        list[i].answer = String(a.prefix(600))
        save()
        let item = list[i]
        if item.job { LongJob.clearWaiting(id) }
        olog("question \(id): answered (\(via)): \(a.prefix(80))")
        let mission = (item.task.isEmpty ? "" : item.task + " / ") + "answered: " + a
        Ollie.shared.answered(Self.answerNote(item, a, via: via), shown: a, mission: mission, phone: via == "app")
        return true
    }

    /// The brain saw the answer in what the user said (`pendingNote`) and is acting on it: just mark it.
    func markAnswered(_ id: String, _ text: String) -> String {
        guard let i = list.firstIndex(where: { $0.id == id }) else { return "error: no question \(id)" }
        if list[i].answered == nil {
            list[i].answered = Date()
            list[i].answer = text.isEmpty ? "(answered in conversation)" : String(text.prefix(600))
            if list[i].job { LongJob.clearWaiting(id) }
            save()
            olog("question \(id): answered in conversation")
        }
        return "marked \(id) answered. Now do what it was for: \(list[i].then)"
    }

    func cancel(_ what: String) -> String {
        let ids = what == "all" ? open.map(\.id) : [what]
        var done: [String] = []
        for id in ids {
            guard let i = list.firstIndex(where: { $0.id == id && $0.answered == nil }) else { continue }
            list[i].answered = Date()
            list[i].answer = "(cancelled)"
            if list[i].job { LongJob.clearWaiting(id) }
            done.append(id)
        }
        save()
        return done.isEmpty ? "no open question \(what)" : "cancelled " + done.joined(separator: ", ")
    }

    static func answerNote(_ q: Q, _ answer: String, via: String) -> String {
        let from = via == "app" ? "in the Ollie app on their iPhone" : via == "text" ? "by text" : "at the Mac"
        var s = "[Answer to your question \(q.id) (asked \(ago(q.asked)) ago): \"\(q.q)\""
        if !q.about.isEmpty { s += " About: \(q.about)." }
        s += " The user answered \(from): \"\(answer)\". Now do what it was for: \(q.then)"
        if !q.task.isEmpty { s += " (The task, in the user's words: \"\(q.task.prefix(300))\".)" }
        if q.job { s += " Then carry on the big job in tasks/current.md from its first open step." }
        return s + " If the answer doesn't settle it, ask one short follow-up the same way. See ASKING THE USER.]"
    }

    /// Added to anything the user says while questions are open, so the brain can tell an answer from a new ask.
    var pendingNote: String? {
        let l = open.suffix(3)
        guard !l.isEmpty else { return nil }
        let each = l.map { q in
            "\(q.id) (\(Self.ago(q.asked)) ago): \"\(q.q.prefix(160))\"" + (q.about.isEmpty ? "" : " about \(q.about.prefix(120))")
                + "; then: \(q.then.prefix(200))"
        }
        return "[Waiting on the user's answer to: " + each.joined(separator: " | ")
            + ". If their words answer one, mark it (curl -s 'localhost:\(Variant.port)/question?answered=<id>' --data-urlencode 'text=<their answer>' --get) "
            + "and do its \"then\" now. If not, leave it open and just do what they asked.]"
    }

    /// GET /question, and the fresh prompt's OPEN QUESTIONS.
    func summary(forPrompt: Bool = false) -> String {
        let l = open
        if l.isEmpty { return forPrompt ? "" : "no open questions" }
        return l.map { q in
            "\(q.id) asked \(Self.ago(q.asked)) ago: \"\(q.q)\"" + (q.about.isEmpty ? "" : " (about: \(q.about.prefix(160)))")
                + " → then: \(q.then.prefix(forPrompt ? 160 : 400))"
                + (forPrompt ? "" : " [\(q.spokenAt != nil ? "said" : "")\(q.textedAt != nil ? " texted" : "")]")
        }.joined(separator: "\n")
    }

    /// For the iPhone app (/phone/events).
    var forPhone: [[String: Any]] {
        open.map { ["id": $0.id, "q": $0.q, "about": $0.about, "options": $0.options,
                    "asked": ISO8601DateFormatter().string(from: $0.asked)] }
    }

    // MARK: helpers

    static func key(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

    static func asQuestion(_ s: String) -> String {
        let t = s.trimmed
        return t.hasSuffix("?") || t.hasSuffix(".") || t.hasSuffix("!") ? t : t + "?"
    }

    static func ago(_ d: Date) -> String {
        let s = Int(Date().timeIntervalSince(d))
        if s < 90 { return "\(max(1, s)) s" }
        if s < 5400 { return "\(s / 60) min" }
        return String(format: "%.1f h", Double(s) / 3600)
    }
}

// MARK: - Where the user is

/// At the Mac or away, for how to ask them something. Main thread.
enum Presence {
    /// Last time the user surely was at the Mac (held the talk key, typed in the notch or side chat).
    static var lastLocal = Date.distantPast
    /// Last ask from the iPhone app or a text.
    static var lastRemote = Date.distantPast

    static var screenLocked: Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (d["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    /// Seconds since the last keyboard/mouse/trackpad input (Ollie's own agent clicks count too, so it's a hint).
    static var idleSeconds: Double {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    static var atMac: Bool {
        if screenLocked || Texts.shared.quiet { return false }
        // Asked from the phone and not back at the Mac since: away, whatever the input timer says.
        if lastRemote > lastLocal, Date().timeIntervalSince(lastRemote) < 30 * 60 { return false }
        if Date().timeIntervalSince(lastLocal) < 300 { return true }
        // Mid-task the agent's own clicks reset the idle timer: only trust it when Ollie isn't driving the Mac.
        return !Ollie.shared.agent.isRunning && idleSeconds < 120
    }
}

// MARK: - Self-test (`Ollie --questions-test`): the big job's decisions and the question notes, no app, no texts.

extension Questions {
    static func selfTest() -> Bool {
        var ok = true
        func check(_ name: String, _ cond: Bool) { print((cond ? "ok   " : "FAIL ") + name); if !cond { ok = false } }
        let dir = NSTemporaryDirectory() + "ollie-qtest-\(getpid())"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let file = dir + "/current.md"
        setenv("OLLIE_TASKS_FILE", file, 1)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        func write(_ t: String) { try? t.write(toFile: file, atomically: true, encoding: .utf8) }
        let start = Date().addingTimeInterval(-5)
        func isKeep(_ n: LongJob.Next) -> Bool { if case .keepGoing = n { return true }; return false }
        func isAsk(_ n: LongJob.Next) -> Bool { if case .askUser = n { return true }; return false }

        write("Goal: tidy the desktop\n- [x] list files\n- [ ] sort screenshots\n- [ ] sort zips\n")
        check("open steps keep it going", isKeep(LongJob.next(since: start, continues: 0, idleTurns: 0)))
        // well past the old 80-continuation cap, still going while it moves
        var n = LongJob.Next.end
        for i in 0..<12 { write("Goal: x\n" + String(repeating: "- [x] a\n", count: i + 1) + "- [ ] b\n"); n = LongJob.next(since: start, continues: 100 + i, idleTurns: 0) }
        check("no fixed cap: continuation 111 still goes on", isKeep(n))
        if case .keepGoing(let note) = LongJob.next(since: start.addingTimeInterval(-1), continues: 6, idleTurns: 0) {
            check("every 6th continuation asks for a self-check", note.contains("check your work"))
        } else { check("every 6th continuation asks for a self-check", false) }
        // no progress: nudge at 10, ask at 16
        let s2 = start.addingTimeInterval(-2)
        write("Goal: y\n- [ ] stuck step\n")
        var nudged = false, asked = false
        for i in 0...17 {
            let r = LongJob.next(since: s2, continues: i, idleTurns: 0)
            if case .keepGoing(let note) = r, note.contains("Stuck check") { nudged = true }
            if isAsk(r) { asked = i >= LongJob.stuckAsk; break }
        }
        check("no progress: nudged, then the user is asked", nudged && asked)
        check("three idle turns: the user is asked", isAsk(LongJob.next(since: start.addingTimeInterval(-3), continues: 3, idleTurns: 3)))
        write("STATUS: blocked: needs Raul's login\nGoal: z\n- [ ] sign in\n")
        if case .askUser(let q, _) = LongJob.next(since: start.addingTimeInterval(-4), continues: 1, idleTurns: 0) {
            check("blocked: asks instead of ending (\(q.prefix(50))…)", q.contains("login"))
        } else { check("blocked: asks instead of ending", false) }
        write("Goal: z\n- [ ] sign in\n")
        LongJob.markWaiting("q7")
        check("markWaiting writes STATUS: waiting", LongJob.read()?.waiting == "q7")
        check("waiting: the task ends quietly", LongJob.next(since: start.addingTimeInterval(-6), continues: 1, idleTurns: 0) == .end)
        LongJob.clearWaiting("q7")
        check("clearWaiting: the job goes on", LongJob.read()?.waiting == nil && isKeep(LongJob.next(since: start.addingTimeInterval(-7), continues: 1, idleTurns: 0)))
        write("STATUS: done\nGoal: z\n- [x] sign in\n")
        let s8 = start.addingTimeInterval(-8)
        if case .keepGoing(let note) = LongJob.next(since: s8, continues: 1, idleTurns: 0) {
            check("done: one final check", note.contains("Final check"))
        } else { check("done: one final check", false) }
        check("done after the final check: ends", LongJob.next(since: s8, continues: 2, idleTurns: 0) == .end)
        write("STATUS: done\nCHECKED: opened the folder\nGoal: z\n- [x] sign in\n")
        check("done and CHECKED: ends at once", LongJob.next(since: start.addingTimeInterval(-9), continues: 1, idleTurns: 0) == .end)
        write("STATUS: paused (user said stop)\n- [ ] more\n")
        check("paused by the user: ends, no question", LongJob.next(since: start.addingTimeInterval(-10), continues: 1, idleTurns: 0) == .end)

        // notes
        let q = Q(id: "q3", q: "Jamie wants dinner tonight. Want to go?", about: "Jamie: should we get dinner tonight?",
                  options: ["Yes", "No"], then: "Text Jamie the answer", task: "auto-reply to Jamie", watcher: "wabc", job: false,
                  asked: Date().addingTimeInterval(-300), expires: Date().addingTimeInterval(3600))
        let a = answerNote(q, "yeah 7pm", via: "app")
        check("answer note has the question, answer and then", a.contains("q3") && a.contains("yeah 7pm") && a.contains("Text Jamie"))
        check("asQuestion adds a ?", asQuestion("Want to go") == "Want to go?")
        check("same question matches", key("Want to go?") == key("want to go"))
        print(ok ? "all passed" : "some failed")
        return ok
    }
}
