import AppKit
import Combine

// MARK: - Claude mode (talk to Claude through Ollie)
//
// "Claude mode" → Claude opens on its Code tab → "Which project?" → "New chat or recent?" →
// "What should I send?" → the prompt is pasted and sent. From then on everything you say goes
// to that Claude chat. When Claude finishes, Ollie says its question (or first sentence) and
// listens for your answer, hands-free. AskUserQuestion choices are picked by name or number,
// and "allow"/"deny" press a permission card's buttons. "Exit Claude mode" goes back to normal Ollie
// (a chat still working becomes a job, so you still hear when it's done). A background job
// (ClaudeJobs) that needs you switches Claude mode on for its chat (`attach`), and Claude mode
// leaves again by itself once that job is done or you say nothing.

final class ClaudeMode {
    static let shared = ClaudeMode()

    enum Step { case off, project, choice, chat }
    private(set) var step: Step = .off
    var active: Bool { step != .off }

    private var projects: [ClaudeProject] = []
    private var loading = false          // Claude is opening / its sidebar is being read
    private var pendingWhileLoading = ""  // what was said meanwhile
    private var project: ClaudeProject?
    private var chatTitle = ""            // the chat on screen we're talking to ("" until known)
    private var fromJob = false           // switched on by a job that needed you: one answer, then back to Ollie
    private var jobAskedAt: Date?         // when that job's question was put to you
    /// A job's question is answered by what you say within this long; after that you're talking to Ollie again.
    private static let answerWindow: TimeInterval = 40
    private var question: (text: String, options: [String])?
    private var lastReply = ""
    private var claudeWorking = false
    private var misses = 0
    private let watcher = ClaudeWatcher()
    private var subs = Set<AnyCancellable>()
    private var listenAfterSpeech = false
    private let q = DispatchQueue(label: "ollie.claude-mode", qos: .userInitiated)

    // Project mode ("let's work on Vega"): each thing you say is a change or a question for Claude.
    private(set) var projectMode = false
    private var lastKind: ProjectIntent = .change
    private var awaitingAnswer = false   // Claude asked you something: what you say next is the answer, sent as is
    private var sentInChat = 0           // messages sent to this chat (the first one explains the tags)
    private var asked: String?           // project mode: the question Claude ended its reply with

    // Sorting what you say between Claude and Ollie (`Addressee.route`), one utterance at a time.
    private var routing = false
    private var routeQueue: [String] = []
    private var passThrough: String?     // a part handed to Ollie: let it through when it comes back in here

    private var o: Ollie { Ollie.shared }

    private init() {
        watcher.onUpdate = { [weak self] u in self?.claudeUpdate(u) }
    }

    // MARK: routing (called for every finished utterance)

    /// Handle `text` if it belongs to Claude mode. Returns false to let Ollie handle it.
    func handle(_ text: String) -> Bool {
        if let p = passThrough, p == text.trimmed { passThrough = nil; return false }   // Ollie's part of a split
        let w = ClaudeMatch.words(text)
        if !active {
            if let name = Self.workTrigger(w) { enter(name, work: true); return true }
            guard let rest = Self.trigger(w) else { return false }
            enter(rest)
            return true
        }
        if Self.isExit(w) { exit(); return true }
        // A job pulled you into its chat to answer one question. Said long after it, this isn't the answer.
        if fromJob, step == .chat, let t = jobAskedAt, Date().timeIntervalSince(t) > Self.answerWindow {
            leaveQuietly("Claude can wait: say “Claude mode, this chat” to answer")
            return false
        }
        // "Let's work on fern" while in it: another project (only if it names one; else it's a request).
        if let name = Self.workTrigger(w), !projects.isEmpty,
           let p = ClaudeMatch.best(Self.alias(name), projects, floor: 0.72, name: { [$0.name, $0.folder] }) {
            if p.folder == project?.folder, projectMode { say("We're on \(Self.spoken(p.name)). What's next?"); return true }
            handOff()
            enter(name, work: true)
            return true
        }
        let bare = Array(w.drop(while: { ["ollie", "olly", "hey", "enter", "go", "to", "into", "start", "back"].contains($0) }))
        if bare.count >= 2, bare.count <= 9, Self.trigger(Array(bare.prefix(2))) != nil {   // "Claude mode" again while in it
            let rest = bare.dropFirst(2).joined(separator: " ")
            fromJob = false
            if rest.trimmed.isEmpty { say(step == .chat ? "Still in Claude mode." : "Which project?") }
            else if Self.wantsCurrent(ClaudeMatch.words(rest)) { openCurrent() }
            else { navigate(rest) }
            return true
        }
        if Self.isStop(w) {
            let s = w.joined(separator: " ")
            if step != .chat { exit() }
            else if ["stop claude", "stop cloud", "interrupt", "interrupt claude"].contains(s) { interruptClaude() }
            else { o.stop() }   // just hush Ollie; still in Claude mode
            return true
        }
        // "Ollie, …" in a chat is for Ollie, not Claude (unless it's one of Claude mode's own commands).
        let names: Set<String> = ["ollie", "olly", "ollies", "hey"]
        if step == .chat, !projectMode, let first = w.first, first != "hey" ? names.contains(first) : (w.count > 1 && names.contains(w[1])) {
            let rest = Array(w.drop(while: { names.contains($0) }))
            if rest.isEmpty { return true }      // just "Ollie": nothing to do
            if action(rest) { return true }
            olog("claude mode: \"\(text.prefix(60))\" → Ollie")
            return false
        }
        // In a chat, what you say is sorted: for Claude, for Ollie ("open Spotify", "text mom…", "what's the weather"),
        // or split between the two ("yes, the second one, and play some music").
        if step == .chat { routeChat(text); return true }
        switch step {
        case .off: return false
        case .project:
            if loading { pendingWhileLoading = text; return true }   // list isn't read yet: keep it for then
            pickProject(text)
        case .choice: pickChat(text)
        case .chat: chat(text)
        }
        return true
    }

