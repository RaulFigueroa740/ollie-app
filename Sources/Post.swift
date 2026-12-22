// Post: put something on X (Twitter) in one call.
//
//   GET /post?site=x&text=<words>[&file=<path>…][&draft=1][&browser=Safari]     (or POST with the text as the body)
//
// It opens X's compose box with the words already in it, attaches the files through the file dialog
// (`FilePicker`), waits until the upload is done (the Post button turns on), presses Post and checks the box went
// away. `draft=1` stops just before Post. Everything is read and pressed over Accessibility, so the user's pointer
// never moves; the only keys sent are the ones inside the file dialog.
//
// By hand this took the brain a dozen steps of screenshots and guessed clicks, and usually died in the file dialog.
// The site's labels live in `Site`, so another site is one more entry.

import AppKit
import ApplicationServices

enum Poster {
    struct Site {
        let name: String
        let browser: String
        let compose: (String) -> URL?
        /// The button that opens the file dialog, as the page labels it.
        let media: [String]
        /// The button that publishes.
        let post: [String]
        /// Words on screen while a file is still going up.
        let uploading: [String]
        /// Words on screen once it's out.
        let sent: [String]
        let maxFiles: Int
        /// The box the words go in, and what shows in it once a file is attached.
        var box: [String] = ["Post text"]
        var attached: [String] = ["Remove", "Edit", "Alt", "Tag people", "media", "description"]
    }

    static let sites: [String: Site] = {
        let x = Site(
            name: "X", browser: "Safari",
            compose: { text in
                var c = URLComponents(string: "https://x.com/intent/post")
                c?.queryItems = [URLQueryItem(name: "text", value: text)]
                // URLComponents leaves "+" as is, which X reads as a space.
                let q = c?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
                c?.percentEncodedQuery = q
                return c?.url
            },
            media: ["Add photos or video", "Add media", "Media"],
            post: ["Post", "Post all", "Tweet"],
            uploading: ["Uploading", "Processing"],
            sent: ["Your post was sent", "Your Tweet was sent"],
            maxFiles: 4)
        return ["x": x, "twitter": x]
    }()

    static func http(_ path: String, _ body: Data) throws -> String {
        let q = ScreenServer.query(path)
        let key = (q["site"] ?? q["to"] ?? "x").lowercased().trimmed
        guard let site = sites[key] else {
            throw PlayError.msg("I can post to X by myself (site=x). For \(key): open its upload page and attach the file with /pick")
        }
        var text = String(decoding: body, as: UTF8.self).trimmed
        if text.isEmpty { text = (q["text"] ?? "").trimmed }
        let files = (ScreenServer.queryAll(path, "file") + ScreenServer.queryAll(path, "path")).map(FilePicker.expand)
        let draft = ["1", "true", "yes"].contains(q["draft"] ?? "")
        // Every journal is cut down to its best parts before it goes out (Dec 19, his ask), unless he wants it whole.
        if !["1", "true", "yes"].contains(q["full"] ?? ""), let raw = files.first(where: Journal.needsHighlights) {
            throw PlayError.msg("that journal isn't edited yet: run /journal?highlights=1&file=\(raw), keep only the " +
                                "interesting, cool lines with /journal?keep=…, then post the -highlights file " +
                                "(full=1 posts it uncut, only if he asks for the whole thing)")
        }
        return try post(site, text: text, files: files, draft: draft, browser: q["browser"] ?? site.browser)
    }

