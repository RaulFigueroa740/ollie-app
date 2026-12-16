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
            case .some(.claude): return .claude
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

    /// nil = nothing but filler.
    private static func one(_ sentence: String) -> Addressee? {
        var w = Array(words(sentence).drop(while: lead.contains))
        // "can you", "could you please", "i want you to", "i need you to", "go ahead and"
        if w.count > 2, ["can", "could", "would", "will"].contains(w[0]), ["you", "u"].contains(w[1]) { w.removeFirst(2) }
        if w.count > 4, w[0] == "i", ["want", "need"].contains(w[1]), w[2] == "you", w[3] == "to" { w.removeFirst(4) }
        if w.count > 3, w[0] == "go", w[1] == "ahead", w[2] == "and" { w.removeFirst(3) }
        w = Array(w.drop(while: lead.contains))
        guard let first = w.first else { return nil }
        let s = " " + w.joined(separator: " ") + " "
        let has = { (x: String) in s.contains(" \(x) ") }

        if w.contains(where: claudeNames.contains) { return .claude }   // "tell Claude…", "ask Claude…"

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

        if w.contains(where: codeWords.contains) { return .claude }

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

        return .claude
    }

    // MARK: helpers (same as ClaudeMatch, kept here so this file stands alone)

    private static func words(_ s: String) -> [String] {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    private static func key(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }
}