    /// "Claude mode …" (and its usual mishearings). Returns what was said after it.
    static func trigger(_ w: [String]) -> String? {
        let names: Set<String> = ["claude", "claudes", "cloud", "clouds", "clawed", "claud", "clod", "clyde", "clawd", "clode",
                                  "claw", "claws", "clog", "clogged", "clause"]
        if let i = w.firstIndex(where: { ["mode", "moon", "mood", "modes"].contains($0) }), i > 0, names.contains(w[i - 1]),
           !w[..<i].contains(where: { ["exit", "leave", "quit", "close", "end", "off"].contains($0) }) {
            return w[(i + 1)...].joined(separator: " ")
        }
        if w.count >= 3, w[0] == "talk", w[1] == "to", names.contains(w[2]) { return w[3...].joined(separator: " ") }
        return nil
    }

    /// "Let's work on the Vega options bot", "Ollie, work on project fern", "I want to work on ollie".
    /// Returns the project name that was said.
    static func workTrigger(_ w: [String]) -> String? {
        guard let i = w.firstIndex(where: { $0 == "work" || $0 == "working" }), i + 1 < w.count, w[i + 1] == "on" else { return nil }
        let lead: Set<String> = ["ollie", "olly", "hey", "okay", "ok", "so", "alright", "now", "let", "lets", "s", "we", "re", "are",
                                 "going", "gonna", "to", "start", "can", "i", "want", "wanna", "time", "back", "and", "um", "uh", "yo"]
        guard w[..<i].allSatisfy(lead.contains), !(w[..<i].contains("can") && !w[..<i].contains("we")) else { return nil }
        let name = w[(i + 2)...].drop(while: { ["the", "project", "my", "our", "a"].contains($0) })
            .filter { !["project", "please", "now"].contains($0) }
        return name.isEmpty ? nil : name.joined(separator: " ")
    }

    /// Names that don't sound like their folder.
    private static let aliases: [String: String] = ["vega": "options trading bot", "vegas": "options trading bot",
        "vaga": "options trading bot", "vecka": "options trading bot", "options bot": "options trading bot",
        "trading bot": "options trading bot"]
    static func alias(_ heard: String) -> String {
        let s = " " + ClaudeMatch.words(heard).joined(separator: " ") + " "
        for (k, v) in aliases where s.contains(" \(k) ") { return v }
        return heard
    }
    /// "options-trading-bot" → "options trading bot", for speaking.
    static func spoken(_ name: String) -> String { name.replacingOccurrences(of: "[-_]+", with: " ", options: .regularExpression) }

    static func isExit(_ w: [String]) -> Bool {
        let s = w.joined(separator: " ")
        if ["done with the project", "done with this project", "stop working on", "done working", "exit project", "leave project",
            "leave the project", "close the project", "close project", "end project"].contains(where: s.contains) { return true }
        if ["we re done", "that s all", "that s all for now", "that s it for now", "all done"].contains(s) { return true }
        if w.contains("mode"), w.contains(where: { ["exit", "leave", "quit", "close", "end", "off", "done", "out"].contains($0) }) { return true }
        if w.count <= 3, w.contains("stop"), w.contains("mode") { return true }
        return ["ollie mode", "normal mode", "back to ollie", "done with claude", "bye claude", "goodbye claude"].contains { s.contains($0) }
    }

    /// "The chat that's already open", "this chat", "the current one", "what's on screen".
    static func wantsCurrent(_ w: [String]) -> Bool {
        if w.contains("new") { return false }
        if w.contains(where: { ["current", "currently", "already", "screen", "same", "opened"].contains($0) }) { return true }
        let s = " " + w.joined(separator: " ") + " "
        return [" this chat ", " that chat ", " this one ", " the open chat ", " open chat ", " chat that s open ", " one that s open ",
                " this conversation ", " this session "].contains { s.contains($0) }
    }

    static func modelName(_ s: String) -> String? { ClaudeMatch.words(s).compactMap { models[$0] }.first }
    static func effortName(_ s: String) -> String? { ClaudeMatch.words(s).compactMap { efforts[$0] }.first }

    /// Is Claude mode talking to the chat in `file` right now?
    func isFollowing(_ file: URL?) -> Bool { active && file != nil && watcher.file == file }

    static func isStop(_ w: [String]) -> Bool {
        let s = w.joined(separator: " ")
        let phrases: Set<String> = ["stop", "stop it", "cancel", "cancel that", "never mind", "nevermind", "forget it",
                                    "stop claude", "stop cloud", "interrupt", "interrupt claude"]
        return phrases.contains(s)
    }

    // MARK: entering and leaving

    func enter(_ rest: String, work: Bool = false) {
        // Ollie's own task (if one is running) keeps going: Claude mode and Ollie work side by side.
        subscribe()
        RouterBrain.shared.warmUp()
        routeQueue = []
        projectMode = work
        awaitingAnswer = false
        step = .project
        misses = 0
        project = nil
        chatTitle = ""
        fromJob = false
        question = nil
        o.note(work ? "Project mode" : "Claude mode", icon: work ? "hammer" : "sparkles")
        o.state = .working
        loading = true
        pendingWhileLoading = ""
        ClaudeApp.open(activate: !work) { [weak self] ok in   // project mode works in the background
            guard let self, self.step == .project else { return }
            guard ok else {
                olog("claude mode: Claude didn't open (or its sidebar never showed)")
                self.loading = false
                self.step = .off
                self.o.state = .idle
                self.say("Couldn't open Claude.", listen: false)
                return
            }
            self.q.async {
                ClaudeApp.ensureCodeTab()
                let ps = ClaudeApp.projects()
                olog("claude mode: \(ps.count) projects: \(ps.map { "\($0.name) [\($0.sessions.count)]" }.joined(separator: ", "))")
                DispatchQueue.main.async {
                    self.projects = ps
                    self.loading = false
                    self.o.state = .idle
                    if ps.isEmpty { self.step = .off; self.say("I can't read Claude's projects.", listen: false); return }
                    let said = rest.trimmed.isEmpty ? self.pendingWhileLoading : rest
                    self.pendingWhileLoading = ""
                    guard self.step == .project else { return }
                    if Self.wantsCurrent(ClaudeMatch.words(said)) { self.openCurrent() }
                    else if !said.trimmed.isEmpty { self.pickProject(said) } else { self.askProject() }
                }
            }
        }
    }

