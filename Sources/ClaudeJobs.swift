import AppKit

// MARK: - Claude jobs (hand work to the Claude app, hear back when it's done)
//
// Ollie's agent gives work to the Claude desktop app's Code tab through 127.0.0.1:8180/claude/*, so it
// never has to click around in Claude: /claude/send picks the project and chat, adds file paths, sends
// the prompt, and starts a job. Ollie follows each job's transcript in the background, even when Claude
// mode is off, and speaks up when Claude finishes. When Claude asks something or waits on a permission
// card, Ollie switches into Claude mode on that chat so the answer can just be said; Claude mode leaves
// again by itself once that job is done. "Is Claude done?" answers from the jobs and the sidebar.

final class ClaudeJobs {
    static let shared = ClaudeJobs()

    enum State {
        case working(String)                  // the tool it's on, or ""
        case permission(String)               // the card's question
        case asking(String, [String])
        case done(String)                     // Claude's reply
        case lost                             // its transcript never showed up
    }

    final class Job {
        let id: Int
        var project: String
        let prompt: String
        let started = Date()
        var title = ""
        var file: URL?
        var state: State = .working("")
        var changed = Date()
        var card = ""                         // its ClaudeCard key ("" = none)
        var auto = false                      // a chat the user runs themselves (found by `scout`): only its questions are said
        let watcher = ClaudeWatcher()
        init(id: Int, project: String, prompt: String) { self.id = id; self.project = project; self.prompt = prompt }

        var name: String { title.isEmpty ? "“\(ClaudeDigest.cap(prompt.components(separatedBy: .newlines).first ?? "", words: 6))”" : "“\(title)”" }
        var finished: Bool { if case .done = state { return true }; if case .lost = state { return true }; return false }
    }

    private(set) var jobs: [Job] = []       // main thread only
    private var nextId = 1
    private let q = DispatchQueue(label: "ollie.claude-jobs", qos: .userInitiated)
    private var o: Ollie { Ollie.shared }

    // MARK: sending

    struct Request {
        var project: String?
        var chat: String?          // "new", "current", "recent", or words of a chat's title
        var text: String
        var files: [String] = []
        var model: String?
        var effort: String?
    }

    /// Open the right chat in Claude and send `r.text` there, then follow it as a job. Claude stays in the
    /// background (no swiping over to it): a small card shows the prompt that went out, then how it's going.
    /// Blocking (a few seconds): call it off the main thread. Returns the HTTP reply text.
    func send(_ r: Request) -> (ok: Bool, text: String) {
        let key = "send-\(UUID().uuidString.prefix(8))"
        if !r.text.trimmed.isEmpty {
            onMain { ClaudeCard.shared.sending(key: key, project: r.project?.trimmed ?? "", prompt: r.text.trimmed,
                                               files: r.files.filter { !$0.trimmed.isEmpty }) }
        }
        let res = deliver(r, card: key)
        if !res.ok { onMain { ClaudeCard.shared.failed(key: key, res.text.replacingOccurrences(of: "error: ", with: "")) } }
        return res
    }

