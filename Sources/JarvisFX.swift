import AppKit
import ApplicationServices
import QuartzCore

/// Jarvis action effects (Dec 20, the user's ask: "when Ollie performs an action on my screen, it has to look super
/// cool … keep it brief, a few seconds, and it should not get in the way of the action itself").
///
/// Only while the Jarvis theme is on (and Look & Feel → Jarvis Action Effects, pref `actionFX`). A short HUD is drawn
/// right where Ollie acts, then fades (about 2 s):
///   - `target` (a click, press, scroll, drag, menu): corner brackets snap onto the element and flash amber
///     ("TARGET LOCKED"), two counter-spinning rings, a ripple, a scan line, and a readout tag (what it is, where).
///   - `input` (typing, keys): brackets on the field, a sweep across it, level bars under it, "INPUT STREAM" tag.
///   - `launch` (opening an app or a page): a ring set in the middle of the screen (ticks, a radar sweep, a progress
///     arc, the name) and four brackets at the screen's corners.
/// Drawn with Core Animation in a click-through, non-activating panel per display (status-bar level, every Space,
/// over full-screen apps), so it never takes a click, a key or focus, and never delays the action: every call returns
/// at once. Ollie's own captures (/shot, /click's checks, Seek, Pointer, Tracker) leave Ollie's windows out, and
/// `SmartClick.ownerAt` skips Ollie's pid, so the HUD can't confuse them.
///
/// Fed from: SmartClick's cursor helpers (every /click, /notify, /find press, /input click or key, AXQ.press:
/// /pick, /post, YouTube), Quick's opens, /go, apps launched while a task runs (the brain's `open -a`), and the
/// brain's own Cua actions: cua_cursor_proxy.py sends UDP `{kind, x, y, label, pid}` to the port in `fx.port`
/// (data folder) after each successful click/type/key/scroll/launch, with the agent cursor's position.
/// Test: `curl '127.0.0.1:8180/fx?kind=target&x=600&y=400&label=Sign+in'` (`kind=input|launch`, `force=1` shows it
/// in any theme).
enum JarvisFX {

    enum Kind: String { case target, input, launch }

    static let cyan = NSColor(srgbRed: 0x22 / 255.0, green: 0xD3 / 255.0, blue: 0xEE / 255.0, alpha: 1)
    static let ice = NSColor(srgbRed: 0xA5 / 255.0, green: 0xF3 / 255.0, blue: 0xFC / 255.0, alpha: 1)
    static let amber = NSColor(srgbRed: 0xFB / 255.0, green: 0xBF / 255.0, blue: 0x24 / 255.0, alpha: 1)
    static let navy = NSColor(srgbRed: 0x03 / 255.0, green: 0x1A / 255.0, blue: 0x26 / 255.0, alpha: 1)

    /// Shown only in the Jarvis theme with the setting on. Main thread.
    static var enabled: Bool { Theme.current.id == "jarvis" && Prefs.shared.actionFX }

    private static let axQ = DispatchQueue(label: "ollie.jarvisfx", qos: .utility)

    // MARK: entry points (any thread, return at once; global top-left points)

    /// A click/press on a known rectangle.
    static func target(_ rect: CGRect, label: String, force: Bool = false) {
        show(.target, rect: rect, label: label, force: force)
    }

    /// A click at a point: the element there is looked up over Accessibility for its outline (off the main thread).
    static func target(at p: CGPoint, label: String = "", force: Bool = false) {
        axQ.async {
            let (r, l) = elementAt(p)
            show(.target, rect: r ?? CGRect(x: p.x - 22, y: p.y - 22, width: 44, height: 44),
                 label: label.isEmpty ? (l ?? "") : label, force: force)
        }
    }

    /// An element Ollie is about to act on (press, focus, type).
    static func element(_ el: AXUIElement, kind: Kind = .target, label: String? = nil) {
        axQ.async {
            guard let f = SmartClick.frame(el) else { return }
            show(kind, rect: f, label: label ?? describe(el))
        }
    }