    func exit() {
        let still = claudeWorking ? watcher.file : nil
        let wasProject = projectMode, pname = project?.name ?? ""
        handOff()
        leave()
        o.note(wasProject ? "Done with \(pname)" : "Left Claude mode", icon: "arrow.uturn.left")
        let head = wasProject && !pname.isEmpty ? "Done with \(Self.spoken(pname))." : "Back to normal."
        say(still != nil ? "\(head) I'll tell you when Claude's done." : head, listen: false)
    }

    /// Claude is still working on this chat: keep following it as a job (you hear when it's done).
    private func handOff() {
        guard claudeWorking, let f = watcher.file else { return }
        ClaudeJobs.shared.adopt(file: f, title: chatTitle.isEmpty ? ClaudeWatcher.title(of: f) ?? "" : chatTitle, project: project?.name ?? "")
        claudeWorking = false
        watcher.forget()
    }

    private func leave() {
        step = .off
        projectMode = false
        awaitingAnswer = false
        asked = nil
        routeQueue = []
        RouterBrain.shared.stop()
        loading = false
        fromJob = false
        jobAskedAt = nil
        watcher.forget()
        question = nil
        claudeWorking = false
        permissionWaiting = false
        listenAfterSpeech = false
        autoListening = false
        listenTimer?.invalidate()
        ScreenShow.shared.clear()
        o.state = .idle
    }

    /// A job switched Claude mode on and it's over (done, or you didn't answer): back to Ollie, quietly.
    private func leaveQuietly(_ why: String) {
        guard fromJob else { return }
        let still = claudeWorking ? watcher.file : nil
        let title = chatTitle, pname = project?.name ?? ""
        let waiting = routeQueue   // said while the last one was being sorted: those are Ollie's now
        leave()
        if let still { ClaudeJobs.shared.adopt(file: still, title: title, project: pname) }
        o.note(why, icon: "arrow.uturn.left")
        for t in waiting { o.typed(t) }
    }

    // MARK: a job needs you

    /// A background job needs you: talk to its chat. `ask` is Claude's question (nil = a permission card).
    func attach(job j: ClaudeJobs.Job, ask: (String, [String])?, intro: String) {
        if active && !fromJob { return }   // you're already talking to Claude
        subscribe()
        RouterBrain.shared.warmUp()
        step = .chat
        projectMode = false
        awaitingAnswer = false
        fromJob = true
        jobAskedAt = Date()
        loading = false
        misses = 0
        question = nil
        lastReply = ""
        permissionWaiting = false
        claudeWorking = false
        chatTitle = j.title
        watcher.forget()
        if let f = j.file { watcher.follow(file: f) }   // what's there now is already being said
        let title = j.title
        q.async {
            let ps = ClaudeApp.projects()
            let shown = ClaudeApp.show(chat: title)   // buttons are pressed on the chat that's on screen
            let card = ask == nil ? ClaudeApp.permissionPrompt() : nil
            DispatchQueue.main.async {
                guard self.step == .chat, self.fromJob else { return }
                // Its chat couldn't be put on screen: an answer would land in whatever chat is there instead
                // (Dec 18 test: "Blue." went to another chat mid-turn). Say the question, answer in Claude.
                guard shown else {
                    olog("claude mode: couldn't open “\(title)” in Claude; the question is said, not answered here")
                    self.leave()
                    let qn = ask?.0 ?? card ?? "It's waiting on a permission."
                    self.o.announce("Claude asks in \(j.name): \(ClaudeDigest.cap(qn, words: 20)) Answer it in Claude.",
                                    chat: "Claude asks in \(j.name): \(qn)")
                    return
                }
                if !ps.isEmpty { self.projects = ps }
                self.project = ps.first { p in p.sessions.contains { $0.title == title } }
                    ?? ClaudeMatch.best(j.project, ps, floor: 0.8, name: { [$0.name] })
                self.o.note("Claude needs you: \(j.name)", icon: "hand.raised")
                self.jobAskedAt = Date()
                if let ask {
                    self.ask(ask.0, ask.1, intro: intro)
                } else {
                    self.permissionWaiting = true
                    let qn = card ?? "Claude wants to use a tool."
                    self.say("Claude needs permission. \(ClaudeDigest.cap(qn, words: 20)) Allow or deny?", chat: "Claude asks: \(qn)")
                }
            }
        }
    }

    // MARK: step 1: project

    private func askProject() {
        step = .project
        card(title: "Which project?", subtitle: "Say its name", items: projects.prefix(10).map(\.name))
        say("Which project?")
    }

    private static let chatWords: Set<String> = ["new", "chat", "session", "recent", "last", "latest", "resume", "continue",
                                                 "previous", "one", "and", "a", "the", "in", "on", "project", "open", "go", "to",
                                                 "please", "start", "my", "of", "with", "folder"]

