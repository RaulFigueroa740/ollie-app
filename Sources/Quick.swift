import AppKit

/// Instant actions: the everyday asks ("pull up X", "open Messages", "quit Chrome", "volume up", "pause", "what time is
/// it") done right here in ~0.1–0.3 s, with no model turn. A model step takes 1.5–4 s, and "pull up X" used to take
/// 2–21 s (the user said it up to four times in a row). Only an ask that is *nothing but* one of these is taken: any
/// extra words ("pull up X and make a post") go to the brain as before. What was done is passed to the brain with the
/// next ask (`Ollie.quickDone`), so "close it" still knows what "it" is.
enum Quick {
    struct Action {
        let reply: String          // spoken (or shown only, when `silent`)
        let log: String            // for the task log and the brain's note
        var silent = false
        let run: (@escaping (String?) -> Void) -> Void   // calls back with a replacement reply (or nil = keep `reply`)
    }

    struct Site {
        let name: String
        let url: String
        let prefixes: [String]     // an open tab whose URL starts with one of these is reused
        var chrome = false
        var ownerOnly = false
    }

    // MARK: matching

    private static let leadFiller: Set<String> = ["ollie", "olly", "oli", "hey", "yo", "okay", "ok", "alright", "all",
                                                   "right", "so", "um", "uh", "please", "now", "and", "just", "ahead",
                                                   "also", "then", "hello", "hi", "yeah", "yep", "oh", "actually", "well"]
    private static let tailFiller: Set<String> = ["please", "for", "me", "now", "real", "quick", "again", "app", "rn",
                                                  "right", "thanks", "thank", "you", "yeah", "too", "okay", "ok", "bro", "man"]

    private static let openVerbs: [[String]] = [
        ["can", "you", "pull", "up"], ["can", "you", "open", "up"], ["can", "you", "open"], ["could", "you", "open"],
        ["can", "you", "bring", "up"], ["pull", "up"], ["pullup"], ["open", "up"], ["bring", "up"], ["open"],
        ["launch"], ["start"], ["go", "to"], ["take", "me", "to"], ["show", "me"], ["get", "me"], ["put", "on"],
        ["i", "want"], ["lets", "go", "to"],
    ]
    private static let closeVerbs: [[String]] = [["close", "out"], ["close"], ["quit"], ["exit"], ["kill"], ["shut", "down"]]

