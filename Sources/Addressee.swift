import Foundation

// MARK: - Claude or Ollie? (Claude mode and project mode)

/// In Claude mode everything you say used to go to the Claude chat. This decides whether it's really for Claude
/// (the code, the project, the chat) or something you want Ollie to do for you on the Mac ("open Spotify",
/// "text mom I'm late", "what's the weather", "set a timer for 10 minutes", "turn the volume up").
/// Only clear "do it for me" requests go to Ollie; anything unsure stays with Claude, since that's the mode you're in.
/// Saying "Claude" ("tell Claude to…", "ask Claude…") always means Claude.
enum Addressee {
    case claude, ollie

    static func of(_ text: String) -> Addressee {
        var parts: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sub, _, _, _ in
            if let sub = sub?.trimmingCharacters(in: .whitespacesAndNewlines), !sub.isEmpty { parts.append(sub) }
        }
        if parts.isEmpty { parts = [text] }
        // Every real sentence has to be for Ollie ("Open Spotify. Then fix the login bug." stays with Claude).
        var any = false
        for p in parts {
            switch one(p) {
            case .some(.claudeSure), .some(.claudeGuess): return .claude
            case .some(.ollie): any = true
            case .none: continue   // filler ("Okay.")
            }
        }
        return any ? .ollie : .claude
    }

    // MARK: word lists

    private static let lead: Set<String> = ["ollie", "olly", "ollies", "hey", "ok", "okay", "so", "um", "uh", "and", "also",
        "alright", "yo", "now", "oh", "well", "actually", "then", "next", "just", "quickly", "please", "real", "quick", "first"]
    private static let claudeNames: Set<String> = ["claude", "claudes", "clawed", "claud", "clod", "clyde", "clawd", "clode"]
    /// Words that only make sense about the project / code: these keep it with Claude.
    private static let codeWords: Set<String> = ["code", "codebase", "file", "files", "function", "functions", "bug", "bugs",
        "error", "errors", "test", "tests", "build", "compile", "commit", "commits", "repo", "repository", "branch", "git",
        "github", "component", "components", "css", "html", "swift", "python", "javascript", "typescript", "react", "api",
        "endpoint", "deploy", "refactor", "variable", "class", "method", "feature", "features", "readme", "project", "script",
        "database", "backend", "frontend", "ui", "ux", "button", "buttons", "crash", "crashes", "lint", "import", "module",
        "package", "dependency", "dependencies", "npm", "pip", "config", "diff", "pr", "merge", "implement", "debug",
        "localhost", "terminal", "prompt", "persona", "layout", "animation", "modal", "field", "page", "view"]
    /// Websites Ollie opens in the browser.
    private static let sites: Set<String> = ["youtube", "google", "gmail", "netflix", "spotify", "instagram", "insta", "tiktok",
        "snapchat", "snap", "twitter", "x", "facebook", "reddit", "amazon", "chatgpt", "wikipedia", "twitch", "discord",
        "whatsapp", "hulu", "disney", "espn", "linkedin", "pinterest", "ebay", "canvas", "schoology", "classroom", "outlook",
        "weather", "maps", "shorts", "reels", "prime", "max", "crunchyroll", "roblox", "steam"]
    /// Installed apps a too-close match would steal from Claude ("open the preview" means Claude's preview).
    private static let appBlock: Set<String> = ["preview", "code", "claude", "terminal", "console", "automator"]
    private static let messageVerbs: Set<String> = ["text", "message", "imessage", "call", "facetime", "email", "dm", "snapchat"]
    /// "text should be bigger", "email field", "call this endpoint": the next word says it's not a message to someone.
    private static let notAPerson: Set<String> = ["is", "isn", "s", "should", "needs", "looks", "size", "color", "colour", "field",
        "box", "input", "area", "label", "style", "font", "wrap", "wrapping", "overflow", "alignment", "on", "in", "of", "at",
        "that", "this", "it", "gets", "doesn", "does", "from", "inside", "button", "goes", "shows", "isnt", "and", "with", "for"]
    private static let personal: Set<String> = ["messages", "texts", "emails", "email", "inbox", "mail", "calendar", "grades",
        "notifications", "schedule", "reminders", "notes", "music", "playlist", "volume", "mac", "computer", "laptop", "desktop",
        "wifi", "battery", "downloads", "spotify", "photos", "alarm", "alarms", "homework", "assignments", "classes", "day",
        "dms", "snaps", "chats", "voicemail"]
    private static let mediaWords: Set<String> = ["volume", "louder", "quieter", "softer", "brightness", "brighter", "dimmer",
        "mute", "unmute"]

    /// Installed app names (lowercased letters/digits), plus the last word of multi-word ones ("google chrome" → "chrome").
    private static let apps: Set<String> = {
        var out: Set<String> = []
        let fm = FileManager.default
        let dirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                    NSHomeDirectory() + "/Applications"]
        for d in dirs {
            for f in (try? fm.contentsOfDirectory(atPath: d)) ?? [] where f.hasSuffix(".app") {
                let name = String(f.dropLast(4))
                out.insert(key(name))
                let w = words(name)
                if w.count > 1, let last = w.last, last.count > 2 { out.insert(last) }
            }
        }
        return out.subtracting(appBlock)
    }()

    // MARK: one sentence

    /// What one sentence (or clause) is: for Ollie, surely for Claude (names Claude, talks code), or for Claude
    /// only because nothing said otherwise (a guess). nil = nothing but filler.
    fileprivate enum Verdict { case ollie, claudeSure, claudeGuess }

    fileprivate static func one(_ sentence: String) -> Verdict? {
        var w = Array(words(sentence).drop(while: lead.contains))
        // "can you", "could you please", "i want you to", "i need you to", "go ahead and"
        if w.count > 2, ["can", "could", "would", "will"].contains(w[0]), ["you", "u"].contains(w[1]) { w.removeFirst(2) }
        if w.count > 4, w[0] == "i", ["want", "need"].contains(w[1]), w[2] == "you", w[3] == "to" { w.removeFirst(4) }
        if w.count > 3, w[0] == "go", w[1] == "ahead", w[2] == "and" { w.removeFirst(3) }
        w = Array(w.drop(while: lead.contains))
        guard let first = w.first else { return nil }
        let s = " " + w.joined(separator: " ") + " "
        let has = { (x: String) in s.contains(" \(x) ") }

        // "pull up Claude", "open Claude", "go to Claude": the app itself, which Ollie opens.
        if w.count <= 4, w.contains(where: claudeNames.contains),
           ["open", "show", "launch"].contains(first) || (w.count > 2 && ["pull", "bring"].contains(first) && w[1] == "up")
            || (w.count > 2 && ["go", "switch"].contains(first) && w[1] == "to"),
           w.filter({ !["open", "show", "launch", "pull", "bring", "up", "go", "switch", "to", "the", "app", "me", "my"].contains($0) })
            .allSatisfy(claudeNames.contains) { return .ollie }
        if w.contains(where: claudeNames.contains) { return .claudeSure }   // "tell Claude…", "ask Claude…"

        // "open Spotify", "launch Xcode", "quit Safari", "pull up YouTube", "go to netflix.com", "switch to Messages".
        var target: [String]? = nil
        if ["open", "launch", "start", "close", "quit"].contains(first) { target = Array(w.dropFirst()) }
        else if w.count > 2, ["pull", "bring"].contains(first), w[1] == "up" { target = Array(w.dropFirst(2)) }
        else if w.count > 2, ["go", "switch", "head"].contains(first), ["to", "over"].contains(w[1]) {
            target = Array(w.dropFirst(2).drop(while: { $0 == "to" }))
        }
        if var t = target {
            t = t.filter { !["the", "my", "up", "a", "app", "application", "website", "site", "com", "org", "net", "for", "me"].contains($0) }
            if !t.isEmpty, t.count <= 3 {
                let k = t.joined()
                if apps.contains(k) || sites.contains(k) || (t.count == 1 && sites.contains(t[0])) { return .ollie }
            }
            // "close all windows", "close everything", "close this tab"
            if ["close", "quit"].contains(first), w.contains(where: { ["everything", "windows", "window", "tab", "tabs", "apps", "all"].contains($0) }),
               !w.contains(where: codeWords.contains) { return .ollie }
        }

        if w.contains(where: codeWords.contains) { return .claudeSure }

        // Ollie's own features.
        let norm = w.joined(separator: " ")
        if Stocks.spoken(norm) != nil || Theme.spoken(norm) != nil { return .ollie }
        if ["eyes on", "eyes off", "sight on", "sight off", "x mode", "ex mode", "become ollie", "side chat", "sidechat"].contains(where: s.contains) { return .ollie }

        // Media and sound: "play some music", "pause", "skip this song", "turn the volume up", "mute".
        if ["play", "pause", "resume", "unpause", "skip"].contains(first),
           !w.contains(where: { ["around", "with", "when", "whenever", "if"].contains($0) }) { return .ollie }
        if has("next song") || has("previous song") || has("next track") || has("last song") { return .ollie }
        if w.count <= 8, w.contains(where: mediaWords.contains) { return .ollie }

        // Messages: "text mom I'm on my way", "call dad", "email my teacher", "send a text to Jake", "reply to Sam".
        if messageVerbs.contains(first), w.count > 1, !notAPerson.contains(w[1]) { return .ollie }
        if first == "send", w.contains(where: { ["text", "texts", "message", "email", "imessage", "snap", "dm"].contains($0) }) { return .ollie }
        if ["reply", "respond", "answer"].contains(first), w.count > 2, w[1] == "to", !["it", "that", "this", "the", "claude"].contains(w[2]) { return .ollie }

        // Your stuff: "check my messages", "read my texts", "what's on my calendar", "add milk to my to do list".
        for (i, x) in w.enumerated() where x == "my" && i + 1 < w.count && personal.contains(w[i + 1]) { return .ollie }
        if has("to do") || has("todo") || has("to do list") { return .ollie }
        if has("what do i have") || has("do i have any") || has("did anyone") || has("who texted") || has("who called") { return .ollie }

        // Time, weather, timers, reminders.
        if w.contains("weather") || has("temperature outside") || has("is it going to rain") || has("will it rain") { return .ollie }
        if has("what time is it") || has("what s the time") || has("what day is it") || has("what s the date") || has("today s date") { return .ollie }
        if has("set a timer") || has("set an alarm") || has("timer for") || has("alarm for") || first == "timer" { return .ollie }
        if first == "remind", w.count > 2, w[1] == "me", !["how", "what", "why", "where", "which"].contains(w[2]) { return .ollie }
        if has("let me know when") && !w.contains("done") && !w.contains("finished") { return .ollie }

        // The web: "google best pizza near me", "search YouTube for lo-fi", "look it up on google".
        if first == "google" && w.count > 1 { return .ollie }
        if ["search", "look", "find"].contains(first),
           (has("on google") || has("on youtube") || has("on amazon") || has("online") || has("the web") || has("the internet")
            || (w.count > 1 && ["google", "youtube", "amazon"].contains(w[1]))) { return .ollie }

        // The Mac itself.
        if has("take a screenshot") || first == "screenshot" || has("lock my") || has("lock the computer")
            || has("do not disturb") || has("empty the trash") || has("show the desktop") || has("show desktop") { return .ollie }
        if ["order", "buy"].contains(first), w.count > 1 { return .ollie }   // payments still ask first (persona)

        return .claudeGuess
    }

    // MARK: helpers (same as ClaudeMatch, kept here so this file stands alone)

    fileprivate static func words(_ s: String) -> [String] {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    private static func key(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }
}

