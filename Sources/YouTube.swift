import AppKit

/// "Play Roses by the Chainsmokers on YouTube" in one call (~1–3 s), instead of the brain opening a search page and
/// clicking a result (history.jsonl, Dec 15–18: ~30 such asks at 4–21 s each, and several ended on the search page:
/// "I didn't pick a video, so tap one", "I couldn't confirm it's playing").
///
/// YouTube's own results page is fetched (no API key; the first `videoRenderer`s in its `ytInitialData`), the best
/// video is opened in Safari (reusing an open YouTube tab; Chrome when asked), and the player is checked over
/// Accessibility: its button says "Pause (k)" while playing; a paused player's "Play (k)" is pressed once (AXPress,
/// no mouse). `GET /youtube?q=…` for the brain, and `spoken` for a bare "play <x> on YouTube" (no model turn).
enum YouTube {
    struct Video {
        let id: String, title: String, channel: String, length: String, views: String
        let live: Bool
        var seconds: Int {
            let p = length.split(separator: ":").compactMap { Int($0) }
            return p.reduce(0) { $0 * 60 + $1 }
        }
        var url: String { "https://www.youtube.com/watch?v=\(id)" }
        var line: String {
            [title, channel, live ? "LIVE" : length, views].filter { !$0.isEmpty }.joined(separator: " · ") + " · " + url
        }
    }

    enum Failure: LocalizedError {
        case network(String), nothing(String)
        var errorDescription: String? {
            switch self {
            case .network(let s): return "couldn't reach YouTube (\(s))"
            case .nothing(let q): return "YouTube found no videos for \"\(q)\""
            }
        }
    }

    // MARK: search

    static func search(_ q: String, timeout: TimeInterval = 6) throws -> [Video] {
        var c = URLComponents(string: "https://www.youtube.com/results")!
        c.queryItems = [URLQueryItem(name: "search_query", value: q)]
        var req = URLRequest(url: c.url!, timeoutInterval: timeout)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        req.setValue("SOCS=CAI", forHTTPHeaderField: "Cookie")   // skips the EU consent page
        var html: String?, err: String?
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { d, r, e in
            if let e { err = e.localizedDescription }
            else if let h = r as? HTTPURLResponse, h.statusCode != 200 { err = "HTTP \(h.statusCode)" }
            else if let d { html = String(decoding: d, as: UTF8.self) }
            sem.signal()
        }.resume()
        if sem.wait(timeout: .now() + timeout + 1) == .timedOut { throw Failure.network("timed out") }
        guard let html else { throw Failure.network(err ?? "no page") }
        let v = parse(html)
        if v.isEmpty { throw Failure.nothing(q) }
        return v
    }