    private func pickProject(_ text: String) {
        let w = ClaudeMatch.words(text)
        let wantsNew = w.contains("new")
        let wantsRecent = w.contains { ["recent", "last", "latest", "resume", "continue", "previous"].contains($0) }
        let name = w.filter { !Self.chatWords.contains($0) }.joined(separator: " ")
        let candidate = Self.alias(name.isEmpty ? text : name)
        guard let p = ClaudeMatch.best(candidate, projects, floor: 0.55, name: { [$0.name, $0.folder] }) else {
            misses += 1
            card(title: "Which project?", subtitle: "Say its name", items: projects.prefix(10).map(\.name))
            say(misses > 1 ? "Say a project from the list." : "Which project? Didn't catch that.")
            return
        }
        misses = 0
        project = p
        o.note("Project: \(p.name)", icon: "folder")
        if wantsNew || projectMode { openNew(); return }   // project mode: always a fresh chat
        if p.sessions.isEmpty, let heading = p.heading {
            // Collapsed in the sidebar: expand it to see its chats (and fold it back if that showed nothing).
            q.async {
                _ = ClaudeApp.press(heading)
                Thread.sleep(forTimeInterval: 0.5)
                let all = ClaudeApp.projects()
                let fresh = all.first { $0.name == p.name && $0.folder == p.folder }
                if fresh?.sessions.isEmpty ?? true, let h = fresh?.heading { _ = ClaudeApp.press(h) }
                DispatchQueue.main.async {
                    guard self.step == .project else { return }
                    self.projects = all
                    if let fresh, !fresh.sessions.isEmpty { self.project = fresh; self.offerChats(fresh, recent: wantsRecent) }
                    else { self.openNew() }
                }
            }
            return
        }
        if p.sessions.isEmpty { openNew(); return }
        offerChats(p, recent: wantsRecent)
    }

    private func offerChats(_ p: ClaudeProject, recent: Bool) {
        if recent { openRecent(0); return }
        step = .choice
        card(title: p.name, subtitle: "Say “new chat” or a number",
             items: ["New chat"] + p.sessions.prefix(5).enumerated().map { "\($0.offset + 1). \($0.element.title)" })
        say("\(p.name). New chat or recent?")
    }

    // MARK: step 2: new or recent chat

    private func pickChat(_ text: String) {
        guard let p = project else { askProject(); return }
        let w = ClaudeMatch.words(text)
        if w.contains("new") { openNew(); return }
        if Self.wantsCurrent(w) { openCurrent(); return }
        if let n = w.compactMap({ ClaudeMatch.ordinals[$0] }).first, n <= p.sessions.count { openRecent(n - 1); return }
        if w.contains(where: { ["recent", "last", "latest", "resume", "continue", "previous"].contains($0) }) { openRecent(0); return }
        let titles = Array(p.sessions.prefix(12).enumerated())
        if let hit = ClaudeMatch.best(text, titles, floor: 0.5, name: { [$0.element.title] }) { openRecent(hit.offset); return }
        if let other = ClaudeMatch.best(text, projects, floor: 0.85, name: { [$0.name, $0.folder] }), other.folder != p.folder {
            pickProject(text)
            return
        }
        say("New chat, or which one?")
    }

    private func openNew() {
        guard let p = project else { askProject(); return }
        step = .chat
        fromJob = false
        chatTitle = ""
        question = nil
        lastReply = ""
        sentInChat = 0
        awaitingAnswer = false
        watcher.forget()
        ScreenShow.shared.clear()
        let quiet = projectMode
        q.async {
            if !quiet { ClaudeApp.activate() }
            var ok = ClaudeApp.press(p.newSession)
            if !ok {   // the sidebar was rebuilt: find the button again
                ok = ClaudeApp.projects().first { $0.folder == p.folder }.map { ClaudeApp.press($0.newSession) } ?? false
            }
            DispatchQueue.main.async {
                guard self.step == .chat else { return }
                guard ok else { self.say("Couldn't start a new chat.", listen: false); return }
                self.o.note("New chat in \(p.name)", icon: "plus.bubble")
                self.say(self.projectMode ? "Okay, \(Self.spoken(p.name)). What are we doing?" : "What should I send?")
            }
        }
    }

    private func openRecent(_ i: Int) {
        guard let p = project, i < p.sessions.count else { openNew(); return }
        let s = p.sessions[i]
        step = .chat
        fromJob = false
        chatTitle = s.title
        question = nil
        lastReply = ""
        watcher.forget()
        ScreenShow.shared.clear()
        let quiet = projectMode
        q.async {
            if !quiet { ClaudeApp.activate() }
            var ok = ClaudeApp.press(s.el)
            if !ok, let fresh = ClaudeApp.projects().first(where: { $0.folder == p.folder })?.sessions.first(where: { $0.title == s.title }) {
                ok = ClaudeApp.press(fresh.el)
            }
            let file = ClaudeWatcher.findSession(titled: s.title)
            let now = file.flatMap { ClaudeWatcher.analyze($0) }
            DispatchQueue.main.async {
                guard self.step == .chat else { return }
                guard ok else { self.say("Couldn't open that chat.", listen: false); return }
                self.o.note("Opened “\(s.title)”", icon: "bubble.left.and.bubble.right")
                self.resume(file, now)
            }
        }
    }

    /// The chat that's already open in Claude (no clicking around).
    private func openCurrent() {
        step = .chat
        fromJob = false
        question = nil
        lastReply = ""
        watcher.forget()
        ScreenShow.shared.clear()
        q.async {
            let title = ClaudeApp.currentChat()
            let ps = ClaudeApp.projects()
            let file = title.flatMap { ClaudeWatcher.findSession(titled: $0) } ?? ClaudeWatcher.newestSession(within: 3600)
            let now = file.flatMap { ClaudeWatcher.analyze($0) }
            DispatchQueue.main.async {
                guard self.step == .chat else { return }
                if !ps.isEmpty { self.projects = ps }
                guard let title else {
                    self.step = .project
                    self.say("No chat is open in Claude. Which project?")
                    return
                }
                self.chatTitle = title
                self.project = self.projects.first { p in p.sessions.contains { $0.title == title } }
                self.o.note("Talking to “\(title)”", icon: "bubble.left.and.bubble.right")
                self.resume(file, now)
            }
        }
    }

    /// Just opened a chat: follow it and say where it's at.
    private func resume(_ file: URL?, _ now: ClaudeWatcher.Snapshot?) {
                if let file { self.watcher.follow(file: file) }
                switch now?.update {
                case .asking(let question, let options)?:
                    self.ask(question, options)
                case .finished(let text)?:
                    self.lastReply = text
                    if let qn = ClaudeDigest.question(text) {
                        self.say("Claude asked: \(qn)", chat: "Claude asked: \(qn)")
                    } else {
                        self.say("Opened. What should I send?")
                    }
                case .waitingOnTool?:
                    self.claudeWorking = true
                    self.say("Opened. Claude's still working.", listen: false)
                default:
                    self.say("Opened. What should I send?")
                }
    }