    private func deliver(_ r: Request, card: String) -> (ok: Bool, text: String) {
        var text = r.text.trimmed
        guard !text.isEmpty else { return (false, "error: no text to send (put the prompt in the body)") }
        var paths: [String] = []
        for f in r.files where !f.trimmed.isEmpty {
            let p = (f.trimmed as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: p) else { return (false, "error: no file at \(f)") }
            paths.append(p)
        }
        if !paths.isEmpty {
            text += "\n\n" + (paths.count == 1 ? "File: " : "Files:\n") + paths.map { paths.count == 1 ? $0 : "- \($0)" }.joined(separator: "\n")
        }
        guard Self.openClaude() else { return (false, Self.openError) }
        ClaudeApp.ensureCodeTab()
        var projects = ClaudeApp.projects()
        guard !projects.isEmpty else { return (false, "error: can't read Claude's sidebar (is the Code tab showing?)") }

        var target: ClaudeProject?
        if let name = r.project?.trimmed, !name.isEmpty {
            guard let p = ClaudeMatch.best(name, projects, floor: 0.55, name: { [$0.name, $0.folder] }) else {
                return (false, "error: no Claude project like \"\(name)\". Projects: " + projects.map(\.name).joined(separator: ", "))
            }
            target = p
        }
        let current = ClaudeApp.currentChat()
        let chat = ClaudeMatch.words(r.chat ?? "").joined(separator: " ")
        let mode = chat.isEmpty ? (target == nil ? "current" : "new") : chat
        var whereTo = "", title = "", projectName = target?.name ?? ""

        switch mode {
        case "new", "new chat", "new session", "a new chat", "fresh":
            // No project named: a general chat ("No folder"), else the open chat's project.
            let general = projects.first { ClaudeMatch.key($0.name) == "nofolder" || ClaudeMatch.key($0.folder) == "nofolder" }
            guard let p = target ?? general ?? projects.first(where: { p in p.sessions.contains { $0.title == current } }) else {
                return (false, "error: which project? Pass project=<name>. Projects: " + projects.map(\.name).joined(separator: ", "))
            }
            var ok = ClaudeApp.press(p.newSession)
            if !ok { ok = ClaudeApp.projects().first { $0.folder == p.folder }.map { ClaudeApp.press($0.newSession) } ?? false }
            guard ok else { return (false, "error: couldn't start a new chat in \(p.name)") }
            Thread.sleep(forTimeInterval: 0.6)
            projectName = p.name
            whereTo = "a new chat in \(p.name)"
        case "current", "this", "this chat", "open", "the open chat", "same", "same chat", "on screen":
            guard let t = current else {
                return (false, "error: no chat is open in Claude. Pass project=<name> (a new chat), or chat=<title words>")
            }
            title = t
            projectName = projects.first { p in p.sessions.contains { $0.title == t } }?.name ?? ""
            whereTo = "the open chat “\(t)”"
        default:
            let recent = ["recent", "latest", "last", "last chat", "most recent", "recent chat"].contains(mode)
            var pool: [(ClaudeProject, (title: String, el: AXUIElement, status: String))] = []
            if let p = target, p.sessions.isEmpty, let h = p.heading {   // collapsed in the sidebar: open it up
                _ = ClaudeApp.press(h)
                Thread.sleep(forTimeInterval: 0.5)
                projects = ClaudeApp.projects()
            }
            for p in projects where target == nil || p.folder == target?.folder { for s in p.sessions { pool.append((p, s)) } }
            let hit: (ClaudeProject, (title: String, el: AXUIElement, status: String))?
            if recent { hit = target == nil ? nil : pool.first }
            else { hit = ClaudeMatch.best(r.chat ?? "", pool, floor: 0.5, name: { [$0.1.title] }) }
            guard let hit else {
                let some = pool.prefix(8).map { "“\($0.1.title)”" }.joined(separator: ", ")
                return (false, recent ? "error: recent needs project=<name>" : "error: no chat like \"\(r.chat ?? "")\"" + (some.isEmpty ? "" : ". Recent chats: \(some)"))
            }
            title = hit.1.title
            projectName = hit.0.name
            if title != current {
                guard ClaudeApp.press(hit.1.el) else { return (false, "error: couldn't open “\(title)”") }
                Thread.sleep(forTimeInterval: 0.7)
            }
            whereTo = "“\(title)” in \(hit.0.name)"
        }

        if r.model != nil || r.effort != nil {
            let m = r.model.flatMap { ClaudeMode.modelName($0) }
            let e = r.effort.flatMap { ClaudeMode.effortName($0) }
            let got = ClaudeApp.setModel(m, effort: e)
            if (m != nil && !got.model) || (e != nil && !got.effort) { olog("claude jobs: couldn't fully set model \(m ?? "-") / \(e ?? "-")") }
        }

        let sem = DispatchSemaphore(value: 0)
        var sent = false
        DispatchQueue.main.async { ClaudeApp.send(text) { ok, _ in sent = ok; sem.signal() } }
        guard sem.wait(timeout: .now() + 25) == .success, sent else {
            return (false, "error: couldn't type into Claude's prompt box")
        }
        let id: Int = onMain {
            let j = self.track(project: projectName, title: title, prompt: text)
            j.card = card
            ClaudeCard.shared.sent(key: card, project: projectName, whereTo: title.isEmpty ? "New chat" : "“\(title)”", chat: title)
            self.o.note("Sent to Claude: \(whereTo)", icon: "paperplane")
            return j.id
        }
        // You're looking at Claude right now: put back the chat you had open instead of jumping to this one.
        if ClaudeApp.running?.isActive == true, let before = current, before != title {
            Thread.sleep(forTimeInterval: 0.8)
            ClaudeApp.show(chat: before)
        }
        olog("claude jobs: #\(id) sent to \(whereTo) (\(text.count) chars)")
        return (true, "sent to \(whereTo); job #\(id). Ollie will say when Claude finishes or needs the user. Reply to the user now; don't wait.")
    }

    /// Open Claude if it isn't (without bringing it forward) and wait until its sidebar can be read.
    /// What the brain gets when Claude can't be read: it used to retry the same send 2-3 times (15-20 s each).
    static var openError: String {
        ClaudeApp.running == nil
            ? "error: couldn't open the Claude app. Nothing was sent."
            : "error: the Claude app is running but its window can't be read, even brought to the front for 24 s. " +
              "Nothing was sent. Don't retry now: tell the user Claude's window isn't responding (clicking into it " +
              "or reopening Claude fixes it), then send again when they say."
    }

