import AppKit
import ApplicationServices
import ScreenCaptureKit

/// Smart clicks and notification buttons, one call each (Dec 16: the user wanted clicks "wayyy faster and sharper").
///
/// Before, every click was a model step: read the window (get_window_state), find the row, click its token
/// (≈1 s of cursor glide and waits), then often read again to see if it took. A stale token, an ended Cua session
/// or a click that didn't take each cost another 1.5–4 s model step.
///
/// `GET /click?app=Safari&find=Sign in` does the whole ladder here, in ~0.1–0.8 s:
///   1. Accessibility: the best-matching control (exact label > word match > contains; buttons and visible ones
///      first; `nth`, `role`, `window` narrow it) gets AXPress (or focus, for a text field). No pointer moves.
///   2. Verify: the window's pixels and the app's windows/focus are compared before and after (up to `settle` s).
///   3. Nothing changed (or no press action): a real mouse click at the element's center, app raised first if
///      something covers it; the user's pointer is put back after.
///   4. Not in the Accessibility tree at all (canvases, some web apps): the words are found on screen with Vision
///      text recognition and clicked with the real mouse.
/// Ollie's agent cursor (Cua's overlay) is moved to the target through cua_cursor_proxy.py, so the user still sees
/// where Ollie clicked. `method=ax|mouse|text` forces one rung, `dry=1` only says what it would click.
///
/// `GET /notify` lists the notification banners on screen with their buttons; `?press=Reply[&match=Mom]` presses
/// one over Accessibility (open, close, Reply, Mark as Read, Accept…), with no pointer at all.
enum SmartClick {

    // MARK: Ollie's cursor

    /// Move the brain's agent cursor (Cua's overlay, owned by cua_cursor_proxy.py) to a screen point (top-left
    /// global points). Fire and forget: the proxy reads one UDP datagram per move.
    /// `rect`: the thing being clicked there, when it's known.
    static func showCursor(at p: CGPoint, rect: CGRect? = nil) {
        moveOverlay(p)
        if let rect, Wow.on { Wow.press(rect); return }
        JarvisFX.target(at: p)   // Jarvis theme: a target lock where Ollie clicks (visual only, returns at once)
    }