    // MARK: step 3: talking to Claude

    // MARK: Claude or Ollie?

    private func routeChat(_ text: String) {
        if routing { routeQueue.append(text); return }
        if action(ClaudeMatch.words(text)) { return }   // Claude mode's own commands ("allow", "new chat", "switch to Opus")
        let ctx = Addressee.Context(
            asked: claudeWorking ? nil : (question?.text ?? asked ?? ClaudeDigest.question(lastReply)),
            options: question?.options ?? [], project: project.map { Self.spoken($0.name) } ?? "", projectMode: projectMode)
        routing = true
        let was = o.state
        if was == .idle || was == .listening { o.state = .thinking }
        Addressee.route(text, ctx) { [weak self] r in
            guard let self else { return }
            self.routing = false
            if self.o.state == .thinking { self.o.state = was == .listening ? .idle : was }
            self.deliver(r)
            if !self.routeQueue.isEmpty { self.routeChat(self.routeQueue.removeFirst()) }
        }
    }

    private func deliver(_ r: Routed) {
        if !r.claude.isEmpty, !r.ollie.isEmpty {
            olog("claude mode: split → Claude \"\(r.claude.prefix(60))\" + Ollie \"\(r.ollie.prefix(60))\"")
            o.note("Split: Claude gets the rest, I'll do “\(r.ollie.prefix(60))”", icon: "arrow.triangle.branch")
        }
        if !r.claude.isEmpty {
            if step == .chat { chat(r.claude) } else { olog("claude mode: left before \"\(r.claude.prefix(40))\" was sent") }
        }
        if !r.ollie.isEmpty {
            if r.claude.isEmpty { olog("claude mode: \"\(r.ollie.prefix(60))\" is for me → Ollie") }
            // A job's question, and you went on with something else: Claude can wait, you're back with Ollie.
            if r.claude.isEmpty, fromJob { leaveQuietly("Claude can wait: say “Claude mode, this chat” to answer") }
            passThrough = r.ollie.trimmed
            o.typed(r.ollie.trimmed)
        }
    }

    private func chat(_ text: String) {
        let w = ClaudeMatch.words(text)
        if action(w) { return }
        if projectMode && !(question.map { !$0.options.isEmpty } ?? false) { work(text); return }
        if let qn = question, !qn.options.isEmpty {
            var pick: String?
            if w.count <= 4, let n = w.compactMap({ ClaudeMatch.ordinals[$0] }).first, n <= qn.options.count { pick = qn.options[n - 1] }
            if pick == nil { pick = ClaudeMatch.best(text, qn.options, floor: 0.6, name: { [$0] }) }
            if let pick {
                question = nil
                ScreenShow.shared.clear()
                q.async {
                    let ok = ClaudeApp.pickOption(pick)
                    DispatchQueue.main.async {
                        if ok {
                            self.o.note("Answered: \(pick)", icon: "checkmark.circle")
                            self.claudeWorking = true
                            self.o.state = .working
                            self.answeredJob()
                        } else {
                            self.send(text)   // couldn't find the choice on screen: type it instead
                        }
                    }
                }
                return
            }
        }
        send(text)
    }

    // MARK: spoken commands (done by Ollie, never typed to Claude)

    private var permissionWaiting = false

    private static let allowPhrases: Set<String> = ["allow", "allow it", "allow once", "allow that", "allow this", "yes allow",
        "yes allow it", "approve", "approve it", "approved", "accept", "accept it", "allowed", "always allow", "allow always",
        "go ahead and allow", "go ahead and allow it"]
    private static let denyPhrases: Set<String> = ["deny", "deny it", "deny that", "denied", "don t allow", "dont allow",
        "do not allow", "don t allow it", "reject", "reject it", "decline", "no deny"]
    private static let models: [String: String] = ["sonnet": "Sonnet", "sonnets": "Sonnet", "sonic": "Sonnet", "sonet": "Sonnet",
        "opus": "Opus", "opis": "Opus", "opus's": "Opus", "haiku": "Haiku", "hiku": "Haiku", "haikus": "Haiku"]
    private static let efforts: [String: String] = ["low": "Low", "medium": "Medium", "high": "High", "max": "Max", "maximum": "Max"]

