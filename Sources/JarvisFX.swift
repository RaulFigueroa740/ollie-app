import AppKit
import ApplicationServices
import QuartzCore

/// Jarvis action effects (Dec 20). The user's ask, first: "when Ollie performs an action on my screen, it has to look
/// super cool … keep it brief … it should not get in the way". The first version (target-lock brackets, spinning
/// rings, readouts, a launch ring) was too busy ("take off the random circles"); now it's one move, everywhere:
/// a small glowing circle appears on the thing, expands and morphs into an exact outline of it (the window Ollie
/// pulled up, the button it pressed, the field it types in) in the Jarvis cyan glow, holds a beat, and fades (~1.7 s).
///
/// Only while the Jarvis theme is on (and Look & Feel → Jarvis Action Effects, pref `actionFX`). Core Animation in a
/// click-through, non-activating panel per display (status-bar level, every Space, over full-screen apps): it never
/// takes a click, a key or focus, and every call returns at once. Ollie's own captures leave Ollie's windows out and
/// `SmartClick.ownerAt` skips Ollie's pid, so it can't confuse /click's checks.
///
/// Fed from: SmartClick's cursor helpers (/click, /notify, /find, /input, AXQ.press), Quick's opens and /go (the
/// window that came up), apps launched while a task runs (the brain's `open -a`), and the brain's own Cua actions:
/// cua_cursor_proxy.py sends UDP `{kind, x, y, label, pid}` to the port in `fx.port` (data folder) after each
/// successful click/type/key/scroll/launch, with the agent cursor's position.
/// Test: `curl '127.0.0.1:8180/fx?kind=launch&label=Finder'` (`kind=target&x=&y=[&w=&h=]`, `kind=input`; `force=1`
/// shows it in any theme).
enum JarvisFX {

    enum Kind: String { case target, input, launch }

    static let cyan = NSColor(srgbRed: 0x22 / 255.0, green: 0xD3 / 255.0, blue: 0xEE / 255.0, alpha: 1)
    static let ice = NSColor(srgbRed: 0xA5 / 255.0, green: 0xF3 / 255.0, blue: 0xFC / 255.0, alpha: 1)

    /// Shown only in the Jarvis theme with the setting on. Main thread.
    static var enabled: Bool { Theme.current.id == "jarvis" && Prefs.shared.actionFX }

    private static let axQ = DispatchQueue(label: "ollie.jarvisfx", qos: .utility)

    // MARK: entry points (any thread, return at once; global top-left points)

    /// A press on a known rectangle.
    static func target(_ rect: CGRect, label: String = "", force: Bool = false) {
        if Wow.on, !force { Wow.press(rect); return }   // Wow Factor (Wow.swift) has its own version of each of these
        show(rect, radius: elementRadius(rect), force: force)
    }

    /// A click at a point: the element there is looked up over Accessibility for its outline (off the main thread).
    static func target(at p: CGPoint, label: String = "", force: Bool = false) {
        if Wow.on, !force { Wow.press(at: p); return }
        axQ.async {
            if let r = elementAt(p) { show(r, radius: elementRadius(r), force: force) }
            else { show(CGRect(x: p.x - 20, y: p.y - 20, width: 40, height: 40), radius: 20, force: force) }
        }
    }

    /// An element Ollie is about to act on (press, focus, type).
    static func element(_ el: AXUIElement, kind: Kind = .target, label: String? = nil) {
        if Wow.on {
            if kind != .input { Wow.press(el) }
            else if label != "NAVIGATE" { Wow.typing(el, keys: label?.hasPrefix("KEY ") ?? false) }   // a page opening lights its window
            return
        }
        axQ.async {
            guard let f = SmartClick.frame(el), f.width < 1600, f.height < 900 else { return }
            show(f, radius: elementRadius(f))
        }
    }

