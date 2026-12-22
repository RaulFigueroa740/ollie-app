import Foundation

/// Stopping Claude chats and taking messages back (Dec 22: "stop Claude chats, unsend chats").
///
/// Before, "stop Claude" only reached a chat Ollie was already following, and nothing could take a message back.
///   - **stop**: the Stop button of any running chat, by name, the likeliest one, or all of them.
///   - **cancel**: a message Claude hasn't read yet is removed from its queue. One it just started on (under 3 minutes)
///     can only be cancelled by stopping that turn, so that's what happens; older than that, Ollie says so instead of
///     killing long work. A sent message can't be unsent once Claude has answered it.
///   - **clear**: empties the prompt box (what was in it is kept in Ollie's chat).
/// All of it over Accessibility with Claude in the background; the chat that was open is put back.
/// Spoken (no model) via `parse`; for the brain: `/claude/stop`, `/claude/cancel`, `/claude/clear` (`?chat=<words>|all`).
enum ClaudeControl {
    enum Ask: Equatable {
        case stop(String?)                    // nil = the likeliest one
        case stopAll
        case cancel(String?, all: Bool)
        case clear(String?)
    }

    struct Chat: Equatable { var project: String, title: String, status: String }

    static func running(_ status: String) -> Bool {
        let s = status.lowercased()
        return ["running", "working", "thinking"].contains { s.contains($0) }
    }

    // MARK: what was said

    private static let fillers: Set<String> = ["ollie", "olly", "hey", "yo", "okay", "ok", "please", "now", "just", "can", "could", "you", "um", "uh",
                                               "alright", "actually", "wait", "no", "go", "ahead"]
    private static let generic: Set<String> = ["the", "my", "a", "that", "this", "those", "these", "in", "to", "for", "of", "on", "i", "it", "all", "every",
        "both", "one", "chat", "chats", "session", "sessions", "conversation", "conversations", "project", "message", "messages", "prompt",
        "prompts", "request", "sent", "send", "running", "last", "from", "with", "what", "is", "s", "are", "doing", "working", "current", "open",
        "box", "draft", "input", "text", "typed", "queue", "queued", "called", "named", "about", "back", "up", "out", "gave", "told", "had", "right", "job", "jobs"]
    /// Anything with these is a bigger ask (or about something else): the brain gets it.
    private static let bail: Set<String> = ["and", "then", "but", "mode", "moon", "after", "when", "if", "instead", "unless", "until", "except", "screen",
        "screens", "window", "windows", "leave", "keep", "watching", "telling", "notifying", "letting", "reading", "asking", "app", "tab", "tabs"]

    /// "Stop all the Claude chats", "stop the Vega chat in Claude", "unsend that Claude message", "clear Claude's box".
    /// `inClaude`: said in Claude mode, where Claude needn't be named (kept narrow: most words there are for Claude).
    static func parse(_ text: String, inClaude: Bool = false) -> Ask? {
        var w = ClaudeMatch.words(text.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: ""))
        while let f = w.first, fillers.contains(f) { w.removeFirst() }
        while let l = w.last, ["please", "now", "ollie", "okay", "ok"].contains(l) { w.removeLast() }
        guard w.count >= 2, w.count <= 14, !w.contains(where: bail.contains) else { return nil }
        let names = ClaudeJobs.claudeNames
        // "Tell Claude to stop", "make Claude stop", "Claude, stop."
        if w.count <= 5, w.last == "stop", names.contains(w[0]) || (["tell", "make", "have", "get"].contains(w[0]) && names.contains(w[1])) { return .stop(nil) }
        let named = w.contains(where: names.contains)
        guard named || inClaude else { return nil }

        let two = w.prefix(2).joined(separator: " ")
        let takeBack = two == "take back" || (w[0] == "take" && w.contains("back"))
        let unsend = takeBack || ["unsend", "unsent", "retract"].contains(w[0]) || two == "un send"
        let messageWord = w.contains { ["message", "messages", "prompt", "prompts", "request", "sent", "queue", "queued"].contains($0) }
        let boxWord = w.contains { ["box", "draft", "input", "typed"].contains($0) }
        let plural = w.contains { ["all", "every", "both", "messages", "prompts", "queue"].contains($0) }
        let verb = w[0]
        let rest = w.dropFirst().filter { !generic.contains($0) && !names.contains($0) && !fillers.contains($0) }
        guard rest.count <= 6 else { return nil }
        let who: String? = rest.isEmpty ? (w.contains("current") || two.hasSuffix(" this") ? "current" : nil) : rest.joined(separator: " ")