    static func openClaude() -> Bool {
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        DispatchQueue.main.async { ClaudeApp.open(activate: false) { r in ok = r; sem.signal() } }
        return sem.wait(timeout: .now() + 30) == .success && ok   // ClaudeApp.open gives up at 24 s
    }

    // MARK: following jobs

    @discardableResult
    private func track(project: String, title: String, prompt: String, file: URL? = nil, auto: Bool = false,
                       announceNow: Bool = false, skipKey: String? = nil) -> Job {
        let j = Job(id: nextId, project: project, prompt: prompt)
        nextId += 1
        j.title = title
        j.auto = auto
        j.watcher.onFound = { [weak self, weak j] url in
            guard let self, let j else { return }
            self.found(j, url)
        }
        j.watcher.onUpdate = { [weak self, weak j] u in
            guard let self, let j else { return }
            self.update(j, u)
        }
        if let file { j.watcher.follow(file: file, announceNow: announceNow, skipKey: skipKey); found(j, file) }
        else { j.watcher.follow(prompt: prompt) }
        jobs.append(j)
        // Keep the 20 newest; drop old finished ones first.
        while jobs.count > 20 {
            let i = jobs.firstIndex(where: \.finished) ?? 0
            jobs[i].watcher.forget()
            jobs.remove(at: i)
        }
        return j
    }