    /// Commands Ollie carries out itself: permission answers, "send now", model and effort,
    /// and moving around (another project, a new chat, a recent chat). Returns false for a message to Claude.
    private func action(_ raw: [String]) -> Bool {
        // "Ollie" first is usually you addressing Ollie; anywhere else it may be the ollie project.
        var w = raw.count > 1 && ["ollie", "olly", "hey"].contains(raw[0]) ? Array(raw.dropFirst()) : raw
        w = w.filter { !["please", "okay", "ok", "um", "uh", "now"].contains($0) || w.count == 1 }
        let s = w.joined(separator: " ")
        guard !w.isEmpty, w.count <= 10 else { return false }

        // Permission card: "allow" / "deny" (and a bare yes/no while one is waiting).
        let yes = permissionWaiting && ["yes", "yeah", "yep", "sure", "do it", "go ahead", "yes please"].contains(s)
        let no = permissionWaiting && ["no", "nope", "no thanks", "don t"].contains(s)
        if Self.allowPhrases.contains(s) || Self.denyPhrases.contains(s) || yes || no {
            let allow = Self.allowPhrases.contains(s) || yes
            let always = s.contains("always")
            q.async {
                let ok = ClaudeApp.answerPermission(allow: allow, always: always)
                DispatchQueue.main.async {
                    if ok {
                        self.permissionWaiting = false
                        self.o.note(allow ? (always ? "Always allowed" : "Allowed") : "Denied", icon: allow ? "checkmark.shield" : "xmark.shield")
                        self.claudeWorking = true
                        self.o.state = .working
                        self.answeredJob()
                    } else {
                        self.say("Nothing to \(allow ? "allow" : "deny").", listen: false)
                    }
                }
            }
            return true
        }

        // A queued message: "send now".
        if ["send now", "send it now", "send that now"].contains(raw.joined(separator: " ")) {
            q.async {
                let ok = ClaudeApp.sendNow()
                DispatchQueue.main.async { if ok { self.o.note("Sent now", icon: "paperplane") } else { self.say("Nothing queued.", listen: false) } }
            }
            return true
        }

        // "Cancel that message", "clear the box", "stop all the Claude chats" ("stop Claude" itself is just below).
        if let ask = ClaudeControl.parse(raw.joined(separator: " "), inClaude: true), ask != .stop(nil) {
            q.async {
                let r = ClaudeControl.run(ask)
                DispatchQueue.main.async {
                    if r.ok, !ClaudeApp.canStop() { self.claudeWorking = false; self.o.state = .idle }
                    self.say(r.text, listen: false)
                }
            }
            return true
        }

        // "Stop Claude" / "interrupt".
        if ["stop claude", "stop cloud", "interrupt", "interrupt claude", "interrupt it"].contains(s) { interruptClaude(); return true }

        // Model and effort: "switch to Sonnet", "Sonnet medium", "turn effort to high".
        let model = w.compactMap { Self.models[$0] }.first
        let mentionsEffort = w.contains("effort") || w.contains("thinking")
        let effort = (model != nil || mentionsEffort) ? w.compactMap({ Self.efforts[$0] }).first : nil
        let verbs: Set<String> = ["switch", "use", "change", "turn", "set", "make", "put", "go", "model", "effort", "try"]
        if (model != nil || (mentionsEffort && effort != nil)), w.count <= 8, w.contains(where: verbs.contains) || w.count <= 3 {
            let label = [model, effort.map { "\($0) effort" }].compactMap { $0 }.joined(separator: ", ")
            q.async {
                let r = ClaudeApp.setModel(model, effort: effort)
                DispatchQueue.main.async {
                    let ok = (model == nil || r.model) && (effort == nil || r.effort)
                    if ok { self.o.note("Model: \(label)", icon: "cpu"); self.say("\(label).", listen: false) }
                    else if r.model || r.effort { self.say("Changed some of it. Check the model menu.", listen: false) }
                    else { self.say("Couldn't change the model.", listen: false) }
                }
            }
            return true
        }

        // Repeat what Claude said.
        if ["repeat", "repeat that", "say that again", "what did it say", "what did claude say", "read it", "read that",
            "what did he say", "what did she say", "what did they say"].contains(s) {
            if let qn = question { say(qn.text) } else { say(lastReply.isEmpty ? "Nothing yet." : ClaudeDigest.spoken(lastReply)) }
            return true
        }

        // Moving around: "project ollie new chat", "go to fern", "new chat", "switch project", "open the mute button chat".
        let wantsNew = w.contains("new") && w.contains { ["chat", "session", "conversation", "thread", "one"].contains($0) }
        let navVerb = ["project", "go", "switch", "open", "jump", "back", "change", "move"].contains(w[0]) || w.contains("project") || w.contains("projects")
        let filler: Set<String> = ["switch", "jump", "back", "change", "move", "conversation", "thread", "projects", "over", "into"]
        let rest = w.filter { !Self.chatWords.contains($0) && !filler.contains($0) }.joined(separator: " ")
        let named = rest.isEmpty ? nil : ClaudeMatch.best(rest, projects, floor: 0.72, name: { [$0.name, $0.folder] })
        if wantsNew && w.count <= 8 {
            if let named, named.folder != project?.folder { navigate(w.joined(separator: " ")) } else { openNew() }
            return true
        }
        if navVerb && (named != nil || w.contains("project") || w.contains("projects")) {
            if named != nil { navigate(w.joined(separator: " ")) } else { askProject() }
            return true
        }
        if navVerb, let p = project, !rest.isEmpty,
           let hit = ClaudeMatch.best(rest, Array(p.sessions.prefix(12).enumerated()), floor: 0.72, name: { [$0.element.title] }) {
            openRecent(hit.offset)
            return true
        }
        return false
    }

    // MARK: project mode: a change or a question

    private static let workIntro = """
        (I'm talking to you by voice through my assistant Ollie, so this is speech-to-text and a word may be off. \
        Ollie tags each message as a change or a question; if a tag is clearly wrong, go by what I mean. \
        For a change: make it, and if something is unclear or there's a real choice to make, ask me first instead of guessing. \
        For a question: just answer, don't edit any files. Ollie reads the start of your reply out loud, so begin every reply \
        with one or two short plain sentences: what you changed, the answer, or your question for me.)
        """

    private func work(_ raw: String) {
        // "Ollie, make it blue" in project mode is still for the project.
        let text = raw.replacingOccurrences(of: "^\\s*(hey[,\\s]+)?(ollie|olly)[,.!:\\s]+", with: "",
                                            options: [.regularExpression, .caseInsensitive]).trimmed
        guard !text.isEmpty else { return }
        if awaitingAnswer || question != nil {   // answering Claude: send it as is
            awaitingAnswer = false
            asked = nil
            o.note("Answer → Claude", icon: "arrowshape.turn.up.right")
            send(text)
            return
        }
        let kind = ProjectIntent.classify(text)
        lastKind = kind
        let head = kind == .change ? "Change: \(text)" : "Question (just answer, don't edit any files): \(text)"
        o.note(kind == .change ? "Change → Claude" : "Question → Claude", icon: kind == .change ? "hammer" : "questionmark.bubble")
        say(kind == .change ? "On it, telling Claude." : "Asking Claude.", listen: false)
        send(sentInChat == 0 ? head + "\n\n" + Self.workIntro : head, shown: text)
    }

