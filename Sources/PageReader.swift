import AppKit

/// A browser tab's words in one call: `GET /page?app=Safari|Chrome[&url=…]`. Opens the URL in a reused tab (same site)
/// when given, waits until the page stops changing, and returns its title, URL and visible text (plus its links, a
/// filter, or verification codes). For the school portal (homework, grades, schedule), Gmail and "summarize this page".
///
/// Why (history.jsonl, Dec 15–18): "find out what homework I have" took 112 s and 30 steps, "what my grades are" 152 s
/// and 29 steps (both ended with no reply), "check my email for the GitHub code" 20–92 s: the brain read those pages by
/// screenshot + Read, a click, another screenshot. Text is one cheap step.
///
/// Safari's text comes from its own AppleScript (`text of tab`, no page JavaScript); Chrome's (which has no such
/// command, and its page JavaScript over Apple Events is off) from the page's Accessibility tree. Links always come
/// from Accessibility (the front tab of the window).
enum PageReader {
    struct Tab { var title = "", url = "", text = "" }

    static func browserName(_ s: String?) -> String? {
        guard let s = s?.lowercased(), !s.isEmpty else { return nil }
        if s.contains("chrome") { return "Google Chrome" }
        if s.contains("safari") { return "Safari" }
        return nil
    }

    /// The browser to read when none is named: the front app if it's a browser, else Safari if open, else Chrome.
    static func defaultBrowser() -> String {
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        if front == "Safari" || front == "Google Chrome" { return front }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.localizedName))
        if running.contains("Safari") { return "Safari" }
        if running.contains("Google Chrome") { return "Google Chrome" }
        return "Safari"
    }

    private static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Puts `url` in the browser's front window: a tab whose URL starts with `reuse` is reused (and made current),
    /// else a new tab. `front`: the browser comes forward too.
    static func open(_ url: String, reuse: String, browser: String, front: Bool) -> String {
        let running = NSWorkspace.shared.runningApplications.contains { $0.localizedName == browser }
        if !running {
            _ = Quick.shell("/usr/bin/open", (front ? [] : ["-g"]) + ["-a", browser, url])
            return "opened \(browser)"
        }
        let act = front ? "activate" : ""
        let script: String
        if browser == "Safari" {
            script = """
            tell application "Safari"
              repeat with w in windows
                repeat with t in tabs of w
                  try
                    if (URL of t) starts with "\(esc(reuse))" then
                      if (URL of t) is not "\(esc(url))" then set URL of t to "\(esc(url))"
                      set current tab of w to t
                      set index of w to 1
                      \(act)
                      return "reused a tab"
                    end if
                  end try
                end repeat
              end repeat
              if (count of windows) = 0 then
                make new document with properties {URL:"\(esc(url))"}
              else
                tell front window to set current tab to (make new tab with properties {URL:"\(esc(url))"})
              end if
              \(act)
            end tell
            return "new tab"
            """
        } else {
            script = """
            tell application "Google Chrome"
              repeat with w in windows
                set i to 0
                repeat with t in tabs of w
                  set i to i + 1
                  try
                    if (URL of t) starts with "\(esc(reuse))" then
                      if (URL of t) is not "\(esc(url))" then set URL of t to "\(esc(url))"
                      set active tab index of w to i
                      set index of w to 1
                      \(act)
                      return "reused a tab"
                    end if
                  end try
                end repeat
              end repeat
              if (count of windows) = 0 then make new window
              tell front window to make new tab with properties {URL:"\(esc(url))"}
              \(act)
            end tell
            return "new tab"
            """
        }
        return YouTube.osa(script) ?? "couldn't script \(browser) (Automation permission?)"
    }

    /// Title and URL of the browser's front tab (and Safari's text). Nil = no window or not scriptable.
    static func frontTab(_ browser: String, withText: Bool) -> Tab? {
        let sep = "\u{1F}"
        let script: String
        if browser == "Safari" {
            script = """
            tell application "Safari"
              if (count of windows) = 0 then return ""
              set t to current tab of front window
              set out to (name of t) & "\(sep)" & (URL of t)
              \(withText ? "set out to out & \"\(sep)\" & (text of t)" : "")
              return out
            end tell
            """
        } else {
            script = """
            tell application "Google Chrome"
              if (count of windows) = 0 then return ""
              set t to active tab of front window
              return (title of t) & "\(sep)" & (URL of t) & "\(sep)" & (loading of t as text)
            end tell
            """
        }
        guard NSWorkspace.shared.runningApplications.contains(where: { $0.localizedName == browser }),
              let out = YouTube.osa(script, timeout: 5), !out.isEmpty else { return nil }
        let p = out.components(separatedBy: sep)
        var t = Tab(title: p[0], url: p.count > 1 ? p[1] : "")
        if browser == "Safari", p.count > 2 { t.text = p[2...].joined(separator: sep) }
        if browser != "Safari", p.count > 2, p[2] == "true" { t.text = "\u{0}loading" }
        return t
    }

    // MARK: Accessibility (Chrome's text, links)

    /// The page's web area in the browser's window showing `title` (else its main window).
    static func webArea(_ browser: String, title: String) -> AXUIElement? {
        guard AXIsProcessTrusted(),
              let run = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == browser }) else { return nil }
        let app = AXQ.app(run)
        let wins = AXQ.windows(app)
        let t = title.lowercased()
        let win = wins.first { !t.isEmpty && AXQ.str($0, kAXTitleAttribute).lowercased().hasPrefix(String(t.prefix(40))) }
            ?? AXQ.contentWindow(app)
        guard let win else { return nil }
        // Breadth-first: the web area sits a few levels down under the toolbar groups.
        var queue: [(AXUIElement, Int)] = [(win, 0)]
        var seen = 0
        while !queue.isEmpty, seen < 400 {
            let (el, d) = queue.removeFirst()
            seen += 1
            if AXQ.str(el, kAXRoleAttribute) == "AXWebArea" { return el }
            if d < 14 { queue += AXQ.children(el).map { ($0, d + 1) } }
        }
        return nil
    }

    /// Visible text of a web area: static text in document order, pieces at the same depth on one line.
    static func axText(_ area: AXUIElement) -> String {
        let nodes = AXQ.walk(area, maxNodes: 9000, seconds: 3)
        var lines: [String] = []
        var lastDepth = -1
        for n in nodes {
            var s = ""
            switch n.role {
            case "AXStaticText": s = n.value.isEmpty ? n.name : n.value
            case "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField":
                let v = n.value.trimmingCharacters(in: .whitespacesAndNewlines)
                s = "[field: \(n.name)\(v.isEmpty ? "" : " = " + String(v.prefix(200)))]"
            case "AXImage": s = n.name.isEmpty ? "" : "[image: \(n.name.prefix(80))]"
            default: continue
            }
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty else { continue }
            if n.depth == lastDepth, let last = lines.last, last.count + s.count < 400, !last.hasPrefix("[") {
                lines[lines.count - 1] = last + (last.hasSuffix(" ") || s.hasPrefix(",") || s.hasPrefix(".") ? "" : " ") + s
            } else {
                lines.append(s)
            }
            lastDepth = n.depth
        }
        return lines.joined(separator: "\n")
    }

    /// Links in a web area: "label → url" (duplicates dropped), at most `limit`.
    static func links(_ area: AXUIElement, limit: Int = 150) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for n in AXQ.walk(area, maxNodes: 9000, seconds: 3) where n.role == "AXLink" {
            var url = ""
            if let u = AXQ.attr(n.el, kAXURLAttribute) {
                if CFGetTypeID(u) == CFURLGetTypeID() { url = (u as! URL).absoluteString } else { url = AXQ.string(u) }
            }
            var label = n.name
            if label.isEmpty {
                label = AXQ.walk(n.el, maxNodes: 12, seconds: 0.2).filter { $0.role == "AXStaticText" }
                    .map { $0.value.isEmpty ? $0.name : $0.value }.joined(separator: " ")
            }
            label = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty || !label.isEmpty, seen.insert(label + url).inserted else { continue }
            out.append("\(label.isEmpty ? "(no label)" : String(label.prefix(90))) → \(url)")
            if out.count >= limit { break }
        }
        return out
    }

    // MARK: text helpers (no browser; `--page-test`)

    /// Blank lines and repeated lines dropped, spaces squeezed.
    static func tidy(_ s: String) -> String {
        var out: [String] = []
        for raw in s.replacingOccurrences(of: "\u{00A0}", with: " ").components(separatedBy: .newlines) {
            let l = raw.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
            if l.isEmpty || l == out.last { continue }
            out.append(l)
        }
        return out.joined(separator: "\n")
    }

    /// Lines containing any of `words` (all of a quoted phrase), each with one line before and after.
    static func filter(_ text: String, _ words: String, limit: Int = 80) -> String {
        let want = words.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let terms = want.count > 1 ? want : words.lowercased().split(separator: " ").map(String.init).filter { $0.count > 2 }
        guard !terms.isEmpty else { return text }
        let lines = text.components(separatedBy: "\n")
        var keep = IndexSet()
        for (i, l) in lines.enumerated() where terms.contains(where: { l.lowercased().contains($0) }) {
            keep.insert(integersIn: max(0, i - 1)...min(lines.count - 1, i + 1))
        }
        var out: [String] = []
        var prev = -2
        for i in keep {
            if i != prev + 1, !out.isEmpty { out.append("…") }
            out.append(lines[i]); prev = i
            if out.count >= limit { out.append("… (more matches)"); break }
        }
        return out.isEmpty ? "(no line mentions \(terms.joined(separator: ", ")))" : out.joined(separator: "\n")
    }

    /// One-time codes: 4–8 digits (or "ABC-123"-style) on or right after a line that talks about a code.
    static func codes(_ text: String) -> [String] {
        let lines = text.components(separatedBy: "\n")
        let hint = try! NSRegularExpression(pattern: #"(?i)\b(code|verif|otp|one[- ]time|passcode|confirm|security|2fa|sign[- ]in|login|authenticat)"#)
        let num = try! NSRegularExpression(pattern: #"(?<![\w$.,/:-])(\d{4,8}|\d{3}[- ]\d{3}|[A-Z0-9]{3,4}-[A-Z0-9]{3,4})(?![\w%.,/:-]|\.\d)"#)
        var out: [String] = []
        for (i, l) in lines.enumerated() {
            let near = [i > 0 ? lines[i - 1] : "", l].joined(separator: " ")
            guard hint.firstMatch(in: near, range: NSRange(near.startIndex..., in: near)) != nil else { continue }
            for m in num.matches(in: l, range: NSRange(l.startIndex..., in: l)) {
                guard let r = Range(m.range(at: 1), in: l) else { continue }
                let c = String(l[r])
                // Years and times of day aren't codes.
                if let y = Int(c), c.count == 4, (1990...2100).contains(y) { continue }
                let ctx = l.count > 110 ? String(l.prefix(110)) + "…" : l
                if !out.contains(where: { $0.hasPrefix(c + " ") }) { out.append("\(c)  (\(ctx))") }
            }
        }
        return out
    }

    /// A login page? (the brain must stop and ask the user to sign in, never type a password).
    static func looksSignedOut(url: String, text: String) -> Bool {
        let u = url.lowercased()
        if ["accounts.google.com", "/login", "/signin", "/sign-in", "#login", "auth."].contains(where: { u.contains($0) }) {
            return text.count < 3000
        }
        let t = text.lowercased()
        return text.count < 2500 && (t.contains("forgot") || t.contains("[field: password")) && (t.contains("sign in") || t.contains("log in"))
    }

    // MARK: endpoint

    /// GET /page?[app=Safari|Chrome][&url=…][&reuse=<url prefix>][&front=1][&wait=12][&settle=1.5][&find=words]
    /// [&codes=1][&links=1][&max=6000]
    static func http(_ q: [String: String]) -> (status: String, text: String) {
        let t0 = Date()
        let yes: (String) -> Bool = { ["1", "true", "yes"].contains(q[$0]?.lowercased() ?? "") }
        let browser = browserName(q["app"] ?? q["browser"]) ?? defaultBrowser()
        var opened = ""
        var started = Date.distantPast
        if let url = q["url"]?.trimmed, !url.isEmpty {
            guard let u = URL(string: url), ["http", "https"].contains(u.scheme?.lowercased() ?? ""), let host = u.host else {
                return ("400 Bad Request", "error: url must be http(s)")
            }
            let reuse = q["reuse"]?.trimmed.nilIfEmpty ?? "\(u.scheme!)://\(host)"
            opened = open(url, reuse: reuse, browser: browser, front: yes("front"))
            if opened.hasPrefix("couldn't") { return ("500 Internal Server Error", "error: \(opened)") }
            started = Date()
        }
        let wait = min(max(Double(q["wait"] ?? "") ?? (started == .distantPast ? 0 : 12), 0), 45)
        let settle = min(max(Double(q["settle"] ?? "") ?? 1.4, 0.4), 6)
        let deadline = Date().addingTimeInterval(wait)
        // A reused tab (an app like the school portal changing pages) keeps showing the old page's words, unchanged, until
        // its script draws the new one: give it longer before "it holds still" counts.
        let minWait = opened == "reused a tab" ? 2.5 : 1.0
        var tab = Tab()
        var stableSince = Date()
        var last = "\u{0}"
        var loaded = false
        repeat {
            guard var t = frontTab(browser, withText: browser == "Safari") else {
                if Date() >= deadline { return ("404 Not Found", "error: \(browser) has no window open") }
                Thread.sleep(forTimeInterval: 0.4); continue
            }
            let loading = t.text == "\u{0}loading"
            if browser != "Safari" {
                t.text = ""
                if !loading, let area = webArea(browser, title: t.title) { t.text = axText(area) }
            }
            if t.text != last || loading { last = t.text; stableSince = Date() }
            tab = t
            // Done: not loading, text there and unchanged for `settle` s, and (after opening) a moment for it to start.
            if !loading, !t.text.isEmpty, Date().timeIntervalSince(stableSince) >= (wait == 0 ? 0 : settle),
               Date().timeIntervalSince(started) >= minWait { loaded = true; break }
            if Date() >= deadline { break }
            Thread.sleep(forTimeInterval: 0.35)
        } while true
        if let p = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == browser }) { Wow.look(pid: p.processIdentifier) }
        var text = tidy(tab.text)
        let total = text.count
        var out = ["app: \(browser)", "title: \(tab.title)", "url: \(tab.url)"]
        if !opened.isEmpty { out.append("opened: \(opened)") }
        out.append(String(format: "read in %.1f s%@", Date().timeIntervalSince(t0), loaded ? "" : " (still changing or empty when time ran out)"))
        if looksSignedOut(url: tab.url, text: text) { out.append("signed-in: looks like a sign-in page") }
        if text.isEmpty, browser != "Safari", !AXIsProcessTrusted() { out.append("note: Ollie needs Accessibility to read Chrome") }
        if yes("codes") {
            let c = codes(text)
            out.append("codes: " + (c.isEmpty ? "none found" : "\n" + c.prefix(8).joined(separator: "\n")))
        }
        if let f = q["find"]?.trimmed, !f.isEmpty { text = filter(text, f) }
        let maxChars = min(max(Int(q["max"] ?? "") ?? 6000, 200), 60000)
        if text.count > maxChars {
            text = String(text.prefix(maxChars)) + "\n… (\(total - maxChars) more chars: add find=<words> or max=)"
        }
        out.append("--- text (\(total) chars) ---")
        out.append(text.isEmpty ? "(no text)" : text)
        if yes("links"), let area = webArea(browser, title: tab.title) {
            let l = links(area)
            out.append("--- links (\(l.count)) ---")
            out += l
        }
        olog("page: \(browser) \(tab.url.prefix(80)) \(total) chars in \(String(format: "%.1f", Date().timeIntervalSince(t0))) s")
        return ("200 OK", out.joined(separator: "\n"))
    }

    // MARK: test

    /// `Ollie --page-test`: the text helpers (tidy, find, codes, sign-in guess) on made-up pages; no browser is touched.
    static func selfTest() -> Bool {
        var ok = true
        func check(_ name: String, _ got: Bool) { if !got { ok = false; print("FAIL  \(name)") } }
        check("tidy", tidy("a\n\n  b   c \nb c\n\u{00A0}\nd") == "a\nb c\nd")
        let inbox = """
        GitHub
        [GitHub] Please verify your device
        Verification code: 482913 If you did not attempt to sign in, change your password.
        Instagram
        Your Instagram code is 077 431
        Mama
        Dinner at 7:30? It's 2026 and the bill was $1234.
        Order 55555 shipped
        Microsoft account security code
        Security code: K7Q-2M9
        """
        let c = codes(inbox)
        check("codes github", c.contains { $0.hasPrefix("482913 ") })
        check("codes instagram", c.contains { $0.hasPrefix("077 431 ") })
        check("codes dash", c.contains { $0.hasPrefix("K7Q-2M9 ") })
        check("codes no year/money/order", !c.contains { $0.hasPrefix("2026") || $0.hasPrefix("1234") || $0.hasPrefix("55555") })
        let hw = "Spanish\nVocab quiz Friday\nGeometry\nPage 214 #1-20 due tomorrow\nEnglish\nRead ch. 4"
        check("find", filter(hw, "geometry").contains("Page 214"))
        check("find phrases", filter(hw, "spanish, english").contains("Read ch. 4"))
        check("find none", filter(hw, "chemistry").hasPrefix("(no line"))
        check("signed out", looksSignedOut(url: "https://accounts.google.com/v3/signin", text: "Sign in Email Next"))
        check("signed in", !looksSignedOut(url: "https://mail.google.com/mail/u/0/#inbox", text: inbox))
        check("portal login", looksSignedOut(url: "https://yourschool.myschoolapp.com/app/student", text: "Sign in\nUsername\nForgot password?\nNext"))
        check("browser names", browserName("chrome") == "Google Chrome" && browserName("Safari") == "Safari" && browserName("") == nil)
        print("page reader helpers: \(ok ? "ok" : "failures") (codes found: \(c.map { $0.prefix(8) }))")
        return ok
    }
}

