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
    private var fromJob = false           // switched on by a job that needed you: leave when it's done
    private var question: (text: String, options: [String])?
    private var lastReply = ""
    private var claudeWorking = false
    private var misses = 0
    private let watcher = ClaudeWatcher()
    private var subs = Set<AnyCancellable>()
    private var listenAfterSpeech = false
    private let q = DispatchQueue(label: "ollie.claude-mode", qos: .userInitiated)

    private var o: Ollie { Ollie.shared }

    private init() {
        watcher.onUpdate = { [weak self] u in self?.claudeUpdate(u) }
    }

    // MARK: routing (called for every finished utterance)

    /// Handle `text` if it belongs to Claude mode. Returns false to let Ollie handle it.
    func handle(_ text: String) -> Bool {
        let w = ClaudeMatch.words(text)
        if !active {
            guard let rest = Self.trigger(w) else { return false }
            enter(rest)
            return true
        }
        if Self.isExit(w) { exit(); return true }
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
        if step == .chat, let first = w.first, first != "hey" ? names.contains(first) : (w.count > 1 && names.contains(w[1])) {
            let rest = Array(w.drop(while: { names.contains($0) }))
            if rest.isEmpty { return true }      // just "Ollie": nothing to do
            if action(rest) { return true }
            olog("claude mode: \"\(text.prefix(60))\" → Ollie")
            return false
        }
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

    static func isExit(_ w: [String]) -> Bool {
        let s = w.joined(separator: " ")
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

    func enter(_ rest: String) {
        if o.agent.isRunning { o.agent.stop() }
        subscribe()
        step = .project
        misses = 0
        project = nil
        chatTitle = ""
        fromJob = false
        question = nil
        o.note("Claude mode", icon: "sparkles")
        o.state = .working
        loading = true
        pendingWhileLoading = ""
        ClaudeApp.open { [weak self] ok in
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
        let title = chatTitle, pname = project?.name ?? ""
        leave()
        o.note("Left Claude mode", icon: "arrow.uturn.left")
        if let still {
            ClaudeJobs.shared.adopt(file: still, title: title.isEmpty ? ClaudeWatcher.title(of: still) ?? "" : title, project: pname)
            say("Back to normal. I'll tell you when Claude's done.", listen: false)
        } else {
            say("Back to normal.", listen: false)
        }
    }

    private func leave() {
        step = .off
        loading = false
        fromJob = false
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
        leave()
        if let still { ClaudeJobs.shared.adopt(file: still, title: title, project: pname) }
        o.note(why, icon: "arrow.uturn.left")
    }

    // MARK: a job needs you

    /// A background job needs you: talk to its chat. `ask` is Claude's question (nil = a permission card).
    func attach(job j: ClaudeJobs.Job, ask: (String, [String])?, intro: String) {
        if active && !fromJob { return }   // you're already talking to Claude
        subscribe()
        step = .chat
        fromJob = true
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
            ClaudeApp.show(chat: title)   // buttons are pressed on the chat that's on screen
            let card = ask == nil ? ClaudeApp.permissionPrompt() : nil
            DispatchQueue.main.async {
                guard self.step == .chat, self.fromJob else { return }
                if !ps.isEmpty { self.projects = ps }
                self.project = ps.first { p in p.sessions.contains { $0.title == title } }
                    ?? ClaudeMatch.best(j.project, ps, floor: 0.8, name: { [$0.name] })
                self.o.note("Claude needs you: \(j.name)", icon: "hand.raised")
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
        let candidate = name.isEmpty ? text : name
        guard let p = ClaudeMatch.best(candidate, projects, floor: 0.55, name: { [$0.name, $0.folder] }) else {
            misses += 1
            card(title: "Which project?", subtitle: "Say its name", items: projects.prefix(10).map(\.name))
            say(misses > 1 ? "Say a project from the list." : "Which project? Didn't catch that.")
            return
        }
        misses = 0
        project = p
        o.note("Project: \(p.name)", icon: "folder")
        if wantsNew { openNew(); return }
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
        watcher.forget()
        ScreenShow.shared.clear()
        q.async {
            ClaudeApp.activate()
            var ok = ClaudeApp.press(p.newSession)
            if !ok {   // the sidebar was rebuilt: find the button again
                ok = ClaudeApp.projects().first { $0.folder == p.folder }.map { ClaudeApp.press($0.newSession) } ?? false
            }
            DispatchQueue.main.async {
                guard self.step == .chat else { return }
                guard ok else { self.say("Couldn't start a new chat.", listen: false); return }
                self.o.note("New chat in \(p.name)", icon: "plus.bubble")
                self.say("What should I send?")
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
        q.async {
            ClaudeApp.activate()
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

    private func chat(_ text: String) {
        let w = ClaudeMatch.words(text)
        if action(w) { return }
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

    private func send(_ text: String) {
        question = nil
        ScreenShow.shared.clear()
        o.userSaid(text)
        o.state = .thinking
        if chatTitle.isEmpty, let f = watcher.file { chatTitle = ClaudeWatcher.title(of: f) ?? "" }
        let title = chatTitle
        q.async {   // you (or Ollie's agent) may have opened another chat meanwhile: go back to ours
            if !title.isEmpty { ClaudeApp.show(chat: title) }
            DispatchQueue.main.async { self.typeIn(text) }
        }
    }

    private func typeIn(_ text: String) {
        ClaudeApp.send(text) { [weak self] sent, old in
            guard let self else { return }
            if !old.trimmed.isEmpty, !ClaudeMatch.key(old).contains(ClaudeMatch.key(String(text.prefix(30)))) {
                self.o.note("Replaced draft: \(old.prefix(120))", icon: "doc.on.clipboard")
                olog("claude mode: replaced draft: \(old)")
            }
            guard sent else {
                self.o.state = .idle
                self.say("Couldn't type into Claude.", listen: false)
                return
            }
            self.o.note("Sent to Claude", icon: "paperplane")
            self.claudeWorking = true
            self.o.state = .working
            if self.watcher.file == nil { self.watcher.follow(prompt: text) }
        }
    }

    private func interruptClaude() {
        ClaudeApp.activate()
        q.asyncAfter(deadline: .now() + 0.2) {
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