    /// Re-read the sidebar (new chats appear in it), then go where `text` says.
    private func navigate(_ text: String) {
        step = .project
        watcher.forget()
        q.async {
            let ps = ClaudeApp.projects()
            DispatchQueue.main.async {
                if !ps.isEmpty { self.projects = ps }
                self.pickProject(text)
            }
        }
    }

    private func send(_ text: String, shown: String? = nil) {
        question = nil
        asked = nil
        ScreenShow.shared.clear()
        o.userSaid(shown ?? text)
        o.state = .thinking
        if chatTitle.isEmpty, let f = watcher.file { chatTitle = ClaudeWatcher.title(of: f) ?? "" }
        let title = chatTitle
        q.async {   // you (or Ollie's agent) may have opened another chat meanwhile: go back to ours
            if !title.isEmpty { ClaudeApp.show(chat: title) }
            DispatchQueue.main.async { self.typeIn(text) }
        }
    }

    private func typeIn(_ text: String) {
        let quiet = projectMode || fromJob   // a job's chat (Claude asked something) stays in the background too
        if quiet { ClaudeCard.shared.sending(key: "project", project: project.map { Self.spoken($0.name) } ?? "", prompt: text) }
        ClaudeApp.send(text, activate: !quiet) { [weak self] sent, old in
            guard let self else { return }
            if !old.trimmed.isEmpty, !ClaudeMatch.key(old).contains(ClaudeMatch.key(String(text.prefix(30)))) {
                self.o.note("Replaced draft: \(old.prefix(120))", icon: "doc.on.clipboard")
                olog("claude mode: replaced draft: \(old)")
            }
            guard sent else {
                if quiet { ClaudeCard.shared.failed(key: "project", "Couldn't type into Claude.") }
                self.o.state = .idle
                self.say("Couldn't type into Claude.", listen: false)
                return
            }
            if quiet { ClaudeCard.shared.sent(key: "project", whereTo: self.chatTitle.isEmpty ? "New chat" : self.chatTitle) }
            self.o.note("Sent to Claude", icon: "paperplane")
            self.sentInChat += 1
            self.claudeWorking = true
            self.o.state = .working
            if self.watcher.file == nil { self.watcher.follow(prompt: text) }
            self.answeredJob()
        }
    }

    /// A job's question got its answer: back to Ollie. The chat goes on as a job, so a new question pulls you back in.
    private func answeredJob() {
        guard fromJob else { return }
        olog("claude mode: job answered, back to Ollie")
        leaveQuietly("Answer sent to Claude")
    }

    private func interruptClaude() {
        let quiet = projectMode || fromJob
        q.async {
            if ClaudeApp.pressStop() { return }   // the composer's Stop button, over AX: Claude stays where it is
            guard !quiet else { olog("claude mode: no Stop button to press"); return }
            ClaudeApp.activate()
            Thread.sleep(forTimeInterval: 0.2)
            let src = CGEventSource(stateID: .hidSystemState)
            for down in [true, false] { CGEvent(keyboardEventSource: src, virtualKey: 0x35, keyDown: down)?.post(tap: .cghidEventTap) }
        }
        claudeWorking = false
        o.state = .idle
        o.note("Stopped Claude", icon: "stop.circle")
    }

    // MARK: what Claude is doing

    private func claudeUpdate(_ u: ClaudeWatcher.Update) {
        guard step == .chat else { return }
        switch u {
        case .finished(let text):
            claudeWorking = false
            permissionWaiting = false
            lastReply = text
            o.state = .idle
            let plain = ClaudeDigest.plain(text)
            let line = ClaudeDigest.spoken(text)
            o.note("Claude: \(plain.prefix(220))\(plain.count > 220 ? "…" : "")", icon: "text.bubble")
            if projectMode {
                ClaudeCard.shared.update(key: "project", ClaudeDigest.question(text).map { .needs($0) } ?? .done(text))
                if let qn = ClaudeDigest.question(text) {
                    awaitingAnswer = true
                    asked = qn
                    say("Claude asks: \(qn)", chat: "Claude asks: \(qn)")
                } else {
                    let lead = ClaudeDigest.cap(ClaudeDigest.sentences(plain).prefix(2).joined(separator: " "), words: 35)
                    if lastKind == .change { DoneRing.shared.pop() }
                    say(lastKind == .change ? (lead.isEmpty ? "Done." : "Done. \(lead)") : (lead.isEmpty ? "Claude's done." : lead))
                }
                return
            }
            if fromJob && ClaudeDigest.question(text) == nil {
                DoneRing.shared.pop()
                say(line.isEmpty ? "Claude's done." : "Claude's done. \(line)", listen: false)
                leaveQuietly("Back to Ollie")
                return
            }
            say(line.isEmpty ? "Claude's done." : line)
        case .asking(let qn, let options):
            claudeWorking = false
            permissionWaiting = false
            awaitingAnswer = projectMode
            if projectMode { ClaudeCard.shared.update(key: "project", .needs(qn)) }
            o.state = .idle
            ask(qn, options)
        case .waitingOnTool:
            q.async {
                guard let ask = ClaudeApp.permissionPrompt() else { return }
                DispatchQueue.main.async {
                    guard self.step == .chat else { return }
                    self.permissionWaiting = true
                    self.o.state = .idle
                    self.o.note("Permission: \(ask)", icon: "hand.raised")
                    self.say("\(ClaudeDigest.cap(ask, words: 20)) Allow or deny?", chat: "Claude asks: \(ask)")
                }
            }
        }
    }

    private func ask(_ text: String, _ options: [String], intro: String = "") {
        question = (text, options)
        if !options.isEmpty {
            card(title: "Claude asks", subtitle: text, items: options.enumerated().map { "\($0.offset + 1). \($0.element)" })
        }
        let spoken = ClaudeDigest.cap(ClaudeDigest.plain(text), words: 25)
        say(intro.isEmpty ? spoken : "\(intro): \(spoken)", chat: "Claude asks: \(text)")
    }

    // MARK: talking and listening