    /// What `text` asks for, if it's one of the instant actions. Nil = give it to the brain.
    static func match(_ text: String) -> Action? {
        var w = words(text)
        // "go ahead and open X" → "open X" ("go to X" keeps its "go")
        while w.count > 1, let f = w.first, leadFiller.contains(f) || (f == "go" && w[1] != "to") { w.removeFirst() }
        guard !w.isEmpty, w.count <= 9 else { return nil }
        let s = w.joined(separator: " ")

        if let a = clockAnswer(s) { return a }
        if let a = mediaAction(s) { return a }
        if let a = fullScreenAction(s) { return a }

        for v in closeVerbs where w.starts(with: v) {
            var rest = Array(w.dropFirst(v.count))
            trimTail(&rest)
            return closeAction(rest)
        }
        for v in openVerbs where w.starts(with: v) {
            var rest = Array(w.dropFirst(v.count))
            // "pull up X and full screen it", "open the camera, full screen"
            var full = false
            for tail in fullTails where rest.count > tail.count && rest.suffix(tail.count).elementsEqual(tail) {
                rest.removeLast(tail.count)
                full = true
                break
            }
            trimTail(&rest)
            if let a = openAction(rest, fullScreen: full) { return a }
            return full ? nil : gameAction(rest)
        }
        return nil
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "pull-up", with: "pull up")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".")).inverted)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
            .filter { !$0.isEmpty }
    }

    private static func trimTail(_ w: inout [String]) {
        while w.count > 1, let l = w.last, tailFiller.contains(l) { w.removeLast() }
        while let f = w.first, ["the", "my", "up"].contains(f), w.count > 1 { w.removeFirst() }
    }

    // MARK: opening

    private static func openAction(_ raw: [String], fullScreen: Bool = false) -> Action? {
        var w = raw
        var browser: String?   // "in chrome" / "on safari"
        if w.count >= 3, ["in", "on"].contains(w[w.count - 2]), ["chrome", "safari"].contains(w[w.count - 1]) {
            browser = w.last
            w.removeLast(2)
        }
        guard !w.isEmpty, w.count <= 4 else { return nil }
        let key = w.joined(separator: " ")
        let flat = w.joined()

        // Sites first for words that are both ("x"), apps for names that are installed apps ("spotify", "discord").
        if browser == nil, let app = appNamed(key) ?? appNamed(flat) { return openApp(app, fullScreen: fullScreen) }
        if let site = site(key) ?? site(flat) {
            if site.ownerOnly && !AgentBridge.isOwner { return nil }
            let inChrome = browser.map { $0 == "chrome" } ?? site.chrome
            return openSite(site, chrome: inChrome, fullScreen: fullScreen)
        }
        return nil
    }

    private static func openApp(_ app: (name: String, url: URL), fullScreen: Bool = false) -> Action {
        let name = app.name
        let running = NSWorkspace.shared.runningApplications.contains { $0.bundleURL == app.url }
        let reply = fullScreen ? pick(["\(name)'s up, full screen.", "\(name), full screen."])
                               : pick(["\(name)'s up.", "Here's \(name).", "\(name), up front.", "\(name)'s open."])
        return Action(reply: reply,
                      log: "opened \(name)\(running ? " (brought it to the front)" : "")\(fullScreen ? ", full screen" : "")") { done in
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: app.url, configuration: cfg) { opened, err in
                if err == nil, fullScreen {
                    let ok = setFullScreen(true, pid: opened?.processIdentifier, wait: 4)
                    DispatchQueue.main.async { done(ok ? nil : "\(name)'s up, but it wouldn't go full screen.") }
                    return
                }
                DispatchQueue.main.async { done(err.map { _ in "Couldn't open \(name)." }) }
            }
        }
    }

    private static func openSite(_ site: Site, chrome: Bool, fullScreen: Bool = false) -> Action {
        let browser = chrome ? "Google Chrome" : "Safari"
        let reply = fullScreen ? pick(["\(site.name)'s up, full screen.", "\(site.name), full screen."])
                               : pick(["\(site.name)'s up.", "Here's \(site.name).", "\(site.name), right there.", "\(site.name)'s open."])
        return Action(reply: reply, log: "opened \(site.url) in \(browser)\(fullScreen ? ", full screen" : "")") { done in
            DispatchQueue.global(qos: .userInitiated).async {
                // Reuse an open tab for it (the user wants tidy tabs), else a new tab.
                let found = focusTab(browser: browser, prefixes: site.prefixes)
                if !found { _ = shell("/usr/bin/open", ["-a", browser, site.url]) }
                var alt: String?
                if fullScreen {
                    let pid = NSWorkspace.shared.runningApplications.first { $0.localizedName == browser }?.processIdentifier
                    if !setFullScreen(true, pid: pid, wait: 4) { alt = "\(site.name)'s up, but \(browser) wouldn't go full screen." }
                }
                DispatchQueue.main.async { done(alt) }
            }
        }
    }

    // MARK: full screen

    /// Ways an open ask ends when it also wants full screen (longest first).
    private static let fullTails: [[String]] = [
        ["and", "make", "it", "full", "screen"], ["and", "make", "it", "fullscreen"], ["and", "full", "screen", "it"],
        ["and", "fullscreen", "it"], ["and", "go", "full", "screen"], ["in", "full", "screen"], ["in", "fullscreen"],
        ["full", "screen", "it"], ["fullscreen", "it"], ["and", "full", "screen"], ["and", "fullscreen"],
        ["full", "screen"], ["fullscreen"],
    ]

    /// "Full screen it", "exit full screen": the front app's window, over Accessibility (a model step took 2-15 s and
    /// often clicked the wrong menu).
    private static func fullScreenAction(_ s: String) -> Action? {
        let on: Set<String> = ["full screen", "fullscreen", "full screen it", "fullscreen it", "full screen this",
                               "fullscreen this", "full screen that", "fullscreen that", "make it full screen",
                               "make it fullscreen", "make this full screen", "make that full screen", "go full screen",
                               "go fullscreen", "put it in full screen", "put it full screen", "put it on full screen",
                               "full screen mode", "full screen please", "full screen it please", "make it full screen please"]
        let off: Set<String> = ["exit full screen", "exit fullscreen", "leave full screen", "leave fullscreen",
                                "get out of full screen", "get out of fullscreen", "no full screen", "un full screen",
                                "unfullscreen", "take it out of full screen", "stop full screen", "close full screen"]
        guard on.contains(s) || off.contains(s) else { return nil }
        let want = on.contains(s)
        let name = NSWorkspace.shared.frontmostApplication?.localizedName ?? "the front app"
        return Action(reply: want ? pick(["Full screen.", "\(name), full screen.", "There, full screen."]) : "Out of full screen.",
                      log: want ? "made \(name)'s window full screen" : "took \(name)'s window out of full screen") { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = setFullScreen(want, pid: nil, wait: 1)
                DispatchQueue.main.async { done(ok ? nil : "\(name)'s window wouldn't \(want ? "go" : "leave") full screen.") }
            }
        }
    }

    /// Set the AXFullScreen attribute of an app's focused (else main, else first) window. `pid` nil = the front app.
    /// Waits up to `wait` seconds for the app to have a window (it may still be launching). Call off the main thread
    /// when `wait` is long.
    static func setFullScreen(_ on: Bool, pid: pid_t?, wait: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(wait)
        repeat {
            if let p = pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier {
                let app = AXUIElementCreateApplication(p)
                AXUIElementSetMessagingTimeout(app, 1)
                var win: CFTypeRef?
                for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] where win == nil {
                    AXUIElementCopyAttributeValue(app, attr as CFString, &win)
                }
                if win == nil {
                    var all: CFTypeRef?
                    AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &all)
                    win = (all as? [AXUIElement])?.first
                }
                if let w = win, CFGetTypeID(w) == AXUIElementGetTypeID() {
                    let el = w as! AXUIElement
                    var cur: CFTypeRef?
                    AXUIElementCopyAttributeValue(el, "AXFullScreen" as CFString, &cur)
                    if (cur as? Bool) == on { return true }
                    if AXUIElementSetAttributeValue(el, "AXFullScreen" as CFString, (on ? kCFBooleanTrue : kCFBooleanFalse)!) == .success {
                        return true
                    }
                }
            }
            usleep(150_000)
        } while Date() < deadline
        return false
    }

    // MARK: games Ollie made

    /// "Pull up the drifting game": a game in ~/Documents/Ollie/games whose file name matches the words (newest wins),
    /// put on screen like `/game?file=`. Only when the ask says "game"; just "the game" = the loaded or newest one.
    private static func gameAction(_ raw: [String]) -> Action? {
        guard raw.contains("game"), raw.count <= 5 else { return nil }
        let skip: Set<String> = ["game", "the", "my", "a", "that", "this", "little", "new", "one"]
        let want = raw.filter { !skip.contains($0) }
        let fm = FileManager.default
        let dir = GameOverlay.folder
        let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension.lowercased() == "html" }
            .filter { f in   // not the copies the brain keeps before an edit ("pet-car.before-marks.html")
                let n = f.lastPathComponent.lowercased()
                return !["before", "backup", ".bak", "-old", "copy"].contains { n.contains($0) }
            }
            .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
        guard !files.isEmpty else { return nil }
        func stem(_ w: String) -> String {
            var w = w
            for end in ["ing", "er", "s"] where w.count > end.count + 3 && w.hasSuffix(end) { w.removeLast(end.count); break }
            return w
        }
        let hit: URL?
        if want.isEmpty {
            hit = files[0].0
        } else {
            hit = files.first { f in
                let name = norm(f.0.deletingPathExtension().lastPathComponent)
                return want.allSatisfy { name.contains(stem($0)) }
            }?.0
        }
        guard let file = hit else { return nil }
        let title = file.deletingPathExtension().lastPathComponent
        return Action(reply: pick(["Game's up. Esc closes it.", "There's your game. Esc quits.", "Game on. Esc to close."]),
                      log: "put the game \(title) on screen (\(file.path))") { done in
            GameOverlay.shared.open(html: nil, file: file, title: title, seconds: 0)
            done(nil)
        }
    }

    /// Bring the browser's first tab whose URL starts with one of `prefixes` to the front. False if there's none
    /// (or the browser can't be scripted).
    private static func focusTab(browser: String, prefixes: [String]) -> Bool {
        guard NSWorkspace.shared.runningApplications.contains(where: { $0.localizedName == browser }) else { return false }
        let cond = prefixes.map { "u starts with \"\($0)\"" }.joined(separator: " or ")
        let script: String
        if browser == "Safari" {
            script = """
            tell application "Safari"
              repeat with w in windows
                repeat with t in tabs of w
                  try
                    set u to URL of t
                    if \(cond) then
                      set current tab of w to t
                      set index of w to 1
                      activate
                      return "found"
                    end if
                  end try
                end repeat
              end repeat
            end tell
            return "none"
            """
        } else {
            script = """
            tell application "Google Chrome"
              repeat with w in windows
                set i to 0
                repeat with t in tabs of w
                  set i to i + 1
                  try
                    set u to URL of t
                    if \(cond) then
                      set active tab index of w to i
                      set index of w to 1
                      activate
                      return "found"
                    end if
                  end try
                end repeat
              end repeat
            end tell
            return "none"
            """
        }
        return shell("/usr/bin/osascript", ["-e", script], timeout: 2.5)?.contains("found") == true
    }

    // MARK: closing

    private static func closeAction(_ w: [String]) -> Action? {
        guard !w.isEmpty, w.count <= 4 else { return nil }
        let key = w.joined(separator: " ")
        let flat = w.joined()
        if let app = appNamed(key) ?? appNamed(flat) {
            guard app.name != "Finder" else { return nil }
            let name = app.name
            return Action(reply: pick(["Closed \(name).", "\(name)'s closed.", "Done, \(name)'s gone."]),
                          log: "quit \(name)") { done in
                let apps = NSWorkspace.shared.runningApplications.filter { $0.bundleURL == app.url }
                if apps.isEmpty { done("\(name) wasn't open."); return }
                apps.forEach { $0.terminate() }
                done(nil)
            }
        }
        if let site = site(key) ?? site(flat), !(site.ownerOnly && !AgentBridge.isOwner) {
            return Action(reply: pick(["Closed \(site.name).", "\(site.name)'s closed."]),
                          log: "closed the \(site.name) tabs") { done in
                DispatchQueue.global(qos: .userInitiated).async {
                    let n = closeTabs(prefixes: site.prefixes)
                    DispatchQueue.main.async { done(n == 0 ? "\(site.name) wasn't open." : nil) }
                }
            }
        }
        return nil
    }

    /// Close every Safari and Chrome tab whose URL starts with one of `prefixes`. Returns how many.
    private static func closeTabs(prefixes: [String]) -> Int {
        let cond = prefixes.map { "u starts with \"\($0)\"" }.joined(separator: " or ")
        var total = 0
        for browser in ["Safari", "Google Chrome"]
        where NSWorkspace.shared.runningApplications.contains(where: { $0.localizedName == browser }) {
            let script = """
            set n to 0
            tell application "\(browser)"
              repeat with w in (every window)
                repeat with t in (reverse of (tabs of w as list))
                  try
                    set u to URL of t
                    if \(cond) then
                      close t
                      set n to n + 1
                    end if
                  end try
                end repeat
              end repeat
            end tell
            return n
            """
            total += Int(shell("/usr/bin/osascript", ["-e", script], timeout: 3) ?? "") ?? 0
        }
        return total
    }

    // MARK: media and volume

    private static func mediaAction(_ s: String) -> Action? {
        let pause: Set<String> = ["pause", "pause it", "pause that", "pause the video", "pause the music", "pause music",
                                  "pause the song", "pause video", "pause this"]
        let play: Set<String> = ["play", "resume", "unpause", "play it", "resume it", "resume the video", "play the music",
                                 "resume the music", "keep playing"]
        let next: Set<String> = ["next song", "skip", "skip it", "skip this", "skip song", "skip this song", "skip the song",
                                 "next track", "play the next song"]
        let prev: Set<String> = ["previous song", "last song", "go back a song", "previous track", "play the last song"]
        let up: Set<String> = ["volume up", "turn it up", "turn up the volume", "turn the volume up", "louder", "turn it up a bit",
                               "raise the volume", "make it louder"]
        let down: Set<String> = ["volume down", "turn it down", "turn down the volume", "turn the volume down", "quieter",
                                 "turn it down a bit", "lower the volume", "make it quieter"]
        if pause.contains(s) { return media("Paused.", "pressed play/pause (pause)", key: 16, silent: false) }
        if play.contains(s) { return media("Playing.", "pressed play/pause (play)", key: 16, silent: true) }
        if next.contains(s) { return media("Next one.", "pressed next track", key: 17, silent: true) }
        if prev.contains(s) { return media("Back one.", "pressed previous track", key: 18, silent: true) }
        if up.contains(s) { return media("Louder.", "volume up", key: 0, times: 2, silent: true) }
        if down.contains(s) { return media("Quieter.", "volume down", key: 1, times: 2, silent: true) }
        return nil
    }

    private static func media(_ reply: String, _ log: String, key: Int, times: Int = 1, silent: Bool) -> Action {
        Action(reply: reply, log: log, silent: silent) { done in
            for _ in 0..<times { Eyes.mediaKey(key) }
            done(nil)
        }
    }

    // MARK: time and date

    private static func clockAnswer(_ s: String) -> Action? {
        let timeAsks: Set<String> = ["what time is it", "whats the time", "what is the time", "time", "what time", "the time",
                                     "what time is it right now", "what time is it now", "tell me the time"]
        let dateAsks: Set<String> = ["what day is it", "whats the date", "what is the date", "whats todays date",
                                     "what is todays date", "what day is today", "whats today", "what is today", "date",
                                     "todays date", "whats the date today", "what day is it today", "tell me the date"]
        let now = Date()
        if timeAsks.contains(s) {
            let f = DateFormatter()
            f.dateFormat = "h:mm"
            return Action(reply: "It's \(f.string(from: now)).", log: "told the time") { $0(nil) }
        }
        if dateAsks.contains(s) {
            let f = DateFormatter()
            f.dateFormat = "EEEE, MMMM d"
            let day = Calendar.current.component(.day, from: now)
            return Action(reply: "It's \(f.string(from: now))\(ordinal(day)).", log: "told the date") { $0(nil) }
        }
        return nil
    }

    private static func ordinal(_ d: Int) -> String {
        if (11...13).contains(d % 100) { return "th" }
        switch d % 10 { case 1: return "st"; case 2: return "nd"; case 3: return "rd"; default: return "th" }
    }

    // MARK: names

    static let sites: [String: Site] = {
        func s(_ name: String, _ url: String, _ prefixes: [String], chrome: Bool = false, owner: Bool = false) -> Site {
            Site(name: name, url: url, prefixes: prefixes, chrome: chrome, ownerOnly: owner)
        }
        let x = s("X", "https://x.com", ["https://x.com", "https://www.x.com", "https://twitter.com", "https://mobile.x.com"])
        let yt = s("YouTube", "https://www.youtube.com", ["https://www.youtube.com", "https://youtube.com", "https://m.youtube.com"])
        let shorts = s("Shorts", "https://www.youtube.com/shorts", ["https://www.youtube.com/shorts", "https://youtube.com/shorts"])
        let gmail = s("Gmail", "https://mail.google.com/mail/u/0/#inbox", ["https://mail.google.com"], chrome: true)
        let insta = s("Instagram", "https://www.instagram.com", ["https://www.instagram.com", "https://instagram.com"], chrome: true)
        let snap = s("Snapchat", "https://web.snapchat.com", ["https://web.snapchat.com", "https://www.snapchat.com/web"], chrome: true)
        let school = s("Your school portal",
                       "https://yourschool.myschoolapp.com/app/student",
                       ["https://yourschool.myschoolapp.com"], owner: true)
        let vega = s("Vega", "https://vega.example.com", ["https://vega.example.com"], owner: true)
        let etrade = s("E*TRADE", "https://us.etrade.com/home", ["https://us.etrade.com", "https://www.etrade.com", "https://etrade.com"], owner: true)
        func plain(_ name: String, _ host: String) -> Site {
            s(name, "https://www.\(host)", ["https://www.\(host)", "https://\(host)"])
        }
        var m: [String: Site] = [
            "x": x, "x.com": x, "xcom": x, "twitter": x, "ex": x, "exit": x, "my x": x, "my twitter": x, "x feed": x, "my feed": x,
            "youtube": yt, "you tube": yt, "yt": yt,
            "youtube shorts": shorts, "shorts": shorts, "yt shorts": shorts, "youtubeshorts": shorts,
            "gmail": gmail, "my gmail": gmail, "email": gmail, "my email": gmail, "my inbox": gmail, "inbox": gmail, "mail": gmail,
            "instagram": insta, "insta": insta, "ig": insta,
            "snapchat": snap, "snap": snap,
            "school portal": school, "my school": school, "my school stuff": school, "school stuff": school,
            "the school portal": school, "my school portal": school,
            "vega": vega, "options bot": vega, "the options bot": vega, "my options bot": vega, "vega options": vega,
            "trading bot": vega, "the trading bot": vega,
            "etrade": etrade, "e trade": etrade, "my etrade": etrade, "my e trade": etrade, "e*trade": etrade,
        ]
        for (k, name, host) in [("netflix", "Netflix", "netflix.com"), ("reddit", "Reddit", "reddit.com"),
                                ("amazon", "Amazon", "amazon.com"), ("google", "Google", "google.com"),
                                ("github", "GitHub", "github.com"), ("tiktok", "TikTok", "tiktok.com"),
                                ("tik tok", "TikTok", "tiktok.com"), ("wikipedia", "Wikipedia", "wikipedia.org"),
                                ("twitch", "Twitch", "twitch.tv"), ("linkedin", "LinkedIn", "linkedin.com"),
                                ("espn", "ESPN", "espn.com"), ("facebook", "Facebook", "facebook.com"),
                                ("pinterest", "Pinterest", "pinterest.com"), ("chatgpt", "ChatGPT", "chatgpt.com"),
                                ("chat gpt", "ChatGPT", "chatgpt.com"), ("spotify", "Spotify", "open.spotify.com"),
                                ("hulu", "Hulu", "hulu.com"), ("disney plus", "Disney+", "disneyplus.com")] {
            m[k] = host.hasPrefix("open.") ? s(name, "https://\(host)", ["https://\(host)"]) : plain(name, host)
        }
        return m
    }()

    private static func site(_ key: String) -> Site? { sites[key] }

    /// Spoken names for apps whose real name differs.
    private static let appAliases: [String: String] = [
        "camera": "Photo Booth", "the camera": "Photo Booth", "my camera": "Photo Booth", "photobooth": "Photo Booth",
        "messages": "Messages", "my messages": "Messages", "texts": "Messages", "my texts": "Messages", "imessage": "Messages",
        "imessages": "Messages", "chrome": "Google Chrome", "google chrome": "Google Chrome",
        "settings": "System Settings", "system settings": "System Settings", "system preferences": "System Settings",
        "preferences": "System Settings", "calculator": "Calculator", "calc": "Calculator", "notes": "Notes",
        "my notes": "Notes", "apple music": "Music", "music": "Music", "terminal": "Terminal", "finder": "Finder",
        "calendar": "Calendar", "my calendar": "Calendar", "facetime": "FaceTime", "face time": "FaceTime",
        "maps": "Maps", "photos": "Photos", "my photos": "Photos", "app store": "App Store", "appstore": "App Store",
        "activity monitor": "Activity Monitor", "task manager": "Activity Monitor", "reminders": "Reminders",
        "my reminders": "Reminders", "contacts": "Contacts", "weather": "Weather", "clock": "Clock",
        "claude": "Claude", "claude app": "Claude", "text edit": "TextEdit", "textedit": "TextEdit", "preview": "Preview",
        "safari": "Safari", "quicktime": "QuickTime Player", "quick time": "QuickTime Player", "voice memos": "Voice Memos",
        "freeform": "Freeform", "books": "Books", "podcasts": "Podcasts", "tv": "TV", "apple tv": "TV",
        "find my": "Find My", "shortcuts": "Shortcuts", "home": "Home", "stocks app": "Stocks", "news": "News",
    ]
    /// Names that are app names but mean something else here (the brain decides).
    private static let notApps: Set<String> = ["home", "news", "stocks", "clock", "weather", "tv", "books", "preview", "mail"]

    /// An installed app by spoken name: an alias, or an app whose name matches exactly (letters and digits only).
    static func appNamed(_ spoken: String) -> (name: String, url: URL)? {
        let index = appIndex()
        if let real = appAliases[spoken] {
            return index[norm(real)].map { (real, $0) }
        }
        if notApps.contains(spoken) { return nil }
        let k = norm(spoken)
        guard k.count >= 2, let url = index[k] else { return nil }
        return (url.deletingPathExtension().lastPathComponent, url)
    }

    private static func norm(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    private static var cachedIndex: [String: URL] = [:]
    private static var indexedAt = Date.distantPast

    /// Installed apps (normalized name → bundle URL), re-read every 5 minutes.
    private static func appIndex() -> [String: URL] {
        if Date().timeIntervalSince(indexedAt) < 300, !cachedIndex.isEmpty { return cachedIndex }
        var m: [String: URL] = [:]
        let fm = FileManager.default
        let dirs = ["/System/Applications/Utilities", "/Applications/Utilities", "/System/Applications",
                    NSHomeDirectory() + "/Applications", "/Applications",
                    "/System/Volumes/Preboot/Cryptexes/App/System/Applications"]   // Safari lives here on new macOS
        for d in dirs {
            for f in (try? fm.contentsOfDirectory(atPath: d)) ?? [] where f.hasSuffix(".app") {
                let name = String(f.dropLast(4))
                if ["Ollie", "Ollie Local"].contains(name) { continue }
                m[norm(name)] = URL(fileURLWithPath: d + "/" + f)
            }
        }
        // Safari's real path differs between macOS versions; ask Launch Services for the ones that matter.
        for id in ["com.apple.Safari", "com.google.Chrome"] {
            if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                m[norm(u.deletingPathExtension().lastPathComponent)] = u
            }
        }
        cachedIndex = m
        indexedAt = Date()
        return m
    }

    // MARK: self-test (`Ollie --quick-test`: matching only, nothing is run)

    static func selfTest() -> Bool {
        let take: [(String, String)] = [
            ("Pull up X.", "opened https://x.com in Safari"), ("Pull-up X.", "opened https://x.com in Safari"),
            ("Ollie, pull up X.", "opened https://x.com in Safari"), ("Open X.", "opened https://x.com in Safari"),
            ("Open up X.", "opened https://x.com in Safari"), ("Open YouTube shorts.", "opened https://www.youtube.com/shorts in Safari"),
            ("Pull up my messages.", "opened Messages"), ("Pull up messages.", "opened Messages"),
            ("Open up camera.", "opened Photo Booth"), ("Pull up Chrome.", "opened Google Chrome"),
            ("Open YouTube in Chrome.", "opened https://www.youtube.com in Google Chrome"),
            ("Go ahead and open Safari please.", "opened Safari"), ("Go to YouTube.", "opened https://www.youtube.com in Safari"),
            ("Open Gmail.", "opened https://mail.google.com/mail/u/0/#inbox in Google Chrome"),
            ("Quit Chrome.", "quit Google Chrome"), ("Close Messages.", "quit Messages"), ("Close X.", "closed the X tabs"),
            ("Pause.", "pressed play/pause (pause)"), ("Pause it.", "pressed play/pause (pause)"), ("Volume up.", "volume up"),
            ("Turn it down.", "volume down"), ("Next song.", "pressed next track"),
            ("What time is it?", "told the time"), ("What day is it?", "told the date"),
            ("Open System Settings.", "opened System Settings"), ("Open calculator.", "opened Calculator"),
            ("Okay, also pull up the options bot.", "opened https://vega.example.com"),
            ("Pull up E-Trade.", "opened https://us.etrade.com/home"), ("Open E*TRADE.", "opened https://us.etrade.com/home"),
            ("Pull up YouTube. Yeah.", "opened https://www.youtube.com in Safari"), ("Hello, Pull Up X.", "opened https://x.com"),
            ("Pull up, exit.", "opened https://x.com in Safari"),
            ("Pull up X and full screen it.", "opened https://x.com in Safari, full screen"),
            ("Pull up camera, full screen.", "opened Photo Booth"), ("Pull up X fullscreen.", "opened https://x.com in Safari, full screen"),
            ("Full screen it.", "made "), ("Fullscreen.", "made "), ("Exit full screen.", "took "),
        ]
        let leave = ["Pull up X and make a post.", "Close it.", "Pull it up.", "Pull it back.", "Closex.",
                     "Open up camera and record me.", "Close everything.", "Fullscreen X.", "Pull up eggs.",
                     "Pull up the infidious dog.", "Open the to do list.", "Play the video.", "Start a timer for 5 minutes.",
                     "Close down.", "Open legs.", "Pull up X, find a post about skydive.", "Go to sleep.",
                     "Open my homework folder.", "Show me my grades.", "Send my dad a text.", "Open Ollie.",
                     "Full screen the video.", "Exit.", "Pull up a game for me to play.", "Pull up the zzqx game.",
                     "It's not full screen. Full screen it."]
        var ok = true
        // The stock windows' fast path (checked just before this one) leaves the user's own money to the brain.
        for (t, own) in [("How much did I make today?", true), ("What's my portfolio at?", true), ("How are my stocks doing?", true),
                         ("Am I up today?", true), ("How's my E*TRADE?", true), ("What's my balance?", true),
                         ("Apple stock.", false), ("How's the Dow doing?", false), ("Apple, Tesla and Nvidia stock.", false)] {
            let stock = Stocks.spoken(t.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces)))   // as Ollie.command does
            let pass = own ? stock == nil : stock != nil
            if !pass { ok = false }
            print(pass ? "ok  " : "FAIL", t, "→", stock.map { "stock window \($0.queries)" } ?? "brain (portfolio)")
        }
        for (t, want) in take {
            let got = match(t)?.log
            let pass = got.map { $0.hasPrefix(want) } ?? false
            if !pass { ok = false }
            print(pass ? "ok  " : "FAIL", t, "→", got ?? "nil", pass ? "" : "(want \(want))")
        }
        for t in leave {
            let got = match(t)?.log
            if got != nil { ok = false }
            print(got == nil ? "ok  " : "FAIL", t, "→", got ?? "brain")
        }
        print(ok ? "all passed" : "FAILED")
        return ok
    }

    // MARK: helpers

    private static func pick(_ lines: [String]) -> String { lines.randomElement()! }

    @discardableResult
    static func shell(_ exe: String, _ args: [String], timeout: TimeInterval = 4) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning, Date() < deadline { usleep(5_000) }
        if p.isRunning { p.terminate(); return nil }
        return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