    /// Typing or keys into whatever has the keyboard (in `pid`'s app, else the front app).
    static func input(pid: pid_t? = nil, label: String = "", fallback: CGPoint? = nil, force: Bool = false) {
        if Wow.on, !force { Wow.typing(pid: pid, keys: label.hasPrefix("KEY ")); return }
        axQ.async {
            let owner = pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
            if let owner {
                let app = AXUIElementCreateApplication(owner)
                AXUIElementSetMessagingTimeout(app, 0.25)
                if let f = AXQ.attr(app, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID(),
                   let r = SmartClick.frame(f as! AXUIElement), r.width < 1600, r.height < 700 {
                    show(r, radius: elementRadius(r), force: force)
                    return
                }
            }
            if let p = fallback { target(at: p, force: force) }
        }
    }

    /// Something was pulled up: once its window is on screen and has stopped moving, outline the whole window.
    /// `name` = the app's name as running ("Safari", "Google Chrome", "Notes"), or give `pid`.
    static func launch(_ name: String = "", pid: pid_t? = nil, detail: String = "", force: Bool = false) {
        if Wow.on, !force { Wow.open(name, pid: pid); return }
        axQ.async {
            let key = pid.map { "pid \($0)" } ?? name.lowercased()
            guard !key.isEmpty else { return }
            let now = Date()
            if let l = lastLaunch, l.key == key, now.timeIntervalSince(l.at) < 2.5 { return }
            lastLaunch = (key, now)
            // Wait for the app and its window (a launch takes a moment, and a window grows in), up to 4 s.
            let end = now.addingTimeInterval(4)
            var last: CGRect?
            usleep(120_000)
            while Date() < end {
                let p = pid ?? NSWorkspace.shared.runningApplications.first {
                    $0.localizedName?.lowercased() == name.lowercased()
                }?.processIdentifier
                if let p, let r = windowFrame(p) {
                    if r == last { show(r, radius: windowRadius, force: force); return }
                    last = r
                }
                usleep(100_000)
            }
            if let last { show(last, radius: windowRadius, force: force) }
        }
    }

    // MARK: Cua actions from cua_cursor_proxy.py

    /// UDP `{kind, x, y, label, pid}` from the proxy (the brain's own clicks, typing, keys, launches).
    static func listen() {
        DispatchQueue.global(qos: .utility).async {
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else { return }
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let ok = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard ok == 0 else { Darwin.close(fd); return }
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
            }
            let port = UInt16(bigEndian: addr.sin_port)
            let path = Variant.dataDir + "/fx.port"
            try? "\(port)".write(toFile: path + ".tmp", atomically: false, encoding: .utf8)
            _ = rename(path + ".tmp", path)
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = recv(fd, &buf, buf.count, 0)
                guard n > 0, let o = try? JSONSerialization.jsonObject(with: Data(buf[0..<n])) as? [String: Any] else { continue }
                handle(o)
            }
        }
    }

    static func handle(_ o: [String: Any]) {
        if Wow.handle(o) { return }
        let kind = Kind(rawValue: o["kind"] as? String ?? "") ?? .target
        let label = (o["label"] as? String) ?? ""
        let pid = (o["pid"] as? NSNumber).map { pid_t($0.int32Value) }
        let p: CGPoint? = {
            guard let x = (o["x"] as? NSNumber)?.doubleValue, let y = (o["y"] as? NSNumber)?.doubleValue else { return nil }
            return CGPoint(x: x, y: y)
        }()
        let force = (o["force"] as? Bool) == true
        switch kind {
        case .launch: launch(label, force: force)
        case .input: input(pid: pid, label: label, fallback: p, force: force)
        case .target: if let p { target(at: p, force: force) }
        }
    }

    /// GET /fx?kind=target|input|launch&x=&y=[&w=&h=]&label=…[&force=1]: fire one by hand (testing).
    static func http(_ q: [String: String]) -> String {
        let force = q["force"] == "1"
        let kind = Kind(rawValue: q["kind"] ?? "target") ?? .target
        let x = Double(q["x"] ?? ""), y = Double(q["y"] ?? "")
        switch kind {
        case .launch:
            launch(q["label"] ?? q["app"] ?? "Finder", force: force)
        case .input:
            input(fallback: x.flatMap { x in y.map { CGPoint(x: x, y: $0) } }, force: force)
        case .target:
            guard let x, let y else { return "error: give x and y (screen points, top-left origin)" }
            if let w = Double(q["w"] ?? ""), let h = Double(q["h"] ?? "") {
                target(CGRect(x: x, y: y, width: w, height: h), force: force)
            } else {
                target(at: CGPoint(x: x, y: y), force: force)
            }
        }
        return "fx \(kind.rawValue)\(force ? " (forced)" : "")"
    }

    // MARK: Accessibility bits

    /// macOS 26 windows' corner radius (toolbar windows).
    static let windowRadius: CGFloat = 16

    /// Round things stay round (Calculator's keys, toggles), the rest gets a soft corner.
    static func elementRadius(_ r: CGRect) -> CGFloat {
        abs(r.width - r.height) < 6 ? min(r.width, r.height) / 2 : min(8, min(r.width, r.height) / 2)
    }

    /// The app's front window (focused, else main), when it's a real on-screen window.
    private static func windowFrame(_ pid: pid_t) -> CGRect? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        for a in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let w = AXQ.attr(app, a), CFGetTypeID(w) == AXUIElementGetTypeID(),
               let f = SmartClick.frame(w as! AXUIElement), f.width > 120, f.height > 80 {
                return f
            }
        }
        return nil
    }

    /// The element at a screen point that isn't Ollie's, when it's a sensible size.
    static func elementAt(_ p: CGPoint) -> CGRect? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.2)
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sys, Float(p.x), Float(p.y), &el) == .success, let el else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        guard pid != getpid(), let f = SmartClick.frame(el), f.insetBy(dx: -2, dy: -2).contains(p),
              f.width <= 700, f.height <= 320 else { return nil }
        return f
    }

    // MARK: drawing

    private static var lastLaunch: (key: String, at: Date)?
    private static var recent: [(at: Date, c: CGPoint, size: CGSize)] = []

    /// Circle → outline of `rect` (global top-left points), on whichever display holds its middle.
    private static func show(_ rect: CGRect, radius: CGFloat, force: Bool = false) {
        DispatchQueue.main.async {
            guard force || enabled, rect.width > 0, rect.height > 0 else { return }
            // One per thing: /input sends a key per letter, Seek and AXQ.press can both report the same press.
            let now = Date(), c = CGPoint(x: rect.midX, y: rect.midY)
            recent.removeAll { now.timeIntervalSince($0.at) > 0.8 }
            if recent.contains(where: { hypot($0.c.x - c.x, $0.c.y - c.y) < 12
                                        && abs($0.size.width - rect.width) < 12 && abs($0.size.height - rect.height) < 12 }) { return }
            recent.append((now, c, rect.size))
            let primaryH = NSScreen.screens.first?.frame.height ?? 0
            let ak = CGRect(x: rect.minX, y: primaryH - rect.maxY, width: rect.width, height: rect.height)
            let mid = CGPoint(x: ak.midX, y: ak.midY)
            guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mid, $0.frame, false) }) else { return }
            Stage.on(screen).outline(ak.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY), radius: radius)
        }
    }

    /// One click-through panel per display, holding the outlines now playing.
    final class Stage {
        private static var stages: [CGDirectDisplayID: Stage] = [:]

        static func on(_ screen: NSScreen) -> Stage {
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            if let s = stages[id] {
                if s.panel.frame != screen.frame { s.panel.setFrame(screen.frame, display: false) }
                return s
            }
            let s = Stage(screen)
            stages[id] = s
            return s
        }

        let panel: NSPanel
        private let root: CALayer
        private var live: [(layer: CALayer, c: CGPoint)] = []

        private init(_ screen: NSScreen) {
            panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.title = "Ollie Jarvis FX"
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.level = .statusBar
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            let v = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            v.wantsLayer = true
            v.layer?.backgroundColor = .clear
            panel.contentView = v
            root = v.layer!
            panel.setFrame(screen.frame, display: false)
        }

        /// A small circle in the middle of `r` grows and morphs (bounds + corner radius together) into the outline
        /// of `r`, glowing; a faint wash lights the inside on the way; it holds a beat and fades.
        func outline(_ r: CGRect, radius: CGFloat) {
            let grow = 0.5, hold = 0.65, fade = 0.55
            let life = grow + hold + fade
            let c = CGPoint(x: r.midX, y: r.midY)
            let box = r.insetBy(dx: -2, dy: -2)      // just outside the edge, so it frames rather than covers
            let rad = min(radius + 2, min(box.width, box.height) / 2)
            let dot = min(22, box.width, box.height)
            let t0 = CACurrentMediaTime()
            let curve = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)

            let g = CALayer()
            g.frame = root.bounds

            func ring(width: CGFloat, color: NSColor, glow: CGFloat, fill: NSColor? = nil) -> CALayer {
                let l = CALayer()
                l.bounds = CGRect(origin: .zero, size: box.size)
                l.position = c
                l.cornerRadius = rad
                l.borderWidth = width
                l.borderColor = color.cgColor
                l.backgroundColor = fill?.cgColor
                l.shadowColor = JarvisFX.cyan.cgColor
                l.shadowRadius = glow
                l.shadowOpacity = glow > 0 ? 1 : 0
                l.shadowOffset = .zero
                let b = CABasicAnimation(keyPath: "bounds.size")
                b.fromValue = CGSize(width: dot, height: dot)
                b.toValue = box.size
                let k = CABasicAnimation(keyPath: "cornerRadius")
                k.fromValue = dot / 2
                k.toValue = rad
                let grp = CAAnimationGroup()
                grp.animations = [b, k]
                grp.duration = grow
                grp.timingFunction = curve
                l.add(grp, forKey: "morph")
                return l
            }

            // soft wide halo, then the crisp line on top
            let halo = ring(width: 5, color: JarvisFX.cyan.withAlphaComponent(0.35), glow: 14)
            let line = ring(width: 1.8, color: JarvisFX.ice, glow: 6)
            // the line lands brighter, then settles to cyan
            let settle = CABasicAnimation(keyPath: "borderColor")
            settle.fromValue = JarvisFX.ice.cgColor
            settle.toValue = JarvisFX.cyan.cgColor
            settle.beginTime = t0 + grow
            settle.duration = 0.4
            settle.fillMode = .forwards
            settle.isRemovedOnCompletion = false
            line.add(settle, forKey: "settle")
            // a faint wash inside, only while it opens up
            let wash = ring(width: 0, color: .clear, glow: 0, fill: JarvisFX.cyan.withAlphaComponent(0.10))
            wash.opacity = 0
            let wo = CAKeyframeAnimation(keyPath: "opacity")
            wo.values = [0, 1, 0]
            wo.keyTimes = [0, 0.35, 1]
            wo.duration = grow + 0.35
            wash.add(wo, forKey: "wash")

            for l in [wash, halo, line] { g.addSublayer(l) }

            let appear = CABasicAnimation(keyPath: "opacity")
            appear.fromValue = 0; appear.toValue = 1; appear.duration = 0.12
            g.add(appear, forKey: "appear")
            let out = CABasicAnimation(keyPath: "opacity")
            out.fromValue = 1; out.toValue = 0
            out.beginTime = t0 + grow + hold; out.duration = fade
            out.timingFunction = CAMediaTimingFunction(name: .easeIn)
            out.fillMode = .forwards; out.isRemovedOnCompletion = false
            g.add(out, forKey: "out")

            // a newer one on the same thing replaces the old (a click on a field, then typing into it)
            for old in live where hypot(old.c.x - c.x, old.c.y - c.y) < 60 { old.layer.removeFromSuperlayer() }
            live.removeAll { $0.layer.superlayer == nil }
            if live.count >= 6 { live.removeFirst().layer.removeFromSuperlayer() }
            live.append((g, c))
            root.addSublayer(g)
            panel.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + life + 0.05) { [weak self, weak g] in
                guard let self, let g else { return }
                g.removeFromSuperlayer()
                self.live.removeAll { $0.layer === g }
                if self.live.isEmpty { self.panel.orderOut(nil) }
            }
        }
    }
}