// MARK: - Splitting what you said between Claude and Ollie

/// One utterance in Claude mode / project mode, split: the part for the Claude chat and the part Ollie does itself.
/// Either can be empty. "Yes, go with the second one, and play some music" → Claude: "Yes, go with the second one",
/// Ollie: "play some music".
struct Routed: Equatable {
    var claude: String
    var ollie: String
}

extension Addressee {
    /// What Ollie knows about the chat when you speak.
    struct Context {
        var asked: String? = nil        // what Claude is waiting on (its question), nil = nothing
        var options: [String] = []      // its multiple-choice options, if any
        var project = ""
        var projectMode = false
    }

    /// The instant, word-list split. `sure` = no need to ask the router model.
    static func split(_ text: String, _ ctx: Context = Context()) -> (Routed, sure: Bool) {
        let pieces = clauses(text)
        let verdicts = pieces.map { one($0.text) }
        let w = words(text)

        // A short answer to Claude's question ("yes", "the second one", "blue") is Claude's, unless it's clearly Ollie's.
        let answering = ctx.asked != nil || !ctx.options.isEmpty
        if answering, !verdicts.contains(where: { $0 == .ollie }) {
            if w.count <= 3 { return (Routed(claude: text, ollie: ""), true) }
            if !ctx.options.isEmpty, w.count <= 6, w.contains(where: { ClaudeMatch.ordinals[$0] != nil || $0 == "option" }) {
                return (Routed(claude: text, ollie: ""), true)
            }
        }

        // Runs of the same side are put back together from the original text (your own words, punctuation and all).
        var claudeParts: [String] = [], ollieParts: [String] = []
        var guessHint = false
        var runSide: Verdict? = nil, runStart = text.startIndex, runEnd = text.startIndex
        func flush() {
            guard let side = runSide else { return }
            let s = trimJoin(String(text[runStart..<runEnd]))
            if !s.isEmpty { if side == .ollie { ollieParts.append(s) } else { claudeParts.append(s) } }
        }
        for (p, v) in zip(pieces, verdicts) {
            let side: Verdict = v == .ollie ? .ollie : .claudeSure   // filler sticks with Claude's side
            if v == .claudeGuess, hints(p.text, answering: answering) { guessHint = true }
            if side != runSide { flush(); runSide = side; runStart = p.range.lowerBound }
            runEnd = p.range.upperBound
        }
        flush()
        let r = Routed(claude: claudeParts.joined(separator: " "), ollie: ollieParts.joined(separator: " "))
        let mixed = !r.claude.isEmpty && !r.ollie.isEmpty
        let lead = w.first.map { ["ollie", "olly"].contains($0) } ?? false
        // Unsure: a split, a guess with words that smell like an Ollie job, or "Ollie, …" in project mode.
        let sure = !mixed && !guessHint && !(lead && ctx.projectMode && !r.claude.isEmpty)
        return (r, sure)
    }