    /// "Let me know when Claude replies": follow chats the user started themselves, so Ollie speaks up when
    /// they finish. `chat`: nil/"" = every chat the sidebar shows as working (else the one on screen),
    /// "current" = the open chat, else words of a chat's title. Blocking (reads Claude's sidebar): call off main.
    func watch(chat: String?) -> (ok: Bool, text: String) {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: ClaudeApp.bundleID).isEmpty else {
            return (false, "error: the Claude app isn't open")
        }
        let projects = ClaudeApp.projects()
        let all = projects.flatMap { p in p.sessions.map { (project: p.name, title: $0.title, status: $0.status) } }
        let want = (chat ?? "").trimmed.lowercased()
        var targets: [(project: String, title: String, status: String)] = []
        if want.isEmpty || want == "all" || want == "running" {
            targets = all.filter { Self.busy($0.status) }
            if targets.isEmpty, let cur = ClaudeApp.currentChat(), let c = all.first(where: { $0.title == cur }) { targets = [c] }
        } else if ["current", "this", "open", "this chat", "the open one"].contains(want) {
            if let cur = ClaudeApp.currentChat(), let c = all.first(where: { $0.title == cur }) { targets = [c] }
        } else if let c = ClaudeMatch.best(want, all, floor: 0.5, name: { [$0.title] }) {
            targets = [c]
        }
        guard !targets.isEmpty else {
            let names = all.prefix(8).map { "“\($0.title)”" + ($0.status.isEmpty ? "" : " [\($0.status)]") }.joined(separator: ", ")
            return (false, "error: no Claude chat is working right now and none matched. Chats: \(names)")
        }
        var lines: [String] = []
        for t in targets {
            guard let file = ClaudeWatcher.findSession(titled: t.title) else {
                lines.append("“\(t.title)”: couldn't find its transcript"); continue
            }
            let mod = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let snap = ClaudeWatcher.analyze(file)
            if !Self.busy(t.status), Date().timeIntervalSince(mod) > 8, case .finished(let reply)? = snap?.update {
                lines.append("“\(t.title)” already replied: \(ClaudeDigest.spoken(reply))")
                continue
            }
            onMain { self.adopt(file: file, title: t.title, project: t.project) }
            lines.append("watching “\(t.title)”\(t.status.isEmpty ? "" : " (\(t.status))")")
        }
        olog("claude jobs: watch \(want.isEmpty ? "busy chats" : want) → \(lines.joined(separator: "; "))")
        let watching = lines.contains { $0.hasPrefix("watching") }
        return (true, lines.joined(separator: "\n") + (watching ? "\nOllie will say when it replies. Tell the user so now; don't wait." : ""))
    }

    /// A sidebar status that means the chat is still going (or waiting on the user).
    private static func busy(_ status: String) -> Bool {
        let l = status.lowercased()
        return ["running", "working", "thinking", "needs", "waiting"].contains { l.contains($0) }
    }

    // MARK: every chat the user runs (Dec 18: "whenever a running Claude prompt has a question, let me know")

    // Before, only chats Ollie sent (/claude/send) or was told to watch were followed, so a question in a chat
    // the user started in the Claude app waited unseen. `scout` looks at Claude Code's transcripts every 3 s:
    // any Claude-app chat (entrypoint claude-desktop, with a sidebar title; not Ollie's own sessions) written
    // to in the last 90 s is followed as an `auto` job. Only its questions are said: an AskUserQuestion
    // (options on a card), a permission card, or a reply that ends on a question; then Claude mode attaches
    // to that chat for one answer, as for any job. Nothing is said while that chat is on screen in Claude.

    private var scoutTimer: Timer?
    private var scouting = false
    private var appChats: [URL: (desktop: Bool, checked: Date)] = [:]   // q only
    private var handled: [URL: String] = [:]      // main: the last state an earlier job passed on, per chat

    func startScout() {
        guard scoutTimer == nil else { return }
        scoutTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.scout() }
    }

    private func scout() {
        guard Prefs.shared.claudeQuestions, !scouting,
              !NSRunningApplication.runningApplications(withBundleIdentifier: ClaudeApp.bundleID).isEmpty else { return }
        scouting = true
        // An `auto` job keeps following its chat after a reply (the next turn may ask); 30 quiet minutes end it.
        for j in jobs where j.auto && j.watcher.isRunning {
            let m = j.file.flatMap { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }
            if Date().timeIntervalSince(m ?? .distantPast) > 1800 { j.watcher.stop(); if !j.finished { j.state = .done("") } }
        }
        jobs.removeAll { $0.auto && $0.finished && !$0.watcher.isRunning }
        let followed = Set(jobs.filter(following).compactMap(\.file))
        q.async { [self] in
            let found = Self.activeChats(within: 90).filter { !followed.contains($0) && isAppChat($0) }
            var picks: [(URL, String, String, ClaudeWatcher.Snapshot?)] = []
            for f in found {
                guard let title = ClaudeWatcher.title(of: f) else { continue }   // no sidebar title (yet): not a chat
                let cwd = ClaudeWatcher.tail(f, bytes: 200_000).last?["cwd"] as? String ?? ""
                picks.append((f, title, (cwd as NSString).lastPathComponent, ClaudeWatcher.analyze(f)))
            }
            DispatchQueue.main.async { [self] in
                scouting = false
                for (f, title, project, snap) in picks where !jobs.contains(where: { $0.file == f && following($0) }) {
                    guard !ClaudeMode.shared.isFollowing(f) else { continue }
                    // A question asked right now is said; a state an earlier job already passed on isn't.
                    var asking = false
                    if case .asking? = snap?.update { asking = true }
                    if case .finished(let r)? = snap?.update, ClaudeDigest.question(r) != nil { asking = true }
                    let fresh = asking && snap?.key != handled[f]
                    let prompt = ClaudeWatcher.tail(f, bytes: 400_000).reversed().lazy.compactMap { ClaudeWatcher.promptText($0) }.first ?? title
                    if prompt.hasPrefix("[Request interrupted") { continue }   // just stopped: nothing to follow until its next turn
                    let j = track(project: project, title: title, prompt: prompt, file: f, auto: true,
                                  announceNow: fresh, skipKey: handled[f])
                    olog("claude jobs: following the user's chat “\(title)” (\(project)) as #\(j.id)\(fresh ? ", it asks now" : "")")
                }
            }
        }
    }

    private func following(_ j: Job) -> Bool { !j.finished || (j.auto && j.watcher.isRunning) }

    /// Transcripts (outside Ollie's own folders) written to in the last `within` seconds.
    private static func activeChats(within: TimeInterval) -> [URL] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: ClaudeWatcher.root, includingPropertiesForKeys: nil) else { return [] }
        let cutoff = Date().addingTimeInterval(-within)
        var out: [URL] = []
        for d in dirs where !d.lastPathComponent.hasPrefix(ClaudeWatcher.ollieDir) {
            for f in (try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            where f.pathExtension == "jsonl" {
                if let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, m > cutoff {
                    out.append(f)
                }
            }
        }
        return out
    }

    /// A chat in the Claude app (not a terminal `claude` or someone's `claude -p`), judged by its entrypoint. On q.
    private func isAppChat(_ f: URL) -> Bool {
        if let c = appChats[f], Date().timeIntervalSince(c.checked) < 600 { return c.desktop }
        let lines = ClaudeWatcher.tail(f, bytes: 300_000)
        let entry = lines.last { $0["entrypoint"] != nil }?["entrypoint"] as? String ?? ""
        let desktop = entry == "claude-desktop"
        appChats[f] = (desktop, Date())
        return desktop
    }

    /// The user has this chat on screen in Claude right now (then a question needn't be said). Blocking.
    private static func looking(at title: String) -> Bool {
        guard !title.isEmpty, NSWorkspace.shared.frontmostApplication?.bundleIdentifier == ClaudeApp.bundleID else { return false }
        return ClaudeApp.currentChat() == title
    }

    /// For an `auto` job: say it unless its chat is on screen in Claude (checked off the main thread).
    private func unlessLooking(_ j: Job, _ f: @escaping () -> Void) {
        guard j.auto else { return f() }
        let title = j.title
        q.async {
            let looking = Self.looking(at: title)
            DispatchQueue.main.async {
                if looking { olog("claude jobs: #\(j.id) asks, but “\(title)” is on screen: not said"); return }
                f()
            }
        }
    }

    /// A chat Claude mode was following when it was left: keep an ear on it.
    func adopt(file: URL, title: String, project: String) {
        if jobs.contains(where: { $0.file == file && !$0.finished }) { return }
        let prompt = ClaudeWatcher.tail(file).reversed().lazy.compactMap { ClaudeWatcher.promptText($0) }.first ?? title
        track(project: project, title: title, prompt: prompt, file: file)
    }

    private func found(_ j: Job, _ url: URL) {
        j.file = url
        // Only one job follows a chat: a newer message to the same chat takes over.
        for other in jobs where other !== j && other.file == url && !other.finished {
            other.watcher.forget()
            other.state = .done("")
        }
        if j.title.isEmpty {
            q.asyncAfter(deadline: .now() + 6) { [weak j] in   // a new chat gets its title after a few seconds
                guard let j, let t = ClaudeWatcher.title(of: url) else { return }
                DispatchQueue.main.async { j.title = t }
            }
        }
    }

    private func update(_ j: Job, _ u: ClaudeWatcher.Update) {
        j.changed = Date()
        if j.title.isEmpty, let f = j.file, let t = ClaudeWatcher.title(of: f) {
            j.title = t
            if !j.card.isEmpty { ClaudeCard.shared.titled(key: j.card, t) }
        }
        let claudeModeHasIt = ClaudeMode.shared.isFollowing(j.file)
        if !j.card.isEmpty {
            switch u {
            case .finished(let reply):
                ClaudeCard.shared.update(key: j.card, ClaudeDigest.question(reply).map { .needs($0) } ?? .done(reply))
            case .asking(let qn, _): ClaudeCard.shared.update(key: j.card, .needs(qn))
            case .waitingOnTool(let tool): ClaudeCard.shared.update(key: j.card, .working(tool))
            }
        }
        switch u {
        case .finished(let reply):
            j.state = .done(reply)
            if !j.auto { j.watcher.stop() }
            if let f = j.file, let k = j.watcher.lastKey { handled[f] = k }
            guard !claudeModeHasIt else { return }
            olog("claude jobs: #\(j.id) done")
            if j.auto {
                // The user's own chat: only a reply that asks something is said.
                guard let qn = ClaudeDigest.question(reply), Prefs.shared.claudeQuestions else { return }
                unlessLooking(j) { [self] in whenFree { [self] in
                    o.note("Claude asks in \(j.name): \(qn)", icon: "text.bubble")
                    if ClaudeMode.shared.active { o.announce("Claude has a question in \(j.name).") }
                    else { ClaudeMode.shared.attach(job: j, ask: (qn, []), intro: "Claude asks in \(j.title.isEmpty ? "a chat" : j.name)") }
                } }
                return
            }
            whenFree { [self] in
                let plain = ClaudeDigest.plain(reply)
                o.note("Claude: \(plain.prefix(220))\(plain.count > 220 ? "…" : "")", icon: "text.bubble")
                DoneRing.shared.pop()
                if let qn = ClaudeDigest.question(reply), !ClaudeMode.shared.active {
                    ClaudeMode.shared.attach(job: j, ask: (qn, []), intro: "Claude asks")
                } else {
                    let line = ClaudeDigest.spoken(reply)
                    o.announce(line.isEmpty ? "Claude's done with \(j.name)." : "Claude's done. \(line)",
                               chat: "Claude finished \(j.name)")
                }
            }
        case .asking(let qn, let options):
            j.state = .asking(qn, options)
            guard !claudeModeHasIt else { return }
            if let f = j.file, let k = j.watcher.lastKey { handled[f] = k }
            olog("claude jobs: #\(j.id) asks: \(qn.prefix(80))")
            if j.auto && !Prefs.shared.claudeQuestions { return }
            unlessLooking(j) { [self] in whenFree { [self] in
                if ClaudeMode.shared.active { o.announce("Claude has a question in \(j.name).") }
                else { ClaudeMode.shared.attach(job: j, ask: (qn, options), intro: j.auto ? "Claude asks in \(j.name)" : "Claude asks") }
            } }
        case .waitingOnTool(let tool):
            j.state = .working(tool)
            guard !claudeModeHasIt else { return }
            // A tool that's been quiet for a while: is a permission card waiting for it?
            let title = j.title
            q.async { [weak self, weak j] in
                let chats = ClaudeApp.projects().flatMap(\.sessions)
                let status = chats.first { $0.title == title }?.status.lowercased() ?? ""
                let flagged = status.contains("need") || status.contains("permission") || status.contains("waiting")
                let onScreen = ClaudeApp.permissionPrompt()
                let mine = title.isEmpty || ClaudeApp.currentChat() == title
                let looking = Self.looking(at: title)
                guard flagged || (onScreen != nil && mine) else { return }
                DispatchQueue.main.async {
                    guard let self, let j, case .working = j.state else { return }
                    j.state = .permission(onScreen ?? "Claude wants to use \(tool).")
                    if !j.card.isEmpty { ClaudeCard.shared.update(key: j.card, .needs(onScreen ?? "Allow \(tool)?")) }
                    olog("claude jobs: #\(j.id) waits for permission (\(tool))")
                    if j.auto && (!Prefs.shared.claudeQuestions || looking) { return }
                    self.whenFree {
                        if ClaudeMode.shared.active { self.o.announce("Claude needs permission in \(j.name).") }
                        else { ClaudeMode.shared.attach(job: j, ask: nil, intro: "") }
                    }
                }
            }
        }
    }

    /// Run `f` once Ollie isn't busy with you (not listening, thinking, working or talking); 2 minutes at most.
    private func whenFree(_ tries: Int = 0, _ f: @escaping () -> Void) {
        let busy = o.holding || o.agent.isRunning || [.thinking, .speaking].contains(o.state)
        if busy, tries < 240 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.whenFree(tries + 1, f) }
            return
        }
        f()
    }

    /// These chats were stopped because the user said so: nothing left to announce about them. Main thread.
    func stopped(_ titles: [String]) {
        for j in jobs where !j.finished && titles.contains(j.title) {
            j.watcher.stop()
            j.state = .done("")
            j.changed = Date()
            if !j.card.isEmpty { ClaudeCard.shared.update(key: j.card, .done("Stopped.")) }
        }
    }

    // MARK: status

    /// Every job and every busy chat in Claude's sidebar, as text for the agent (and the card).
    func status(full: Bool) -> String {
        let chats = ClaudeApp.projects().flatMap { p in p.sessions.map { (p.name, $0.title, $0.status) } }
        let current = ClaudeApp.currentChat()
        let list: [Job] = onMain {
            for j in jobs where j.file == nil && !j.finished && Date().timeIntervalSince(j.started) > 200 { j.state = .lost }
            return jobs
        }
        var lines: [String] = []
        if list.isEmpty { lines.append("No jobs sent through Ollie yet.") }
        else { lines.append("Jobs Ollie sent (newest last):") }
        for j in list.suffix(full ? 20 : 8) {
            let ago = Self.ago(j.changed)
            var l = "#\(j.id) \(j.project.isEmpty ? "" : j.project + " · ")\(j.name) · "
            switch j.state {
            case .working(let tool): l += "working for \(Self.ago(j.started).replacingOccurrences(of: " ago", with: ""))" + (tool.isEmpty ? "" : " (on \(tool))")
            case .permission(let qn): l += "waiting for permission: \(qn)"
            case .asking(let qn, let opts): l += "asks: \(qn)" + (opts.isEmpty ? "" : " Options: " + opts.joined(separator: " / "))
            case .done(let reply):
                let plain = ClaudeDigest.plain(reply)
                l += "done \(ago)" + (plain.isEmpty ? "" : ": " + (full ? reply.trimmed : String(plain.prefix(400)) + (plain.count > 400 ? "…" : "")))
            case .lost: l += "sent, but its transcript never showed up"
            }
            lines.append(l)
        }
        let busy = chats.filter { !$0.2.isEmpty }
        if !busy.isEmpty {
            lines.append("Claude app chats with a status:")
            for c in busy { lines.append("\(c.0) · “\(c.1)” · \(c.2)") }
        }
        if let current {
            lines.append("Open on screen: “\(current)”")
            if full, !list.contains(where: { $0.title == current }), let f = ClaudeWatcher.findSession(titled: current),
               case .finished(let reply)? = ClaudeWatcher.analyze(f)?.update {
                lines.append("Its latest reply:\n\(reply.trimmed)")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func ago(_ d: Date) -> String {
        let s = Int(Date().timeIntervalSince(d))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(s / 60) min ago" }
        return "\(s / 3600) h ago"
    }

    /// "Is Claude done?" spoken: one line, plus a card of what's going on.
    private func speakStatus() {
        q.async { [self] in
            let chats = ClaudeApp.projects().flatMap { p in p.sessions.map { (p.name, $0.title, $0.status) } }
            DispatchQueue.main.async { [self] in
                var items: [String] = []
                var working: [String] = [], needs: [String] = [], done: [String] = []
                for j in jobs.suffix(6) {
                    switch j.state {
                    case .working: working.append(j.name); items.append("⏳ \(j.name)")
                    case .permission, .asking: needs.append(j.name); items.append("✋ \(j.name) needs you")
                    case .done where Date().timeIntervalSince(j.changed) < 3600: done.append(j.name); items.append("✓ \(j.name)")
                    default: break
                    }
                }
                for c in chats where !c.2.isEmpty && !jobs.contains(where: { $0.title == c.1 && !$0.finished }) {
                    let s = c.2.lowercased()
                    if s.contains("run") { working.append("“\(c.1)”"); items.append("⏳ \(c.1)") }
                    else if s.contains("need") || s.contains("wait") || s.contains("permission") { needs.append("“\(c.1)”"); items.append("✋ \(c.1) needs you") }
                    else if s.contains("unread") { items.append("✓ \(c.1) (unread)") }
                }
                let line: String
                if !needs.isEmpty { line = "\(needs[0]) needs you." }
                else if working.count == 1 { line = "Still working on \(working[0])." }
                else if working.count > 1 { line = "\(working.count) chats still working." }
                else if let d = done.last { line = "Claude's done with \(d)." }
                else { line = "Claude's not working on anything." }
                if !items.isEmpty, let spec = try? ScreenSpec(json: ["title": "Claude", "items": Array(items.prefix(8)), "position": "top-right"]) {
                    ScreenShow.shared.show(spec)
                }
                o.announce(line)
            }
        }
    }

    // MARK: spoken commands (Claude mode off)

    static let claudeNames: Set<String> = ["claude", "claudes", "cloud", "clouds", "clawed", "claud", "clod", "clawd", "claw", "claws"]

    /// "Is Claude done?", and "allow"/"deny" while a job waits on a permission card. Returns true if handled.
    func handle(_ text: String) -> Bool {
        let w = ClaudeMatch.words(text).filter { !["ollie", "olly", "hey", "um", "uh", "so", "yo", "okay", "ok"].contains($0) }
        guard !w.isEmpty, w.count <= 8 else { return false }
        let s = w.joined(separator: " ")
        // "Let me know when Claude replies / is done", "tell me when Claude finishes": watch, no model needed.
        if w.contains(where: Self.claudeNames.contains),
           ["let me know", "tell me when", "ping me", "notify me", "alert me", "give me a heads up", "say when", "lmk"].contains(where: { s.contains($0) }),
           w.contains(where: ["replies", "reply", "responds", "respond", "answers", "answer", "done", "finishes", "finished", "finish",
                              "ready", "back", "writes"].contains) {
            q.async { [self] in
                let r = watch(chat: nil)
                DispatchQueue.main.async { [self] in
                    o.userSaid(text)
                    if r.ok {
                        let already = r.text.components(separatedBy: "\n").first { $0.contains("already replied") }
                        if let already, !r.text.contains("watching") {
                            o.announce("It already did. " + (already.components(separatedBy: "already replied: ").last ?? ""))
                        } else {
                            o.announce(["Will do. I'll tell you when Claude replies.", "You got it. I'll keep an ear out."].randomElement()!)
                        }
                    } else {
                        o.announce(r.text.contains("isn't open") ? "Claude isn't open right now." : "No Claude chat is working right now.")
                    }
                }
            }
            return true
        }
        let asks: Set<String> = ["is", "how", "hows", "what", "whats", "did", "has", "are", "any", "status", "check"]
        if asks.contains(w[0]) || (Self.claudeNames.contains(w[0]) && w.count <= 4),
           w.contains(where: Self.claudeNames.contains),
           w.contains(where: ["done", "doing", "finished", "finish", "status", "working", "progress", "up", "ready"].contains),
           w.contains(where: ["is", "s", "how", "what", "did", "has", "status", "are"].contains) {
            speakStatus()
            return true
        }
        if let j = jobs.last(where: { if case .permission = $0.state { return true }; return false }) {
            let allow = ["allow", "allow it", "approve", "approve it", "always allow", "allow claude", "yes allow"].contains(s)
            let deny = ["deny", "deny it", "don t allow", "dont allow", "reject", "deny claude"].contains(s)
            guard allow || deny else { return false }
            let title = j.title
            q.async { [self] in
                ClaudeApp.show(chat: title)
                let ok = ClaudeApp.answerPermission(allow: allow, always: s.contains("always"))
                DispatchQueue.main.async { [self] in
                    if ok { j.state = .working(""); o.note(allow ? "Allowed" : "Denied", icon: allow ? "checkmark.shield" : "xmark.shield") }
                    else { o.announce("No permission card on screen.") }
                }
            }
            return true
        }
        return false
    }

    // MARK: HTTP (/claude/…)

    func http(_ method: String, _ path: String, _ body: Data) -> (status: String, text: String) {
        let route = path.split(separator: "?").first.map(String.init) ?? path
        let qy = ScreenServer.query(path)
        switch route {
        case "/claude/send":
            var r = Request(project: qy["project"], chat: qy["chat"], text: "", files: ScreenServer.queryAll(path, "file"),
                            model: qy["model"], effort: qy["effort"])
            let raw = String(decoding: body, as: UTF8.self)
            if raw.trimmed.hasPrefix("{"), let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], obj["text"] != nil {
                r.text = obj["text"] as? String ?? ""
                r.project = obj["project"] as? String ?? r.project
                r.chat = obj["chat"] as? String ?? r.chat
                r.model = obj["model"] as? String ?? r.model
                r.effort = obj["effort"] as? String ?? r.effort
                if let fs = obj["files"] as? [String] { r.files += fs } else if let f = obj["files"] as? String { r.files.append(f) }
            } else {
                r.text = raw
            }
            if r.text.trimmed.isEmpty, let t = qy["text"] { r.text = t }
            let res = send(r)
            return (res.ok ? "200 OK" : "400 Bad Request", res.text)
        case "/claude/watch":
            let res = watch(chat: qy["chat"])
            return (res.ok ? "200 OK" : "400 Bad Request", res.text)
        case "/claude/status", "/claude":
            return ("200 OK", status(full: qy["full"] != nil))
        case "/claude/projects":
            guard Self.openClaude() else { return ("400 Bad Request", Self.openError) }
            ClaudeApp.ensureCodeTab()
            let ps = ClaudeApp.projects()
            let current = ClaudeApp.currentChat()
            var out = ps.map { p in
                "\(p.name) (\(p.folder)): " + (p.sessions.isEmpty ? "no chats listed" :
                    p.sessions.prefix(6).map { "“\($0.title)”" + ($0.status.isEmpty ? "" : " [\($0.status)]") }.joined(separator: ", "))
            }
            if let current { out.append("Open on screen: “\(current)”") }
            return ("200 OK", out.joined(separator: "\n"))
        case "/claude/model":
            var m = qy["model"], e = qy["effort"]
            if let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
                m = obj["model"] as? String ?? m
                e = obj["effort"] as? String ?? e
            }
            let mm = m.flatMap { ClaudeMode.modelName($0) }, ee = e.flatMap { ClaudeMode.effortName($0) }
            guard mm != nil || ee != nil else { return ("400 Bad Request", "error: give model (Opus, Sonnet, Haiku) and/or effort (low, medium, high, max)") }
            guard Self.openClaude() else { return ("400 Bad Request", Self.openError) }
            let r = ClaudeApp.setModel(mm, effort: ee)
            let ok = (mm == nil || r.model) && (ee == nil || r.effort)
            return (ok ? "200 OK" : "400 Bad Request", ok ? "set \([mm, ee].compactMap { $0 }.joined(separator: ", ")) on the open chat" : "error: couldn't change it in the model menu (model set: \(r.model), effort set: \(r.effort))")
        case "/claude/stop", "/claude/cancel", "/claude/clear":
            // Stop running chats, take back a message, empty the prompt box (Sources/ClaudeControl.swift).
            let who = qy["chat"]?.trimmed
            let all = who?.lowercased() == "all" || ["1", "true"].contains(qy["all"] ?? "")
            let name = who.flatMap { $0.isEmpty || $0.lowercased() == "all" ? nil : $0 }
            let ask: ClaudeControl.Ask = route == "/claude/stop" ? (all ? .stopAll : .stop(name))
                : route == "/claude/cancel" ? .cancel(name, all: all) : .clear(name)
            let r = ClaudeControl.run(ask)
            return (r.ok ? "200 OK" : "400 Bad Request", (r.ok ? "" : "error: ") + r.text)
        case "/claude/permission":
            let allow = !["0", "false", "no", "deny"].contains((qy["allow"] ?? "1").lowercased())
            if let t = qy["chat"] { ClaudeApp.show(chat: t) }
            let card = ClaudeApp.permissionPrompt()
            let ok = ClaudeApp.answerPermission(allow: allow, always: qy["always"] != nil)
            return ok ? ("200 OK", "\(allow ? "allowed" : "denied")\(card.map { ": \($0)" } ?? "")") : ("400 Bad Request", "error: no permission card on the open chat")
        default:
            return ("404 Not Found", "use POST /claude/send, GET /claude/watch, /claude/status, /claude/projects, POST /claude/model, /claude/permission?allow=1, /claude/stop?chat=, /claude/cancel?chat=, /claude/clear?chat=")
        }
    }
}
