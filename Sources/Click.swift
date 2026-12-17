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
    static func showCursor(at p: CGPoint) {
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
        let appName = q["app"] ?? ""
        if ["notification", "notifications", "notificationcenter", "banner"].contains(AXQ.norm(appName).replacingOccurrences(of: " ", with: "")) {
            var nq = q
            nq["press"] = q["press"] ?? (want.isEmpty ? "open" : want)
            return try notify(nq)
        }
        let at = q["at"].flatMap { s -> CGPoint? in
            let v = s.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            return v.count == 2 ? CGPoint(x: v[0], y: v[1]) : nil
        }
        guard !want.isEmpty || at != nil else { throw PlayError.msg("say what to click: find=<its label or the words on it>, or at=x,y") }
        let run = try AXQ.running(appName)
        let name = run.localizedName ?? appName
        let app = AXQ.app(run)
        let method = AXQ.norm(q["method"] ?? "auto")
        let right = q["right"] == "1" || q["button"] == "right"
        let count = max(1, min(3, Int(q["count"] ?? (q["double"] == "1" ? "2" : "1")) ?? 1))
        let dry = q["dry"] == "1"
        let stay = q["stay"] == "1"
        let settle = min(3, max(0.15, Double(q["settle"] ?? "") ?? 0.7))
        let nth = max(1, Int(q["nth"] ?? "1") ?? 1)
        let target = try? Tracker.resolve(appName.isEmpty ? name : appName, wait: 0.4, title: q["window"])
        func ms() -> String { String(format: "%.2f s", Date().timeIntervalSince(t0)) }
        func pt(_ p: CGPoint) -> String { "\(Int(p.x)),\(Int(p.y))" }

        // A plain point: real mouse, verified.
        if let p = at, want.isEmpty {
            if dry { return "would click \(name) at \(pt(p)) with the mouse" }
            let before = look(app, name, title: q["window"], target: target)
            showCursor(at: p)
            if let why = mouse(p, run: run, right: right, count: count, stay: stay) { return "error: couldn't click: \(why)" }
            let c = changed(since: before, app: app, settle: settle)
            return "clicked \(name) at \(pt(p)) with the mouse in \(ms())" + (c.isEmpty ? "; nothing changed on screen yet" : "; \(c)")
        }

        // 1. Find it in the Accessibility tree: the window in front (or the named one), then the app's other
        //    windows, sheets and open menus.
        var nodes: [AXQ.Node] = []
        var hits: [Hit] = []
        var area: CGRect? = target?.frame
        if method != "text" && method != "screen" {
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
        }

        if hits.count >= nth {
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
            if let c = center { showCursor(at: c) }
            let before = look(app, name, title: q["window"], target: target)

            // 2. Press it over Accessibility.
            var how = ""
            if method != "mouse" && count == 1 {
                let acts = actions(el)
                let role = AXQ.str(el, kAXRoleAttribute)
                if right, acts.contains("AXShowMenu") {
                    if AXUIElementPerformAction(el, "AXShowMenu" as CFString) == .success { how = "Accessibility (menu)" }
                } else if !right, fields.contains(role) {
                    if AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success {
                        how = "Accessibility (focused the field)"
                    }
                } else if !right {
                    for a in ["AXPress", "AXConfirm", "AXPick", "AXOpen"] where acts.contains(a) {
                        if AXUIElementPerformAction(el, a as CFString) == .success { how = "Accessibility"; break }
                    }
                }
            }
            if !how.isEmpty {
                let c = changed(since: before, app: app, settle: settle)
                if !c.isEmpty || method == "ax" || center == nil {
                    olog("click: \(what) in \(name) via \(how) in \(ms())\(c.isEmpty ? ", no change seen" : "")")
                    return "clicked \(what) in \(name) with \(how) in \(ms())" + others
                        + (c.isEmpty ? "; nothing changed on screen (it may need a moment, or try method=mouse)" : "; \(c)")
                }
                olog("click: \(what) in \(name): AX press showed no change, trying the mouse")
            }

            // 3. The real mouse at its center.
            guard let c = center else {
                return "error: found \(what) in \(name) but it has no position on screen and doesn't take a press"
            }
            if let why = mouse(c, run: run, right: right, count: count, stay: stay) {
                return "error: found \(what) at \(pt(c)) but couldn't click it: \(why)"
            }
            let ch = changed(since: before, app: app, settle: settle)
            let pre = how.isEmpty ? "" : "pressed it over Accessibility with no visible change, then "
            olog("click: \(what) in \(name) with the mouse at \(pt(c)) in \(ms())\(ch.isEmpty ? ", no change seen" : "")")
            return "clicked \(what) in \(name): \(pre)the mouse at \(pt(c)) in \(ms())" + others
                + (ch.isEmpty ? "; nothing changed on screen yet" : "; \(ch)")
        }

        // 4. Not in the tree: find the words on screen and click them with the mouse.
        if method != "ax", Tracker.hasPermission(), let win = Pointer.window(appName.isEmpty ? name : appName) {
            let lines = (try? Pointer.shared.ocr(win)) ?? []
            let rects = Pointer.locate(want, in: lines, all: true)
            if rects.count >= nth {
                let r = rects[nth - 1]
                let c = CGPoint(x: r.midX, y: r.midY)
                if dry { return "would click the words \"\(want)\" seen on screen in \(name) at \(pt(c)) · found in \(ms())" }
                let before = look(app, name, title: q["window"], target: target)
                showCursor(at: c)
                if let why = mouse(c, run: run, right: right, count: count, stay: stay) {
                    return "error: saw \"\(want)\" at \(pt(c)) but couldn't click it: \(why)"
                }
                let ch = changed(since: before, app: app, settle: settle)
                olog("click: \"\(want)\" in \(name) by screen text at \(pt(c)) in \(ms())")
                return "clicked the words \"\(want)\" in \(name) (found on screen, not in Accessibility) with the mouse at \(pt(c)) in \(ms())"
                    + (ch.isEmpty ? "; nothing changed on screen yet" : "; \(ch)")
            }
        }
        let seen = AXQ.names(nodes, limit: 18)
        return "error: no \"\(want)\" in \(name)" + (seen.isEmpty ? "" : ". I can see: \(seen)")
            + ". Try other words, role=, window=, or /shot and at=x,y"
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

    static func notify(_ q: [String: String]) throws -> String {
        let list = banners()
        let press = q["press"].map(AXQ.norm) ?? ""
        if list.isEmpty {
            return press.isEmpty ? "no notifications on screen" : "error: no notification is on screen to press (they leave after a few seconds; Notification Center keeps older ones)"
        }
        func describe(_ i: Int, _ b: Banner) -> String {
            "\(i + 1). \(b.text) [\(b.actions.map(\.name).joined(separator: ", "))]"
        }
        guard !press.isEmpty else { return list.enumerated().map { describe($0.offset, $0.element) }.joined(separator: "\n") }
        var pick = list[0]
        if let m = q["match"].map(AXQ.norm), !m.isEmpty {
            guard let b = list.first(where: { AXQ.norm($0.text).contains(m) }) else {
                return "error: no notification mentions \"\(q["match"] ?? "")\". On screen:\n"
                    + list.enumerated().map { describe($0.offset, $0.element) }.joined(separator: "\n")
            }
            pick = b
        } else if let n = Int(q["n"] ?? ""), n >= 1, n <= list.count {
            pick = list[n - 1]
        }
        let aliases: [String: [String]] = ["open": ["open", "show", "click"], "close": ["close", "dismiss", "clear", "x"],
                                           "show": ["show details", "show", "expand"]]
        let wanted = aliases.first { $0.value.contains(press) }?.key ?? press
        let act = pick.actions.first { AXQ.norm($0.name) == wanted }
            ?? pick.actions.first { AXQ.norm($0.name).contains(wanted) || wanted.contains(AXQ.norm($0.name)) }
            ?? (wanted == "open" ? pick.actions.first { AXQ.norm($0.name) == "show" } : nil)
        guard let act else {
            return "error: that notification has no \"\(q["press"] ?? "")\" button. It has: \(pick.actions.map(\.name).joined(separator: ", "))"
        }
        if let f = pick.frame { showCursor(at: CGPoint(x: f.midX, y: f.midY)) }
        let r = AXUIElementPerformAction(pick.el, act.raw as CFString)
        guard r == .success else { return "error: macOS refused \"\(act.name)\" on that notification (\(r.rawValue))" }
        olog("notify: pressed \(act.name) on \"\(pick.text.prefix(80))\"")
        return "pressed \(act.name) on the notification \"\(pick.text.prefix(120))\""
    }
}
