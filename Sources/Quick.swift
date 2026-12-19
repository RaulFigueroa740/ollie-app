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
    // "closed" = Whisper's usual spelling of a quick "close" ("Closed notes." went to the brain, 2.8 s).
    private static let closeVerbs: [[String]] = [["close", "out"], ["close"], ["closed"], ["quit"], ["exit"], ["kill"], ["shut", "down"]]

    /// The last app or site the quick path opened, for "close it" / "close that" right after (a model turn took
    /// 2–6 s for it, often with a sleep + pgrep check after). Forgotten after 3 minutes or once the brain gets an ask
    /// (`forgetOpened`), since "it" may then mean what the brain did. Main thread only.
    private static var lastOpened: (app: (name: String, url: URL)?, site: Site?, at: Date)?
    static func forgetOpened() { lastOpened = nil }
    private static func remember(app: (name: String, url: URL)? = nil, site: Site? = nil) {
        DispatchQueue.main.async { lastOpened = (app, site, Date()) }
    }

    /// What `text` asks for, if it's one of the instant actions. Nil = give it to the brain.
    static func match(_ text: String) -> Action? {
        var w = words(text)
        // "go ahead and open X" → "open X" ("go to X" keeps its "go")
        while w.count > 1, let f = w.first, leadFiller.contains(f) || (f == "go" && w[1] != "to") { w.removeFirst() }
        guard !w.isEmpty, w.count <= 9 else { return nil }
        let s = w.joined(separator: " ")
        // "Start the journal" is Ollie's daily X journal (the brain's /journal), not Apple's Journal app: Dec 18 it
        // opened the app. Only "journal app" / "the Journal app" means Apple's.
        if w.contains("journal") || w.contains("journaling"), !s.contains("journal app") { return nil }

        if let a = clockAnswer(s) { return a }
        if let a = mediaAction(s) { return a }
        if let a = fullScreenAction(s) { return a }
        if let a = moveAction(w) { return a }
        // "Put the drift game on my screen" (a model turn each time, 2–5 s)
        if w.first == "put", var rest = Optional(Array(w.dropFirst())), dropScreenTail(&rest) {
            trimTail(&rest)
            return gameAction(rest)
        }

        for v in closeVerbs where w.starts(with: v) {
            var rest = Array(w.dropFirst(v.count))
            trimTail(&rest)
            // "Closed it (up)." is the user telling Ollie, not asking (memory.md): only "closed <name>" is an ask.
            if v == ["closed"], let f = rest.first, ["it", "that", "this", "them"].contains(f) { return nil }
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
            // "pull up Notes on my monitor": open it, then move its window to that screen
            let display = displayTail(&rest)
            trimTail(&rest)
            if let a = openAction(rest, fullScreen: full, display: display) { return a }
            if full || display != nil { return nil }
            _ = dropScreenTail(&rest)
            return gameAction(rest)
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

    private static func openAction(_ raw: [String], fullScreen: Bool = false, display: Display? = nil) -> Action? {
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
        if browser == nil, let app = appNamed(key) ?? appNamed(flat) { return openApp(app, fullScreen: fullScreen, display: display) }
        if let site = site(key) ?? site(flat) {
            if site.ownerOnly && !AgentBridge.isOwner { return nil }
            let inChrome = browser.map { $0 == "chrome" } ?? site.chrome
            return openSite(site, chrome: inChrome, fullScreen: fullScreen, display: display)
        }
        return nil
    }

    private static func openApp(_ app: (name: String, url: URL), fullScreen: Bool = false, display: Display? = nil) -> Action {
        let name = app.name
        let running = NSWorkspace.shared.runningApplications.contains { $0.bundleURL == app.url }
        let reply = display.map { "\(name)'s up on \($0.spoken)." }
            ?? (fullScreen ? pick(["\(name)'s up, full screen.", "\(name), full screen."])
                           : pick(["\(name)'s up.", "Here's \(name).", "\(name), up front.", "\(name)'s open."]))
        return Action(reply: reply,
                      log: "opened \(name)\(running ? " (brought it to the front)" : "")\(display.map { " on \($0.spoken)" } ?? "")\(fullScreen ? ", full screen" : "")") { done in
            remember(app: app)
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: app.url, configuration: cfg) { opened, err in
                if err == nil, let display {
                    let moved = moveWindow(pid: opened?.processIdentifier, to: display, wait: 4)
                    let full = !fullScreen || setFullScreen(true, pid: opened?.processIdentifier, wait: 2)
                    DispatchQueue.main.async { done(moved == nil ? (full ? nil : "\(name)'s on \(display.spoken), but it wouldn't go full screen.") : "\(name)'s up, but \(moved!)") }
                    return
                }
                if err == nil, fullScreen {
                    let ok = setFullScreen(true, pid: opened?.processIdentifier, wait: 4)
                    DispatchQueue.main.async { done(ok ? nil : "\(name)'s up, but it wouldn't go full screen.") }
                    return
                }
                DispatchQueue.main.async { done(err.map { _ in "Couldn't open \(name)." }) }
            }
        }
    }

    private static func openSite(_ site: Site, chrome: Bool, fullScreen: Bool = false, display: Display? = nil) -> Action {
        let browser = chrome ? "Google Chrome" : "Safari"
        let reply = display.map { "\(site.name)'s up on \($0.spoken)." }
            ?? (fullScreen ? pick(["\(site.name)'s up, full screen.", "\(site.name), full screen."])
                           : pick(["\(site.name)'s up.", "Here's \(site.name).", "\(site.name), right there.", "\(site.name)'s open."]))
        return Action(reply: reply, log: "opened \(site.url) in \(browser)\(display.map { " on \($0.spoken)" } ?? "")\(fullScreen ? ", full screen" : "")") { done in
            remember(site: site)
            DispatchQueue.global(qos: .userInitiated).async {
                // Reuse an open tab for it (the user wants tidy tabs), else a new tab.
                let found = focusTab(browser: browser, prefixes: site.prefixes)
                if !found { _ = shell("/usr/bin/open", ["-a", browser, site.url]) }
                var alt: String?
                let pid = NSWorkspace.shared.runningApplications.first { $0.localizedName == browser }?.processIdentifier
                if let display, let why = moveWindow(pid: pid, to: display, wait: 4) { alt = "\(site.name)'s up, but \(why)" }
                if fullScreen {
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
        guard raw.count <= 5 else { return nil }
        let skip: Set<String> = ["game", "the", "my", "a", "that", "this", "little", "new", "one"]
        // Without "game", a game is still meant when its name is said with a noun like "car" ("pull up the little
        // drifting car" went to the brain four times): the other words must all be in one game's file name.
        let saysGame = raw.contains("game")
        let nouns: Set<String> = ["car", "racer", "runner", "thing"]
        let want = raw.filter { !skip.contains($0) && (saysGame || !nouns.contains($0)) }
        guard saysGame || (!want.isEmpty && raw.contains(where: nouns.contains) && want.allSatisfy { $0.count >= 4 }) else { return nil }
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

    // MARK: which screen

    /// The two screens people name: the plugged-in monitor and the MacBook's own. "Pull up Notes on my monitor",
    /// "on the monitor", "my main screen, not the monitor" each took the brain 2 steps, 4–7 s (Dec 18, a new monitor).
    enum Display {
        case external, builtin
        var spoken: String { self == .external ? "your monitor" : "your MacBook screen" }
    }

    private static let externalWords: [[String]] = [
        ["on", "my", "monitor"], ["on", "the", "monitor"], ["on", "my", "other", "screen"], ["on", "the", "other", "screen"],
        ["on", "my", "right", "monitor"], ["on", "the", "right", "monitor"], ["on", "my", "left", "monitor"],
        ["on", "the", "left", "monitor"], ["on", "my", "external", "monitor"], ["on", "the", "external", "monitor"],
        ["on", "my", "second", "screen"], ["on", "the", "second", "screen"], ["on", "the", "big", "screen"],
        ["on", "my", "big", "screen"], ["on", "monitor"], ["to", "my", "monitor"], ["to", "the", "monitor"],
        ["to", "the", "other", "screen"], ["to", "my", "other", "screen"], ["onto", "my", "monitor"], ["onto", "the", "monitor"],
    ]
    private static let builtinWords: [[String]] = [
        ["on", "my", "main", "screen"], ["on", "the", "main", "screen"], ["on", "my", "laptop"], ["on", "my", "laptop", "screen"],
        ["on", "the", "laptop", "screen"], ["on", "my", "macbook"], ["on", "my", "macbook", "screen"], ["on", "the", "macbook", "screen"],
        ["on", "my", "computer", "screen"], ["to", "my", "main", "screen"], ["to", "the", "main", "screen"], ["to", "my", "laptop"],
        ["to", "my", "macbook"], ["back", "to", "my", "laptop"], ["back", "to", "my", "main", "screen"], ["back", "on", "my", "laptop"],
    ]

    /// Take "on my monitor" (etc.) off the end of `w`, if it's there. "not the monitor" after a main-screen tail is
    /// dropped first ("my main screen, not the monitor").
    private static func displayTail(_ w: inout [String]) -> Display? {
        if w.count > 3, w.suffix(3).elementsEqual(["not", "the", "monitor"]) { w.removeLast(3) }
        for (list, d) in [(externalWords, Display.external), (builtinWords, .builtin)] {
            for t in list.sorted(by: { $0.count > $1.count }) where w.count > t.count && w.suffix(t.count).elementsEqual(t) {
                w.removeLast(t.count)
                return d
            }
        }
        return nil
    }

    /// Take "on my screen" / "on the screen" off the end (for games put on screen).
    private static func dropScreenTail(_ w: inout [String]) -> Bool {
        for t in [["on", "my", "screen"], ["on", "the", "screen"], ["on", "screen"], ["on", "my", "desktop"]]
        where w.count > t.count && w.suffix(t.count).elementsEqual(t) {
            w.removeLast(t.count)
            return true
        }
        return false
    }

    /// "On the monitor", "move it to my monitor", "my main screen": the front app's window goes to that screen.
    private static func moveAction(_ w: [String]) -> Action? {
        var rest = w
        while let f = rest.first, ["move", "put", "throw", "send", "it", "that", "this", "no", "not", "i", "want", "the",
                                    "window", "screen", "app"].contains(f), rest.count > 1 { rest.removeFirst() }
        if rest.count > 2, rest.suffix(3).elementsEqual(["not", "the", "monitor"]) { rest.removeLast(3) }
        let s = rest.joined(separator: " ")
        let d: Display?
        if externalWords.contains(where: { $0.joined(separator: " ") == s }) || ["monitor", "my monitor", "the monitor"].contains(s) { d = .external }
        else if builtinWords.contains(where: { $0.joined(separator: " ") == s })
                    || ["main screen", "my main screen", "the main screen", "my laptop", "my laptop screen", "my macbook"].contains(s) { d = .builtin }
        else { d = nil }
        guard let d else { return nil }
        let name = NSWorkspace.shared.frontmostApplication?.localizedName ?? "It"
        return Action(reply: "\(name)'s on \(d.spoken).", log: "moved \(name)'s window to \(d.spoken)") { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let why = moveWindow(pid: nil, to: d, wait: 1)
                DispatchQueue.main.async { done(why.map { "Couldn't move it: \($0)" }) }
            }
        }
    }

    /// The screen's usable area in Accessibility coordinates (top-left origin of the main screen, y down).
    static func screenRect(_ d: Display) -> CGRect? {
        let screens = NSScreen.screens
        guard let main = screens.first else { return nil }
        func builtin(_ s: NSScreen) -> Bool {
            guard let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return CGDisplayIsBuiltin(CGDirectDisplayID(id.uint32Value)) != 0
        }
        guard let target = d == .external ? screens.first(where: { !builtin($0) }) : (screens.first(where: builtin) ?? main) else { return nil }
        let v = target.visibleFrame
        return CGRect(x: v.minX, y: main.frame.maxY - v.maxY, width: v.width, height: v.height)
    }

    /// Move an app's focused window (`pid` nil = the front app) onto that screen, shrunk to fit if it's bigger.
    /// Waits up to `wait` s for a window. Nil when done, else why not (spoken after "but"). Call off the main thread.
    static func moveWindow(pid: pid_t?, to d: Display, wait: TimeInterval) -> String? {
        guard let r = screenRect(d) else { return d == .external ? "there's no monitor plugged in." : "I couldn't find that screen." }
        if d == .external, NSScreen.screens.count < 2 { return "there's no monitor plugged in." }
        let deadline = Date().addingTimeInterval(wait)
        repeat {
            if let p = pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier {
                let app = AXUIElementCreateApplication(p)
                AXUIElementSetMessagingTimeout(app, 1)
                var win: CFTypeRef?
                for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] where win == nil {
                    AXUIElementCopyAttributeValue(app, attr as CFString, &win)
                }
                if let w = win, CFGetTypeID(w) == AXUIElementGetTypeID() {
                    let el = w as! AXUIElement
                    var fs: CFTypeRef?
                    AXUIElementCopyAttributeValue(el, "AXFullScreen" as CFString, &fs)
                    if (fs as? Bool) == true {   // a full-screen window can't be moved: out of full screen first
                        AXUIElementSetAttributeValue(el, "AXFullScreen" as CFString, kCFBooleanFalse)
                        usleep(900_000)
                    }
                    var sizeRef: CFTypeRef?
                    var size = CGSize(width: 900, height: 700)
                    if AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success, let sr = sizeRef {
                        AXValueGetValue(sr as! AXValue, .cgSize, &size)
                    }
                    var fit = CGSize(width: min(size.width, r.width), height: min(size.height, r.height))
                    var origin = CGPoint(x: r.minX + (r.width - fit.width) / 2, y: r.minY + (r.height - fit.height) / 2)
                    if let pos = AXValueCreate(.cgPoint, &origin), AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, pos) == .success {
                        if fit != size, let sz = AXValueCreate(.cgSize, &fit) { AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, sz) }
                        NSRunningApplication(processIdentifier: p)?.activate()
                        return nil
                    }
                }
            }
            usleep(150_000)
        } while Date() < deadline
        return "its window wouldn't move."
    }

    // MARK: closing

    private static func closeAction(_ w: [String]) -> Action? {
        guard !w.isEmpty, w.count <= 4 else { return nil }
        let key = w.joined(separator: " ")
        if ["it", "that", "this", "that tab", "this tab", "it out", "that out", "this one", "that one"].contains(key) {
            return closeLastOpened()
        }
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

    /// "Close it" right after the quick path opened something: that app (quit) or site (its tabs).
    private static func closeLastOpened() -> Action? {
        guard let last = lastOpened, Date().timeIntervalSince(last.at) < 180 else { return nil }
        if let app = last.app {
            let k = norm(app.name)
            return closeAction([k]) ?? closeAction(app.name.lowercased().split(separator: " ").map(String.init))
        }
        if let site = last.site {
            // Just the tab Ollie brought up (memory.md: "don't touch earlier tabs"), else its tabs.
            return Action(reply: pick(["Closed \(site.name).", "\(site.name)'s closed."]),
                          log: "closed the \(site.name) tabs") { done in
                DispatchQueue.global(qos: .userInitiated).async {
                    let n = closeFrontTab(prefixes: site.prefixes) ? 1 : closeTabs(prefixes: site.prefixes)
                    DispatchQueue.main.async { done(n == 0 ? "\(site.name) wasn't open." : nil) }
                }
            }
        }
        return nil
    }

    /// Close the front browser window's current tab if it's on one of `prefixes`. False if it isn't (or no browser is in front).
    private static func closeFrontTab(prefixes: [String]) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication?.localizedName, ["Safari", "Google Chrome"].contains(front) else { return false }
        let cond = prefixes.map { "u starts with \"\($0)\"" }.joined(separator: " or ")
        let tab = front == "Safari" ? "current tab of front window" : "active tab of front window"
        let script = """
        tell application "\(front)"
          set u to URL of \(tab)
          if \(cond) then
            close \(tab)
            return "closed"
          end if
        end tell
        return "no"
        """
        return shell("/usr/bin/osascript", ["-e", script], timeout: 2.5)?.contains("closed") == true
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
                                  "pause the song", "pause video", "pause this",
                                  // Dec 18: "Stop the music." from bed was taken as "stop Ollie's task" and the music played on
                                  "stop the music", "stop music", "stop the song", "stop the video", "stop the youtube",
                                  "stop this song", "stop this video", "turn off the music", "turn the music off",
                                  "turn off music", "turn music off", "turn off the video", "shut off the music", "kill the music",
                                  "pause the youtube", "pause youtube", "stop youtube"]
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
            ("Stop the music.", "pressed play/pause (pause)"), ("Turn off the music.", "pressed play/pause (pause)"),
            ("Stop the video.", "pressed play/pause (pause)"),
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
            // Dec 18 speed audit (from history.jsonl: each went to the brain at 2–7 s)
            ("Closed notes.", "quit Notes"), ("Pull up Notes on my monitor.", "opened Notes"),
            ("Pull up messages on the monitor.", "opened Messages"), ("Alright, pull up YouTube on my right monitor.", "opened https://www.youtube.com in Safari on your monitor"),
            ("Pull up camera on my main screen.", "opened Photo Booth"), ("On the monitor.", "moved "),
            ("My main screen, not the monitor.", "moved "), ("Move it to my monitor.", "moved "), ("Put it on the monitor.", "moved "),
            ("Pull up the little drifting car.", "put the game drift-core"), ("Put the drift game on my screen.", "put the game drift-core"),
            ("Okay, put the little drifting car on my screen.", "put the game drift-core"), ("Pull up the drifting game.", "put the game drift-core"),
        ]
        let leave = ["Pull up X and make a post.", "Close it.", "Pull it up.", "Pull it back.", "Closex.",
                     "Open up camera and record me.", "Close everything.", "Fullscreen X.", "Pull up eggs.",
                     "Pull up the infidious dog.", "Open the to do list.", "Play the video.", "Start a timer for 5 minutes.",
                     "Close down.", "Open legs.", "Pull up X, find a post about skydive.", "Go to sleep.",
                     "Open my homework folder.", "Show me my grades.", "Send my dad a text.", "Open Ollie.",
                     "Full screen the video.", "Exit.", "Pull up a game for me to play.", "Pull up the zzqx game.",
                     "It's not full screen. Full screen it.", "Pull up car.", "Pull up the red car.", "Closed, the tone tabs are gone and only your X tab is left.",
                     "I closed YouTube in my monitor.", "Put it on my screen.", "Pull up X on my monitor and make a post.", "The monitor is broken."]
        var ok = true
        // "Close it" / "close that" right after a quick open closes that; with nothing opened by the quick path, the brain.
        let notes = appNamed("notes")!
        lastOpened = (notes, nil, Date())
        for (t, want) in [("Close it.", "quit Notes"), ("Alright, close that.", "quit Notes"), ("Close this one.", "quit Notes")] {
            let got = match(t)?.log
            let pass = got.map { $0.hasPrefix(want) } ?? false
            if !pass { ok = false }
            print(pass ? "ok  " : "FAIL", t, "(after opening Notes) →", got ?? "nil")
        }
        if match("Closed it up.") != nil || match("Closed it.") != nil { ok = false; print("FAIL Closed it. is a statement") } else { print("ok   Closed it. / Closed it up. (after opening Notes) → brain") }
        lastOpened = (nil, sites["x"], Date())
        if match("Close that.")?.log != "closed the X tabs" { ok = false; print("FAIL Close that. (after X)") } else { print("ok   Close that. (after opening X) → closed the X tabs") }
        lastOpened = (notes, nil, Date().addingTimeInterval(-200))
        if match("Close it.") != nil { ok = false; print("FAIL Close it. (3+ min later) should go to the brain") } else { print("ok   Close it. (3+ min later) → brain") }
        lastOpened = nil
        print("screens:", NSScreen.screens.count, "external", screenRect(.external).map { "\($0)" } ?? "none", "builtin", screenRect(.builtin).map { "\($0)" } ?? "none")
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