    /// The videos in a results page, in YouTube's order (ads, shorts shelves and channels are other renderers).
    static func parse(_ html: String) -> [Video] {
        guard let a = html.range(of: "var ytInitialData = ") ?? html.range(of: "window[\"ytInitialData\"] = "),
              let b = html.range(of: ";</script>", range: a.upperBound..<html.endIndex),
              let obj = try? JSONSerialization.jsonObject(with: Data(html[a.upperBound..<b.lowerBound].utf8)) else { return [] }
        var out: [Video] = []
        func text(_ o: Any?) -> String {
            guard let d = o as? [String: Any] else { return "" }
            if let s = d["simpleText"] as? String { return s }
            return ((d["runs"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined()
        }
        func walk(_ o: Any) {
            guard out.count < 20 else { return }
            if let d = o as? [String: Any] {
                for (k, v) in d {
                    if k == "videoRenderer", let r = v as? [String: Any], let id = r["videoId"] as? String {
                        let badges = ((r["badges"] as? [[String: Any]]) ?? [])
                            .compactMap { (($0["metadataBadgeRenderer"] as? [String: Any])?["label"] as? String) }
                        let len = text(r["lengthText"])
                        out.append(Video(id: id, title: text(r["title"]), channel: text(r["ownerText"]), length: len,
                                         views: text(r["shortViewCountText"]).isEmpty ? text(r["viewCountText"]) : text(r["shortViewCountText"]),
                                         live: len.isEmpty && (badges.contains { $0.uppercased().contains("LIVE") } || text(r["viewCountText"]).contains("watching"))))
                    } else {
                        walk(v)
                    }
                }
            } else if let a = o as? [Any] {
                for x in a { walk(x) }
            }
        }
        walk(obj)
        // Dictionaries aren't ordered, but the results live in arrays, so a walk keeps their order.
        var seen = Set<String>()
        return out.filter { seen.insert($0.id).inserted }
    }

    /// Which result to play: the `n`th if given; "6 hour …" → the one closest to 6 hours; else YouTube's first.
    static func choose(_ v: [Video], query: String, n: Int? = nil) -> Video? {
        if let n, n >= 1, n <= v.count { return v[n - 1] }
        let w = query.lowercased().split(separator: " ").map(String.init)
        let numbers = ["one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "eight": 8, "ten": 10, "twelve": 12]
        if let i = w.firstIndex(where: { $0.hasPrefix("hour") }), i > 0,
           let h = Int(w[i - 1]) ?? numbers[w[i - 1]] {
            let want = h * 3600
            return v.filter { !$0.live }.min { abs($0.seconds - want) < abs($1.seconds - want) } ?? v.first
        }
        return v.first
    }

    // MARK: playing

    /// Opens `v` in the browser (a YouTube tab is reused), checks the player and returns what happened.
    /// `background`: Safari is hidden again once it plays (the music keeps going).
    static func play(_ v: Video, chrome: Bool = false, background: Bool = false, full: Bool = false) -> (ok: Bool, note: String) {
        let browser = chrome ? "Google Chrome" : "Safari"
        let running = NSWorkspace.shared.runningApplications.contains { $0.localizedName == browser }
        if !background { Wow.open(browser) }
        var how = "new tab"
        if running, let r = osa(reuseScript(browser: browser, url: v.url)), r.contains("reused") {
            how = "reused a YouTube tab"
        } else if running, osa(newTabScript(browser: browser, url: v.url)) != nil {
            how = "new tab"
        } else {
            _ = Quick.shell("/usr/bin/open", ["-a", browser, v.url])
            how = "opened \(browser)"
        }
        let app = waitForApp(browser)
        var state = checkPlayer(app, pressIfPaused: true)
        // An ad first: press its Skip button the moment it shows (Dec 18: "skip the ad, skip the ad" took 29 s and
        // ended with the tab closed; /click looked for "Skip Ad", YouTube's button says "Skip").
        if state == "ad playing first", let app {
            DispatchQueue.global(qos: .userInitiated).async { olog("youtube: ad → \(skipAd(app, wait: 45))") }
            state = "ad playing first (Ollie presses Skip as soon as YouTube allows)"
        }
        if full, let pid = app?.processIdentifier { _ = Quick.setFullScreen(true, pid: pid, wait: 3) }
        if background, let app {
            // Let a paused-by-policy start happen while it's visible, then tuck the browser away.
            if state == "not checked" { Thread.sleep(forTimeInterval: 1.5); state = checkPlayer(app, pressIfPaused: true) }
            DispatchQueue.main.async { app.hide() }
        }
        return (state != "paused", "in \(browser) (\(how)); player: \(state)\(background ? "; \(browser) hidden" : "")")
    }

    private static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static let prefixes = ["https://www.youtube.com", "https://youtube.com", "https://m.youtube.com", "https://music.youtube.com"]

    static func reuseScript(browser: String, url: String) -> String {
        let cond = prefixes.map { "u starts with \"\($0)\"" }.joined(separator: " or ")
        if browser == "Safari" {
            return """
            tell application "Safari"
              repeat with w in windows
                repeat with t in tabs of w
                  try
                    set u to URL of t
                    if \(cond) then
                      set URL of t to "\(esc(url))"
                      set current tab of w to t
                      set index of w to 1
                      activate
                      return "reused"
                    end if
                  end try
                end repeat
              end repeat
            end tell
            return "none"
            """
        }
        return """
        tell application "Google Chrome"
          repeat with w in windows
            set i to 0
            repeat with t in tabs of w
              set i to i + 1
              try
                set u to URL of t
                if \(cond) then
                  set URL of t to "\(esc(url))"
                  set active tab index of w to i
                  set index of w to 1
                  activate
                  return "reused"
                end if
              end try
            end repeat
          end repeat
        end tell
        return "none"
        """
    }

    static func newTabScript(browser: String, url: String) -> String {
        if browser == "Safari" {
            return """
            tell application "Safari"
              if (count of windows) = 0 then
                make new document with properties {URL:"\(esc(url))"}
              else
                tell front window to set current tab to (make new tab with properties {URL:"\(esc(url))"})
              end if
              activate
            end tell
            return "new"
            """
        }
        return """
        tell application "Google Chrome"
          if (count of windows) = 0 then make new window
          tell front window to make new tab with properties {URL:"\(esc(url))"}
          activate
        end tell
        return "new"
        """
    }

    private static func waitForApp(_ name: String) -> NSRunningApplication? {
        for _ in 0..<20 {
            if let a = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == name }) { return a }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return nil
    }

    /// "playing", "playing (after pressing play)", "ad playing", "paused", or "not checked" (no player found in time).
    static func checkPlayer(_ app: NSRunningApplication?, pressIfPaused: Bool, seconds: Double = 7) -> String {
        guard let app, AXIsProcessTrusted() else { return "not checked" }
        let ax = AXQ.app(app)
        let deadline = Date().addingTimeInterval(seconds)
        var pressed = false
        Thread.sleep(forTimeInterval: 0.8)   // the new page replaces the old one first
        while Date() < deadline {
            if let win = AXQ.contentWindow(ax) {
                let nodes = AXQ.walk(win, maxNodes: 2500, seconds: 1.2)
                let buttons = nodes.filter { $0.role == "AXButton" }
                let names = buttons.map { ($0.name + " " + $0.alt).lowercased() }
                let ad = names.contains { $0.hasPrefix("skip") || $0.contains("skip ad") }
                    || nodes.contains { $0.role == "AXStaticText" && ($0.value == "Sponsored" || $0.value.hasPrefix("Ad ·")) }
                if names.contains(where: { $0.hasPrefix("pause (k)") || $0.hasPrefix("pause keyboard shortcut") || $0.trimmed == "pause" }) {
                    return ad ? "ad playing first" : (pressed ? "playing (after pressing play)" : "playing")
                }
                if let play = buttons.first(where: { let n = ($0.name + " " + $0.alt).lowercased()
                    return n.hasPrefix("play (k)") || n.hasPrefix("play keyboard shortcut") || n.trimmed == "play" }) {
                    if pressIfPaused, !pressed { pressed = AXQ.press(play.el); Thread.sleep(forTimeInterval: 0.6); continue }
                    if Date().addingTimeInterval(1) >= deadline { return "paused" }
                }
            }
            Thread.sleep(forTimeInterval: 0.4)
        }
        return pressed ? "pressed play, not confirmed" : "not checked"
    }

    // MARK: ads

    private static func adState(_ nodes: [AXQ.Node]) -> (skip: AXQ.Node?, ad: Bool) {
        let buttons = nodes.filter { $0.role == "AXButton" }
        let skip = buttons.first { b in
            let n = AXQ.norm(b.name + " " + b.alt)
            return n == "skip" || n.hasPrefix("skip ad") || n.hasPrefix("skip ads") || n.hasPrefix("skip video") || n == "skip skip"
        }
        let ad = skip != nil || nodes.contains { n in
            n.role == "AXStaticText" && (n.value == "Sponsored" || n.value.hasPrefix("Ad ·") || n.value.hasPrefix("Ad 1 of")
                || n.value.hasPrefix("Ad 2 of") || n.value.lowercased().hasPrefix("video will play after ad"))
        }
        return (skip, ad)
    }

    /// Presses YouTube's Skip button in `app`'s front window as soon as it shows (within `wait` s), and checks the ad
    /// went. Accessibility only (no pointer, the browser can stay in the background or full screen).
    static func skipAd(_ app: NSRunningApplication, wait: Double = 20) -> String {
        guard AXIsProcessTrusted() else { return "error: Ollie needs Accessibility to press Skip" }
        let ax = AXQ.app(app)
        let deadline = Date().addingTimeInterval(wait)
        var sawAd = false, pressed = false
        while Date() < deadline {
            if let win = AXQ.contentWindow(ax) {
                let st = adState(AXQ.walk(win, maxNodes: 3000, seconds: 1.2))
                if st.ad { sawAd = true }
                if let b = st.skip, !pressed || Date() < deadline {
                    if AXQ.press(b.el) {
                        pressed = true
                        Thread.sleep(forTimeInterval: 0.9)
                        let after = AXQ.contentWindow(ax).map { adState(AXQ.walk($0, maxNodes: 3000, seconds: 1.2)) }
                        if after?.skip == nil { return after?.ad == true ? "skipped one ad; another ad is playing" : "skipped the ad" }
                        continue
                    }
                }
                if !st.ad { return sawAd ? (pressed ? "skipped the ad" : "the ad ended") : "no ad playing" }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return sawAd ? "the ad can't be skipped yet (no Skip button within \(Int(wait)) s); it plays to the end" : "no ad found"
    }

    /// The browser with YouTube to skip in: the front one if it's a browser, else Safari, else Chrome.
    static func youTubeBrowser(chrome: Bool? = nil) -> NSRunningApplication? {
        let names = chrome == true ? ["Google Chrome"] : chrome == false ? ["Safari"] : ["Safari", "Google Chrome"]
        let apps = NSWorkspace.shared.runningApplications
        if let f = NSWorkspace.shared.frontmostApplication, let n = f.localizedName, names.contains(n) { return f }
        for n in names { if let a = apps.first(where: { $0.localizedName == n }) { return a } }
        return nil
    }

    /// "skip the ad", "skip ads", "skip this ad", "skip the commercial" (Whisper: "skip the R").
    static func isSkipAd(_ text: String) -> Bool {
        let words = text.lowercased().split { !$0.isLetter }.map(String.init).filter { $0 != "ollie" }
        guard words.contains(where: { $0.hasPrefix("skip") }), words.count <= 12 else { return false }
        return words.contains { ["ad", "ads", "advert", "commercial", "commercials", "r"].contains($0) }
    }

    /// AppleScript with the output read while it runs (a long reply would fill the pipe and hang `Quick.shell`).
    static func osa(_ script: String, timeout: TimeInterval = 4) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        var data = Data()
        let reader = DispatchGroup()
        reader.enter()
        DispatchQueue.global().async { data = out.fileHandleForReading.readDataToEndOfFile(); reader.leave() }
        do { try p.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning, Date() < deadline { usleep(5_000) }
        if p.isRunning { p.terminate(); return nil }
        _ = reader.wait(timeout: .now() + 1)
        guard p.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: endpoint

    /// GET /youtube?q=<words>[&n=2][&list=1][&browser=chrome][&bg=1][&full=1] or ?id=<video id or URL>.
    /// GET /youtube?skip=1[&browser=chrome][&wait=20]: press the ad's Skip button in the YouTube tab (waits for it).
    static func http(_ q: [String: String]) -> (status: String, text: String) {
        let words = (q["q"] ?? q["search"] ?? "").trimmed
        let yes: (String) -> Bool = { ["1", "true", "yes"].contains(q[$0]?.lowercased() ?? "") }
        if yes("skip") {
            let b = (q["browser"] ?? "").lowercased()
            guard let app = youTubeBrowser(chrome: b.isEmpty ? nil : b.contains("chrome")) else {
                return ("404 Not Found", "error: no Safari or Chrome is open")
            }
            let r = skipAd(app, wait: min(60, max(1, q["wait"].flatMap(Double.init) ?? 20)))
            olog("youtube: skip in \(app.localizedName ?? "?") → \(r)")
            return ("200 OK", r + " (in \(app.localizedName ?? "the browser"))")
        }
        var video: Video?
        var others: [Video] = []
        if let raw = q["id"]?.trimmed, !raw.isEmpty {
            let id = videoID(raw) ?? raw
            video = Video(id: id, title: "video \(id)", channel: "", length: "", views: "", live: false)
        } else {
            guard !words.isEmpty else { return ("400 Bad Request", "error: give q=<what to play> (or id=<video id>)") }
            do {
                let all = try search(words)
                if yes("list") {
                    return ("200 OK", all.prefix(10).enumerated().map { "\($0.offset + 1). \($0.element.line)" }.joined(separator: "\n"))
                }
                video = choose(all, query: words, n: q["n"].flatMap { Int($0) })
                others = all.filter { $0.id != video?.id }
            } catch {
                return ("502 Bad Gateway", "error: \(error.localizedDescription)")
            }
        }
        guard let v = video else { return ("404 Not Found", "error: nothing to play") }
        let r = play(v, chrome: (q["browser"] ?? "").lowercased().contains("chrome"), background: yes("bg") || yes("background"),
                     full: yes("full"))
        olog("youtube: \(words.isEmpty ? v.id : words) → \(v.title) \(r.note)")
        var lines = ["\(r.ok ? "playing" : "opened (not playing yet)"): \(v.line)", r.note]
        if !others.isEmpty {
            lines.append("other results (n=2… to pick one):")
            lines += others.prefix(5).enumerated().map { "\($0.offset + 2). \($0.element.line)" }
        }
        return ("200 OK", lines.joined(separator: "\n"))
    }

    static func videoID(_ s: String) -> String? {
        if let c = URLComponents(string: s), let v = c.queryItems?.first(where: { $0.name == "v" })?.value { return v }
        if let r = s.range(of: "youtu.be/") { return String(s[r.upperBound...].prefix { $0 != "?" && $0 != "&" }) }
        if let r = s.range(of: "/shorts/") { return String(s[r.upperBound...].prefix { $0 != "?" && $0 != "/" }) }
        return nil
    }

    // MARK: spoken

    struct Ask: Equatable { var query: String; var background = false; var full = false; var chrome = false }

    private static let lead: Set<String> = ["ollie", "olly", "hey", "yo", "okay", "ok", "alright", "um", "uh", "so", "now",
                                            "just", "please", "and", "also", "then", "can", "could", "you", "go", "ahead"]
    private static let verbs: [[String]] = [["start", "playing"], ["put", "on"], ["throw", "on"], ["play"], ["blast"]]
    /// Words that point back at something ("play that again", "play it"): the brain knows what they mean.
    private static let pointing: Set<String> = ["it", "that", "this", "those", "again", "same", "next", "previous", "last",
                                                "something", "anything", "game", "games", "chess", "there", "here"]
    /// Without the word YouTube, the ask must name a kind of thing YouTube plays.
    private static let playable: Set<String> = ["music", "song", "songs", "video", "videos", "playlist", "mix", "beats", "noise",
                                                "noises", "sound", "sounds", "tunes", "remix", "album", "podcast", "lofi"]

    /// "Play Roses by the Chainsmokers on YouTube", "play some Christmas music", "on YouTube, play a Togi video in the
    /// background". Nil for anything else (it goes to the brain): other apps (Spotify, Apple Music), "and/then" asks,
    /// pointing words ("play that again").
    static func ask(_ text: String) -> Ask? {
        var w = text.lowercased().replacingOccurrences(of: "you tube", with: "youtube")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty }
        guard w.count >= 2, w.count <= 16 else { return nil }
        if w.contains(where: { ["spotify", "apple", "pandora", "soundcloud", "and", "then", "but", "netflix", "hulu"].contains($0) }) { return nil }
        var a = Ask(query: "")
        var saidYouTube = false
        func dropTail(_ t: [String]) -> Bool {
            if w.count > t.count, w.suffix(t.count).elementsEqual(t) { w.removeLast(t.count); return true }
            return false
        }
        func dropHead(_ t: [String]) -> Bool {
            if w.count > t.count, w.prefix(t.count).elementsEqual(t) { w.removeFirst(t.count); return true }
            return false
        }
        while let f = w.first, lead.contains(f), w.count > 1 { w.removeFirst() }
        for h in [["on", "youtube"], ["in", "youtube"], ["go", "to", "youtube"], ["youtube"]] where dropHead(h) { saidYouTube = true; break }
        while let f = w.first, lead.contains(f), w.count > 1 { w.removeFirst() }
        guard let v = verbs.first(where: { w.count > $0.count && w.prefix($0.count).elementsEqual($0) }) else { return nil }
        w.removeFirst(v.count)
        var changed = true
        while changed {
            changed = false
            for t in [["please"], ["for", "me"], ["now"], ["right", "now"], ["real", "quick"], ["bro"]] where dropTail(t) { changed = true }
            for t in [["in", "the", "background"], ["in", "background"], ["on", "the", "background"]] where dropTail(t) { a.background = true; changed = true }
            for t in [["full", "screen"], ["fullscreen"], ["in", "full", "screen"], ["and", "full", "screen", "it"]] where dropTail(t) { a.full = true; changed = true }
            for t in [["in", "chrome"], ["on", "chrome"], ["in", "google", "chrome"]] where dropTail(t) { a.chrome = true; changed = true }
            for t in [["in", "safari"], ["on", "safari"]] where dropTail(t) { changed = true }
            for t in [["on", "youtube"], ["in", "youtube"], ["from", "youtube"], ["off", "youtube"], ["youtube"]] where dropTail(t) { saidYouTube = true; changed = true }
            for t in [["on", "my", "computer"], ["on", "my", "mac"], ["on", "the", "mac"]] where dropTail(t) { changed = true }
        }
        for h in [["me", "some"], ["some"], ["me"]] where dropHead(h) { break }
        for h in [["a", "video", "of"], ["a", "video", "about"], ["a", "video", "with"], ["a", "video", "on"], ["an"], ["a"]] where dropHead(h) { break }
        guard !w.isEmpty, !w.contains(where: { pointing.contains($0) }), !w.contains("youtube") else { return nil }
        if !saidYouTube, !w.contains(where: { playable.contains($0) }), !w.contains("by") { return nil }
        if w.first == "the", w.count == 2, playable.contains(w[1]) { return nil }   // "play the video" = the one on screen
        // "music" or "a video" alone says nothing about what: the brain can pick (or ask the memory) better.
        if w.count == 1, ["music", "video", "song", "something", "videos", "songs"].contains(w[0]) { return nil }
        a.query = w.joined(separator: " ")
        return a
    }

    /// The no-model path, run like `Quick`'s actions (logged, passed to the brain as "[Done instantly …]").
    static func spoken(_ text: String) -> Quick.Action? {
        if isSkipAd(text), let app = youTubeBrowser() {
            return Quick.Action(reply: "Skipping it.", log: "pressed YouTube's Skip Ad in \(app.localizedName ?? "the browser")") { done in
                DispatchQueue.global(qos: .userInitiated).async {
                    let r = skipAd(app, wait: 15)
                    olog("youtube (spoken): skip → \(r)")
                    let alt: String? = r.hasPrefix("skipped") ? nil
                        : r.hasPrefix("the ad can't") ? "This ad can't be skipped yet." : r.hasPrefix("no ad") ? "No ad's playing." : nil
                    DispatchQueue.main.async { done(alt) }
                }
            }
        }
        guard let a = ask(text) else { return nil }
        let shown = a.query.split(separator: " ").count <= 7 ? a.query : "it"
        let reply = shown == "it" ? "Playing it." : "Playing \(shown)."
        let log = "played the top YouTube result for \"\(a.query)\" in \(a.chrome ? "Chrome" : "Safari")\(a.background ? ", then hid the browser" : "")\(a.full ? ", full screen" : "")"
        return Quick.Action(reply: reply, log: log) { done in
            DispatchQueue.global(qos: .userInitiated).async {
                var alt: String?
                do {
                    let all = try search(a.query)
                    if let v = choose(all, query: a.query) {
                        let r = play(v, chrome: a.chrome, background: a.background, full: a.full)
                        olog("youtube (spoken): \(a.query) → \(v.title) \(r.note)")
                        if !r.ok { alt = "It's up, but it's paused. Hit play." }
                    }
                } catch {
                    olog("youtube (spoken): \(error.localizedDescription)")
                    alt = "Couldn't reach YouTube."
                }
                DispatchQueue.main.async { done(alt) }
            }
        }
    }

    // MARK: test

    /// `Ollie --youtube-test [--online]`: the spoken matching (nothing is opened); --online also runs one real search.
    static func selfTest(online: Bool) -> Bool {
        let cases: [(String, Ask?)] = [
            ("Play Roses by the Chainsmokers on YouTube.", Ask(query: "roses by the chainsmokers")),
            ("Ollie, play some nighttime lo-fi music on YouTube.", Ask(query: "nighttime lo fi music")),
            ("Play Christmas music in YouTube.", Ask(query: "christmas music")),
            ("Play house music on YouTube.", Ask(query: "house music")),
            ("On YouTube, play a popular video by Togi.", Ask(query: "popular video by togi")),
            ("Play a video with loud barking noises.", Ask(query: "loud barking noises")),
            ("Play some chill nighttime tunes on YouTube in the background.", Ask(query: "chill nighttime tunes", background: true)),
            ("Play Epstein Funk on YouTube.", Ask(query: "epstein funk")),
            ("Play an interesting GTA video.", Ask(query: "interesting gta video")),
            ("Play Roses by the Chainsmokers in Chrome", Ask(query: "roses by the chainsmokers", chrome: true)),
            ("Play a six hour rain sounds video full screen", Ask(query: "six hour rain sounds video", full: true)),
            ("Play.", nil), ("Play the video.", nil), ("Um, play that house music again.", nil),
            ("Play the Togi video right there.", nil), ("Play chess with me", nil), ("Play some music", nil),
            ("Play Roses on Spotify", nil), ("Open up YouTube and play a Christmas song.", nil),
            ("Play the game", nil), ("Play Fortnite", nil), ("Pull up YouTube", nil),
            ("Close Gmail and play Roses on YouTube", nil),
        ]
        var ok = true
        for (text, want) in cases {
            let got = ask(text)
            if got != want { ok = false; print("FAIL  \(text) → \(String(describing: got)), wanted \(String(describing: want))") }
        }
        let picks = [Video(id: "a", title: "", channel: "", length: "3:10", views: "", live: false),
                     Video(id: "b", title: "", channel: "", length: "10:02:00", views: "", live: false),
                     Video(id: "c", title: "", channel: "", length: "6:12:40", views: "", live: false)]
        if choose(picks, query: "six hour rain sounds")?.id != "c" { ok = false; print("FAIL  six hour pick") }
        if choose(picks, query: "rain sounds")?.id != "a" { ok = false; print("FAIL  default pick") }
        if choose(picks, query: "x", n: 2)?.id != "b" { ok = false; print("FAIL  nth pick") }
        if videoID("https://www.youtube.com/watch?v=G5Mv2iV0wkU&t=3") != "G5Mv2iV0wkU" || videoID("https://youtu.be/abc?si=1") != "abc" {
            ok = false; print("FAIL  video id")
        }
        for (text, want) in [("Skip the ad.", true), ("Play and skip the ad. Skip the ad, skip the ad.", true), ("Skip ads", true),
                             ("Skip, click the skip the R button.", true), ("Ollie, skip this commercial", true),
                             ("Skip this song", false), ("Skip to the next one", false), ("Skip this song and add it to my playlist", false),
                             ("Add milk to my list", false)] where isSkipAd(text) != want {
            ok = false; print("FAIL  skip ad: \(text) → \(!want)")
        }
                print("youtube spoken: \(cases.count) cases \(ok ? "ok" : "with failures")")
        if online {
            let t0 = Date()
            do {
                let v = try search("roses chainsmokers")
                print(String(format: "online search: %d videos in %.2f s; first: %@", v.count, Date().timeIntervalSince(t0), v.first?.line ?? "-"))
                if v.count < 3 { ok = false }
            } catch { ok = false; print("FAIL  online search: \(error.localizedDescription)") }
        }
        return ok
    }
}
