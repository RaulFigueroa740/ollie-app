import AppKit
import ApplicationServices

/// Everyday GUI work in one call each (Dec 22: "click little buttons, navigate menus and windows, scroll, click anywhere,
/// type, press keys", "harder multi-step tasks across apps, with checks along the way"). Before, only clicking (`/click`)
/// had a fast verified path; menus, scrolling, typing into a named field and arranging windows were each a model step
/// (1.5-4 s) per action, and "scroll up in the chat" failed outright.
///
///   GET  /menu?app=X[&path=File > Export…]      run a menu item over Accessibility (no path = list what's there)
///   GET  /scroll?app=X&dir=down[&amount=0.8]    scroll bar over Accessibility, else the wheel; `to=top|bottom`, `find=words`
///   POST /type?app=X[&into=Search][&clear=1][&enter=1]   type into a field found by its label, then read it back
///   GET  /window?app=X&do=list|front|left|…     arrange windows
///   POST /do  {"app":"Safari","steps":[…]}      all of these (and go, open, click, key, wait, see, gone) in one call,
///                                               each step checked, stopping at the first that fails
///
/// What stays protected, here and not only in the persona:
///   - never types into a password field (`passwordField`; /input checks it too);
///   - Apple menu Sleep / Restart / Shut Down / Lock / Log Out only when the user's words ask for it (`PowerGuard.check`,
///     /click checks it too), and closing or quitting by key or menu follows the same close rule as everywhere;
///   - /do never presses a pay/buy/send-money or sign-in button: the batch stops there, so the yes comes first.
enum Hands {

    // MARK: what stays protected

    private static let payWords = #"\b(pay|buy|purchase|order now|place (your |my |the )?order|submit (your |my |the )?order|complete (your |my |the )?(order|purchase|payment)|confirm (and pay|(your |my |the )?(order|purchase|payment|transfer))|check ?out|subscribe|donate|send money|transfer|start (free )?trial|add (credit |debit )?card|trade|sell|zelle|venmo|cash app)\b"#
    private static let signWords = #"^(log ?in|sign ?in|log ?on|sign ?up|create (an |your )?account|continue with (google|apple|facebook|microsoft|email)|sign in with .*|use (a )?passkey)\b"#
    private static let secretWords = #"\b(password|passcode|passwort|contraseña|pin|cvv|cvc|security code|verification code|one time code|2fa|otp)\b"#

    static func pays(_ label: String) -> Bool { AXQ.norm(label).range(of: payWords, options: .regularExpression) != nil }
    static func signsIn(_ label: String) -> Bool { AXQ.norm(label).range(of: signWords, options: .regularExpression) != nil }

    /// Why a batch may not press this, or nil.
    static func batchStop(_ label: String) -> String? {
        if pays(label) { return "“\(label.prefix(50))” may spend or move money, so the batch stops before it. Ask the user first (SAFETY); after their yes, press it on its own with /click. If it surely costs nothing, just press it with /click" }
        if signsIn(label) { return "“\(label.prefix(50))” is a sign-in, and signing in is the user's job. Tell them what to sign in to (a plain link that only opens another page can be pressed with /click)" }
        return nil
    }