    private static func moveOverlay(_ p: CGPoint) {
        guard let s = try? String(contentsOfFile: Variant.dataDir + "/cursor.port", encoding: .utf8),
              let port = UInt16(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let msg = Array("{\"x\":\(Int(p.x)),\"y\":\(Int(p.y))}".utf8)
        _ = withUnsafePointer(to: &addr) { a in
            a.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, msg, msg.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private static let cursorQ = DispatchQueue(label: "ollie.cursor", qos: .utility)

    /// Show Ollie's cursor on an element it's about to act on, when that element is really on screen (its app owns the
    /// spot: not on another desktop or behind a window). Visual only: runs on its own queue and never delays, focuses or
    /// moves the real pointer.
    static func showCursor(on el: AXUIElement, fx: JarvisFX.Kind = .target, label: String? = nil) {
        cursorQ.async {
            var pid: pid_t = 0
            guard AXUIElementGetPid(el, &pid) == .success, let f = frame(el), f.width > 0, f.height > 0 else { return }
            let p = CGPoint(x: f.midX, y: f.midY)
            guard ownerAt(p) == pid else { return }
            moveOverlay(p)
            JarvisFX.element(el, kind: fx, label: label)
        }
    }

    /// Show Ollie's cursor where the keyboard is in the front app (typing, key presses). Visual only, as above.
    /// `label` is what goes in (the Jarvis theme's "INPUT STREAM" readout).
    static func showCursorAtFocus(label: String = "") {
        cursorQ.async {
            guard let run = NSWorkspace.shared.frontmostApplication else { return }
            let app = AXUIElementCreateApplication(run.processIdentifier)
            AXUIElementSetMessagingTimeout(app, 0.3)
            guard let f = AXQ.attr(app, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() else { return }
            showCursor(on: f as! AXUIElement, fx: .input, label: label.isEmpty ? nil : label)
        }
    }

    /// The same for a screen point (a real-mouse click or drag): the overlay goes along with the pointer.
    /// `press`: false = the pointer only passes there.
    static func showCursorAsync(at p: CGPoint, press: Bool = true) { cursorQ.async { if press || !Wow.on { showCursor(at: p) } else { moveOverlay(p) } } }

    // MARK: Accessibility bits

    static func frame(_ el: AXUIElement) -> CGRect? {
        guard let p = AXQ.attr(el, kAXPositionAttribute), let s = AXQ.attr(el, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt)
        AXValueGetValue(s as! AXValue, .cgSize, &sz)
        guard sz.width >= 1, sz.height >= 1 else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    static func actions(_ el: AXUIElement) -> [String] {
        var n: CFArray?
        AXUIElementCopyActionNames(el, &n)
        return (n as? [String]) ?? []
    }

    static func parent(_ el: AXUIElement) -> AXUIElement? {
        guard let p = AXQ.attr(el, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { return nil }
        return (p as! AXUIElement)
    }

    static let fields: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField"]
    /// Roles a click can mean. Text and images count (a label is often what people name), but rank below controls.
    static let targets: Set<String> = AXQ.pressable.union(fields).union(
        ["AXCell", "AXRow", "AXOutlineRow", "AXStaticText", "AXImage", "AXGroup", "AXDisclosureTriangle",
         "AXSegmentedControl", "AXSlider", "AXMenuBarItem", "AXSwitch", "AXToggle", "AXHeading", "AXListItem"])

    static func roleFilter(_ hint: String?) -> Set<String>? {
        switch AXQ.norm(hint ?? "") {
        case "": return nil
        case "button": return ["AXButton", "AXMenuButton", "AXPopUpButton"]
        case "link": return ["AXLink"]
        case "field", "text field", "input", "box", "search": return fields
        case "tab": return ["AXTab", "AXRadioButton"]
        case "checkbox", "check box", "toggle", "switch": return ["AXCheckBox", "AXSwitch", "AXToggle"]
        case "menu", "menu item", "item": return ["AXMenuItem", "AXMenuBarItem", "AXPopUpButton", "AXMenuButton"]
        case "row", "cell", "list": return ["AXRow", "AXCell", "AXOutlineRow", "AXListItem"]
        case "text", "label": return ["AXStaticText", "AXHeading"]
        case "image", "icon": return ["AXImage"]
        default: return nil
        }
    }

    struct Hit {
        var node: AXQ.Node
        var score: Int
        var frame: CGRect?
        var visible: Bool
    }

    /// Every element whose label matches `want`, best first.
    static func matches(_ nodes: [AXQ.Node], _ want: String, roles: Set<String>?, area: CGRect?) -> [Hit] {
        let w = AXQ.norm(want)
        guard !w.isEmpty else { return [] }
        var hits: [Hit] = []
        for n in nodes where (roles ?? targets).contains(n.role) {
            var s = 0
            var labels = [n.name, n.alt]
            if n.role == "AXStaticText" || n.role == "AXHeading" || fields.contains(n.role) { labels.append(n.value) }
            if !n.id.isEmpty, n.id.count <= 60 { labels.append(n.id) }
            if fields.contains(n.role), let ph = AXQ.attr(n.el, "AXPlaceholderValue") { labels.append(AXQ.string(ph)) }
            for raw in labels {
                let h = AXQ.norm(raw)
                guard !h.isEmpty else { continue }
                if h == w { s = max(s, 100) }
                else if h.hasPrefix(w + " ") || h.hasSuffix(" " + w) || h.contains(" " + w + " ") { s = max(s, 72) }
                else if w.count >= 3, h.contains(w), h.count <= max(w.count * 4, 24) { s = max(s, 52) }
                else if w.count >= 6, w.contains(h), h.count >= w.count / 2 { s = max(s, 40) }
            }
            guard s > 0 else { continue }
            if AXQ.pressable.contains(n.role) { s += 16 } else if fields.contains(n.role) { s += 10 }
            if n.role == "AXButton" { s += 4 }
            if n.enabled { s += 6 }
            let f = frame(n.el)
            let vis = f.map { r in area.map { $0.intersects(r) } ?? true } ?? false
            s += vis ? 10 : -25
            hits.append(Hit(node: n, score: s, frame: f, visible: vis))
        }
        return hits.sorted { $0.score > $1.score }
    }

    /// A word/label's element is often plain text inside the real control: climb to the control (≤ 3 levels).
    static func pressableAncestor(_ el: AXUIElement) -> AXUIElement? {
        var cur: AXUIElement? = el
        for _ in 0..<3 {
            guard let c = cur else { return nil }
            let role = AXQ.str(c, kAXRoleAttribute)
            if AXQ.pressable.contains(role) || actions(c).contains("AXPress") && role != "AXGroup" && role != "AXWindow" { return c }
            cur = parent(c)
        }
        return nil
    }

    /// What can tell a click took, apart from pixels: the app's windows, the focused window and element.
    static func axState(_ app: AXUIElement) -> String {
        var parts: [String] = []
        let wins = (AXQ.attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        parts.append("\(wins.count)")
        if let w = AXQ.attr(app, kAXFocusedWindowAttribute), CFGetTypeID(w) == AXUIElementGetTypeID() {
            parts.append(AXQ.str(w as! AXUIElement, kAXTitleAttribute))
        }
        if let f = AXQ.attr(app, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() {
            let el = f as! AXUIElement
            parts.append(AXQ.str(el, kAXRoleAttribute) + AXQ.str(el, kAXTitleAttribute) + "\(CFHash(el))")
        }
        return parts.joined(separator: "|")
    }

    // MARK: seeing a change

    struct Look {
        var target: Tracker.Target?
        var pixels: [UInt8] = []
        var ax = ""
    }

    static func look(_ app: AXUIElement, _ appName: String, title: String?, target: Tracker.Target?) -> Look {
        var l = Look(target: target, ax: axState(app))
        if let t = target, let (img, _) = try? Shot.capture(t, maxPixels: 360, maxScale: 1) {
            l.pixels = Shot.gray(img)
        }
        return l
    }

    /// Share of pixels that changed by more than a little (0…1).
    static func diff(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard !a.isEmpty, a.count == b.count else { return a.count == b.count ? 0 : 1 }
        var n = 0
        for i in stride(from: 0, to: a.count, by: 2) where abs(Int(a[i]) - Int(b[i])) > 24 { n += 1 }
        return Double(n) / Double(a.count / 2)
    }

    /// Poll until something visibly changed, or `settle` seconds pass. Returns what changed ("" = nothing).
    static func changed(since before: Look, app: AXUIElement, settle: Double) -> String {
        let end = Date().addingTimeInterval(settle)
        repeat {
            usleep(70_000)
            if axState(app) != before.ax { return "the app's windows or focus changed" }
            if let t = before.target, !before.pixels.isEmpty, let (img, _) = try? Shot.capture(t, maxPixels: 360, maxScale: 1) {
                let d = diff(before.pixels, Shot.gray(img))
                if d > 0.002 { return String(format: "the window changed (%.1f%% of it)", d * 100) }
            }
        } while Date() < end
        return ""
    }

    static func valueOf(_ el: AXUIElement) -> String {
        AXQ.attr(el, kAXValueAttribute).map { "\($0)" } ?? ""
    }

    /// After an Accessibility press: a page load (on a web page), else what Accessibility shows changing (windows,
    /// focus, the thing gone, moved or its value), polled briefly. "" = nothing seen. No screenshots: they cost
    /// ~0.1 s each and made a plain button take 1.6 s.
    static func afterPress(el: AXUIElement, app: AXUIElement, pid: pid_t, web: WebLoad.State?, ax: String,
                           value: String, frame frame0: CGRect?, wait: Double) -> String {
        if web != nil, let s = WebLoad.follow(pid: pid, before: web, appear: 0.3, limit: wait) { return s }
        let end = Date().addingTimeInterval(web != nil ? 0.05 : 0.12)
        repeat {
            if axState(app) != ax { return "the app's windows or focus changed" }
            let f = frame(el)
            if f == nil, frame0 != nil { return "it's gone from the screen" }
            if let f, let o = frame0, abs(f.minX - o.minX) + abs(f.minY - o.minY) > 6 { return "it moved" }
            if valueOf(el) != value { return "its value changed" }
            usleep(40_000)
        } while Date() < end
        return ""
    }

    // MARK: the real mouse

    /// The owner of the topmost window under a screen point (skipping Ollie's own overlays).
    static func ownerAt(_ p: CGPoint) -> pid_t? {
        let me = ProcessInfo.processInfo.processIdentifier
        let infos = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        for w in infos {
            guard let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != me,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.05 else { continue }
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            guard layer < 1000 else { continue }     // cursor, screen-saver-level overlays
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if r.contains(p) { return pid }
        }
        return nil
    }

    /// Click the real mouse at `p` (global top-left points) for app `run`; raises the app first if something else
    /// is on top there. Puts the user's pointer back after unless `stay`. Returns nil or why it couldn't.
    static func mouse(_ p: CGPoint, run: NSRunningApplication, right: Bool, count: Int, stay: Bool) -> String? {
        let pid = run.processIdentifier
        if ownerAt(p) != pid {
            onMain { _ = run.activate(options: []) }
            for _ in 0..<8 where ownerAt(p) != pid { usleep(50_000) }
            if let o = ownerAt(p), o != pid {
                let name = NSRunningApplication(processIdentifier: o)?.localizedName ?? "another window"
                return "\(name) is on top of that spot"
            }
        }
        let back = CGEvent(source: nil)?.location
        RealInput.click(p, button: right ? .right : .left, count: count)
        if !stay, let back {
            usleep(40_000)
            CGWarpMouseCursorPosition(back)
            CGAssociateMouseAndMouseCursorPosition(1)
        }
        return nil
    }

    // MARK: /click

    static func http(_ q: [String: String]) throws -> String {
        let t0 = Date()
        let want = (q["find"] ?? q["text"] ?? q["label"] ?? q["name"] ?? "").trimmingCharacters(in: .whitespaces)
        var appName = q["app"] ?? ""
        let appKey = AXQ.norm(appName).replacingOccurrences(of: " ", with: "")
        if ["notification", "notifications", "notificationcenter", "banner", "pill"].contains(appKey) {
            var nq = q
            nq["press"] = q["press"] ?? (want.isEmpty ? "open" : want)
            return try notify(nq)
        }
        // "screen" / "anywhere": not one app; look everywhere (Seek).
        let everywhere = ["screen", "anywhere", "everywhere", "any"].contains(appKey)
        if everywhere { appName = "" }
        let at = q["at"].flatMap { s -> CGPoint? in
            let v = s.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            return v.count == 2 ? CGPoint(x: v[0], y: v[1]) : nil
        }
        guard !want.isEmpty || at != nil else { throw PlayError.msg("say what to click: find=<its label or the words on it>, or at=x,y") }
        let method = AXQ.norm(q["method"] ?? "auto")
        let right = q["right"] == "1" || q["button"] == "right"
        let count = max(1, min(3, Int(q["count"] ?? (q["double"] == "1" ? "2" : "1")) ?? 1))
        let dry = q["dry"] == "1"
        let stay = q["stay"] == "1"
        let settle = min(3, max(0.15, Double(q["settle"] ?? "") ?? 0.7))
        let nth = max(1, Int(q["nth"] ?? "1") ?? 1)
        func ms() -> String { String(format: "%.2f s", Date().timeIntervalSince(t0)) }
        func pt(_ p: CGPoint) -> String { "\(Int(p.x)),\(Int(p.y))" }

        // From /do: a batch never presses a pay or sign-in button (Hands.batchStop).
        let batch = q["batch"] == "1"
        if batch, !want.isEmpty, let why = Hands.batchStop(want) { return "error: " + why }
        if batch, let p = at {
            var under: AXUIElement?
            AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &under)
            if let u = under {
                let el = pressableAncestor(u) ?? u
                let label = [AXQ.str(el, kAXTitleAttribute), AXQ.str(el, kAXDescriptionAttribute)].first { !$0.isEmpty } ?? ""
                if let why = Hands.batchStop(label) { return "error: " + why }
            }
        }

        // A plain point: real mouse, verified by looking at that spot again. With no app named, the app is whoever
        // owns the spot (a floating pill, a banner, another app's window), not the front app.
        if let p = at, want.isEmpty {
            let run: NSRunningApplication
            if appName.isEmpty, let o = ownerAt(p), let r = NSRunningApplication(processIdentifier: o) { run = r }
            else { run = try AXQ.running(appName) }
            let name = run.localizedName ?? appName
            if dry { return "would click \(name) at \(pt(p)) with the mouse" }
            let app = AXQ.app(run)
            let target = try? Tracker.resolve(name, wait: 0.3, title: q["window"])
            let before = look(app, name, title: q["window"], target: target)
            let spot = Seek.before(p, el: nil)
            showCursor(at: p)
            if let why = mouse(p, run: run, right: right, count: count, stay: stay) { return "error: couldn't click: \(why)" }
            var c = changed(since: before, app: app, settle: settle)
            if c.isEmpty { c = Seek.changed(since: spot, el: nil, settle: 0.25) }
            return "clicked \(name) at \(pt(p)) with the mouse in \(ms())" + (c.isEmpty
                ? "; nothing changed on screen when I looked again. Look with /shot&crop around \(pt(p)) before saying anything"
                : "; looked again: \(c)")
        }

        let run: NSRunningApplication? = everywhere ? nil : (try? AXQ.running(appName))
        if run == nil, !appName.isEmpty, !everywhere {
            // The named app isn't open; the thing may still be on screen somewhere else.
            olog("click: \(appName) isn't running; looking everywhere for \"\(want)\"")
        }
        let name = run?.localizedName ?? appName
        let app = run.map(AXQ.app)
        // The window's screen capture is only needed to look at pixels (the mouse route, verify=1): fetching it up
        // front cost a ScreenCaptureKit round trip on every click.
        var targetCache: Tracker.Target?? = nil
        func target() -> Tracker.Target? {
            if targetCache == nil {
                targetCache = .some(run == nil ? nil : try? Tracker.resolve(appName.isEmpty ? name : appName, wait: 0.3, title: q["window"]))
            }
            return targetCache!
        }
        // verify=1: the old full check (window pixels before/after, then the mouse and keyboard if no change showed).
        let verify = q["verify"] == "1"
        // A page still drawing (just opened, a web app changing views): look again for the label for up to `wait` s
        // before going further, instead of the brain sleeping and calling again.
        let findWait = min(8, max(0, Double(q["wait"] ?? "") ?? (WebLoad.isBrowser(run) ? 2 : 0.8)))

        // 1. Find it in the Accessibility tree: the window in front (or the named one), then the app's other
        //    windows, sheets and open menus.
        var nodes: [AXQ.Node] = []
        var hits: [Hit] = []
        var area: CGRect?
        let findEnd = Date().addingTimeInterval(findWait)
        var reads = 0
        while let app, method != "text" && method != "screen" {
            nodes = []; hits = []; reads += 1
            if area == nil { area = AXQ.windows(app).first.flatMap(frame) }
            // On a web page, the page's own search first (~30 ms); the whole tree (~0.3 s on a long page, and the
            // browser's toolbar and tabs) only when it finds no exact label.
            if let run, WebLoad.isBrowser(run), let web = WebLoad.webArea(pid: run.processIdentifier) {
                let found = AXQ.search(web, text: want)
                let h = matches(found, want, roles: roleFilter(q["role"]), area: area)
                if h.count >= nth, h[nth - 1].score >= 120 { nodes = found; hits = h; break }
            }
            var roots = AXQ.windows(app)
            if let words = q["window"].map(AXQ.norm), !words.isEmpty {
                let named = roots.filter { AXQ.norm(AXQ.str($0, kAXTitleAttribute)).contains(words) }
                if !named.isEmpty { roots = named + roots.filter { r in !named.contains { CFEqual($0, r) } } }
            }
            roots += AXQ.children(app).filter { AXQ.str($0, kAXRoleAttribute) == "AXMenu" }
            let roles = roleFilter(q["role"])
            for (i, root) in roots.prefix(6).enumerated() {
                if i == 0, let f = frame(root) { area = area ?? f }
                nodes += AXQ.walk(root, maxNodes: 9000, seconds: 2.5)
                hits = matches(nodes, want, roles: roles, area: area)
                // The front window had a good visible match: don't read the rest.
                if hits.count >= nth, hits[nth - 1].score >= 90, hits[nth - 1].visible { break }
            }
            if hits.count >= nth || dry || Date() >= findEnd { break }
            usleep(150_000)
        }
        if reads > 1 { olog("click: read \(name) \(reads) times for \"\(want)\" (\(ms()))") }

        if let run, let app, hits.count >= nth {
            let hit = hits[nth - 1]
            let n = hit.node
            let label = n.name.isEmpty ? (n.value.isEmpty ? want : n.value) : n.name
            let what = "\"\(label.prefix(60))\" (\(n.role.replacingOccurrences(of: "AX", with: "")))"
            var el = n.el
            if !AXQ.pressable.contains(n.role), !fields.contains(n.role), let up = pressableAncestor(n.el) { el = up }
            let center = (frame(el) ?? hit.frame).map { CGPoint(x: $0.midX, y: $0.midY) }
            let others = hits.count > 1 && hits[1].score >= hit.score - 5 && nth == 1
                ? " (\(hits.count) matches; nth=2… picks another)" : ""
            if dry {
                return "would click \(what) in \(name)" + (center.map { " at \(pt($0))" } ?? " (no position)") + others
                    + " · found in \(ms())"
            }
            if batch, let why = Hands.batchStop(label) { return "error: " + why }
            if let why = Hands.powerRefusal(el, label, pid: run.processIdentifier) { return "error: " + why }
            if let c = center { showCursor(at: c, rect: frame(el)) }
            var tried: [String] = []
            /// Did it take? The window's pixels and the app's windows/focus, then the spot itself (looked at again).
            func took(_ b: Look, _ spot: Seek.Before?) -> String {
                let c = changed(since: b, app: app, settle: settle)
                if !c.isEmpty { return c }
                return spot.map { Seek.changed(since: $0, el: el, settle: 0.15) } ?? ""
            }

            // 2. Press it over Accessibility.
            if method != "mouse" && method != "keys" && method != "keyboard" && count == 1 {
                let role = AXQ.str(el, kAXRoleAttribute)
                // What a quick check compares against: Accessibility only (no screenshots), and the page's load state.
                let before = verify ? look(app, name, title: q["window"], target: target()) : Look(target: nil, ax: axState(app))
                let spot = verify ? center.map { Seek.before($0, el: el) } : nil
                let web = fields.contains(role) || q["load"] == "0" ? nil : WebLoad.webArea(containing: el).map(WebLoad.state(of:))
                let value0 = valueOf(el), frame0 = frame(el)
                var how = ""
                let acts = actions(el)
                if right, acts.contains("AXShowMenu") {
                    if AXUIElementPerformAction(el, "AXShowMenu" as CFString) == .success { how = "Accessibility (menu)" }
                } else if !right, fields.contains(role) {
                    if AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success {
                        how = "Accessibility (focused the field)"
                    }
                } else if !right {
                    for a in ["AXPress", "AXConfirm", "AXPick", "AXOpen"] where acts.contains(a) {
                        let r = AXUIElementPerformAction(el, a as CFString)
                        if r == .success { how = "Accessibility"; break }
                        // A press that closes its own window can report a failure although it took: look anyway,
                        // so the mouse never clicks the spot after the thing is gone.
                        if frame(el) == nil || r == .cannotComplete { how = "Accessibility"; break }
                    }
                }
                if !how.isEmpty && !verify {
                    // A press Accessibility took is a click that happened: say what showed, never click it again with
                    // the mouse (that doubled toggles, a photo and a typed digit, Dec 18). A link that opens a page
                    // returns once the page has loaded.
                    let c = afterPress(el: el, app: app, pid: run.processIdentifier, web: web, ax: before.ax,
                                       value: value0, frame: frame0, wait: min(15, max(1, findWait * 5)))
                    olog("click: \(what) in \(name) via \(how) in \(ms())\(c.isEmpty ? ", no change seen yet" : "")")
                    return "clicked \(what) in \(name) with \(how) in \(ms())" + others
                        + (c.isEmpty ? " (the app took the press)" : "; \(c)")
                }
                if !how.isEmpty {
                    let c = took(before, spot)
                    if !c.isEmpty || method == "ax" || center == nil {
                        olog("click: \(what) in \(name) via \(how) in \(ms())\(c.isEmpty ? ", no change seen" : "")")
                        return "clicked \(what) in \(name) with \(how) in \(ms())" + others
                            + (c.isEmpty ? "; nothing changed on screen when I looked again (it may need a moment, or try method=mouse)" : "; looked again: \(c)")
                    }
                    tried.append("Accessibility press (no change seen)")
                    olog("click: \(what) in \(name): AX press showed no change, trying the mouse")
                } else {
                    tried.append("Accessibility press (it takes none)")
                }
            }

            // 3. The real mouse at its center.
            guard let c = center else {
                return "error: found \(what) in \(name) but it has no position on screen and doesn't take a press"
            }
            if method != "keys" && method != "keyboard" {
                let before = look(app, name, title: q["window"], target: target())
                let spot = Seek.before(c, el: el)
                if let why = mouse(c, run: run, right: right, count: count, stay: stay) {
                    tried.append("mouse (couldn't: \(why))")
                } else {
                    let ch = took(before, spot)
                    if !ch.isEmpty || method == "mouse" || right || count > 1 {
                        let pre = tried.isEmpty ? "" : tried.joined(separator: ", ") + ", then "
                        olog("click: \(what) in \(name) with the mouse at \(pt(c)) in \(ms())\(ch.isEmpty ? ", no change seen" : "")")
                        return "clicked \(what) in \(name): \(pre)the mouse at \(pt(c)) in \(ms())" + others
                            + (ch.isEmpty ? "; nothing changed on screen when I looked again" : "; looked again: \(ch)")
                    }
                    tried.append("mouse at \(pt(c)) (no change seen)")
                }
            }

            // 4. The keyboard: focus it, then Space (Return for links and fields).
            if !right, count == 1, frame(el) != nil {
                let before = look(app, name, title: q["window"], target: target())
                let spot = Seek.before(c, el: el)
                RealInput.front(pid: run.processIdentifier, title: q["window"])
                if AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success {
                    let role = AXQ.str(el, kAXRoleAttribute)
                    let key = role == "AXLink" || fields.contains(role) ? "return" : "space"
                    _ = RealInput.combo(key)
                    let ch = took(before, spot)
                    if !ch.isEmpty {
                        olog("click: \(what) in \(name) with the keyboard (\(key)) in \(ms())")
                        return "clicked \(what) in \(name): \(tried.joined(separator: ", ")), then the keyboard (focused it + \(key)) in \(ms())"
                            + others + "; looked again: \(ch)"
                    }
                    tried.append("keyboard focus + \(key) (no change seen)")
                } else {
                    tried.append("keyboard (it wouldn't take focus)")
                }
            }
            olog("click: \(what) in \(name): no route showed a change (\(tried.joined(separator: ", ")))")
            return "tried to click \(what) in \(name) at \(pt(c)) every way: \(tried.joined(separator: ", ")). " +
                "Nothing changed on screen when I looked again after each. It may have worked silently, or a click there " +
                "doesn't do anything. Look with /shot&crop around \(pt(c)) before saying anything."
        }

        // 5. Not in the tree: find the words on screen in that app's window and click them with the mouse.
        if let run, let app, method != "ax", Tracker.hasPermission(), let win = Pointer.window(appName.isEmpty ? name : appName) {
            let lines = (try? Pointer.shared.ocr(win)) ?? []
            let rects = Pointer.locate(want, in: lines, all: true)
            if rects.count >= nth {
                let r = rects[nth - 1]
                let c = CGPoint(x: r.midX, y: r.midY)
                if dry { return "would click the words \"\(want)\" seen on screen in \(name) at \(pt(c)) · found in \(ms())" }
                let before = look(app, name, title: q["window"], target: target())
                let spot = Seek.before(c, el: nil)
                showCursor(at: c, rect: r.insetBy(dx: -8, dy: -5))
                if let why = mouse(c, run: run, right: right, count: count, stay: stay) {
                    return "error: saw \"\(want)\" at \(pt(c)) but couldn't click it: \(why)"
                }
                var ch = changed(since: before, app: app, settle: settle)
                if ch.isEmpty { ch = Seek.changed(since: spot, el: nil, settle: 0.2) }
                olog("click: \"\(want)\" in \(name) by screen text at \(pt(c)) in \(ms())")
                return "clicked the words \"\(want)\" in \(name) (found on screen, not in Accessibility) with the mouse at \(pt(c)) in \(ms())"
                    + (ch.isEmpty ? "; nothing changed on screen when I looked again" : "; looked again: \(ch)")
            }
        }

        // 6. Not in that app: look everywhere else (other apps' windows and floating pills, notifications, the menu
        //    bar, the words on every screen) before saying anything.
        let rep = Seek.search(want, app: appName.isEmpty ? nil : appName, skipApp: true)
        let checkedApp = run.map { "\($0.localizedName ?? appName)'s Accessibility tree (\(nodes.count) items) and the words in its window" }
        var report = rep
        if let c = checkedApp { report.tried.insert(c, at: 0) }
        if report.hits.count >= nth {
            let h = report.hits[nth - 1]
            let c = CGPoint(x: h.rect.midX, y: h.rect.midY)
            let where_ = "\"\(h.label.prefix(60))\" in the \(h.source)"
            if dry { return "would click \(where_) at \(pt(c)) · found in \(ms())" }
            if batch, let why = Hands.batchStop(h.label) { return "error: " + why }
            if let el = h.el, let why = Hands.powerRefusal(el, h.label, pid: h.pid) { return "error: " + why }
            let (how, tried) = Seek.press(el: h.el, at: c, pid: h.pid, settle: settle)
            olog("click: \"\(want)\" found outside \(name.isEmpty ? "the front app" : name): \(h.source) → \(how.isEmpty ? "no change" : how)")
            let lead = run == nil ? "" : "it wasn't in \(name); "
            if how.isEmpty {
                return lead + "found \(where_) at \(pt(c)) and tried every way: \(tried.joined(separator: "; ")). Nothing changed " +
                    "when I looked again. Look at \(rep.zoom ?? "a /shot crop") before saying anything."
            }
            return lead + "found \(where_) and clicked it with \(how) in \(ms())"
        }
        let seen = AXQ.names(nodes, limit: 18)
        olog("click: \"\(want)\" not found anywhere (\(report.tried.count) places) in \(ms())")
        return "error: " + Seek.describe(report, want: want) + (seen.isEmpty ? "" : "\nIn \(name) I can see: \(seen)")
    }

    // MARK: /notify

    struct Banner {
        var el: AXUIElement
        var text: String
        var actions: [(name: String, raw: String)]
        var frame: CGRect?
    }

    /// Notification banners and alerts on screen now (Notification Center's own windows), newest first.
    static func banners() -> [Banner] {
        let runs = onMain { NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui") }
        guard let run = runs.first else { return [] }
        let app = AXUIElementCreateApplication(run.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 1.0)
        var out: [Banner] = []
        for w in (AXQ.attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
            for n in AXQ.walk(w, maxNodes: 600, seconds: 1) where n.subrole.hasPrefix("AXNotificationCenter") {
                var text = n.name
                if text.isEmpty {
                    text = AXQ.walk(n.el, maxNodes: 40, seconds: 0.3).filter { $0.role == "AXStaticText" }
                        .map { $0.value.isEmpty ? $0.name : $0.value }.joined(separator: " · ")
                }
                let acts: [(String, String)] = actions(n.el).compactMap { raw in
                    if raw == "AXPress" { return ("Open", raw) }
                    if raw.hasPrefix("AX") { return nil }
                    let first = raw.split(separator: "\n").first.map(String.init) ?? raw
                    let name = first.hasPrefix("Name:") ? String(first.dropFirst(5)) : first
                    return (name, raw)
                }
                out.append(Banner(el: n.el, text: text, actions: acts, frame: frame(n.el)))
            }
        }
        return out
    }

    /// GET /notify: Notification Center's banners, and (Dec 18) anything else that floats like one: another app's
    /// pill or banner window near the top of a screen. `press` never ends at "it isn't there" after one look: when
    /// Notification Center has no match, it searches everywhere (Seek) and finds the close button by looking.
    static func notify(_ q: [String: String]) throws -> String {
        let t0 = Date()
        let list = banners()
        // ?json=1: [{text, actions}] for scripts (notifications.py follows banners for watchers).
        if q["json"] != nil {
            let arr = list.map { ["text": $0.text, "actions": $0.actions.map(\.name)] as [String: Any] }
            let d = (try? JSONSerialization.data(withJSONObject: arr)) ?? Data("[]".utf8)
            return String(decoding: d, as: UTF8.self)
        }
        let press = q["press"].map(AXQ.norm) ?? ""
        let match = (q["match"] ?? "").trimmingCharacters(in: .whitespaces)
        func describe(_ i: Int, _ b: Banner) -> String {
            "\(i + 1). \(b.text) [\(b.actions.map(\.name).joined(separator: ", "))]"
        }
        guard !press.isEmpty else {
            let nc = list.isEmpty ? "Notification Center: no banners on screen." :
                list.enumerated().map { describe($0.offset, $0.element) }.joined(separator: "\n")
            return nc + "\n" + Seek.floatersReport()
        }
        let aliases: [String: [String]] = ["open": ["open", "show", "click", "tap"], "close": ["close", "dismiss", "clear", "x", "exit", "hide", "remove"],
                                           "show": ["show details", "show", "expand"]]
        let wanted = aliases.first { $0.value.contains(press) }?.key ?? press

        // 1. A Notification Center banner.
        var pick: Banner?
        if !match.isEmpty {
            pick = list.first { AXQ.norm($0.text).contains(AXQ.norm(match)) || Seek.locateText(match, in: $0.text) }
        } else if let n = Int(q["n"] ?? ""), n >= 1, n <= list.count {
            pick = list[n - 1]
        } else {
            pick = list.first
        }
        if let pick {
            let act = pick.actions.first { AXQ.norm($0.name) == wanted }
                ?? pick.actions.first { AXQ.norm($0.name).contains(wanted) || wanted.contains(AXQ.norm($0.name)) }
                ?? (wanted == "open" ? pick.actions.first { AXQ.norm($0.name) == "show" } : nil)
            if let act {
                if let f = pick.frame { moveOverlay(CGPoint(x: f.midX, y: f.midY)); JarvisFX.target(f, label: act.name) }
                let r = AXUIElementPerformAction(pick.el, act.raw as CFString)
                if r == .success {
                    // Look again: a close or open should take the banner away.
                    var still = true
                    for _ in 0..<8 where still { usleep(90_000); still = banners().contains { $0.text == pick.text } }
                    olog("notify: pressed \(act.name) on \"\(pick.text.prefix(80))\"\(still ? " (still on screen)" : "")")
                    if !still || (wanted != "close" && wanted != "open") {
                        return "pressed \(act.name) on the notification \"\(pick.text.prefix(120))\"" + (still ? "" : "; looked again: it's gone")
                    }
                } else {
                    olog("notify: macOS refused \(act.name) (\(r.rawValue)); trying the screen")
                }
            }
            // No such button over Accessibility, or it didn't go away: find it by looking and click it.
            let h = Seek.Hit(label: pick.text, rect: pick.frame ?? .zero, source: "notification banner", app: "Notification Center",
                             pid: 0, el: pick.el, score: 120, window: pick.frame)
            if let f = pick.frame, f.width > 0 {
                return finish(h, wanted: wanted, press: q["press"] ?? press, gone: match.isEmpty ? nil : match, t0: t0,
                              lead: "Notification Center's own \"\(q["press"] ?? press)\" didn't take; ")
            }
            return "error: that notification has no \"\(q["press"] ?? "")\" button and no position on screen. It has: \(pick.actions.map(\.name).joined(separator: ", "))"
        }

        // 2. Not a Notification Center banner: another app's pill or banner, or anything on screen with those words.
        if !match.isEmpty {
            let rep = Seek.search(match)
            guard let h = rep.hits.first else {
                olog("notify: \"\(match)\" not found anywhere")
                return "error: " + Seek.describe(rep, want: match)
            }
            return finish(h, wanted: wanted, press: q["press"] ?? press, gone: wanted == "close" ? match : nil, t0: t0,
                          lead: "it's not a Notification Center banner; found it in the \(h.source). ", zoom: rep.zoom)
        }
        // No words: the floating thing nearest the top right.
        let fl = Seek.floaters().sorted { $0.frame.maxX - $0.frame.minY > $1.frame.maxX - $1.frame.minY }
        if let w = fl.first {
            let text = Seek.floaterText(w)
            let h = Seek.Hit(label: text.isEmpty ? "\(w.owner)'s floating window" : text, rect: w.frame,
                             source: "floating window of \(w.owner)", app: w.owner, pid: w.pid, el: nil, score: 60, window: w.frame)
            return finish(h, wanted: wanted, press: q["press"] ?? press, gone: nil, t0: t0,
                          lead: "Notification Center has none; the floating \(w.owner) window at \(Seek.box(w.frame)) (\(text.prefix(80))) is the one. ")
        }
        var rep = Seek.Report()
        rep.tried = ["Notification Center banners (none)", "floating banners and pills from every app (none near the top)"]
        (rep.shot, rep.zoom) = Seek.images(focus: nil)
        if rep.shot != nil { rep.tried.append("a fresh screenshot and a zoomed crop of the top right") }
        return "error: no banner found to press yet. Add match=<words on it>. " + Seek.describe(rep, want: "a banner")
    }

    /// Press `press` on a found banner/pill: close → its close button (Accessibility, else the ✕ seen on screen),
    /// open → the banner itself, anything else → the button with those words nearest it. Every route, checked.
    private static func finish(_ h: Seek.Hit, wanted: String, press: String, gone: String?, t0: Date, lead: String,
                               zoom: String? = nil) -> String {
        let secs = { String(format: "%.1f s", Date().timeIntervalSince(t0)) }
        let center = CGPoint(x: h.rect.midX, y: h.rect.midY)
        var el: AXUIElement?, p = center, what = "\"\(h.label.prefix(60))\""
        var pid = h.pid > 0 ? h.pid : (ownerAt(center) ?? 0)
        if wanted == "close" {
            guard let spot = Seek.closeButton(near: h) else {
                let (shot, z) = Seek.images(focus: h.rect)
                return lead + "error: found \(what) at \(Seek.box(h.rect)) but no close button yet (none over Accessibility, no ✕ read on " +
                    "screen next to it). Look at \(z ?? zoom ?? shot ?? "a /shot crop") with Read and click the ✕ with /click?at=x,y."
            }
            el = spot.el; p = spot.point; what = spot.how
            pid = ownerAt(p) ?? pid
        } else if wanted != "open" {
            let rep = Seek.search(press, images: false, budget: 4)
            if let b = rep.hits.min(by: { hypot($0.rect.midX - center.x, $0.rect.midY - center.y) < hypot($1.rect.midX - center.x, $1.rect.midY - center.y) }) {
                el = b.el; p = CGPoint(x: b.rect.midX, y: b.rect.midY); what = "\"\(b.label.prefix(40))\""; pid = b.pid > 0 ? b.pid : pid
            } else {
                return lead + "error: found \"\(h.label.prefix(60))\" but no \"\(press)\" button on it yet. " + Seek.describe(rep, want: press)
            }
        } else {
            el = h.el
        }
        let (how, tried) = Seek.press(el: el, at: p, pid: pid, settle: 1.0, gone: gone ?? (wanted == "close" ? h.label : nil),
                                      keyboardClose: wanted == "close")
        olog("notify: \(press) on \"\(h.label.prefix(60))\" (\(h.source)) → \(how.isEmpty ? "no change: \(tried.joined(separator: "; "))" : how)")
        if how.isEmpty {
            let (shot, z) = Seek.images(focus: h.rect)
            return lead + "pressed \(what) at \(Seek.pt(p)) every way (\(tried.joined(separator: "; "))) but when I looked again it was " +
                "still there. Look at \(z ?? shot ?? "a /shot crop") with Read, then /click?at=x,y on the right spot."
        }
        return lead + "pressed \(what) at \(Seek.pt(p)) with \(how) in \(secs())"
    }
}