    static func post(_ site: Site, text: String, files: [String], draft: Bool, browser: String) throws -> String {
        guard AXIsProcessTrusted() else { throw PlayError.msg("Ollie needs Accessibility permission to post") }
        guard !text.isEmpty || !files.isEmpty else { throw PlayError.msg("nothing to post: add text=<words> and/or file=<path>") }
        guard files.count <= site.maxFiles else { throw PlayError.msg("\(site.name) takes \(site.maxFiles) files at most") }
        for f in files where !FileManager.default.fileExists(atPath: f) { throw PlayError.msg("file not found: \(f)") }
        guard let url = site.compose(text) else { throw PlayError.msg("couldn't build the compose link") }
        let started = Date()
        // Ollie's stop (or a brain relaunch) ends a post in progress: Dec 18, "No, don't post that." stopped the brain,
        // but this kept waiting on X for 5 more minutes and would have pressed Post had it not been a draft.
        let gen = Shot.waitGen
        func checkStopped() throws {
            if Shot.waitGen != gen {
                olog("post: stopped with the task; nothing was posted")
                throw PlayError.msg("cancelled: the task was stopped, so nothing was posted (the draft may still be open)")
            }
        }

        // 1. The compose box, in the browser, in front.
        guard let appURL = onMain({ browserURL(browser) }) else { throw PlayError.msg("\(browser) isn't installed") }
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: cfg) { _, _ in sem.signal() }
        }
        _ = sem.wait(timeout: .now() + 8)
        var run: NSRunningApplication?
        for _ in 0..<40 { run = try? AXQ.running(browser); if run != nil { break }; usleep(150_000) }
        guard let run else { throw PlayError.msg("\(browser) didn't open") }
        let app = AXQ.app(run)
        let appName = run.localizedName ?? browser

        func snapshot() -> [AXQ.Node] {
            guard let w = AXQ.contentWindow(app) else { return [] }
            return AXQ.walk(w, maxNodes: 9000, seconds: 3.5)
        }
        func texts(_ nodes: [AXQ.Node], containing words: [String]) -> String? {
            for n in nodes where n.role == "AXStaticText" || n.role == "AXHeading" || n.role == "AXGroup" || n.role == "AXProgressIndicator" {
                let s = n.name.isEmpty ? n.value : n.name
                guard !s.isEmpty, s.count < 160 else { continue }
                if words.contains(where: { s.localizedCaseInsensitiveContains($0) }) { return s }
            }
            return nil
        }
        /// The compose box's own part of the page: from its text box (or media button) to its Post button. The
        /// timeline behind it has posts with any words in them, and a Post button of its own in the sidebar.
        func composer(_ nodes: [AXQ.Node]) -> (part: ArraySlice<AXQ.Node>, post: AXQ.Node?) {
            let media = nodes.firstIndex { n in AXQ.pressable.contains(n.role) && site.media.contains { AXQ.norm($0) == AXQ.norm(n.name) } }
            let box = nodes.firstIndex { n in n.role == "AXTextArea" && site.box.contains { AXQ.norm($0) == AXQ.norm(n.name) } }
            let from = min(box ?? media ?? 0, media ?? 0)
            let after = media ?? from
            var end = nodes.count
            var post: AXQ.Node?
            if let p = AXQ.find(Array(nodes[after...]), site.post, roles: ["AXButton"]),
               let i = nodes[after...].firstIndex(where: { CFEqual($0.el, p.el) }) { post = p; end = i }
            return (nodes[from..<end], post)
        }
        /// Labels in the compose box that say a file is in it ("Remove media", "Edit media"…).
        func attachedMarks(_ part: ArraySlice<AXQ.Node>) -> Set<String> {
            var out = Set<String>()
            for n in part where n.role == "AXButton" || n.role == "AXLink" || n.role == "AXImage" {
                let label = n.name.isEmpty ? n.alt : n.name
                if !label.isEmpty, site.attached.contains(where: { label.localizedCaseInsensitiveContains($0) }) { out.insert(label) }
            }
            return out
        }

        /// The page shows nothing but the site's splash (X's logo on black): no text, links or buttons in the page.
        /// Dec 18: x.com sat on that screen in Safari and Chrome for minutes; the brain spent 2 minutes on screenshots.
        func splash(_ nodes: [AXQ.Node]) -> Bool {
            guard let i = nodes.firstIndex(where: { $0.role == "AXWebArea" }) else { return false }
            let d = nodes[i].depth
            var content = 0
            for n in nodes[(i + 1)...] {
                if n.depth <= d { break }
                if ["AXStaticText", "AXLink", "AXButton", "AXTextArea", "AXTextField"].contains(n.role) { content += 1 }
            }
            return content < 3
        }

        // 2. Wait for the box to load (its media button is the sign). Stuck on the splash: reload once.
        var nodes: [AXQ.Node] = []
        var mediaButton: AXQ.Node?
        var deadline = Date().addingTimeInterval(20)
        var reloaded = false
        while Date() < deadline {
            try checkStopped()
            nodes = snapshot()
            mediaButton = AXQ.find(nodes, site.media)
            if mediaButton != nil { break }
            if !reloaded, Date().timeIntervalSince(started) > 9, splash(nodes) {
                reloaded = true
                // The browser's own Reload button, over Accessibility (no keys, no pointer); else open the link again.
                if let r = nodes.first(where: { $0.role == "AXButton" && AXQ.norm($0.name + " " + $0.alt).contains("reload") }),
                   AXQ.press(r.el) {
                    olog("post: \(site.name) stuck on its loading screen; pressed Reload")
                } else {
                    olog("post: \(site.name) stuck on its loading screen; opening it again")
                    DispatchQueue.main.async {
                        let cfg = NSWorkspace.OpenConfiguration()
                        cfg.activates = true
                        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: cfg)
                    }
                }
                deadline = Date().addingTimeInterval(14)
            }
            usleep(400_000)
        }
        guard mediaButton != nil else {
            let signIn = nodes.contains { AXQ.norm($0.name).contains("sign in") || AXQ.norm($0.name).contains("log in") }
            if !signIn, splash(nodes) {
                throw PlayError.msg("\(site.name) is stuck on its own loading screen (just its logo) in \(appName), even after " +
                    "a reload: the site isn't loading right now, not something Ollie can fix. Nothing was posted. Try " +
                    "browser=\(appName == "Safari" ? "Google Chrome" : "Safari") once; if that's stuck too, tell the user X " +
                    "is down and to try later")
            }
            let seen = AXQ.names(nodes)
            throw PlayError.msg(signIn ? "\(site.name) wants a sign-in in \(appName) first"
                : "\(site.name)'s compose box didn't load in \(appName)" + (seen.isEmpty ? "" : ". I can see: \(seen)"))
        }
        usleep(400_000)
        let before = composer(snapshot()).part
        let marksBefore = attachedMarks(before)
        let sizeBefore = before.count

        // 3. Attach the files (one dialog for all of them). If the dialog won't take them, paste them into the box.
        if !files.isEmpty {
            do {
                _ = try FilePicker.pick(app: appName, files: files, click: mediaButton!.name, timeout: 8)
            } catch {
                olog("post: the file dialog failed (\(error.localizedDescription)); pasting the file instead")
                let box = snapshot().first { n in n.role == "AXTextArea" && site.box.contains { AXQ.norm($0) == AXQ.norm(n.name) } }
                guard let box, RealInput.front(pid: run.processIdentifier) else { throw error }
                var ok = CharacterSet.alphanumerics; ok.insert(charactersIn: "/-._~")
                for f in files {
                    _ = try FilePicker.copy(path: "/copy?file=" + (f.addingPercentEncoding(withAllowedCharacters: ok) ?? f), body: Data())
                    AXUIElementSetAttributeValue(box.el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                    usleep(250_000)
                    let front = onMain { NSWorkspace.shared.frontmostApplication?.processIdentifier }
                    guard front == run.processIdentifier else { throw PlayError.msg("\(appName) lost focus while I was attaching the file; the draft is open") }
                    _ = RealInput.combo("cmd+v")
                    usleep(1_200_000)
                }
            }
        }

        // 4. Wait until the file shows in the box, Post is on and nothing is still uploading. Videos take a while.
        let waitStart = Date()
        deadline = Date().addingTimeInterval(files.isEmpty ? 15 : 300)
        var postButton: AXQ.Node?
        var lastState = ""
        var lastLogged = Date()
        var sawFile = files.isEmpty
        var noButtonSince: Date?
        while true {
            usleep(files.isEmpty ? 300_000 : 700_000)
            try checkStopped()
            if !files.isEmpty, case .open = FilePicker.panelState(app) {
                throw PlayError.msg("a file dialog is still open in \(appName), so the file isn't attached. Close it and try again; the draft is open")
            }
            nodes = snapshot()
            let c = composer(nodes)
            postButton = c.post
            let busy = texts(Array(c.part), containing: site.uploading)
            let marks = attachedMarks(c.part).subtracting(marksBefore)
            if !marks.isEmpty, !sawFile { sawFile = true; olog("post: \(site.name) shows the file (\(marks.sorted().joined(separator: ", ")))") }
            if busy != nil || c.part.count >= sizeBefore + 2 { sawFile = true }   // an attached file adds its picture and buttons
            if let p = postButton, p.enabled, busy == nil, sawFile { break }
            lastState = busy ?? (postButton == nil ? "no Post button in view" : !sawFile ? "the file isn't showing in the box" : "Post is still off")
            // The compose box went away (closed, tab gone): it won't come back by waiting. Dec 18 waited 3+ minutes.
            if postButton == nil, AXQ.find(nodes, site.media) == nil {
                if noButtonSince == nil { noButtonSince = Date() }
                if Date().timeIntervalSince(noButtonSince!) > 12 {
                    throw PlayError.msg("\(site.name)'s compose box is gone (closed or its tab moved), so nothing was posted")
                }
            } else { noButtonSince = nil }
            if Date().timeIntervalSince(lastLogged) > 10 { lastLogged = Date(); olog("post: waiting on \(site.name) (\(lastState))") }
            // The dialog took the file but the page never showed it: don't sit here for five minutes.
            if !sawFile, Date().timeIntervalSince(waitStart) > 20 {
                throw PlayError.msg("the file never showed up in \(site.name)'s compose box. The draft is still open in \(appName); attach it with /pick and try again")
            }
            if Date() > deadline {
                let alert = texts(nodes, containing: ["went wrong", "too large", "not supported", "can't be", "cannot", "try again", "limit"])
                throw PlayError.msg("\(site.name) never got ready to post (\(alert ?? lastState))" +
                    (text.count > 280 ? ". The text is \(text.count) characters; the limit is 280" : "") + ". The draft is still open in \(appName)")
            }
        }
        let what = files.isEmpty ? "text" : (files.count == 1 ? (files[0] as NSString).lastPathComponent : "\(files.count) files")
        if draft {
            olog("post: \(site.name) draft ready (\(what))")
            return "draft ready on \(site.name) with \(what) attached; not posted (it's open in \(appName))"
        }

        // 5. Post, then make sure the box went away.
        try checkStopped()
        guard let postButton, AXQ.press(postButton.el) else { throw PlayError.msg("couldn't press Post on \(site.name); the draft is open in \(appName)") }
        deadline = Date().addingTimeInterval(25)
        while Date() < deadline {
            usleep(600_000)
            nodes = snapshot()
            if texts(nodes, containing: site.sent) != nil || AXQ.find(nodes, site.media) == nil {
                let secs = Int(Date().timeIntervalSince(started).rounded())
                Wow.sent()
                olog("post: \(site.name) posted (\(what)) in \(secs) s")
                return "posted to \(site.name)" + (files.isEmpty ? "" : " with \(what)") + " in \(secs) s"
            }
            if let alert = texts(nodes, containing: ["went wrong", "already said that", "try again", "over the daily limit"]) {
                throw PlayError.msg("\(site.name) refused the post: \(alert)")
            }
        }
        throw PlayError.msg("pressed Post, but \(site.name)'s compose box is still open; check \(appName)")
    }

    private static func browserURL(_ name: String) -> URL? {
        let ids = ["safari": "com.apple.Safari", "chrome": "com.google.Chrome", "googlechrome": "com.google.Chrome",
                   "brave": "com.brave.Browser", "edge": "com.microsoft.edgemac", "arc": "company.thebrowser.Browser"]
        let key = name.lowercased().filter { $0.isLetter }
        if let id = ids[key], let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { return u }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari")
    }
}
