import AppKit

/// Page loads seen over Accessibility, so clicks and opens return the moment the next page is really there.
///
/// Why (Dec 18 speed audit): the brain opened pages with `set URL …; curl /wait?app=Safari&timeout=15`, and /wait
/// waits for the window's pixels to change: a page that loaded before /wait's first look (example.com, Wikipedia) never
/// "changed", so every such open took the full 15 s. Clicking a link + /wait took 8.6 s. The browser already knows: the
/// web area (WebKit and Chromium) has `AXURL`, `AXLoaded` and `AXLoadingProgress`.
enum WebLoad {
    struct State: Equatable {
        var url = ""
        var title = ""
        var loaded = true
        var progress = 1.0
        var done: Bool { loaded && progress >= 0.999 }
    }

    static let browserNames: Set<String> = ["safari", "google chrome", "arc", "microsoft edge", "brave browser",
                                            "chromium", "safari technology preview", "firefox", "orion"]

    static func isBrowser(_ run: NSRunningApplication?) -> Bool {
        browserNames.contains((run?.localizedName ?? "").lowercased())
    }

    private static func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
    }

    /// The front window's web area (the page showing in its current tab), breadth first, never inside a page.
    static func webArea(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var wins: [AXUIElement] = []
        for k in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] as [String] {
            if let w = attr(app, k), CFGetTypeID(w) == AXUIElementGetTypeID() { wins.append(w as! AXUIElement) }
        }
        if wins.isEmpty { wins = (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] }
        guard let win = wins.first else { return nil }
        return webArea(in: win)
    }

    static func webArea(in root: AXUIElement) -> AXUIElement? {
        var queue = [root], seen = 0
        while !queue.isEmpty, seen < 500 {
            let e = queue.removeFirst()
            seen += 1
            if (attr(e, kAXRoleAttribute) as? String) == "AXWebArea" { return e }
            queue += (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        return nil
    }

    /// The web area an element sits in (it or an ancestor), or nil when it isn't on a web page.
    static func webArea(containing el: AXUIElement) -> AXUIElement? {
        var cur: AXUIElement? = el
        for _ in 0..<60 {
            guard let c = cur else { return nil }
            if (attr(c, kAXRoleAttribute) as? String) == "AXWebArea" { return c }
            guard let p = attr(c, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { return nil }
            cur = (p as! AXUIElement)
        }
        return nil
    }

    static func state(of web: AXUIElement) -> State {
        var s = State()
        if let u = attr(web, "AXURL") {
            if CFGetTypeID(u) == CFURLGetTypeID() { s.url = (u as! URL).absoluteString } else { s.url = "\(u)" }
        }
        s.title = (attr(web, kAXTitleAttribute) as? String) ?? ""
        if let l = attr(web, "AXLoaded") as? Bool { s.loaded = l }
        if let p = attr(web, "AXLoadingProgress") as? NSNumber { s.progress = p.doubleValue }
        return s
    }

    static func state(pid: pid_t) -> State? { webArea(pid: pid).map { state(of: $0) } }

    /// The window title, for a page whose web area has no title of its own.
    private static func windowTitle(_ pid: pid_t) -> String {
        let app = AXUIElementCreateApplication(pid)
        guard let w = attr(app, kAXFocusedWindowAttribute), CFGetTypeID(w) == AXUIElementGetTypeID() else { return "" }
        return (attr(w as! AXUIElement, kAXTitleAttribute) as? String) ?? ""
    }

    /// After an action that may open a page: if a load (or a new URL) shows up within `appear` s, wait until it's done
    /// (at most `limit` s) and describe it; nil when no page change started. Call off the main thread.
    static func follow(pid: pid_t, before: State?, appear: Double = 0.35, limit: Double = 10,
                       cancelled: () -> Bool = { false }) -> String? {
        let t0 = Date()
        var started = false, sawURL = false
        var last: State?
        let title0 = windowTitle(pid)
        while Date().timeIntervalSince(t0) < limit {
            usleep(40_000)
            if cancelled() { return "stopped while the page loaded" }
            let s = state(pid: pid)
            if let s {
                last = s
                if !s.done { started = true }
                if let b = before, s.url != b.url, !s.url.isEmpty { started = true; sawURL = true }
                if started && s.done {
                    // A page that only swapped its URL (a web app) draws the new view right after: a moment for it.
                    if !sawURL || before?.done == true { usleep(60_000) }
                    // Safari's page has no title of its own and the window's title follows a beat after the URL.
                    if s.title.isEmpty, sawURL {
                        let end = Date().addingTimeInterval(0.4)
                        while windowTitle(pid) == title0, Date() < end { usleep(30_000) }
                    }
                    return describe(s, pid: pid, secs: Date().timeIntervalSince(t0))
                }
            }
            if !started && Date().timeIntervalSince(t0) >= appear { return nil }
        }
        guard started else { return nil }
        let s = last ?? State()
        return String(format: "the page is still loading after %.1f s (%@, %.0f%%)", Date().timeIntervalSince(t0),
                      s.url, s.progress * 100)
    }

    static func describe(_ s: State, pid: pid_t, secs: Double) -> String {
        let title = s.title.isEmpty ? windowTitle(pid) : s.title
        return String(format: "the page loaded in %.1f s: “%@” %@", secs, String(title.prefix(80)), String(s.url.prefix(140)))
    }

    /// Ollie's cursor on the browser's address field while a page opens (visual only, its own queue).
    static func showCursorAtAddressBar(pid: pid_t) {
        DispatchQueue.global(qos: .utility).async {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.3)
            guard let w = attr(app, kAXFocusedWindowAttribute) ?? attr(app, kAXMainWindowAttribute),
                  CFGetTypeID(w) == AXUIElementGetTypeID() else { return }
            var queue = [w as! AXUIElement], seen = 0
            while !queue.isEmpty, seen < 300 {
                let e = queue.removeFirst()
                seen += 1
                let role = attr(e, kAXRoleAttribute) as? String
                if role == "AXTextField" { SmartClick.showCursor(on: e, fx: .input, label: "NAVIGATE"); return }
                if role == "AXWebArea" { continue }   // the page's own fields aren't the address bar
                queue += (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            }
        }
    }

    // MARK: /go

    /// GET /go?url=…[&app=Safari|Chrome][&here=1 (this tab)][&reuse=<url prefix>][&front=0][&wait=10]
    /// Opens a page (a tab already on that site is reused, else a new tab; `here=1` = the current tab) and returns once
    /// it has loaded, with its title. One call instead of open + sleep + /wait.
    static func http(_ q: [String: String]) -> String {
        let t0 = Date()
        let raw = (q["url"] ?? "").trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty else { return "error: say which page: /go?url=https://…" }
        let url = raw.contains("://") ? raw : "https://" + raw
        guard let u = URL(string: url), ["http", "https"].contains(u.scheme?.lowercased() ?? ""), let host = u.host else {
            return "error: url must be an http(s) address"
        }
        let browser = PageReader.browserName(q["app"] ?? q["browser"]) ?? PageReader.defaultBrowser()
        let front = q["front"] != "0"
        let limit = min(30, max(1, Double(q["wait"] ?? "") ?? 10))
        let pidOf = { NSWorkspace.shared.runningApplications.first { $0.localizedName == browser }?.processIdentifier }
        let before = pidOf().flatMap { state(pid: $0) }
        var how: String
        if q["here"] == "1", pidOf() != nil {
            let esc = url.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            let tab = browser == "Safari" ? "current tab of front window" : "active tab of front window"
            let act = front ? "activate" : ""
            how = YouTube.osa("tell application \"\(browser)\"\nset URL of \(tab) to \"\(esc)\"\n\(act)\nend tell\nreturn \"this tab\"")
                ?? "couldn't script \(browser) (Automation permission?)"
        } else {
            let reuse = q["reuse"]?.trimmingCharacters(in: .whitespaces).nilIfEmpty ?? "\(u.scheme!)://\(host)"
            how = PageReader.open(url, reuse: reuse, browser: browser, front: front)
        }
        if how.hasPrefix("couldn't") { return "error: \(how)" }
        // A browser that was just launched needs a moment for its window.
        var pid = pidOf()
        let launchEnd = Date().addingTimeInterval(6)
        while pid == nil || state(pid: pid!) == nil, Date() < launchEnd { usleep(100_000); pid = pidOf() }
        guard let pid else { return "opened \(url) in \(browser) (\(how)); it isn't running yet" }
        if front {
            showCursorAtAddressBar(pid: pid)
            JarvisFX.launch(host.hasPrefix("www.") ? String(host.dropFirst(4)) : host, detail: "ESTABLISHING LINK")
        }
        let gen = Shot.waitGen
        let seen = follow(pid: pid, before: before, appear: how == "reused a tab" ? 0.5 : 1.2, limit: limit,
                          cancelled: { Shot.waitGen != gen })
        let took = String(format: "%.2f s", Date().timeIntervalSince(t0))
        let page = seen ?? state(pid: pid).map { "it was already there: " + describe($0, pid: pid, secs: 0) } ?? "no page seen"
        olog("go: \(url.prefix(80)) in \(browser) (\(how)) in \(took)")
        return "opened \(url) in \(browser) (\(how)) in \(took); \(page)"
    }
}