    /// Typing or keys into whatever has the keyboard (in `pid`'s app, else the front app); `fallback` when there's no
    /// focused element with a frame.
    static func input(pid: pid_t? = nil, label: String, fallback: CGPoint? = nil, force: Bool = false) {
        axQ.async {
            let owner = pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
            var rect: CGRect?
            if let owner {
                let app = AXUIElementCreateApplication(owner)
                AXUIElementSetMessagingTimeout(app, 0.25)
                if let f = AXQ.attr(app, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID(),
                   let r = SmartClick.frame(f as! AXUIElement), r.width < 1600, r.height < 700 {
                    rect = r
                }
            }
            if rect == nil, let p = fallback { rect = CGRect(x: p.x - 40, y: p.y - 14, width: 80, height: 28) }
            guard let rect else { return }
            show(.input, rect: rect, label: label, force: force)
        }
    }

    /// Opening an app or a page: the ring set in the middle of the screen the pointer is on.
    static func launch(_ name: String, detail: String = "INITIALIZING", force: Bool = false) {
        DispatchQueue.main.async {
            guard force || enabled, !name.isEmpty else { return }
            let now = Date()
            if let l = lastLaunch, l.name == name.lowercased(), now.timeIntervalSince(l.at) < 3 { return }
            lastLaunch = (name.lowercased(), now)
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
            guard let screen else { return }
            Stage.on(screen).launch(name: name, detail: detail)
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
        case .target:
            if let p { target(at: p, label: label, force: force) }
        }
    }

    /// GET /fx?kind=target|input|launch&x=&y=[&w=&h=]&label=…[&force=1]: fire one by hand (testing).
    static func http(_ q: [String: String]) -> String {
        let force = q["force"] == "1"
        let kind = Kind(rawValue: q["kind"] ?? "target") ?? .target
        let label = q["label"] ?? ""
        let x = Double(q["x"] ?? ""), y = Double(q["y"] ?? "")
        switch kind {
        case .launch:
            launch(label.isEmpty ? "SAFARI" : label, force: force)
        case .input:
            input(label: label.isEmpty ? "hello world" : label, fallback: x.flatMap { x in y.map { CGPoint(x: x, y: $0) } }, force: force)
        case .target:
            guard let x, let y else { return "error: give x and y (screen points, top-left origin)" }
            if let w = Double(q["w"] ?? ""), let h = Double(q["h"] ?? "") {
                target(CGRect(x: x, y: y, width: w, height: h), label: label, force: force)
            } else {
                target(at: CGPoint(x: x, y: y), label: label, force: force)
            }
        }
        return "fx \(kind.rawValue)\(force ? " (forced)" : "")"
    }

    // MARK: Accessibility bits

    /// The element at a screen point that isn't Ollie's, and its outline when it's a sensible size.
    private static func elementAt(_ p: CGPoint) -> (CGRect?, String?) {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.2)
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sys, Float(p.x), Float(p.y), &el) == .success, let el else { return (nil, nil) }
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        guard pid != getpid(), let f = SmartClick.frame(el), f.insetBy(dx: -2, dy: -2).contains(p),
              f.width <= 700, f.height <= 320 else { return (nil, nil) }
        return (f, describe(el))
    }

    /// "BUTTON · Sign in"
    static func describe(_ el: AXUIElement) -> String {
        AXUIElementSetMessagingTimeout(el, 0.2)
        let role = (AXQ.attr(el, kAXRoleDescriptionAttribute) as? String)
            ?? (AXQ.attr(el, kAXRoleAttribute) as? String).map { String($0.dropFirst(2)) } ?? ""
        var name = ""
        for a in [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue", kAXValueAttribute] {
            if let s = AXQ.attr(el, a) as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                name = s; break
            }
        }
        name = name.replacingOccurrences(of: "\n", with: " ")
        return [role, name].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    // MARK: drawing

    private static var lastLaunch: (name: String, at: Date)?
    private static var recent: [(kind: Kind, at: Date, c: CGPoint)] = []

    private static func show(_ kind: Kind, rect: CGRect, label: String, force: Bool = false) {
        DispatchQueue.main.async {
            guard force || enabled, rect.width > 0, rect.height > 0 else { return }
            // One per spot: /input sends a key per letter, Seek and AXQ.press can both report the same press.
            let now = Date(), c = CGPoint(x: rect.midX, y: rect.midY)
            recent.removeAll { now.timeIntervalSince($0.at) > 0.6 }
            if recent.contains(where: { $0.kind == kind && hypot($0.c.x - c.x, $0.c.y - c.y) < 40 }) { return }
            recent.append((kind, now, c))
            // Global top-left → AppKit global (bottom-left).
            let primaryH = NSScreen.screens.first?.frame.height ?? 0
            let ak = CGRect(x: rect.minX, y: primaryH - rect.maxY, width: rect.width, height: rect.height)
            let mid = CGPoint(x: ak.midX, y: ak.midY)
            guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mid, $0.frame, false) }) else { return }
            let local = ak.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
            let stage = Stage.on(screen)
            if kind == .input { stage.input(local, label: label) } else { stage.target(local, label: label) }
        }
    }

    /// One click-through panel per display, holding the effects now playing.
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
        private var live: [(layer: CALayer, c: CGPoint?)] = []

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

        private var scale: CGFloat { panel.screen?.backingScaleFactor ?? 2 }
        private var size: CGSize { panel.frame.size }

        /// `at`: where it's drawn; one already playing there gives way (a click then typing into the same field).
        private func play(_ layer: CALayer, life: Double, at: CGPoint? = nil) {
            if let at {
                for old in live where old.c.map({ hypot($0.x - at.x, $0.y - at.y) < 90 }) == true {
                    old.layer.removeFromSuperlayer()
                }
                live.removeAll { $0.layer.superlayer == nil }
            }
            if live.count >= 6 { live.removeFirst().layer.removeFromSuperlayer() }
            live.append((layer, at))
            root.addSublayer(layer)
            panel.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + life + 0.05) { [weak self, weak layer] in
                guard let self, let layer else { return }
                layer.removeFromSuperlayer()
                self.live.removeAll { $0.layer === layer }
                if self.live.isEmpty { self.panel.orderOut(nil) }
            }
        }

        // MARK: target lock

        func target(_ r: CGRect, label: String) { lock(r, label: label, input: false) }
        func input(_ r: CGRect, label: String) { lock(r, label: label, input: true) }

        private func lock(_ r: CGRect, label: String, input: Bool) {
            let life = 2.0
            let g = CALayer()
            g.frame = CGRect(origin: .zero, size: size)
            fadeOut(g, at: life - 0.45, over: 0.45)

            // The box: the element's outline with a little air, kept to a sensible size.
            let w = min(max(r.width, 30), 520) + 12, h = min(max(r.height, 24), 280) + 12
            let c = CGPoint(x: r.midX, y: r.midY)
            let box = CGRect(x: c.x - w / 2, y: c.y - h / 2, width: w, height: h)

            // Corner brackets: snap in from wide, flash amber on lock.
            let brk = CAShapeLayer()
            brk.frame = box
            brk.path = JarvisFX.brackets(CGRect(origin: .zero, size: box.size), arm: min(16, w / 3, h / 3))
            styleLine(brk, JarvisFX.cyan, width: 2)
            let snap = CABasicAnimation(keyPath: "transform.scale")
            snap.fromValue = 1.9; snap.toValue = 1; snap.duration = 0.3
            snap.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1.15)
            brk.add(snap, forKey: "snap")
            appear(brk, over: 0.18)
            let flash = CAKeyframeAnimation(keyPath: "strokeColor")
            let lockColor = input ? JarvisFX.ice : JarvisFX.amber
            flash.values = [JarvisFX.cyan.cgColor, JarvisFX.cyan.cgColor, lockColor.cgColor, lockColor.cgColor, JarvisFX.cyan.cgColor]
            flash.keyTimes = [0, 0.15, 0.2, 0.55, 0.75]
            flash.duration = life
            brk.add(flash, forKey: "flash")
            g.addSublayer(brk)

            // Faint fill + a scan line sweeping the box once.
            let fill = CALayer()
            fill.frame = box
            fill.backgroundColor = JarvisFX.cyan.withAlphaComponent(0.06).cgColor
            appear(fill, over: 0.3)
            g.addSublayer(fill)
            let scanLine = CAGradientLayer()
            scanLine.colors = [JarvisFX.ice.withAlphaComponent(0).cgColor, JarvisFX.ice.withAlphaComponent(0.85).cgColor,
                               JarvisFX.ice.withAlphaComponent(0).cgColor]
            scanLine.opacity = 0
            if input {
                // a vertical bar sweeping left → right, twice
                scanLine.startPoint = CGPoint(x: 0.5, y: 0); scanLine.endPoint = CGPoint(x: 0.5, y: 1)
                scanLine.frame = CGRect(x: box.minX, y: box.minY + 2, width: 2, height: box.height - 4)
                let mv = CABasicAnimation(keyPath: "position.x")
                mv.fromValue = box.minX + 3; mv.toValue = box.maxX - 3
                mv.duration = 0.55; mv.beginTime = CACurrentMediaTime() + 0.12; mv.repeatCount = 2
                mv.fillMode = .both
                scanLine.add(mv, forKey: "mv")
                pulse(scanLine, from: 0.12, to: 1.25)
            } else {
                scanLine.startPoint = CGPoint(x: 0, y: 0.5); scanLine.endPoint = CGPoint(x: 1, y: 0.5)
                scanLine.frame = CGRect(x: box.minX + 2, y: box.maxY, width: box.width - 4, height: 2)
                let mv = CABasicAnimation(keyPath: "position.y")
                mv.fromValue = box.maxY - 2; mv.toValue = box.minY + 2
                mv.duration = 0.45; mv.beginTime = CACurrentMediaTime() + 0.08
                mv.fillMode = .both
                scanLine.add(mv, forKey: "mv")
                pulse(scanLine, from: 0.08, to: 0.55)
            }
            glow(scanLine, JarvisFX.ice, 3)
            g.addSublayer(scanLine)

            if input {
                // Level bars under the field, like a signal coming in.
                let bars = CALayer()
                let n = 14, bw: CGFloat = 3, gap: CGFloat = 3
                let total = CGFloat(n) * (bw + gap) - gap
                bars.frame = CGRect(x: box.minX + 4, y: box.minY - 18, width: total, height: 12)
                for i in 0..<n {
                    let b = CALayer()
                    b.anchorPoint = CGPoint(x: 0.5, y: 0)
                    b.frame = CGRect(x: CGFloat(i) * (bw + gap), y: 0, width: bw, height: 12)
                    b.backgroundColor = JarvisFX.cyan.withAlphaComponent(0.85).cgColor
                    let a = CAKeyframeAnimation(keyPath: "transform.scale.y")
                    a.values = (0..<6).map { _ in Double.random(in: 0.15...1) }
                    a.duration = Double.random(in: 0.35...0.6)
                    a.repeatCount = .infinity
                    a.autoreverses = true
                    b.add(a, forKey: "lvl")
                    bars.addSublayer(b)
                }
                glow(bars, JarvisFX.cyan, 3)
                appear(bars, over: 0.2, delay: 0.1)
                g.addSublayer(bars)
            } else {
                // Reticle: a dashed ring and two arcs spinning opposite ways, ticks, a center dot, a ripple on lock.
                let R = min(max(min(w, h) / 2 + 14, 26), 46)
                let ring = CAShapeLayer()
                ring.frame = CGRect(x: c.x - R, y: c.y - R, width: 2 * R, height: 2 * R)
                ring.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 2 * R, height: 2 * R), transform: nil)
                styleLine(ring, JarvisFX.cyan.withAlphaComponent(0.8), width: 1)
                ring.lineDashPattern = [2, 4]
                spin(ring, seconds: 2.4, clockwise: true)
                appear(ring, over: 0.25, delay: 0.05)
                g.addSublayer(ring)

                let arcs = CAShapeLayer()
                let r2 = R - 7
                arcs.frame = CGRect(x: c.x - r2, y: c.y - r2, width: 2 * r2, height: 2 * r2)
                let ap = CGMutablePath()
                for start in [0.0, Double.pi] {
                    ap.addArc(center: CGPoint(x: r2, y: r2), radius: r2, startAngle: start, endAngle: start + 1.35, clockwise: false)
                    ap.move(to: CGPoint(x: r2 + r2 * cos(start + Double.pi), y: r2 + r2 * sin(start + Double.pi)))
                }
                arcs.path = ap
                styleLine(arcs, JarvisFX.ice, width: 2.5)
                spin(arcs, seconds: 1.4, clockwise: false)
                let grow = CABasicAnimation(keyPath: "transform.scale")
                grow.fromValue = 0.3; grow.toValue = 1; grow.duration = 0.35
                grow.timingFunction = CAMediaTimingFunction(name: .easeOut)
                arcs.add(grow, forKey: "grow")
                appear(arcs, over: 0.2, delay: 0.05)
                g.addSublayer(arcs)

                let ticks = CAShapeLayer()
                ticks.frame = ring.frame
                let tp = CGMutablePath()
                for k in 0..<4 {
                    let a = Double(k) * Double.pi / 2
                    tp.move(to: CGPoint(x: R + (R + 2) * cos(a), y: R + (R + 2) * sin(a)))
                    tp.addLine(to: CGPoint(x: R + (R + 9) * cos(a), y: R + (R + 9) * sin(a)))
                }
                ticks.path = tp
                styleLine(ticks, JarvisFX.cyan, width: 1.5)
                appear(ticks, over: 0.2, delay: 0.1)
                g.addSublayer(ticks)

                let dot = CAShapeLayer()
                dot.path = CGPath(ellipseIn: CGRect(x: c.x - 2.5, y: c.y - 2.5, width: 5, height: 5), transform: nil)
                dot.fillColor = JarvisFX.ice.cgColor
                glow(dot, JarvisFX.ice, 4)
                g.addSublayer(dot)

                let ripple = CAShapeLayer()
                ripple.frame = CGRect(x: c.x - 10, y: c.y - 10, width: 20, height: 20)
                ripple.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 20, height: 20), transform: nil)
                styleLine(ripple, JarvisFX.amber, width: 1.5)
                ripple.opacity = 0
                let rs = CABasicAnimation(keyPath: "transform.scale")
                rs.fromValue = 1; rs.toValue = 6
                let ro = CAKeyframeAnimation(keyPath: "opacity")
                ro.values = [0.95, 0]
                let rg = CAAnimationGroup()
                rg.animations = [rs, ro]
                rg.duration = 0.6; rg.beginTime = CACurrentMediaTime() + 0.3
                rg.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ripple.add(rg, forKey: "ripple")
                g.addSublayer(ripple)
            }

            // Readout tag off the box's top corner.
            let primaryH = NSScreen.screens.first?.frame.height ?? 0
            let global = CGPoint(x: c.x + (panel.frame.minX), y: primaryH - (c.y + panel.frame.minY))
            let title = input ? "INPUT STREAM" : "TARGET LOCKED"
            let line2 = label.isEmpty ? (input ? "KEYBOARD" : "UI ELEMENT") : String(label.prefix(34))
            let line3 = String(format: "X %04d  Y %04d  ·  %@", Int(global.x), Int(global.y), input ? "TX" : "LOCK OK")
            g.addSublayer(tag(from: box, lines: [title, line2, line3], titleColor: input ? JarvisFX.ice : JarvisFX.amber))

            play(g, life: life, at: c)
        }

        /// A leader line from the box's corner and a small readout, typed out left to right.
        private func tag(from box: CGRect, lines: [String], titleColor: NSColor) -> CALayer {
            let t = CALayer()
            let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
            let small = NSFont.monospacedSystemFont(ofSize: 9, weight: .regular)
            let widths = lines.enumerated().map { i, s in
                (s.uppercased() as NSString).size(withAttributes: [.font: i == 0 ? font : small, .kern: 1.2]).width
            }
            let tw = min(260, (widths.max() ?? 80) + 16), th: CGFloat = 46
            // right of the box and above it, flipped where the screen ends
            let right = box.maxX + 24 + tw < size.width - 8
            let up = box.maxY + 20 + th < size.height - 30
            let corner = CGPoint(x: right ? box.maxX : box.minX, y: up ? box.maxY : box.minY)
            let elbow = CGPoint(x: corner.x + (right ? 16 : -16), y: corner.y + (up ? 16 : -16))
            let end = CGPoint(x: elbow.x + (right ? 22 : -22), y: elbow.y)
            let leader = CAShapeLayer()
            let lp = CGMutablePath()
            lp.move(to: corner); lp.addLine(to: elbow); lp.addLine(to: end)
            leader.path = lp
            styleLine(leader, JarvisFX.cyan, width: 1)
            let draw = CABasicAnimation(keyPath: "strokeEnd")
            draw.fromValue = 0; draw.toValue = 1; draw.duration = 0.22
            draw.beginTime = CACurrentMediaTime() + 0.18; draw.fillMode = .backwards
            leader.add(draw, forKey: "draw")
            t.addSublayer(leader)

            let panelRect = CGRect(x: right ? end.x : end.x - tw, y: up ? end.y - 6 : end.y - th + 6, width: tw, height: th)
            let card = CALayer()
            card.frame = panelRect
            card.backgroundColor = JarvisFX.navy.withAlphaComponent(0.72).cgColor
            card.borderColor = JarvisFX.cyan.withAlphaComponent(0.45).cgColor
            card.borderWidth = 0.6
            let edge = CALayer()
            edge.frame = CGRect(x: 0, y: 0, width: 2, height: th)
            edge.backgroundColor = JarvisFX.cyan.cgColor
            card.addSublayer(edge)
            for (i, s) in lines.enumerated() {
                let tl = CATextLayer()
                tl.contentsScale = scale
                tl.string = NSAttributedString(string: s.uppercased(), attributes: [
                    .font: i == 0 ? font : small,
                    .foregroundColor: i == 0 ? titleColor : (i == 1 ? JarvisFX.ice : JarvisFX.cyan.withAlphaComponent(0.75)),
                    .kern: 1.2])
                tl.frame = CGRect(x: 9, y: th - 5 - CGFloat(i + 1) * 13, width: tw - 12, height: 13)
                tl.truncationMode = .end
                card.addSublayer(tl)
            }
            // typed out: a mask that widens
            let mask = CALayer()
            mask.backgroundColor = NSColor.black.cgColor
            mask.anchorPoint = CGPoint(x: right ? 0 : 1, y: 0.5)
            mask.frame = CGRect(origin: .zero, size: panelRect.size)
            let wipe = CABasicAnimation(keyPath: "bounds.size.width")
            wipe.fromValue = 0; wipe.toValue = tw; wipe.duration = 0.35
            wipe.beginTime = CACurrentMediaTime() + 0.36; wipe.fillMode = .backwards
            wipe.timingFunction = CAMediaTimingFunction(name: .easeOut)
            mask.add(wipe, forKey: "wipe")
            card.mask = mask
            t.addSublayer(card)
            return t
        }

        // MARK: launch

        func launch(name: String, detail: String) {
            let life = 2.1
            let g = CALayer()
            g.frame = CGRect(origin: .zero, size: size)
            fadeOut(g, at: life - 0.5, over: 0.5)
            let c = CGPoint(x: size.width / 2, y: size.height / 2)

            // Screen-corner brackets: the whole display "comes online".
            let frameL = CAShapeLayer()
            frameL.frame = g.bounds
            frameL.path = JarvisFX.brackets(g.bounds.insetBy(dx: 18, dy: 18), arm: 46)
            styleLine(frameL, JarvisFX.cyan.withAlphaComponent(0.8), width: 2)
            let inS = CABasicAnimation(keyPath: "transform.scale")
            inS.fromValue = 1.04; inS.toValue = 1; inS.duration = 0.4
            inS.timingFunction = CAMediaTimingFunction(name: .easeOut)
            frameL.add(inS, forKey: "in")
            appear(frameL, over: 0.25)
            g.addSublayer(frameL)

            let hud = CALayer()
            let R: CGFloat = 118
            hud.frame = CGRect(x: c.x - R - 20, y: c.y - R - 20, width: 2 * R + 40, height: 2 * R + 40)
            let o = CGPoint(x: R + 20, y: R + 20)
            let zoom = CABasicAnimation(keyPath: "transform.scale")
            zoom.fromValue = 0.78; zoom.toValue = 1; zoom.duration = 0.4
            zoom.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1.1)
            hud.add(zoom, forKey: "zoom")
            appear(hud, over: 0.2)
            g.addSublayer(hud)

            func ringLayer(_ r: CGFloat) -> CAShapeLayer {
                let l = CAShapeLayer()
                l.frame = CGRect(x: o.x - r, y: o.y - r, width: 2 * r, height: 2 * r)
                l.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 2 * r, height: 2 * r), transform: nil)
                l.fillColor = nil
                return l
            }

            // faint disc so the text reads over anything
            let disc = ringLayer(R - 4)
            disc.fillColor = JarvisFX.navy.withAlphaComponent(0.45).cgColor
            hud.addSublayer(disc)

            // outer tick ring
            let ticks = CAShapeLayer()
            ticks.frame = CGRect(x: o.x - R, y: o.y - R, width: 2 * R, height: 2 * R)
            let tp = CGMutablePath()
            for k in 0..<72 {
                let a = Double(k) * Double.pi * 2 / 72
                let long = k % 6 == 0
                tp.move(to: CGPoint(x: R + (R - (long ? 12 : 6)) * cos(a), y: R + (R - (long ? 12 : 6)) * sin(a)))
                tp.addLine(to: CGPoint(x: R + R * cos(a), y: R + R * sin(a)))
            }
            ticks.path = tp
            styleLine(ticks, JarvisFX.cyan.withAlphaComponent(0.75), width: 1)
            spin(ticks, seconds: 10, clockwise: true)
            hud.addSublayer(ticks)

            // progress arc filling up, amber → cyan
            let prog = ringLayer(R - 18)
            styleLine(prog, JarvisFX.amber, width: 3)
            prog.transform = CATransform3DMakeRotation(.pi / 2, 0, 0, 1)
            prog.transform = CATransform3DScale(prog.transform, 1, -1, 1)   // start at 12 o'clock, go clockwise
            let fillUp = CABasicAnimation(keyPath: "strokeEnd")
            fillUp.fromValue = 0; fillUp.toValue = 1; fillUp.duration = 0.95
            fillUp.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            prog.add(fillUp, forKey: "fill")
            let toCyan = CABasicAnimation(keyPath: "strokeColor")
            toCyan.fromValue = JarvisFX.amber.cgColor; toCyan.toValue = JarvisFX.cyan.cgColor
            toCyan.beginTime = CACurrentMediaTime() + 0.95; toCyan.duration = 0.2; toCyan.fillMode = .forwards
            toCyan.isRemovedOnCompletion = false
            prog.add(toCyan, forKey: "done")
            hud.addSublayer(prog)

            // dashed middle ring, the other way round
            let mid = ringLayer(R - 30)
            styleLine(mid, JarvisFX.ice.withAlphaComponent(0.7), width: 1.5)
            mid.lineDashPattern = [10, 6, 2, 6]
            spin(mid, seconds: 3, clockwise: false)
            hud.addSublayer(mid)

            // radar sweep
            let sweep = CAGradientLayer()
            sweep.type = .conic
            sweep.frame = CGRect(x: o.x - (R - 34), y: o.y - (R - 34), width: 2 * (R - 34), height: 2 * (R - 34))
            sweep.startPoint = CGPoint(x: 0.5, y: 0.5); sweep.endPoint = CGPoint(x: 0.5, y: 0)
            sweep.colors = [JarvisFX.cyan.withAlphaComponent(0.4).cgColor, JarvisFX.cyan.withAlphaComponent(0).cgColor,
                            JarvisFX.cyan.withAlphaComponent(0).cgColor]
            sweep.locations = [0, 0.18, 1]
            let sm = CAShapeLayer()
            sm.path = CGPath(ellipseIn: sweep.bounds, transform: nil)
            sweep.mask = sm
            spin(sweep, seconds: 1.1, clockwise: true)
            hud.addSublayer(sweep)

            // crosshair ticks just inside the dashed ring (the middle stays clear for the text)
            let cross = CAShapeLayer()
            let cp = CGMutablePath()
            for (dx, dy) in [(1.0, 0.0), (-1.0, 0.0), (0.0, 1.0), (0.0, -1.0)] {
                cp.move(to: CGPoint(x: o.x + dx * (R - 36), y: o.y + dy * (R - 36)))
                cp.addLine(to: CGPoint(x: o.x + dx * (R - 50), y: o.y + dy * (R - 50)))
            }
            cross.path = cp
            styleLine(cross, JarvisFX.cyan.withAlphaComponent(0.6), width: 1.2)
            hud.addSublayer(cross)

            // text: detail, the name, a percent counter
            func text(_ s: String, _ f: NSFont, _ col: NSColor, y: CGFloat, h: CGFloat) -> CATextLayer {
                let tl = CATextLayer()
                tl.contentsScale = scale
                tl.alignmentMode = .center
                tl.truncationMode = .end
                tl.string = NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: col, .kern: 2])
                tl.frame = CGRect(x: o.x - 110, y: o.y + y, width: 220, height: h)
                return tl
            }
            hud.addSublayer(text(detail.uppercased(), .monospacedSystemFont(ofSize: 9, weight: .medium), JarvisFX.cyan, y: 18, h: 13))
            let title = text(String(name.uppercased().prefix(18)), .monospacedSystemFont(ofSize: 19, weight: .bold), JarvisFX.ice, y: -12, h: 26)
            glow(title, JarvisFX.cyan, 6)
            hud.addSublayer(title)
            let pct = text("000%", .monospacedSystemFont(ofSize: 10, weight: .semibold), JarvisFX.amber, y: -32, h: 14)
            hud.addSublayer(pct)
            let t0 = Date()
            Timer.scheduledTimer(withTimeInterval: 1 / 30.0, repeats: true) { tm in
                let k = min(1, Date().timeIntervalSince(t0) / 0.95)
                let e = k < 0.5 ? 2 * k * k : 1 - pow(-2 * k + 2, 2) / 2
                let done = k >= 1
                pct.string = NSAttributedString(string: done ? "ONLINE" : String(format: "%03d%%", Int(e * 100)), attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold),
                    .foregroundColor: done ? JarvisFX.cyan : JarvisFX.amber, .kern: 2])
                if done { tm.invalidate() }
            }

            play(g, life: life)
        }

        // MARK: helpers

        private func styleLine(_ l: CAShapeLayer, _ c: NSColor, width: CGFloat) {
            l.strokeColor = c.cgColor
            l.fillColor = nil
            l.lineWidth = width
            l.lineCap = .square
            glow(l, c, 4)
        }

        private func glow(_ l: CALayer, _ c: NSColor, _ r: CGFloat) {
            l.shadowColor = c.cgColor
            l.shadowRadius = r
            l.shadowOpacity = 0.9
            l.shadowOffset = .zero
        }

        private func spin(_ l: CALayer, seconds: Double, clockwise: Bool) {
            let a = CABasicAnimation(keyPath: "transform.rotation.z")
            a.byValue = (clockwise ? -1 : 1) * Double.pi * 2
            a.duration = seconds
            a.repeatCount = .infinity
            l.add(a, forKey: "spin")
        }

        private func appear(_ l: CALayer, over: Double, delay: Double = 0) {
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 0; a.toValue = l.opacity; a.duration = over
            a.beginTime = CACurrentMediaTime() + delay
            a.fillMode = .backwards
            l.add(a, forKey: "appear")
        }

        /// Visible only between `from` and `to` seconds from now.
        private func pulse(_ l: CALayer, from: Double, to: Double) {
            let a = CAKeyframeAnimation(keyPath: "opacity")
            a.values = [0, 1, 1, 0]
            a.keyTimes = [0, 0.1, 0.85, 1]
            a.beginTime = CACurrentMediaTime() + from
            a.duration = to - from
            l.add(a, forKey: "pulse")
        }

        private func fadeOut(_ l: CALayer, at: Double, over: Double) {
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 1; a.toValue = 0
            a.beginTime = CACurrentMediaTime() + at
            a.duration = over
            a.fillMode = .forwards
            a.isRemovedOnCompletion = false
            l.add(a, forKey: "fadeOut")
        }
    }

    /// Four L-shaped corners around a rectangle.
    static func brackets(_ r: CGRect, arm: CGFloat) -> CGPath {
        let p = CGMutablePath()
        let corners: [(CGPoint, CGFloat, CGFloat)] = [
            (CGPoint(x: r.minX, y: r.minY), 1, 1), (CGPoint(x: r.maxX, y: r.minY), -1, 1),
            (CGPoint(x: r.minX, y: r.maxY), 1, -1), (CGPoint(x: r.maxX, y: r.maxY), -1, -1),
        ]
        for (c, dx, dy) in corners {
            p.move(to: CGPoint(x: c.x + dx * arm, y: c.y))
            p.addLine(to: c)
            p.addLine(to: CGPoint(x: c.x, y: c.y + dy * arm))
        }
        return p
    }
}