    /// Splits `text` into sentences, then each sentence at "and", "then", "also", "plus" (when there's
    /// a request on both sides), so "fix the header and then text mom I'm late" has two pieces.
    private static func clauses(_ text: String) -> [(text: String, range: Range<String.Index>)] {
        let joiner = try! NSRegularExpression(pattern: "(,\\s*|\\s+)(and then|and also|and|then|also|plus)\\s+", options: .caseInsensitive)
        var out: [(String, Range<String.Index>)] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sub, range, _, _ in
            guard let sub, !sub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let ns = sub as NSString
            // Cut at a joiner only with at least two words on each side.
            var cuts: [Int] = [0]
            for m in joiner.matches(in: sub, range: NSRange(location: 0, length: ns.length)) {
                let before = ns.substring(with: NSRange(location: cuts.last!, length: m.range.location - cuts.last!))
                let after = ns.substring(from: m.range.location + m.range.length)
                if words(before).count >= 2, words(after).count >= 2 { cuts.append(m.range.location) }
            }
            cuts.append(ns.length)
            for i in 0..<(cuts.count - 1) where cuts[i] < cuts[i + 1] {
                let lo = text.index(range.lowerBound, offsetBy: cuts[i]), hi = text.index(range.lowerBound, offsetBy: cuts[i + 1])
                out.append((String(text[lo..<hi]), lo..<hi))
            }
        }
        if out.isEmpty { out = [(text, text.startIndex..<text.endIndex)] }
        return out
    }

    /// Drop the joining words and stray punctuation at the edges of a piece.
    private static func trimJoin(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        t = t.replacingOccurrences(of: "^(,\\s*)?(and then|and also|and|then|also|plus)[,\\s]+", with: "", options: [.regularExpression, .caseInsensitive])
        t = t.replacingOccurrences(of: "[,;\\s]+(and then|and also|and|then|also|plus)?[,;\\s]*$", with: "", options: [.regularExpression, .caseInsensitive])
        return t.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;")))
    }

    /// Words that might mean a job for Ollie even though the word lists didn't say so for sure: worth asking the model.
    private static let hintWords: Set<String> = ["weather", "time", "timer", "alarm", "remind", "reminder", "song", "songs",
        "music", "tab", "tabs", "safari", "chrome", "browser", "screen", "desktop", "mom", "dad", "mama", "papa", "google",
        "youtube", "calendar", "ollie", "olly", "stock", "stocks", "news", "tomorrow", "tonight", "text", "call", "email",
        "play", "search", "order", "buy", "spotify", "website", "internet", "downloads", "finder", "notes"]
    private static let hintVerbs: Set<String> = ["open", "pull", "bring", "close", "quit", "show", "check", "look", "find",
        "put", "turn", "go", "switch"]

    private static func hints(_ piece: String, answering: Bool) -> Bool {
        let w = words(piece)
        if w.contains(where: { hintWords.contains($0) || sites.contains($0) || personal.contains($0) || mediaWords.contains($0) }) { return true }
        if w.contains(where: { apps.contains($0) && $0.count > 3 }) { return true }
        // While Claude waits on you, "pull up the doc first" or "check something" may be for Ollie.
        return answering && w.count >= 3 && w.contains(where: hintVerbs.contains)
    }

    // MARK: the router model

    static let routerPrompt = """
    You sort one spoken message (speech-to-text, so a word may be misheard) between two helpers.
    CLAUDE: a coding agent in the Claude app, working with the user on PROJECT. Claude gets anything about the project: its \
    code, files, design, look, bugs, features, the app being built, questions about it, and every answer to what Claude asked.
    OLLIE: the user's voice assistant that runs their Mac. Ollie gets jobs that are not about the project: open or quit apps \
    and websites, music and volume, texts, calls, email, weather, time, timers, reminders, calendar, to-do list, web searches, \
    stock prices, questions about other things on screen, small talk aimed at Ollie.
    CLAUDE ASKED is what Claude is waiting on. Words that answer it are Claude's, even if they mention an app or a site.
    One message can hold parts for both ("yes, the second one, and play some music"): split it.
    Copy the user's own words for each part. Only drop joining words ("and then", "also") and a leading "Ollie,". \
    Never add, rephrase or translate. When unsure, it's Claude's. "Claude" or "tell Claude" always means Claude.
    Each message is separate; ignore earlier ones.
    Reply with ONLY one JSON object: {"claude":"<part for Claude, or empty>","ollie":"<part for Ollie, or empty>"}
    """

    /// Asks the router model when the word lists aren't sure (≤ 3.5 s, else the word-list split). Calls back on main.
    static func route(_ text: String, _ ctx: Context, _ done: @escaping (Routed) -> Void) {
        let (local, sure) = split(text, ctx)
        if sure { return done(local) }
        var msg = "PROJECT: \(ctx.project.isEmpty ? "(the chat open in Claude)" : ctx.project)\n"
        msg += "CLAUDE ASKED: \(ctx.asked ?? "nothing")\n"
        if !ctx.options.isEmpty { msg += "OPTIONS: " + ctx.options.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: " | ") + "\n" }
        msg += "MESSAGE: \(text)"
        let t0 = Date()
        RouterBrain.shared.ask(msg, timeout: 3.5) { reply in
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            guard let reply, let r = parse(reply, original: text) else {
                olog("route: model \(reply == nil ? "timed out" : "gave junk") after \(ms) ms, word lists: claude=\"\(local.claude.prefix(50))\" ollie=\"\(local.ollie.prefix(50))\"")
                return done(local)
            }
            olog("route: \(ms) ms → claude=\"\(r.claude.prefix(60))\" ollie=\"\(r.ollie.prefix(60))\"")
            done(r)
        }
    }

    /// The model's JSON, checked: each part has to be the user's own words (most of its words were said).
    static func parse(_ reply: String, original: String) -> Routed? {
        guard let a = reply.firstIndex(of: "{"), let b = reply.lastIndex(of: "}"), a < b,
              let obj = try? JSONSerialization.jsonObject(with: Data(reply[a...b].utf8)) as? [String: Any] else { return nil }
        let c = ((obj["claude"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let o = ((obj["ollie"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if c.isEmpty && o.isEmpty { return nil }
        let said = Set(words(original))
        func own(_ s: String) -> Bool {
            let w = words(s)
            return w.isEmpty || Double(w.filter(said.contains).count) / Double(w.count) >= 0.75
        }
        guard own(c), own(o) else { return nil }
        return Routed(claude: c, ollie: o)
    }
}

// MARK: - The router model (a warm Haiku, like the reporter's producer)

final class RouterBrain {
    static let shared = RouterBrain(prompt: Addressee.routerPrompt, tag: "route", dir: "ollie-router")
    /// Always-listening mode's judge: was that said to Ollie or to someone else in the room? (`AlwaysListen`)
    static let listener = RouterBrain(prompt: AlwaysListen.judgePrompt, tag: "listen", dir: "ollie-listen")

    private let prompt: String
    private let tag: String
    private let dir: String
    init(prompt: String, tag: String, dir: String) { self.prompt = prompt; self.tag = tag; self.dir = dir }

    private var proc: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var asks = 0
    private var pending: ((String?) -> Void)?
    private var timer: DispatchWorkItem?
    private var outstanding = 0   // asks written whose replies haven't come back (only the newest one counts)

    /// Start it early (entering Claude mode) so the first sort doesn't pay the startup.
    func warmUp() {
        #if !OLLIE_LOCAL
        if proc?.isRunning != true { launch() }
        #endif
    }

    func stop() {
        timer?.cancel()
        let p = pending
        pending = nil
        p?(nil)
        proc?.terminate()
        proc = nil
        input = nil
    }

    /// Main thread. One ask at a time (a newer ask gives up on the older one). Calls back on main; nil = no answer in time.
    func ask(_ msg: String, timeout: TimeInterval, _ cb: @escaping (String?) -> Void) {
        if let p = pending { pending = nil; timer?.cancel(); p(nil) }
        pending = cb
        let to = DispatchWorkItem { [weak self] in
            guard let self, let p = self.pending else { return }
            self.pending = nil
            p(nil)
        }
        timer = to
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: to)
        #if OLLIE_LOCAL
        LocalBridge.complete(system: prompt, user: msg) { text in
            DispatchQueue.main.async { [weak self] in self?.answer(text) }
        }
        #else
        asks += 1
        if asks > 30 { proc?.terminate(); proc = nil; asks = 1 }   // keep its context small
        if proc?.isRunning != true { launch() }
        outstanding += 1
        let line: [String: Any] = ["type": "user", "message": ["role": "user", "content": msg]]
        guard let input, var d = try? JSONSerialization.data(withJSONObject: line) else { answer(nil); return }
        d.append(0x0A)
        try? input.write(contentsOf: d)
        #endif
    }

    private func answer(_ text: String?) {
        timer?.cancel()
        guard let p = pending else { return }   // too late: already gave up
        pending = nil
        p(text)
    }

    #if !OLLIE_LOCAL
    private func launch() {
        guard let claude = AgentBridge.claudePath() else { olog("\(tag): no claude CLI"); return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: claude)
        p.arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                       "--model", "haiku", "--system-prompt", prompt, "--tools", "",
                       "--strict-mcp-config", "--disable-slash-commands", "--setting-sources", "project",
                       "--no-session-persistence"]
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        p.currentDirectoryURL = tmp
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        p.environment = env
        let inp = Pipe(), out = Pipe()
        p.standardInput = inp
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        buffer = Data()
        outstanding = 0
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            DispatchQueue.main.async { self?.read(d) }
        }
        do {
            try p.run()
            proc = p
            input = inp.fileHandleForWriting
            olog("\(tag): router model started")
        } catch {
            olog("\(tag): router model failed to start: \(error.localizedDescription)")
        }
    }

    /// The reply is the assistant message (the late `result` event isn't waited for).
    private func read(_ d: Data) {
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  obj["type"] as? String == "assistant",
                  let content = (obj["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            let text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
            guard !text.isEmpty else { continue }
            outstanding = max(0, outstanding - 1)
            if outstanding == 0 { answer(text) }   // an older ask's late reply isn't this one's
        }
    }
    #endif
}

// MARK: - Self-test (`Ollie --route-test [--model]`)

extension Addressee {
    /// Checks the word-list split on fixed cases; with `model`, also prints what the router model makes of the unsure ones.
    static func selfTest(model: Bool) -> Bool {
        let asked = Context(asked: "Should I use blue or green for the header?", project: "ollie")
        let picks = Context(asked: "Which layout?", options: ["Sidebar", "Tabs", "Cards"], project: "ollie")
        let proj = Context(project: "ollie", projectMode: true)
        // (text, context, claude part, ollie part, sure)
        let cases: [(String, Context, String, String, Bool)] = [
            ("Open Spotify.", Context(), "", "Open Spotify.", true),
            ("Fix the login bug.", Context(), "Fix the login bug.", "", true),
            ("Make the header bigger.", proj, "Make the header bigger.", "", true),
            ("Make the header red and the footer blue.", proj, "Make the header red and the footer blue.", "", true),
            ("Yes.", asked, "Yes.", "", true),
            ("The second one.", picks, "The second one.", "", true),
            ("Use blue, it looks cleaner.", asked, "Use blue, it looks cleaner.", "", true),
            ("What's the weather?", asked, "", "What's the weather?", true),
            ("Yes go with the second one, and play some music.", picks, "Yes go with the second one", "play some music.", false),
            ("Fix the bug and then text mom I'm running late.", proj, "Fix the bug", "text mom I'm running late.", false),
            ("Use blue. Also, what time is it?", asked, "Use blue.", "what time is it?", false),
            ("Ollie, make it blue.", proj, "Ollie, make it blue.", "", false),
            ("Hold on, pull up my calendar first.", asked, "", "Hold on, pull up my calendar first.", true),
            ("Pull up Claude.", asked, "", "Pull up Claude.", true),
            ("Tell Claude to pull up the logs.", Context(), "Tell Claude to pull up the logs.", "", true),
            ("Hold on, look at the screen first.", asked, "Hold on, look at the screen first.", "", false),
        ]
        var ok = true
        for (text, ctx, c, o, sure) in cases {
            let (r, s) = split(text, ctx)
            let pass = r.claude == c && r.ollie == o && s == sure
            if !pass { ok = false }
            print("\(pass ? "ok  " : "FAIL") \"\(text)\" → claude=\"\(r.claude)\" ollie=\"\(r.ollie)\" sure=\(s)"
                  + (pass ? "" : "   (wanted claude=\"\(c)\" ollie=\"\(o)\" sure=\(sure))"))
        }
        guard model else { return ok }
        let tricky: [(String, Context)] = [
            ("Hold on, pull up my calendar first.", asked),
            ("Go with green, and turn the volume down a bit.", asked),
            ("Ollie, make it blue.", proj),
            ("Ollie, what's on my calendar today?", proj),
            ("Yeah do the tabs one, then remind me to call dad at 5.", picks),
            ("Can you open the settings screen and make the toggle bigger?", proj),
            ("Play the new Drake album and tell Claude to keep going.", proj),
        ]
        var i = 0
        func next() {
            guard i < tricky.count else { RouterBrain.shared.stop(); exit(ok ? 0 : 1) }
            let (text, ctx) = tricky[i]; i += 1
            let t0 = Date()
            route(text, ctx) { r in
                print("model \(Int(Date().timeIntervalSince(t0) * 1000)) ms: \"\(text)\" → claude=\"\(r.claude)\" ollie=\"\(r.ollie)\"")
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { next() }   // spaced like real speech
            }
        }
        RouterBrain.shared.warmUp()
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { next() }
        RunLoop.main.run()
        return ok
    }
}