        if !named {   // Claude mode, Claude not named: only what can't be meant for Claude
            guard rest.isEmpty, w.count <= 6 else { return nil }
            if unsend || (verb == "cancel" && messageWord) { return .cancel("current", all: plural) }
            if verb == "clear", boxWord { return .clear("current") }
            return nil
        }
        if unsend { return .cancel(who, all: plural) }
        if ["cancel", "delete", "remove", "undo"].contains(verb), messageWord { return .cancel(who, all: plural) }
        if ["clear", "empty", "erase"].contains(verb) {
            if w.contains("queue") { return .cancel(who, all: true) }
            return boxWord || messageWord ? .clear(who) : nil
        }
        if ["stop", "halt", "interrupt", "pause", "cancel"].contains(verb) {
            if w[1].hasSuffix("ing"), w[1] != "running" { return nil }           // "stop sending Claude…"
            if verb == "stop", w.contains("from") { return nil }                  // "stop Claude from…"
            let every = w.contains { ["all", "every", "both"].contains($0) } || (rest.isEmpty && w.contains { ["chats", "sessions", "conversations", "claudes"].contains($0) && !(w.count == 2) })
            return every && rest.isEmpty ? .stopAll : .stop(who)
        }
        return nil
    }

    // MARK: which chat

    /// The chats a stop is about. No name: the one on screen if it's running, else the newest one Ollie sent, else the
    /// first running one. A name only ever picks a chat that really matches it.
    static func pick(_ who: String?, _ chats: [Chat], current: String?, lastJob: String?) -> Chat? {
        let live = chats.filter { running($0.status) }
        if let who, !["current", "this", "open"].contains(who.lowercased()) {
            let label = { (c: Chat) in [c.title, c.project, c.project + " " + c.title] }
            return ClaudeMatch.best(who, live, floor: 0.6, name: label) ?? ClaudeMatch.best(who, chats, floor: 0.6, name: { [$0.title] })
        }
        if let current, let c = live.first(where: { $0.title == current }) { return c }
        if who != nil { return chats.first { $0.title == current } }
        if let lastJob, let c = live.first(where: { $0.title == lastJob }) { return c }
        return live.first
    }

    // MARK: doing it (blocking: off the main thread)

    private static let lock = NSLock()   // one at a time: they all move the open chat

    static func run(_ ask: Ask) -> (ok: Bool, text: String) {
        lock.lock(); defer { lock.unlock() }
        guard ClaudeApp.running != nil else { return (false, "The Claude app isn't open.") }
        guard ClaudeJobs.openClaude() else { return (false, "Claude's window can't be read right now. Nothing was changed.") }
        ClaudeApp.ensureCodeTab()
        let before = ClaudeApp.currentChat()
        defer { if let before, ClaudeApp.currentChat() != before { ClaudeApp.show(chat: before) } }
        let chats = list()
        let lastJob: String? = onMain { ClaudeJobs.shared.jobs.last { !$0.finished && !$0.auto && !$0.title.isEmpty }?.title }
        let r: (ok: Bool, text: String)
        switch ask {
        case .stopAll:
            let live = chats.filter { running($0.status) }
            guard !live.isEmpty else { r = (false, "No Claude chat is running."); break }
            var done: [String] = [], failed: [String] = []
            for c in live { if stop(c) { done.append(c.title) } else { failed.append(c.title) } }
            onMain { ClaudeJobs.shared.stopped(done) }
            let bad = failed.isEmpty ? "" : " Couldn't stop \(quoted(failed))."
            r = done.isEmpty ? (false, bad.trimmed) : (failed.isEmpty, (done.count == 1 ? "Stopped \(quoted(done))." : "Stopped all \(done.count): \(quoted(done)).") + bad)
        case .stop(let who):
            guard let c = pick(who, chats, current: before, lastJob: lastJob) else {
                // A chat too new to have a title or a sidebar status can still be on screen with a Stop button.
                if who == nil || who == "current", ClaudeApp.stopOpenChat() == true { r = (true, "Stopped Claude."); break }
                r = (false, who == nil ? "No Claude chat is running." : "No running Claude chat like “\(who!)”.\(others(chats, but: ""))"); break
            }
            if !running(c.status), c.title != before || !ClaudeApp.canStop() { r = (false, "“\(c.title)” isn't running.\(others(chats, but: c.title))"); break }
            guard stop(c) else { r = (false, "Couldn't stop “\(c.title)”: it isn't mid-reply, or its Stop button didn't take."); break }
            onMain { ClaudeJobs.shared.stopped([c.title]) }
            r = (true, "Stopped “\(c.title)”.\(others(list(), but: c.title))")
        case .cancel(let who, let all):
            guard let t = target(who, chats, before: before, lastJob: lastJob) else { r = (false, "No Claude chat like “\(who ?? "")”."); break }
            guard open(t) else { r = (false, "Couldn't open “\(t.title)”."); break }
            let n = ClaudeApp.cancelQueued(all: all)
            if n > 0 { r = (true, n == 1 ? "Cancelled it before Claude read it." : "Cancelled \(n) messages before Claude read them."); break }
            guard ClaudeApp.canStop() else {
                if let d = ClaudeApp.draft(), !d.isEmpty { r = clear(t); break }
                r = (false, running(t.status) ? "Claude is still on “\(t.title)”, but nothing is waiting to cancel and I can't find its Stop button."
                     : "Nothing to cancel in “\(t.title)”: Claude already answered it."); break
            }
            let began = ClaudeWatcher.findSession(titled: t.title).flatMap(ClaudeWatcher.turnStarted)
            guard let began, Date().timeIntervalSince(began) < 180 else {
                r = (false, "Claude already read it, and it's been on “\(t.title)” a while. Say stop Claude to end that."); break
            }
            guard ClaudeApp.stopOpenChat() == true else { r = (false, "Claude already started on it, and Stop didn't take."); break }
            onMain { ClaudeJobs.shared.stopped([t.title]) }
            r = (true, "Claude had already started, so I stopped it.")
        case .clear(let who):
            guard let t = target(who, chats, before: before, lastJob: nil) else { r = (false, "No Claude chat like “\(who ?? "")”."); break }
            guard open(t) else { r = (false, "Couldn't open “\(t.title)”."); break }
            r = clear(t)
        }
        olog("claude control: \(ask) → \(r.ok ? "" : "no: ")\(r.text)")
        return r
    }

    private static func list() -> [Chat] {
        ClaudeApp.projects().flatMap { p in p.sessions.map { Chat(project: p.name, title: $0.title, status: $0.status) } }
    }

    private static func quoted(_ t: [String]) -> String { t.map { "“\($0)”" }.joined(separator: ", ") }

    private static func others(_ chats: [Chat], but title: String) -> String {
        let live = chats.filter { running($0.status) && $0.title != title }.map(\.title)
        return live.isEmpty ? "" : " Still running: \(quoted(Array(live.prefix(4))))."
    }

    /// The chat a cancel or clear is about: the named one; else the one on screen, else the last one Ollie sent to.
    private static func target(_ who: String?, _ chats: [Chat], before: String?, lastJob: String?) -> Chat? {
        if let who, who != "current" { return ClaudeMatch.best(who, chats, floor: 0.6, name: { [$0.title, $0.project + " " + $0.title] }) }
        if who == nil, let lastJob, let c = chats.first(where: { $0.title == lastJob }) { return c }   // "what I sent" = through Ollie
        if let c = chats.first(where: { $0.title == before }) { return c }
        return Chat(project: "", title: before ?? "", status: "")   // a new chat with no title yet: whatever is open
    }

    private static func open(_ c: Chat) -> Bool {
        if c.title.isEmpty || ClaudeApp.currentChat() == c.title { return true }
        return ClaudeApp.show(chat: c.title) && ClaudeApp.currentChat() == c.title
    }

    private static func clear(_ c: Chat) -> (ok: Bool, text: String) {
        guard let old = ClaudeApp.clearDraft() else { return (false, "Couldn't clear Claude's prompt box.") }
        if old.isEmpty { return (true, "Claude's prompt box is already empty.") }
        onMain { Ollie.shared.note("Cleared from Claude: \(old.prefix(300))", icon: "eraser") }
        return (true, "Cleared Claude's prompt box.")
    }

    /// Open a running chat and press its Stop. Two chats can share a title ("Full audit"), so it's the running one's own
    /// sidebar link that's pressed, and the Stop button showing up is what says it's the right one.
    private static func stop(_ c: Chat) -> Bool {
        if ClaudeApp.currentChat() == c.title, let ok = ClaudeApp.stopOpenChat() { return ok }
        let all = ClaudeApp.projects().filter { $0.name == c.project }.flatMap(\.sessions).filter { $0.title == c.title }
        guard let s = all.first(where: { running($0.status) }) ?? all.first, ClaudeApp.press(s.el) else { return false }
        for _ in 0..<14 {
            Thread.sleep(forTimeInterval: 0.2)
            if ClaudeApp.currentChat() == c.title, let ok = ClaudeApp.stopOpenChat() { return ok }
        }
        return false
    }

    // MARK: self-test (`Ollie --claude-control-test`: words and picking only, Claude isn't touched)

    static func selfTest() -> Bool {
        var bad = 0
        func check(_ t: String, _ want: Ask?, inClaude: Bool = false) {
            let got = parse(t, inClaude: inClaude)
            if got != want { bad += 1; print("FAIL: \(t) → \(got.map { "\($0)" } ?? "nil"), want \(want.map { "\($0)" } ?? "nil")") }
        }
        check("Stop Claude.", .stop(nil))
        check("Ollie, tell Claude to stop.", .stop(nil))
        check("Okay, stop what Claude is doing.", .stop(nil))
        check("Stop all the Claude chats.", .stopAll)
        check("stop all Claude chats that are running", .stopAll)
        check("Stop my Claude chats", .stopAll)
        check("Stop the full audit chat in Claude.", .stop("full audit"))
        check("stop the Vega Claude chat", .stop("vega"))
        check("cancel Claude", .stop(nil))
        check("Cancel the message I sent to Claude.", .cancel(nil, all: false))
        check("Unsend that Claude message.", .cancel(nil, all: false))
        check("take back what I sent to Claude", .cancel(nil, all: false))
        check("Take that message to Claude back", .cancel(nil, all: false))
        check("cancel all my queued Claude messages", .cancel(nil, all: true))
        check("clear Claude's queue", .cancel(nil, all: true))
        check("Clear the message in Claude.", .clear(nil))
        check("clear Claude's prompt box", .clear(nil))
        // Not these.
        for t in ["Stop Claude mode", "Stop.", "stop the music", "Tell Claude to stop the server and restart it", "stop Claude and open Safari",
                  "Clear my screen except for Claude", "clear the screens, only leave Claude open", "close Claude", "quit Claude",
                  "stop watching Claude", "stop sending Claude messages", "stop Claude from editing the readme", "cancel my subscription",
                  "delete the Claude chat about owls", "Tell Claude to cancel the message queue in the bot", "What did Claude say?"] { check(t, nil) }
        // Claude mode: most words there are for Claude.
        check("cancel that message", .cancel("current", all: false), inClaude: true)
        check("unsend that", .cancel("current", all: false), inClaude: true)
        check("clear the box", .clear("current"), inClaude: true)
        for t in ["delete the message column", "remove the last message from the list", "cancel the subscription button", "stop the server",
                  "clear the cache", "clear the input when they press send"] { check(t, nil, inClaude: true) }

        let chats = [Chat(project: "ollie", title: "Full audit", status: "Unread response"), Chat(project: "vega", title: "Vega redesign", status: "Running"),
                     Chat(project: "ollie", title: "Expand Ollie", status: "Running")]
        func picks(_ who: String?, _ current: String?, _ job: String?, _ want: String?) {
            let got = pick(who, chats, current: current, lastJob: job)?.title
            if got != want { bad += 1; print("FAIL: pick \(who ?? "-") on \(current ?? "-") → \(got ?? "nil"), want \(want ?? "nil")") }
        }
        picks(nil, "Expand Ollie", nil, "Expand Ollie")
        picks(nil, "Full audit", "Vega redesign", "Vega redesign")
        picks(nil, nil, nil, "Vega redesign")
        picks("vega", "Expand Ollie", nil, "Vega redesign")
        picks("ollie", nil, nil, "Expand Ollie")
        picks("full audit", nil, nil, "Full audit")
        picks("banana bread", "Expand Ollie", nil, nil)
        print(bad == 0 ? "claude control: all passed" : "claude control: \(bad) failed")
        return bad == 0
    }
}