    /// A field whose contents are secret: a real password box, or one labelled as a password or code.
    static func passwordField(_ el: AXUIElement) -> Bool {
        if AXQ.str(el, kAXSubroleAttribute) == "AXSecureTextField" || AXQ.str(el, kAXRoleAttribute) == "AXSecureTextField" { return true }
        guard SmartClick.fields.contains(AXQ.str(el, kAXRoleAttribute)) else { return false }
        let label = [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue"].map { AXQ.str(el, $0) }.joined(separator: " ")
        return AXQ.norm(label).range(of: secretWords, options: .regularExpression) != nil
    }
    static let passwordWhy = "that's a password or code field: Ollie never types those. Ask the user to fill it in"

    static func focused(_ pid: pid_t? = nil) -> AXUIElement? {
        guard let p = pid ?? onMain({ NSWorkspace.shared.frontmostApplication?.processIdentifier }) else { return nil }
        let app = AXUIElementCreateApplication(p)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let f = AXQ.attr(app, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() else { return nil }
        return (f as! AXUIElement)
    }

    static func powerItem(_ s: String) -> Bool {
        AXQ.norm(s).range(of: #"^(shut ?down|restart|sleep|lock screen|log ?out)\b"#, options: .regularExpression) != nil
    }

    /// Pressing this menu item is a power action (Apple menu): nil if the user's words ask for it, else why not.
    static func powerRefusal(_ label: String) -> String? {
        guard powerItem(label) else { return nil }
        return PowerGuard.check(tool: "mcp__cua-driver__invoke_menu", input: ["path": ["Apple", label]], strict: true)
    }

    /// The same for a menu item or button already found: only when it really sits in the Apple menu, or in macOS's own
    /// "Are you sure you want to restart?" dialog.
    static func powerRefusal(_ el: AXUIElement, _ label: String, pid: pid_t) -> String? {
        guard powerItem(label) else { return nil }
        if NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.loginwindow" { return powerRefusal(label) }
        var cur = SmartClick.parent(el)
        for _ in 0..<5 {
            guard let c = cur else { break }
            if AXQ.str(c, kAXRoleAttribute) == "AXMenuBarItem" { return AXQ.str(c, kAXTitleAttribute) == "Apple" ? powerRefusal(label) : nil }
            cur = SmartClick.parent(c)
        }
        return nil
    }

    /// Closing or quitting needs the user's words (or an app Ollie opened itself), whichever way it's done.
    private static func closeRefusal(_ key: String, pid: pid_t) -> String? {
        PowerGuard.check(tool: "mcp__cua-driver__hotkey", input: ["pid": Int(pid), "keys": ["cmd", key]])
    }

    private static func fail(_ s: String) -> PlayError { .msg(s) }
    private static func trusted() throws { if !AXIsProcessTrusted() { throw fail("Ollie needs Accessibility permission") } }
    private static func secs(_ t: Date) -> String { String(format: "%.2f s", Date().timeIntervalSince(t)) }

    // MARK: /menu

    static func splitPath(_ s: String) -> [String] {
        s.components(separatedBy: CharacterSet(charactersIn: ">→▸")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The best of `names` for `want`: exact, then starts with, then contains (punctuation and case don't count).
    static func bestName(_ want: String, _ names: [String]) -> Int? {
        let w = AXQ.norm(want), n = names.map(AXQ.norm)
        guard !w.isEmpty else { return nil }
        return n.firstIndex(of: w) ?? n.firstIndex { $0.hasPrefix(w) } ?? (w.count >= 3 ? n.firstIndex { $0.contains(w) } : nil)
    }

    static func menu(_ appName: String, _ path: [String]) throws -> String {
        try trusted()
        let t0 = Date()
        let run = try AXQ.running(appName)
        let name = run.localizedName ?? appName
        guard let b = AXQ.attr(AXQ.app(run), kAXMenuBarAttribute), CFGetTypeID(b) == AXUIElementGetTypeID() else { throw fail("\(name) has no menu bar") }
        func title(_ e: AXUIElement) -> String { AXQ.str(e, kAXTitleAttribute) }
        func enabled(_ e: AXUIElement) -> Bool { (AXQ.attr(e, kAXEnabledAttribute) as? Bool) ?? true }
        func list(_ els: [AXUIElement]) -> String {
            els.filter { !title($0).isEmpty }.prefix(60).map { title($0) + (enabled($0) ? "" : " (off)") }.joined(separator: ", ")
        }
        var items = AXQ.children(b as! AXUIElement)
        guard !path.isEmpty else { return "\(name)'s menus: \(list(items))" }
        var opened: AXUIElement?, top: AXUIElement?
        var walked: [String] = []
        defer { if let o = opened { AXUIElementPerformAction(o, kAXCancelAction as CFString) } }
        for (i, seg) in path.enumerated() {
            guard let k = bestName(seg, items.map(title)) else {
                throw fail("no \"\(seg)\" \(walked.isEmpty ? "in \(name)'s menu bar" : "under \(walked.joined(separator: " > "))"). There: \(list(items))")
            }
            let el = items[k]
            walked.append(title(el))
            if i == 0 { top = el }
            let subs = AXQ.children(el).filter { AXQ.str($0, kAXRoleAttribute) == "AXMenu" }
            if i < path.count - 1 || !subs.isEmpty {
                var inside = subs.first.map(AXQ.children) ?? []
                if inside.isEmpty {   // some apps fill a menu only when it opens
                    AXUIElementPerformAction(el, kAXPressAction as CFString)
                    if opened == nil { opened = el }
                    for _ in 0..<8 where inside.isEmpty { usleep(50_000); inside = AXQ.children(el).first.map(AXQ.children) ?? [] }
                }
                if i == path.count - 1 { return "\(walked.joined(separator: " > ")) has: \(list(inside))" }
                items = inside
                continue
            }
            let leaf = walked.last!, full = walked.joined(separator: " > ")
            if walked.first == "Apple", let why = powerRefusal(leaf) { throw fail(why) }
            let first = AXQ.norm(leaf).split(separator: " ").first.map(String.init) ?? ""
            if ["close", "quit"].contains(first), let why = closeRefusal(first == "quit" ? "q" : "w", pid: run.processIdentifier) { throw fail(why) }
            guard enabled(el) else { throw fail("\(full) is greyed out right now") }
            SmartClick.showCursor(on: el)
            if let top { Wow.menu(top, pid: run.processIdentifier) }
            var r = AXUIElementPerformAction(el, kAXPressAction as CFString)
            if r != .success && r != .cannotComplete {   // some items only work with the app in front
                RealInput.front(pid: run.processIdentifier)
                r = AXUIElementPerformAction(el, kAXPressAction as CFString)
            }
            opened = nil
            // cannotComplete: the item opened a dialog that keeps the app busy; the press took.
            guard r == .success || r == .cannotComplete else { throw fail("\(full) didn't take the press (\(r.rawValue))") }
            olog("menu: \(full) in \(name) in \(secs(t0))")
            return "chose \(full) in \(name) in \(secs(t0))"
        }
        throw fail("no menu item given")
    }

    // MARK: /scroll

    /// New scroll bar position (0…1) after moving `screens` screenfuls.
    static func scrolled(_ v: Double, screens: Double, visible: Double, content: Double) -> Double {
        let room = content - visible
        return room <= 1 ? v : min(1, max(0, v + screens * visible / room))
    }

    static func scroll(_ q: [String: String]) throws -> String {
        try trusted()
        let t0 = Date()
        let run = try AXQ.running(q["app"] ?? "")
        let name = run.localizedName ?? "the app", pid = run.processIdentifier
        let app = AXQ.app(run)
        guard let win = AXQ.contentWindow(app), let wf = SmartClick.frame(win) else { throw fail("\(name) has no window open") }

        // To some words: the element itself is asked to come into view.
        if let want = (q["find"] ?? q["text"])?.nilIfEmpty {
            var nodes = WebLoad.webArea(pid: pid).map { AXQ.search($0, text: want) } ?? []
            var hits = SmartClick.matches(nodes, want, roles: nil, area: nil)
            if hits.isEmpty { nodes = AXQ.walk(win, maxNodes: 9000, seconds: 2.5); hits = SmartClick.matches(nodes, want, roles: nil, area: nil) }
            guard let h = hits.first else { throw fail("no \"\(want)\" in \(name)'s window to scroll to (a long list may load more as it scrolls: /scroll&dir=down, then look again)") }
            var el: AXUIElement? = h.node.el
            if let f = h.frame { Wow.scroll(wf, f.midY < wf.midY ? "up" : "down") }
            for _ in 0..<4 {
                guard let e = el else { break }
                if SmartClick.actions(e).contains("AXScrollToVisible"), AXUIElementPerformAction(e, "AXScrollToVisible" as CFString) == .success {
                    usleep(200_000)
                    let seen = SmartClick.frame(h.node.el).map { wf.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? false
                    return "scrolled \(name) to \"\(want)\" in \(secs(t0))" + (seen ? "; it's in view" : "; couldn't confirm it's in view, look once")
                }
                el = SmartClick.parent(e)
            }
            // It can't be asked to: work out where the words are and move the scroll bar there (text views, native lists).
            if bring(h.node.el, want) { return "scrolled \(name) to \"\(want)\" in \(secs(t0)); it's in view" }
            throw fail("found \"\(want)\" but \(name) can't scroll straight to it; use dir=down or dir=up")
        }

        let to = q["to"]?.lowercased() ?? ""
        let dir = to == "top" ? "up" : to == "bottom" ? "down" : (q["dir"] ?? q["direction"] ?? "down").lowercased()
        guard ["up", "down", "left", "right"].contains(dir) else { throw fail("dir is up, down, left or right (or to=top, to=bottom)") }
        let sideways = dir == "left" || dir == "right"
        let sign: Double = dir == "down" || dir == "right" ? 1 : -1
        let amount = to.isEmpty ? min(20, max(0.05, Double(q["amount"] ?? "") ?? 0.8)) : 1000
        let at = pair(q["at"])

        // 1. The scroll bar's own value: works in the background, no pointer.
        var areas: [(AXUIElement, CGRect)] = []
        for n in AXQ.walk(win, maxNodes: 2500, seconds: 0.8) where n.role == "AXScrollArea" {
            guard let f = SmartClick.frame(n.el) else { continue }
            if let at, !f.contains(at) { continue }
            areas.append((n.el, f))
        }
        // The biggest one, or with at=x,y the innermost one there.
        areas.sort { a, b in
            let x = a.1.width * a.1.height, y = b.1.width * b.1.height
            return at == nil ? x > y : x < y
        }
        for (area, f) in areas {
            guard let b = AXQ.attr(area, sideways ? kAXHorizontalScrollBarAttribute : kAXVerticalScrollBarAttribute),
                  CFGetTypeID(b) == AXUIElementGetTypeID() else { continue }
            let bar = b as! AXUIElement
            guard let v = (AXQ.attr(bar, kAXValueAttribute) as? NSNumber)?.doubleValue else { continue }
            let inner = AXQ.children(area).filter { AXQ.str($0, kAXRoleAttribute) != "AXScrollBar" }.compactMap(SmartClick.frame)
            let visible = Double(sideways ? f.width : f.height)
            let content = Double(inner.map { sideways ? $0.width : $0.height }.max() ?? 0)
            guard content > visible + 1 else { continue }
            if sign > 0 ? v >= 0.999 : v <= 0.001 { return "\(name) is already at the \(edge(dir))" }
            let new = scrolled(v, screens: amount * sign, visible: visible, content: content)
            guard AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: new)) == .success else { continue }
            usleep(60_000)
            let now = (AXQ.attr(bar, kAXValueAttribute) as? NSNumber)?.doubleValue ?? v
            if abs(now - v) > 0.0005 {
                Wow.scroll(f, dir)
                return "scrolled \(name) \(dir) in \(secs(t0)), now \(Int((now * 100).rounded()))% of the way" + (now >= 0.999 || now <= 0.001 ? " (the \(edge(dir)))" : "")
            }
        }

        // 2. The wheel, over the window (Chrome, Claude and other Electron apps have no scroll bar to set).
        let p = at ?? CGPoint(x: wf.midX, y: wf.midY)
        RealInput.front(pid: pid, title: q["window"])
        for _ in 0..<10 where SmartClick.ownerAt(p) != pid { usleep(60_000) }
        guard SmartClick.ownerAt(p) == pid else { throw fail("something is on top of \(name) at \(Int(p.x)),\(Int(p.y)); give at=x,y inside it") }
        let target = try? Tracker.resolve(name, wait: 0.3, title: q["window"])
        let look = SmartClick.look(app, name, title: q["window"], target: target)
        let back = CGEvent(source: nil)?.location
        SmartClick.showCursorAsync(at: p, press: false)
        Wow.scroll(wf, dir)
        RealInput.move(p)
        usleep(20_000)
        RealInput.wheel(dx: sideways ? -sign * amount * Double(wf.width) : 0, dy: sideways ? 0 : -sign * amount * Double(wf.height), at: p)
        let c = SmartClick.changed(since: look, app: app, settle: 0.5)
        if let back { CGWarpMouseCursorPosition(back); CGAssociateMouseAndMouseCursorPosition(1) }
        return "scrolled \(name) \(dir) with the wheel in \(secs(t0))" + (c.isEmpty ? "; nothing moved: it's at the \(edge(dir)), or another part scrolls (give at=x,y over it)" : "; \(c)")
    }

    /// Where `want` sits on screen (also when it's scrolled out of view): the words inside a text view, else the element.
    private static func spot(_ el: AXUIElement, _ want: String) -> CGRect? {
        if AXQ.str(el, kAXRoleAttribute) == "AXTextArea" {
            let r = (SmartClick.valueOf(el) as NSString).range(of: want, options: [.caseInsensitive, .diacriticInsensitive])
            var c = CFRange(location: r.location, length: r.length)
            guard r.location != NSNotFound, let a = AXValueCreate(.cfRange, &c) else { return nil }
            var v: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(el, kAXBoundsForRangeParameterizedAttribute as CFString, a, &v) == .success,
                  let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
            var out = CGRect.zero
            return AXValueGetValue(v as! AXValue, .cgRect, &out) ? out : nil
        }
        return SmartClick.frame(el)
    }

    /// Moves the scroll bar around `el` until the words are in the middle. true only once they're really in view.
    private static func bring(_ el: AXUIElement, _ want: String) -> Bool {
        var up: AXUIElement? = el
        for _ in 0..<12 {
            guard let a = up, AXQ.str(a, kAXRoleAttribute) != "AXScrollArea" else { break }
            up = SmartClick.parent(a)
        }
        guard let area = up, let f = SmartClick.frame(area),
              let b = AXQ.attr(area, kAXVerticalScrollBarAttribute), CFGetTypeID(b) == AXUIElementGetTypeID() else { return false }
        let bar = b as! AXUIElement
        let content = AXQ.children(area).filter { AXQ.str($0, kAXRoleAttribute) != "AXScrollBar" }.compactMap(SmartClick.frame).map(\.height).max() ?? 0
        for _ in 0..<3 {
            guard let r = spot(el, want), let v = (AXQ.attr(bar, kAXValueAttribute) as? NSNumber)?.doubleValue else { return false }
            if f.insetBy(dx: -4000, dy: 0).contains(r) { return true }
            let new = scrolled(v, screens: Double((r.midY - f.midY) / f.height), visible: Double(f.height), content: Double(content))
            guard AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: new)) == .success else { return false }
            usleep(80_000)
        }
        return spot(el, want).map { f.insetBy(dx: -4000, dy: 0).contains($0) } ?? false
    }

    private static func edge(_ dir: String) -> String { ["up": "top", "down": "bottom", "left": "left end", "right": "right end"][dir] ?? "end" }

    private static func pair(_ s: String?) -> CGPoint? {
        let v = (s ?? "").split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        return v.count == 2 ? CGPoint(x: v[0], y: v[1]) : nil
    }

    // MARK: /type

    static func type(_ text: String, _ q: [String: String]) throws -> String {
        try trusted()
        let t0 = Date()
        let run = try AXQ.running(q["app"] ?? "")
        let name = run.localizedName ?? "the app", pid = run.processIdentifier
        let clear = q["clear"] == "1", enter = q["enter"] == "1"
        guard !text.isEmpty || clear || enter else { throw fail("no text to type (put it in the body)") }
        let app = AXQ.app(run)
        if let into = q["into"]?.nilIfEmpty {
            var hit: SmartClick.Hit?
            let end = Date().addingTimeInterval(WebLoad.isBrowser(run) ? 2 : 0.8)
            repeat {
                let area = AXQ.windows(app).first.flatMap(SmartClick.frame)
                for root in AXQ.windows(app).prefix(4) where hit == nil {
                    hit = SmartClick.matches(AXQ.walk(root, maxNodes: 9000, seconds: 2), into, roles: SmartClick.fields, area: area).first
                }
                if hit == nil { usleep(150_000) }
            } while hit == nil && Date() < end
            guard let el = hit?.node.el else {
                // Name what is there, so the next try is right instead of another look.
                let there = AXQ.windows(app).prefix(4).flatMap { AXQ.walk($0, maxNodes: 9000, seconds: 1.5) }.filter { SmartClick.fields.contains($0.role) }
                    .map { n in [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue"].map { AXQ.str(n.el, $0) }.first { !$0.isEmpty } ?? "one with no label" }
                throw fail("no text field called \"\(into)\" in \(name). " + (there.isEmpty ? "It shows no text fields" : "Fields there: \(there.prefix(12).joined(separator: ", "))"))
            }
            if passwordField(el) { throw fail(passwordWhy) }
            RealInput.front(pid: pid, title: q["window"])
            AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            usleep(60_000)
            if focused(pid).map({ !CFEqual($0, el) }) ?? true, let f = SmartClick.frame(el) {   // it wants a real click
                if let why = SmartClick.mouse(CGPoint(x: f.midX, y: f.midY), run: run, right: false, count: 1, stay: false) { throw fail("couldn't click into \"\(into)\": \(why)") }
                usleep(80_000)
            }
        } else {
            RealInput.front(pid: pid, title: q["window"])
        }
        guard onMain({ NSWorkspace.shared.frontmostApplication?.processIdentifier }) == pid else { throw fail("\(name) didn't come to the front, so nothing was typed") }
        guard let f = focused(pid) else { throw fail("nothing in \(name) has the keyboard; give into=<the field's label>") }
        if passwordField(f) { throw fail(passwordWhy) }
        SmartClick.showCursorAtFocus(label: "“\(text.prefix(26))”")
        if clear { _ = RealInput.combo("cmd+a"); usleep(30_000); if text.isEmpty { _ = RealInput.combo("delete") } }
        RealInput.type(text, perCharMs: text.count > 80 ? 3 : 8)
        usleep(80_000)
        let now = SmartClick.valueOf(f)
        var out = "typed \(text.count) characters into \(q["into"].map { "\"\($0)\"" } ?? "the focused field") in \(name)"
        if !text.isEmpty {
            let landed = AXQ.norm(now).contains(AXQ.norm(String(text.suffix(40))))
            if landed { out += "; read back: it's there" }
            else if now.isEmpty { out += "; the field can't be read back, look once if it matters" }
            else { throw fail("typed into \(name), but the field reads \"\(now.prefix(80))\". Look before going on") }
        }
        if enter { _ = RealInput.combo("return"); out += "; pressed Return" }
        olog("type: \(text.count) chars in \(name) in \(secs(t0))")
        return out + " (\(secs(t0)))"
    }

    // MARK: /window

    static let places = ["left", "right", "top", "bottom", "fill", "center"]

    /// Where a window goes on a screen's usable area (top-left coordinates).
    static func place(_ how: String, _ r: CGRect, size: CGSize) -> CGRect {
        switch how {
        case "left": return CGRect(x: r.minX, y: r.minY, width: (r.width / 2).rounded(), height: r.height)
        case "right": return CGRect(x: r.minX + (r.width / 2).rounded(), y: r.minY, width: (r.width / 2).rounded(), height: r.height)
        case "top": return CGRect(x: r.minX, y: r.minY, width: r.width, height: (r.height / 2).rounded())
        case "bottom": return CGRect(x: r.minX, y: r.minY + (r.height / 2).rounded(), width: r.width, height: (r.height / 2).rounded())
        case "fill": return r
        default:
            let w = min(size.width, r.width), h = min(size.height, r.height)
            return CGRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h)
        }
    }

    static func window(_ q: [String: String]) throws -> String {
        try trusted()
        let run = try AXQ.running(q["app"] ?? "")
        let name = run.localizedName ?? "the app", pid = run.processIdentifier
        let app = AXQ.app(run)
        let what = (q["do"] ?? "list").lowercased()
        var wins = AXQ.windows(app).filter { AXQ.str($0, kAXRoleAttribute) == "AXWindow" }
        if let t = q["window"].map(AXQ.norm), !t.isEmpty { wins = wins.filter { AXQ.norm(AXQ.str($0, kAXTitleAttribute)).contains(t) } }
        if what == "list" {
            return wins.isEmpty ? "\(name) has no windows open" : wins.map { w in
                let f = SmartClick.frame(w) ?? .zero
                return "“\(AXQ.str(w, kAXTitleAttribute))” at \(Int(f.minX)),\(Int(f.minY)) size \(Int(f.width))x\(Int(f.height))"
                    + ((AXQ.attr(w, kAXMinimizedAttribute) as? Bool) == true ? " (minimized)" : "") + ((AXQ.attr(w, "AXFullScreen") as? Bool) == true ? " (full screen)" : "")
            }.joined(separator: "\n")
        }
        guard let w = wins.first(where: { AXQ.str($0, kAXSubroleAttribute) == "AXStandardWindow" }) ?? wins.first else {
            throw fail(q["window"] == nil ? "\(name) has no window open" : "\(name) has no window like \"\(q["window"]!)\"")
        }
        func set(_ k: String, _ v: Bool) -> Bool { AXUIElementSetAttributeValue(w, k as CFString, v ? kCFBooleanTrue : kCFBooleanFalse) == .success }
        switch what {
        case "front":
            if (AXQ.attr(w, kAXMinimizedAttribute) as? Bool) == true { _ = set(kAXMinimizedAttribute, false) }
            AXUIElementPerformAction(w, kAXRaiseAction as CFString)
            guard RealInput.front(pid: pid) else { throw fail("\(name) didn't come to the front") }
            Wow.open(pid: pid)
            return "\(name) is in front"
        case "min", "minimize":
            guard set(kAXMinimizedAttribute, true) else { throw fail("\(name)'s window can't be minimized") }
            return "minimized \(name)'s window"
        case "restore", "unmin":
            guard set(kAXMinimizedAttribute, false) else { throw fail("couldn't bring \(name)'s window back") }
            Wow.settles(pid, after: 0.6)
            return "\(name)'s window is back"
        case "full", "unfull":
            guard set("AXFullScreen", what == "full") else { throw fail("\(name)'s window can't do that") }
            Wow.settles(pid)
            return what == "full" ? "\(name) is full screen" : "\(name) is out of full screen"
        case "close": throw fail("close it with /do {\"key\":\"cmd+w\"}, or its own menu (File > Close…), when the user asked to")
        default: break
        }
        guard places.contains(what) || what == "move" else { throw fail("do is list, front, min, restore, full, unfull, move (x,y,w,h), \(places.joined(separator: ", "))") }
        if (AXQ.attr(w, "AXFullScreen") as? Bool) == true { _ = set("AXFullScreen", false); usleep(900_000) }
        let old = SmartClick.frame(w) ?? CGRect(x: 0, y: 40, width: 900, height: 700)
        var to = old
        if what == "move" {
            func n(_ k: String, _ d: CGFloat) -> CGFloat { Double(q[k] ?? "").map { CGFloat($0) } ?? d }
            to = CGRect(x: n("x", old.minX), y: n("y", old.minY), width: n("w", old.width), height: n("h", old.height))
        } else {
            let screen: CGRect? = onMain {
                if let s = q["screen"]?.lowercased() { return Quick.screenRect(s.contains("mon") || s.contains("ext") ? .external : .builtin) }
                guard let top = NSScreen.screens.first?.frame.maxY else { return nil }
                let all = NSScreen.screens.map { s in CGRect(x: s.visibleFrame.minX, y: top - s.visibleFrame.maxY, width: s.visibleFrame.width, height: s.visibleFrame.height) }
                return all.first { $0.contains(CGPoint(x: old.midX, y: old.midY)) } ?? all.first
            }
            guard let screen else { throw fail("couldn't find that screen") }
            to = place(what, screen, size: old.size)
        }
        var o = to.origin, s = to.size
        // Position, size, position: a window too big for its new spot is pushed back by macOS until it's smaller.
        if let v = AXValueCreate(.cgPoint, &o) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v) }
        if let v = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, v) }
        if let v = AXValueCreate(.cgPoint, &o) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v) }
        usleep(80_000)
        let f = SmartClick.frame(w) ?? .zero
        guard abs(f.minX - to.minX) < 40, abs(f.minY - to.minY) < 40 else { throw fail("\(name)'s window didn't go there; it's at \(Int(f.minX)),\(Int(f.minY)) size \(Int(f.width))x\(Int(f.height))") }
        Wow.move(old, f)
        return "\(name)'s window is at \(Int(f.minX)),\(Int(f.minY)) size \(Int(f.width))x\(Int(f.height))"
    }

    // MARK: checks (`see`, `gone`)

    /// The words are in the app's window: its Accessibility text first, then the screen itself.
    static func sees(_ want: String, _ appName: String, ocr: Bool) -> Bool {
        let w = AXQ.norm(want)
        guard !w.isEmpty, let run = try? AXQ.running(appName) else { return false }
        let has = { (nodes: [AXQ.Node]) in nodes.contains { n in [n.name, n.alt, n.value].contains { AXQ.norm($0).contains(w) } } }
        if WebLoad.isBrowser(run), let web = WebLoad.webArea(pid: run.processIdentifier), has(AXQ.search(web, text: want, limit: 5)) { return true }
        for win in AXQ.windows(AXQ.app(run)).prefix(3) where has(AXQ.walk(win, maxNodes: 9000, seconds: 1.5)) { return true }
        guard ocr, Tracker.hasPermission(), let win = Pointer.window(run.localizedName ?? appName), let lines = try? Pointer.shared.ocr(win) else { return false }
        return !Pointer.locate(want, in: lines, all: false).isEmpty
    }

    // MARK: /do

    static let verbs = ["go", "open", "click", "type", "key", "menu", "scroll", "window", "see", "gone", "wait"]

    /// Step values as the strings the one-call endpoints take.
    static func strings(_ o: [String: Any]) -> [String: String] {
        o.compactMapValues { v in
            if let s = v as? String { return s }
            if let n = v as? NSNumber { return CFGetTypeID(n) == CFBooleanGetTypeID() ? (n.boolValue ? "1" : "0") : "\(n)" }
            if let a = v as? [NSNumber] { return a.map { "\($0)" }.joined(separator: ",") }
            return nil
        }
    }

    static func verb(_ s: [String: Any]) -> String? { verbs.first { s[$0] != nil } }

    static func batch(_ body: Data) throws -> String {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], let steps = obj["steps"] as? [[String: Any]], !steps.isEmpty else {
            throw fail(#"send JSON: {"app":"Safari","steps":[{"go":"https://…"},{"click":"New"},{"type":"hi","into":"Title"},{"see":"Saved"}]}"#)
        }
        guard steps.count <= 60 else { throw fail("60 steps at most in one call; split it") }
        // The whole list is checked before anything moves, so a typo can't leave a job half done.
        for (i, s) in steps.enumerated() where verb(s) == nil {
            throw fail("step \(i + 1) has no action (\(s.keys.sorted().joined(separator: ", "))); use \(verbs.joined(separator: ", ")). Nothing was done")
        }
        let gen = Shot.waitGen, t0 = Date()
        var app = obj["app"] as? String ?? ""
        var lines: [String] = []
        for (i, s) in steps.enumerated() {
            if Shot.waitGen != gen { throw fail("stopped by the user before step \(i + 1). Done: \(i == 0 ? "nothing" : "\n" + lines.joined(separator: "\n"))") }
            if let a = s["app"] as? String { app = a }
            let v = verb(s)!, t = Date()
            var out: String, ok = true
            do { out = try step(v, s, app: &app, gen: gen); ok = !out.hasPrefix("error:") && !out.hasPrefix("tried to click") && !out.hasPrefix("cancelled") }
            catch { out = error.localizedDescription; ok = false }
            let skip = !ok && (s["optional"] as? Bool) == true
            lines.append("\(i + 1). \(ok ? "ok" : skip ? "skipped" : "FAILED") \(v) (\(secs(t))): \(out.replacingOccurrences(of: "error: ", with: "").prefix(ok ? 160 : 600))")
            if !ok && !skip {
                let left = steps.count - i - 1
                olog("do: stopped at step \(i + 1) of \(steps.count) (\(v)): \(out.prefix(160))")
                var seen = ""
                if let run = try? AXQ.running(app), let w = AXQ.contentWindow(AXQ.app(run)) { seen = AXQ.names(AXQ.walk(w, maxNodes: 3000, seconds: 0.8), limit: 24) }
                throw fail("stopped at step \(i + 1) of \(steps.count)\(left > 0 ? "; the \(left) after it didn't run" : "").\n" + lines.joined(separator: "\n")
                    + (seen.isEmpty ? "" : "\nIn \(app.isEmpty ? "the front app" : app) now: \(seen)") + "\nFix that step and send only what's left; don't redo the ones that are ok.")
            }
        }
        olog("do: \(steps.count) steps in \(secs(t0))")
        let skipped = lines.filter { $0.contains(". skipped ") }.count
        return (skipped == 0 ? "all \(steps.count) steps done" : "\(steps.count - skipped) steps done, \(skipped) optional skipped")
            + " in \(secs(t0))\n" + lines.joined(separator: "\n")
    }

    private static func step(_ v: String, _ s: [String: Any], app: inout String, gen: Int) throws -> String {
        var q = strings(s)
        q["app"] = app
        let main = q[v] ?? ""
        switch v {
        case "go":
            q["url"] = main
            if PageReader.browserName(app) == nil { q["app"] = nil }
            let r = WebLoad.http(q)
            app = q["app"] ?? PageReader.defaultBrowser()
            return r
        case "open":
            let isPath = main.hasPrefix("/") || main.hasPrefix("~")
            let path = (main as NSString).expandingTildeInPath
            if isPath, !FileManager.default.fileExists(atPath: path) { throw fail("no file at \(main)") }
            _ = Quick.shell("/usr/bin/open", isPath ? (app.isEmpty ? [path] : ["-a", app, path]) : ["-a", main])
            if isPath && app.isEmpty {
                usleep(600_000)
                let front = onMain { NSWorkspace.shared.frontmostApplication }
                app = front?.localizedName ?? ""
                Wow.open(app, pid: front?.processIdentifier)
                return "opened \(main) in \(app)"
            }
            if !isPath { app = main }
            Wow.open(app)
            let end = Date().addingTimeInterval(8)
            while Date() < end, Shot.waitGen == gen {
                if let run = try? AXQ.running(app), !AXQ.windows(AXQ.app(run)).isEmpty { return "\(run.localizedName ?? app) is open" }
                usleep(120_000)
            }
            throw fail("\(app) didn't show a window in 8 s")
        case "click":
            if pair(main) != nil { q["at"] = main } else { q["find"] = main }
            q["batch"] = "1"
            return try SmartClick.http(q)
        case "type": return try type(main, q)
        case "key": return try key(main, app: app, times: Int(q["times"] ?? "1") ?? 1)
        case "menu": return try menu(app, (s["menu"] as? [String]) ?? splitPath(main))
        case "scroll":
            if ["top", "bottom"].contains(main) { q["to"] = main } else if ["up", "down", "left", "right"].contains(main) { q["dir"] = main } else { q["find"] = main }
            return try scroll(q)
        case "window": q["do"] = main; q["window"] = q["title"]; return try window(q)
        case "wait":
            guard let n = Double(main) else { throw fail("wait takes seconds; to wait for words use see") }
            let end = Date().addingTimeInterval(min(120, max(0, n)))
            while Date() < end { if Shot.waitGen != gen { return "cancelled" }; usleep(100_000) }
            return "waited \(main) s"
        default:   // see, gone: the checks
            let end = Date().addingTimeInterval(min(600, max(0, Double(q["timeout"] ?? "") ?? 6)))
            let wantSeen = v == "see"
            repeat {
                if sees(main, app, ocr: false) == wantSeen, wantSeen || !sees(main, app, ocr: true) { return wantSeen ? "\"\(main)\" is there" : "\"\(main)\" is gone" }
                if Shot.waitGen != gen { return "cancelled" }
                usleep(250_000)
            } while Date() < end
            if wantSeen, sees(main, app, ocr: true) { return "\"\(main)\" is on screen" }
            throw fail(wantSeen ? "\"\(main)\" isn't showing" : "\"\(main)\" is still there")
        }
    }

    private static func key(_ k: String, app: String, times: Int) throws -> String {
        try trusted()
        let run = try AXQ.running(app)
        let parts = k.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.contains(where: { $0 == "cmd" || $0 == "command" }), let l = parts.last, l == "w" || l == "q",
           let why = closeRefusal(l, pid: run.processIdentifier) { throw fail(why) }
        guard RealInput.front(pid: run.processIdentifier) else { throw fail("\(run.localizedName ?? app) didn't come to the front, so the key wasn't pressed") }
        if ["return", "enter", "space"].contains(parts.last ?? ""), let f = focused(run.processIdentifier), !SmartClick.fields.contains(AXQ.str(f, kAXRoleAttribute)) {
            let label = [AXQ.str(f, kAXTitleAttribute), AXQ.str(f, kAXDescriptionAttribute)].first { !$0.isEmpty } ?? ""
            if let why = batchStop(label) { throw fail(why) }
        }
        SmartClick.showCursorAtFocus(label: "KEY \(k)")
        for _ in 0..<max(1, min(50, times)) {
            guard RealInput.combo(k) else { throw fail("can't press \"\(k)\" (unknown key, or one Ollie never presses)") }
            usleep(40_000)
        }
        return "pressed \(k)" + (times > 1 ? " \(min(50, times)) times" : "")
    }

    // MARK: self-test (`Ollie --hands-test`: matching and rules only, nothing is pressed)

    static func selfTest() -> Bool {
        var bad = 0
        func check(_ ok: Bool, _ what: String) { if !ok { bad += 1; print("FAIL: \(what)") } }
        for t in ["Pay", "Pay now", "Buy Now", "Place your order", "Checkout", "Check out", "Subscribe", "Send Money", "Confirm and pay", "Complete purchase",
                  "Transfer", "Start free trial", "Sell"] { check(pays(t) && batchStop(t) != nil, "money: \(t)") }
        for t in ["Save", "Display", "Payload", "Send", "Post", "Next", "Continue", "Reorder list", "Order by date", "Best sellers"] { check(batchStop(t) == nil, "not money or sign-in: \(t)") }
        for t in ["Sign in", "Log In", "Log On", "Continue with Google", "Use a passkey"] { check(signsIn(t) && batchStop(t) != nil, "sign-in: \(t)") }
        for t in ["Shut Down…", "Restart…", "Sleep", "Lock Screen", "Log Out Raul…"] { check(powerItem(t), "power: \(t)") }
        for t in ["Save", "About This Mac", "System Settings…", "Force Quit…"] { check(!powerItem(t), "not power: \(t)") }
        for t in ["Sleep", "Restart…"] { check(powerRefusal(t) != nil, "refused unless the user's words ask: \(t) (fails if they just did)") }
        check(splitPath("File > Export As > PDF…") == ["File", "Export As", "PDF…"], "menu path")
        check(bestName("export", ["New", "Export As", "Export…"]) == 2, "exact menu name wins")
        check(bestName("find", ["Undo", "Find and Replace", "Find"]) == 2, "exact beats prefix")
        check(bestName("zzz", ["New"]) == nil, "no menu match")
        check(abs(scrolled(0, screens: 0.8, visible: 500, content: 2500) - 0.2) < 1e-9, "scroll step")
        check(scrolled(0.9, screens: 5, visible: 500, content: 2500) == 1, "scroll stops at the end")
        check(scrolled(0.3, screens: -1000, visible: 500, content: 2500) == 0, "scroll to top")
        let r = CGRect(x: 0, y: 30, width: 1500, height: 900)
        check(place("left", r, size: .zero) == CGRect(x: 0, y: 30, width: 750, height: 900), "left half")
        check(place("right", r, size: .zero).minX == 750, "right half")
        check(place("center", r, size: CGSize(width: 500, height: 300)) == CGRect(x: 500, y: 330, width: 500, height: 300), "center")
        check(verb(["click": "Save", "app": "Notes"]) == "click" && verb(["tap": "x"]) == nil, "step verb")
        check(verb(["type": "hi", "into": "Title", "window": "x"]) == "type", "type with a window title")
        check(strings(["at": [10, 20], "nth": 2, "right": true])["at"] == "10,20" && strings(["right": true])["right"] == "1", "step values")
        print(bad == 0 ? "hands: all passed" : "hands: \(bad) failed")
        return bad == 0
    }
}