    private func say(_ text: String, chat: String? = nil, listen: Bool = true) {
        listenAfterSpeech = listen && active
        o.announce(text, chat: chat)
        if listenAfterSpeech, o.state != .speaking {   // muted, or you're already talking: listen now
            listenAfterSpeech = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.listen() }
        }
    }

    private func subscribe() {
        guard subs.isEmpty else { return }
        var was = o.state
        o.$state.receive(on: DispatchQueue.main).sink { [weak self] s in
            defer { was = s }
            guard let self, was == .speaking, s != .speaking, self.listenAfterSpeech else { return }
            self.listenAfterSpeech = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.listen() }
        }.store(in: &subs)
    }

    private var listenTimer: Timer?
    private var autoListening = false

    /// Hands-free: open the mic, and send what you say once you pause.
    /// Nothing said within 8 s: the mic closes (hold Fn to talk later).
    func listen() {
        guard active, !o.holding else { return }
        if o.io.speaking {   // still talking: try again in a moment
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.listen() }
            return
        }
        o.show()
        o.pttBegin()
        autoListening = true
        let start = Date()
        var lastText = ""
        var lastChange = Date()
        listenTimer?.invalidate()
        listenTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            guard self.autoListening, self.o.holding else { t.invalidate(); self.autoListening = false; return }
            let now = Date()
            let p = self.o.partial.trimmed
            if p != lastText { lastText = p; lastChange = now }
            if !p.isEmpty, now.timeIntervalSince(lastChange) > 1.4 || now.timeIntervalSince(start) > 45 {
                t.invalidate(); self.autoListening = false
                self.o.pttEnd()
            } else if p.isEmpty, now.timeIntervalSince(start) > 8 {
                t.invalidate(); self.autoListening = false
                self.o.pttEnd(cancel: true)
                if self.fromJob { self.leaveQuietly("Claude can wait: say “Claude mode, this chat” to answer") }
            }
        }
    }

    /// Fn went down while Ollie was listening hands-free: you're in charge now (let go to send).
    func fnTookOver() {
        guard autoListening else { return }
        autoListening = false
        listenTimer?.invalidate()
    }

    // MARK: cards

    private func card(title: String, subtitle: String, items: [String]) {
        guard !items.isEmpty,
              let spec = try? ScreenSpec(json: ["title": title, "subtitle": subtitle, "items": items, "position": "top-right", "seconds": 0])
        else { return }
        ScreenShow.shared.show(spec)
    }

    // MARK: dev check

    /// `Ollie --claude-probe`: log what Ollie reads from Claude's sidebar and composer, then quit.
    static func probe() {
        let ps = ClaudeApp.projects()
        var lines = ["claude probe: AX trusted=\(AXIsProcessTrusted()), \(ps.count) projects"]
        for p in ps { lines.append("  \(p.name) (\(p.folder)): \(p.sessions.prefix(4).map(\.title).joined(separator: " | "))") }
        lines.append("  prompt box: \(ClaudeApp.promptText().map { "\"\($0.prefix(40))\"" } ?? "none")")
        lines.append("  permission pending: \(ClaudeApp.permissionPending())")
        lines.forEach(olog)
    }
}

// MARK: - Change or question? (project mode)

/// Sorts what you said in project mode: something to change in the project, or a question to just answer.
/// Whisper punctuates, so each sentence is looked at: any sentence asking for a change makes it a change
/// ("What's wrong with the login? Fix it."). Claude is told the tag is a guess.
enum ProjectIntent {
    case change, question

    private static let lead: Set<String> = ["ollie", "olly", "hey", "ok", "okay", "so", "um", "uh", "and", "also", "alright",
                                            "yo", "now", "claude", "please", "oh", "well", "actually", "then", "next"]
    private static let questionStarts: Set<String> = ["what", "whats", "why", "how", "hows", "where", "when", "which", "who",
        "whose", "is", "isn", "are", "aren", "does", "doesn", "did", "didn", "was", "were", "has", "have", "had", "should",
        "am", "explain", "tell", "describe", "summarize", "remind", "walk"]
    private static let askVerbs: Set<String> = ["tell", "explain", "show", "describe", "summarize", "remind", "walk", "give", "list",
                                              "check", "see", "look", "find"]

    static func classify(_ text: String) -> ProjectIntent {
        var parts: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sub, _, _, _ in
            if let sub = sub?.trimmed, !sub.isEmpty { parts.append(sub) }
        }
        if parts.isEmpty { parts = [text] }
        return parts.contains { one($0) == .change } ? .change : .question
    }

    private static func one(_ sentence: String) -> ProjectIntent {
        let w = Array(ClaudeMatch.words(sentence).drop(while: lead.contains))
        guard let first = w.first else { return .question }   // nothing but filler: doesn't make it a change
        let s = " " + w.joined(separator: " ") + " "
        // A change asked politely: "can you make it faster?", "could we add dark mode".
        if ["can", "could", "would", "will"].contains(first), w.count > 2, ["you", "we", "u"].contains(w[1]) {
            let verb = w.dropFirst(2).first { !["please", "just", "quickly", "maybe", "also", "go", "ahead", "and", "like"].contains($0) } ?? ""
            return askVerbs.contains(verb) ? .question : .change
        }
        if [" want to know ", " wondering ", " curious ", " i wonder ", " do you know ", " any idea "].contains(where: s.contains) { return .question }
        if [" i want ", " i need ", " i d like ", " we need ", " we should ", " let s ", " lets ", " go ahead ", " make sure "].contains(where: s.contains) {
            return .change
        }
        if [" how about ", " what if we ", " why don t we ", " why not "].contains(where: { s.hasPrefix($0) }) { return .change }
        if first == "do" { return w.count > 1 && ["you", "we", "i", "they", "these", "those"].contains(w[1]) ? .question : .change }
        if first == "show" && w.count > 1 && ["me", "us"].contains(w[1]) { return .question }
        if questionStarts.contains(first) { return .question }
        if sentence.trimmed.hasSuffix("?") { return .question }
        return .change
    }
}
