// Play: Ollie's precise eyes and real hands, for games and anything that needs exact clicks or timing.
// The brain is a language model: a few seconds per look-and-act, and it can only "see" through screenshots.
// That's fine for a form, hopeless for steering a car. So this file gives it four things (ScreenServer endpoints):
//
//   GET  /shot?app=…[&grid=0][&crop=x,y,w,h]   a sharp screenshot saved as a PNG, with a labeled grid in screen
//                                              points, so the brain (Read tool) knows exactly where to click.
//                                              crop = zoom into part of the screen (screen points).
//   GET  /wait?app=…[&timeout=60][&region=x,y,w,h][&min=0.01][&settle=0.4][&stable=1]
//                                              blocks until the window changes (the other player moved, a page
//                                              loaded) and then holds still; stable=1 only waits for it to hold still.
//   POST /input {app, actions:[…]}             real keyboard and mouse (HID-level events, app brought to the front):
//                                              clicks, drags, key holds with exact timing, shortcuts, typing.
//                                              Works where background clicks don't (games, canvases, video players).
//   POST /play?app=…&seconds=120&fps=30&width=320  (JavaScript body)
//                                              a reflex loop: the brain writes `function tick(f)`, Ollie runs it on
//                                              every frame of the window (30 fps) and does what it returns (held keys,
//                                              taps, clicks). GET /play = status (fps, logs, errors, the policy's own
//                                              status); /play?shot=1 = what the policy sees, with a pixel grid;
//                                              /play?stop=1 stops it. Input only goes out while the game's app is in
//                                              front; switching away pauses it and lets go of every key.
//
// All screen coordinates are global points, top-left origin (the same numbers /shot's grid shows).

import AppKit
import ScreenCaptureKit
import JavaScriptCore
import CoreMedia
import CoreVideo
import UniformTypeIdentifiers

// MARK: - Real keyboard and mouse

enum RealInput {
    static let keyCodes: [String: CGKeyCode] = {
        var m: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
            "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
            "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36,
            "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
            "tab": 48, "space": 49, "`": 50, "delete": 51, "escape": 53, "command": 55, "shift": 56, "capslock": 57,
            "option": 58, "control": 59, "rightshift": 60, "rightoption": 61, "rightcontrol": 62,
            "f5": 96, "f6": 97, "f7": 98, "f3": 99, "f8": 100, "f9": 101, "f11": 103, "f10": 109, "f12": 111,
            "home": 115, "pageup": 116, "forwarddelete": 117, "f4": 118, "end": 119, "f2": 120, "pagedown": 121,
            "f1": 122, "left": 123, "right": 124, "down": 125, "up": 126,
        ]
        let aliases: [String: String] = [
            "enter": "return", "esc": "escape", "backspace": "delete", "cmd": "command", "ctrl": "control",
            "alt": "option", "opt": "option", "arrowleft": "left", "arrowright": "right", "arrowup": "up",
            "arrowdown": "down", "leftarrow": "left", "rightarrow": "right", "uparrow": "up", "downarrow": "down",
            " ": "space", "spacebar": "space", "del": "forwarddelete", "pgup": "pageup", "pgdn": "pagedown",
        ]
        for (a, b) in aliases { m[a] = m[b] }
        return m
    }()

    static func code(_ name: String) -> CGKeyCode? {
        let n = name.lowercased().trimmingCharacters(in: .whitespaces)
        return keyCodes[n] ?? keyCodes[n.replacingOccurrences(of: " ", with: "")]
    }

    private static func modifierFlag(_ name: String) -> CGEventFlags? {
        switch name.lowercased() {
        case "shift", "rightshift": return .maskShift
        case "control", "ctrl", "rightcontrol": return .maskControl
        case "option", "alt", "opt", "rightoption": return .maskAlternate
        case "command", "cmd": return .maskCommand
        default: return nil
        }
    }

    private static let src = CGEventSource(stateID: .hidSystemState)
    private static let lock = NSLock()
    /// Modifiers held down by `key(_:down:)` (so a held Shift also shifts the other keys).
    private static var heldFlags: CGEventFlags = []

    /// One key going down or up. Modifier names (shift, control, option, command) are held as modifiers.
    static func key(_ name: String, down: Bool) -> Bool {
        guard let c = code(name) else { return false }
        lock.lock()
        if let f = modifierFlag(name) {
            if down { heldFlags.insert(f) } else { heldFlags.remove(f) }
        }
        let flags = heldFlags
        lock.unlock()
        if down, PowerGuard.refusesKeys(name, command: flags.contains(.maskCommand), control: flags.contains(.maskControl),
                                        shift: flags.contains(.maskShift)) { return false }
        guard let e = CGEvent(keyboardEventSource: src, virtualKey: c, keyDown: down) else { return false }
        if modifierFlag(name) != nil { e.type = .flagsChanged }
        e.flags = flags
        e.post(tap: .cghidEventTap)
        return true
    }

    /// "cmd+shift+r", "space", "left": presses and lets go.
    static func combo(_ s: String) -> Bool {
        let parts = s.lowercased().split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces) }
        guard let last = parts.last, let c = code(last) else { return false }
        var flags: CGEventFlags = []
        for p in parts.dropLast() {
            guard let f = modifierFlag(p) else { return false }
            flags.insert(f)
        }
        lock.lock(); flags.formUnion(heldFlags); lock.unlock()
        // ⌃⌘Q (lock) and ⇧⌘Q (log out) are never sent: Ollie doesn't lock or log out the Mac (PowerGuard).
        if PowerGuard.refusesKeys(last, command: flags.contains(.maskCommand), control: flags.contains(.maskControl),
                                  shift: flags.contains(.maskShift)) { return false }
        guard let d = CGEvent(keyboardEventSource: src, virtualKey: c, keyDown: true),
              let u = CGEvent(keyboardEventSource: src, virtualKey: c, keyDown: false) else { return false }
        d.flags = flags; u.flags = flags
        d.post(tap: .cghidEventTap)
        usleep(12_000)
        u.post(tap: .cghidEventTap)
        return true
    }

    static func type(_ text: String, perCharMs: Double = 8) {
        for ch in text {
            if ch == "\n" { _ = combo("return"); usleep(useconds_t(perCharMs * 1000)); continue }
            let units = Array(String(ch).utf16)
            guard let d = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                  let u = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else { continue }
            units.withUnsafeBufferPointer { p in
                d.keyboardSetUnicodeString(stringLength: p.count, unicodeString: p.baseAddress)
                u.keyboardSetUnicodeString(stringLength: p.count, unicodeString: p.baseAddress)
            }
            // Said outright: right after a posted ⌘ shortcut the system still counts ⌘ as down, and these inherited it, so
            // the words went in as shortcuts (a lost line at best, ⌘W or ⌘Q at worst; Dec 22).
            lock.lock(); let held = heldFlags; lock.unlock()
            d.flags = held; u.flags = held
            d.post(tap: .cghidEventTap)
            u.post(tap: .cghidEventTap)
            usleep(useconds_t(perCharMs * 1000))
        }
    }

    enum Button { case left, right
        var down: CGEventType { self == .left ? .leftMouseDown : .rightMouseDown }
        var up: CGEventType { self == .left ? .leftMouseUp : .rightMouseUp }
        var drag: CGEventType { self == .left ? .leftMouseDragged : .rightMouseDragged }
        var cg: CGMouseButton { self == .left ? .left : .right }
    }

    static func move(_ p: CGPoint, dragging: Button? = nil) {
        let t: CGEventType = dragging?.drag ?? .mouseMoved
        CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: dragging?.cg ?? .left)?
            .post(tap: .cghidEventTap)
    }

    /// The scroll wheel over `p`, in points (dy < 0 = down the page), in small bites like a trackpad.
    static func wheel(dx: Double, dy: Double, at p: CGPoint) {
        let big = max(abs(dx), abs(dy))
        let n = max(1, min(80, Int((big / 120).rounded(.up))))
        let sx = max(-3000, min(3000, dx / Double(n))), sy = max(-3000, min(3000, dy / Double(n)))
        for _ in 0..<n {
            guard let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2, wheel1: Int32(sy), wheel2: Int32(sx), wheel3: 0) else { return }
            e.location = p
            e.post(tap: .cghidEventTap)
            usleep(8_000)
        }
    }

    static func button(_ b: Button, down: Bool, at p: CGPoint, clickCount: Int = 1) {
        guard let e = CGEvent(mouseEventSource: src, mouseType: down ? b.down : b.up, mouseCursorPosition: p, mouseButton: b.cg) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        e.post(tap: .cghidEventTap)
    }

    static func click(_ p: CGPoint, button b: Button = .left, count: Int = 1) {
        move(p)
        usleep(15_000)
        for i in 1...max(1, min(3, count)) {
            button(b, down: true, at: p, clickCount: i)
            usleep(25_000)
            button(b, down: false, at: p, clickCount: i)
            if i < count { usleep(60_000) }
        }
    }

    /// Press at `from`, glide to `to` over `ms`, let go. Smooth enough for chess pieces, sliders and sketching.
    static func drag(_ pts: [CGPoint], ms: Double = 300, button b: Button = .left) {
        guard let first = pts.first else { return }
        move(first)
        usleep(30_000)
        button(b, down: true, at: first)
        usleep(40_000)
        let segs = max(1, pts.count - 1)
        let steps = max(6, Int(ms / 12))
        for s in 1...steps {
            let f = Double(s) / Double(steps) * Double(segs)
            let i = min(segs - 1, Int(f)), k = f - Double(i)
            let a = pts[min(i, pts.count - 1)], c = pts[min(i + 1, pts.count - 1)]
            move(CGPoint(x: a.x + (c.x - a.x) * k, y: a.y + (c.y - a.y) * k), dragging: b)
            usleep(useconds_t(ms * 1000 / Double(steps)))
        }
        usleep(40_000)
        button(b, down: false, at: pts.last ?? first)
    }

    /// Puts the app's window whose title contains `title` on top of its other windows (Accessibility).
    static func raise(pid: pid_t, title: String) {
        let app = AXUIElementCreateApplication(pid)
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v) == .success,
              let wins = v as? [AXUIElement] else { return }
        let want = title.lowercased()
        for w in wins {
            var t: CFTypeRef?
            AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &t)
            guard let s = t as? String, s.lowercased().contains(want) else { continue }
            AXUIElementPerformAction(w, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
            return
        }
    }

    /// Bring an app to the front and wait (up to 1.5 s) until it is. Call off the main thread.
    @discardableResult
    static func front(pid: pid_t, title: String? = nil) -> Bool {
        guard pid > 0 else { return true }
        giveBackKeyboard(to: pid)
        // Already in front: nothing to wait for (it used to sleep 120 ms on every /input anyway).
        if (title ?? "").isEmpty, onMain({ NSWorkspace.shared.frontmostApplication?.processIdentifier }) == pid { return true }
        onMain { _ = NSRunningApplication(processIdentifier: pid)?.activate() }
        if let title, !title.isEmpty { raise(pid: pid, title: title) }
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            if onMain({ NSWorkspace.shared.frontmostApplication?.processIdentifier }) == pid {
                usleep(120_000)   // let the window take key status
                return true
            }
            usleep(50_000)
        }
        return false
    }

    /// Ollie's panels can hold the keyboard while another app still counts as the front one (after Ollie is opened or
    /// restarted, or while its type box has focus). Every posted key then went to Ollie's own panel and the front app got
    /// none (Dec 22). Hands the keyboard to `pid`; true if Ollie had it.
    @discardableResult
    static func giveBackKeyboard(to pid: pid_t) -> Bool {
        func held() -> Bool { onMain { NSApp?.isActive == true || NSApp?.keyWindow != nil } }
        guard pid != getpid(), held() else { return false }
        onMain {
            NSApp.deactivate()
            if let t = NSRunningApplication(processIdentifier: pid) { NSApp.yieldActivation(to: t); _ = t.activate(from: .current, options: []) }
        }
        usleep(120_000)
        if held() {   // a non-activating panel stays key through that: only leaving the screen for a moment lets go
            onMain { if let w = NSApp.keyWindow { w.orderOut(nil); w.orderFrontRegardless() } }
            usleep(80_000)
        }
        olog("keyboard: given back to the front app\(held() ? " (still held)" : "")")
        return true
    }
}

// MARK: - Shared helpers

enum PlayError: LocalizedError {
    case msg(String)
    var errorDescription: String? { if case .msg(let m) = self { return m }; return nil }
}

private func parseRect(_ s: String?) -> CGRect? {
    guard let s else { return nil }
    let n = s.split(whereSeparator: { $0 == "," || $0 == " " }).compactMap { Double($0) }
    guard n.count == 4, n[2] > 0, n[3] > 0 else { return nil }
    return CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
}

private func point(_ v: Any?) -> CGPoint? {
    if let a = v as? [Any], a.count >= 2,
       let x = (a[0] as? NSNumber)?.doubleValue, let y = (a[1] as? NSNumber)?.doubleValue { return CGPoint(x: x, y: y) }
    if let d = v as? [String: Any], let x = (d["x"] as? NSNumber)?.doubleValue, let y = (d["y"] as? NSNumber)?.doubleValue {
        return CGPoint(x: x, y: y)
    }
    return nil
}

enum Shot {
    static let dir = URL(fileURLWithPath: Variant.dataDir).appendingPathComponent("shots", isDirectory: true)
    private static var counter = 0
    private static let lock = NSLock()

    /// One frame of `t`, covering `rect` (screen points; nil = the whole target), at most `maxPixels` on its long side.
    static func capture(_ t: Tracker.Target, rect: CGRect? = nil, maxPixels: CGFloat = 1400, maxScale: CGFloat = 2,
                        exactWidth: Int? = nil) throws -> (CGImage, CGRect) {
        let full = t.frame
        let r = (rect ?? full).intersection(full)
        guard r.width >= 4, r.height >= 4 else { throw PlayError.msg("that region is outside the \(t.name) window (\(desc(full)))") }
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = CGRect(x: r.minX - full.minX, y: r.minY - full.minY, width: r.width, height: r.height)
        let k = min(maxScale, maxPixels / max(r.width, r.height))
        cfg.width = max(8, Int(r.width * k))
        cfg.height = max(8, Int(r.height * k))
        if let w = exactWidth {   // the /play frame size: w wide, same shape as the window
            cfg.width = w
            cfg.height = max(32, Int(CGFloat(w) * r.height / max(1, r.width)))
        }
        cfg.showsCursor = false
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        let sem = DispatchSemaphore(value: 0)
        var img: CGImage?, err: Error?
        SCScreenshotManager.captureImage(contentFilter: t.filter, configuration: cfg) { i, e in img = i; err = e; sem.signal() }
        if sem.wait(timeout: .now() + 4) == .timedOut { throw PlayError.msg("screenshot timed out") }
        if let err { throw PlayError.msg("screenshot failed: \(err.localizedDescription)") }
        guard let img else { throw PlayError.msg("screenshot failed") }
        return (img, r)
    }

    static func desc(_ r: CGRect) -> String { "\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height))" }

    /// A grid spacing (in `units`) that gives roughly 8–16 lines across.
    static func step(for span: CGFloat) -> CGFloat {
        for s: CGFloat in [5, 10, 20, 25, 50, 100, 200, 250, 500] where span / s <= 16 { return s }
        return 1000
    }

    /// Draws `img` with a labeled grid. `units` is what the image spans in the coordinates the labels show.
    static func gridded(_ img: CGImage, units: CGRect, upscale: CGFloat = 1, smooth: Bool = false) -> CGImage? {
        let w = Int(CGFloat(img.width) * upscale), h = Int(CGFloat(img.height) * upscale)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = upscale > 1 && !smooth ? .none : .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        // Flip so y grows downward, like screen coordinates.
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        if units.isEmpty { return ctx.makeImage() }   // just enlarged, no grid
        let kx = CGFloat(w) / units.width, ky = CGFloat(h) / units.height
        let s = step(for: max(units.width, units.height))
        let ns = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ns
        let font = NSFont.monospacedDigitSystemFont(ofSize: max(10, min(14, CGFloat(w) / 90)), weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
        func label(_ text: String, at p: CGPoint) {
            let str = NSAttributedString(string: text, attributes: attrs)
            let sz = str.size()
            let box = CGRect(x: p.x, y: p.y, width: sz.width + 4, height: sz.height)
            NSColor.white.withAlphaComponent(0.85).setFill()
            box.fill()
            str.draw(at: CGPoint(x: p.x + 2, y: p.y))
        }
        ctx.setLineWidth(1)
        var x = (units.minX / s).rounded(.up) * s
        while x < units.maxX {
            let px = (x - units.minX) * kx
            let major = Int(x) % Int(s * 2) == 0
            ctx.setStrokeColor(NSColor.systemPink.withAlphaComponent(major ? 0.55 : 0.3).cgColor)
            ctx.move(to: CGPoint(x: px, y: 0)); ctx.addLine(to: CGPoint(x: px, y: CGFloat(h))); ctx.strokePath()
            label("\(Int(x))", at: CGPoint(x: px + 1, y: 1))
            x += s
        }
        var y = (units.minY / s).rounded(.up) * s
        while y < units.maxY {
            let py = (y - units.minY) * ky
            let major = Int(y) % Int(s * 2) == 0
            ctx.setStrokeColor(NSColor.systemPink.withAlphaComponent(major ? 0.55 : 0.3).cgColor)
            ctx.move(to: CGPoint(x: 0, y: py)); ctx.addLine(to: CGPoint(x: CGFloat(w), y: py)); ctx.strokePath()
            if py > 14 { label("\(Int(y))", at: CGPoint(x: 1, y: py + 1)) }
            y += s
        }
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    /// Saves a PNG in the shots folder (newest 40 kept) and returns its path.
    static func save(_ img: CGImage, prefix: String = "shot") throws -> String {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        lock.lock(); counter += 1; let n = counter; lock.unlock()
        let f = DateFormatter(); f.dateFormat = "HHmmss"
        let url = dir.appendingPathComponent("\(prefix)-\(f.string(from: Date()))-\(n).png")
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw PlayError.msg("can't write \(url.path)")
        }
        CGImageDestinationAddImage(d, img, nil)
        guard CGImageDestinationFinalize(d) else { throw PlayError.msg("can't write \(url.path)") }
        if let all = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) {
            let sorted = all.sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
            for u in sorted.dropFirst(40) { try? FileManager.default.removeItem(at: u) }
        }
        return url.path
    }

    /// GET /shot
    static func http(_ q: [String: String]) throws -> String {
        let t = try Tracker.resolve(q["app"] ?? "", wait: 3, title: q["window"])
        var crop = parseRect(q["crop"])
        var found = ""
        // around=x,y[&r=160]: a zoomed crop centered on a screen point. find=<words>: a zoomed crop around those
        // words, read off the screen (Dec 18: so a small pill or ✕ can be looked at closely in one call).
        if crop == nil, let a = q["around"].flatMap({ s -> CGPoint? in
            let v = s.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            return v.count == 2 ? CGPoint(x: v[0], y: v[1]) : nil
        }) {
            let rr = CGFloat(Double(q["r"] ?? "") ?? 160)
            crop = CGRect(x: a.x - rr, y: a.y - rr / 2, width: rr * 2, height: rr)
        }
        if crop == nil, let words = q["find"], !words.isEmpty, let all = try? Seek.screens(),
           let s = all.first(where: { $0.frame.intersects(t.frame) }),
           let (img, r) = try? Seek.grab(s, t.frame, scale: s.scale) {
            if let hit = Seek.locate(words, in: Seek.ocr(img, area: r)).first?.0 {
                crop = hit.insetBy(dx: -max(160, hit.width * 0.6), dy: -max(70, hit.height * 2))
                found = "; \"\(words)\" is at \(desc(hit))"
            } else {
                found = "; \"\(words)\" wasn't read on screen here (this is the whole view: look for it yourself)"
            }
        }
        if crop != nil { Wow.look(rect: crop) } else if t.windowID == 0 { Wow.look() } else { Wow.look(pid: t.pid) }
        let maxPx = CGFloat(Double(q["max"] ?? "") ?? 1400)
        // ScreenCaptureKit won't go past the display's own pixels, so a small crop is enlarged here instead.
        let (img, r) = try capture(t, rect: crop, maxPixels: max(200, min(2400, maxPx)), maxScale: 2)
        let up = crop == nil ? 1 : max(1, min(3, 1000 / CGFloat(max(img.width, img.height))))
        let grid = q["grid"] != "0"
        let out = grid || up > 1 ? (grid ? gridded(img, units: r, upscale: up, smooth: true)
                                         : gridded(img, units: .zero, upscale: up, smooth: true)) ?? img : img
        var path = try save(out)
        // out=<path>: a copy where the brain wants it. The reply is always this text line, never the PNG: the brain
        // kept running `curl /shot -o x.png` and then Read a "PNG" holding "saved /Users/…" (5 failed Reads, Dec 16-18).
        if let want = q["out"], !want.isEmpty {
            let dest = URL(fileURLWithPath: (want as NSString).expandingTildeInPath)
            try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(atPath: path, toPath: dest.path)
            path = dest.path
        }
        return "saved \(path) (\(out.width)x\(out.height) px) of \(t.name), screen area \(desc(r))" +
            (grid ? "; grid labels are screen points (every \(Int(step(for: max(r.width, r.height)))))" : "") +
            found + ". Look at it with the Read tool. Click/drag those screen points with /input. Window: \(desc(t.frame)), pid \(t.pid)."
    }

    /// 8-bit gray copy of a CGImage at its own size.
    static func gray(_ img: CGImage) -> [UInt8] {
        let w = img.width, h = img.height
        var buf = [UInt8](repeating: 0, count: w * h)
        buf.withUnsafeMutableBytes { p in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return buf
    }

    /// Bumped when the brain is stopped or relaunched: its waits end (a 30 min wait mustn't outlive the task).
    private(set) static var waitGen = 0
    static func cancelWaits() { waitGen &+= 1 }

    /// GET /pause?seconds=N (≤1800): just wait. Claude Code's Bash refuses a command that starts with a long `sleep`
    /// ("Blocked: standalone sleep 40", "sleep 75 followed by: curl …": 9 refused steps Dec 15-17), and the brain has
    /// no Monitor tool. Ends early when the brain is stopped or relaunched. Call off the main thread.
    static func pause(_ q: [String: String]) -> String {
        let secs = max(0, min(1800, Double(q["seconds"] ?? q["s"] ?? "") ?? 5))
        let gen = waitGen, end = Date().addingTimeInterval(secs)
        while Date() < end {
            if waitGen != gen { return "cancelled: the task that was waiting was stopped" }
            usleep(200_000)
        }
        return "waited \(Int(secs)) s"
    }

    /// GET /wait: until the window (or region) changes by at least `min` of its pixels, then holds still for `settle` s.
    /// stable=1: only wait until it holds still. Call off the main thread.
    static func wait(_ q: [String: String]) throws -> String {
        let t = try Tracker.resolve(q["app"] ?? "", wait: 3, title: q["window"])
        let region = parseRect(q["region"])
        // Up to 30 min: long jobs wait for downloads, builds, an opponent. Give Bash a timeout a little longer.
        let timeout = max(0.5, min(1800, Double(q["timeout"] ?? "") ?? 60))
        let need = max(0.0005, min(0.9, Double(q["min"] ?? "") ?? 0.01))
        let settle = max(0, min(5, Double(q["settle"] ?? "") ?? 0.4))
        let stableOnly = q["stable"] == "1"
        let start = Date()
        func grab() throws -> ([UInt8], Int, Int, CGRect) {
            let (img, r) = try capture(t, rect: region, maxPixels: 200, maxScale: 1)
            return (gray(img), img.width, img.height, r)
        }
        func diff(_ a: [UInt8], _ b: [UInt8], _ w: Int) -> (Double, CGRect) {
            guard a.count == b.count, w > 0 else { return (1, .zero) }
            var n = 0, minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
            for i in 0..<a.count where abs(Int(a[i]) - Int(b[i])) > 24 {
                n += 1
                let x = i % w, y = i / w
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
            let box = n > 0 ? CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1) : .zero
            return (Double(n) / Double(max(1, a.count)), box)
        }
        // A browser page that's loading: the wait is for the load, which the browser itself reports (Accessibility),
        // not for pixels. A page that loaded before the first look never "changed", and an open + /wait sat out its
        // whole timeout (15 s for example.com, Dec 18). load=1: return at once if the page is already loaded.
        let gen0 = waitGen
        let browser = region == nil && !stableOnly && t.pid > 0 && WebLoad.browserNames.contains(t.name.lowercased())
        func pageLoad() -> String? {
            guard browser, let s = WebLoad.state(pid: t.pid) else { return nil }
            if s.done { return nil }
            let left = max(1, timeout - Date().timeIntervalSince(start))
            return WebLoad.follow(pid: t.pid, before: nil, appear: 0.2, limit: left, cancelled: { waitGen != gen0 })
                ?? "the page finished loading"
        }
        if let r = pageLoad() { return r }
        if browser, q["load"] == "1", let s = WebLoad.state(pid: t.pid) {
            return "the page is loaded: “\(s.title.prefix(80))” \(s.url.prefix(140))"
        }
        var (base, w, h, area) = try grab()
        var changedAt: Date?
        var changeBox = CGRect.zero, changeFrac = 0.0
        var last = base, lastMove = Date()
        let gen = waitGen
        while Date().timeIntervalSince(start) < timeout {
            // 8 looks a second at first; a long wait slows to 2 a second after the first minute.
            usleep(Date().timeIntervalSince(start) > 60 ? 500_000 : 120_000)
            if waitGen != gen { return "cancelled: the task that was waiting was stopped" }
            if let r = pageLoad() { return r }
            let (now, nw, nh, _) = try grab()
            if nw != w || nh != h { base = now; last = now; w = nw; h = nh; lastMove = Date(); continue }   // resized
            let (moving, _) = diff(last, now, w)
            if moving > 0.0015 { lastMove = Date() }   // a blinking cursor or tiny spinner isn't movement
            last = now
            if !stableOnly && changedAt == nil {
                let (f, box) = diff(base, now, w)
                if f >= need { changedAt = Date(); changeFrac = f; changeBox = box }
            }
            let ready = stableOnly || changedAt != nil
            if ready, Date().timeIntervalSince(lastMove) >= settle {
                let secs = String(format: "%.1f", Date().timeIntervalSince(start))
                if stableOnly { return "stable after \(secs) s" }
                let (f, box) = diff(base, now, w)
                if f > 0 { changeFrac = f; changeBox = box }
                // Change box: thumbnail pixels → screen points.
                let sx = area.width / CGFloat(w), sy = area.height / CGFloat(h)
                let b = CGRect(x: area.minX + changeBox.minX * sx, y: area.minY + changeBox.minY * sy,
                               width: changeBox.width * sx, height: changeBox.height * sy)
                return "changed after \(secs) s: \(String(format: "%.1f", changeFrac * 100))% of pixels, around \(desc(b)) (screen points), now still"
            }
        }
        if let changedAt {
            return "changed after \(String(format: "%.1f", changedAt.timeIntervalSince(start))) s but still moving at the \(Int(timeout)) s timeout"
        }
        return stableOnly ? "timeout: still moving after \(Int(timeout)) s" : "timeout: no change in \(Int(timeout)) s"
    }
}

// MARK: - /input

enum InputRunner {
    /// POST /input. Body: {"app":"Safari","actions":[{"click":[x,y]}, {"drag":[[x,y],[x,y]],"ms":300},
    /// {"key":"space"}, {"key":"left","hold":400}, {"down":"w"}, {"up":"w"}, {"keys":"cmd+r"}, {"type":"hi"},
    /// {"move":[x,y]}, {"wait":200}]}. Keys still down at the end are let go.
    static func run(_ body: Data) throws -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw PlayError.msg(#"send JSON: {"app":"…","actions":[{"click":[x,y]},{"key":"space"},…]}"#)
        }
        let actions = (obj["actions"] as? [[String: Any]]) ?? (obj["click"] != nil || obj["key"] != nil ? [obj] : [])
        guard !actions.isEmpty else { throw PlayError.msg("no actions") }
        guard AXIsProcessTrusted() else { throw PlayError.msg("Ollie needs Accessibility permission to use the keyboard and mouse") }
        var note = ""
        if let app = obj["app"] as? String, !app.isEmpty {
            let title = obj["window"] as? String
            let key = app.lowercased().filter { $0.isLetter }
            if !["screen", "wholescreen", "display"].contains(key) {
                // The app's pid straight from the running apps; ScreenCaptureKit's window list (a ~0.1–0.2 s round
                // trip) only when that fails, for its fuzzy match and its error message.
                let pid: pid_t, label: String
                if title == nil || title?.isEmpty == true, let run = try? AXQ.running(app) {
                    pid = run.processIdentifier; label = run.localizedName ?? app
                } else {
                    let t = try Tracker.resolve(app, wait: 2, title: title); pid = t.pid; label = t.name
                }
                if !RealInput.front(pid: pid, title: title) { note = " (\(label) didn't come to the front; input went to the front app)" }
            }
        }
        var down = Set<String>()
        var done = 0
        defer { for k in down { _ = RealInput.key(k, down: false) } }
        // "verify": true → look at the spot of the last click again afterwards and say whether it changed.
        let verify = (obj["verify"] as? Bool) == true || (obj["check"] as? Bool) == true
        let lastClick = actions.reversed().compactMap { point($0["click"]) }.first
        let spot = verify ? lastClick.map { Seek.before($0, el: nil) } : nil
        for (i, a) in actions.prefix(400).enumerated() {
            let fail = { (m: String) -> PlayError in PlayError.msg("action \(i + 1): \(m); \(done) ran before it") }
            let btn: RealInput.Button = (a["button"] as? String) == "right" ? .right : .left
            // Ollie's cursor goes along (visual only: its own queue, no waits).
            if let p = point(a["click"]) ?? point(a["move"]) ?? (a["drag"] as? [Any])?.compactMap(point).last {
                SmartClick.showCursorAsync(at: p, press: a["move"] == nil)
            } else if a["key"] != nil || a["keys"] != nil || a["type"] != nil {
                let what = (a["type"] as? String).map { "“\($0.prefix(26))”" }
                    ?? ((a["keys"] ?? a["key"]).map { k in "KEY " + ((k as? [String])?.joined(separator: " ") ?? "\(k)") } ?? "")
                SmartClick.showCursorAtFocus(label: what)
            }
            if let p = point(a["click"]) {
                RealInput.click(p, button: btn, count: (a["count"] as? Int) ?? 1)
            } else if let raw = a["drag"] as? [Any] {
                let pts = raw.compactMap(point)
                guard pts.count >= 2 else { throw fail("drag needs [[x,y],[x,y],…]") }
                RealInput.drag(pts, ms: (a["ms"] as? NSNumber)?.doubleValue ?? 300, button: btn)
            } else if let p = point(a["move"]) {
                RealInput.move(p)
            } else if let k = a["key"] as? String {
                let hold = (a["hold"] as? NSNumber)?.doubleValue ?? 0
                if hold > 0 {
                    guard RealInput.key(k, down: true) else { throw fail("unknown key \"\(k)\"") }
                    usleep(useconds_t(min(30_000, hold) * 1000))
                    _ = RealInput.key(k, down: false)
                } else {
                    guard RealInput.combo(k) else { throw fail("unknown key \"\(k)\"") }
                }
            } else if let k = a["keys"] as? String {
                guard RealInput.combo(k) else { throw fail("unknown shortcut \"\(k)\"") }
            } else if let k = a["down"] as? String {
                guard RealInput.key(k, down: true) else { throw fail("unknown key \"\(k)\"") }
                down.insert(k)
            } else if let k = a["up"] as? String {
                guard RealInput.key(k, down: false) else { throw fail("unknown key \"\(k)\"") }
                down.remove(k)
            } else if let s = a["type"] as? String {
                if let f = Hands.focused(), Hands.passwordField(f) { throw fail(Hands.passwordWhy) }
                RealInput.type(s)
            } else if let d = (a["scroll"] as? [Any])?.compactMap({ ($0 as? NSNumber)?.doubleValue }), d.count == 2 {
                // {"scroll":[dx,dy],"at":[x,y]}: points, dy > 0 = down the page.
                let p = point(a["at"]) ?? CGEvent(source: nil)?.location ?? .zero
                if a["at"] != nil { RealInput.move(p); usleep(20_000) }
                RealInput.wheel(dx: -d[0], dy: -d[1], at: p)
            } else if let ms = (a["wait"] as? NSNumber)?.doubleValue {
                usleep(useconds_t(max(0, min(30_000, ms)) * 1000))
            } else {
                throw fail("unknown action \(a.keys.sorted()); use click, drag, move, scroll, key, keys, down, up, type or wait")
            }
            done += 1
            if let ms = (a["after"] as? NSNumber)?.doubleValue { usleep(useconds_t(max(0, min(30_000, ms)) * 1000)) }
            else { usleep(30_000) }
        }
        var seen = ""
        if let spot, let p = lastClick {
            let c = Seek.changed(since: spot, el: nil, settle: 0.8)
            seen = c.isEmpty ? "; looked again at \(Int(p.x)),\(Int(p.y)): nothing changed there (the click may have missed: /shot&around=\(Int(p.x)),\(Int(p.y)))"
                             : "; looked again at \(Int(p.x)),\(Int(p.y)): \(c)"
        }
        return "done: \(done) action\(done == 1 ? "" : "s")" + note + seen
    }
}

// MARK: - /play (the reflex loop)

final class Play: NSObject, SCStreamOutput, SCStreamDelegate {
    static let shared = Play()

    private let capQ = DispatchQueue(label: "ollie.play.capture", qos: .userInteractive)
    private let jsQ = DispatchQueue(label: "ollie.play.js", qos: .userInteractive)
    private let lock = NSLock()

    // lock
    private var stream: SCStream?
    private var gen = 0
    private var target: Tracker.Target?
    private var frontPid: pid_t = 0
    private var observer: NSObjectProtocol?

    // capQ
    private var jsBusy = false

    // jsQ
    private var ctx: JSContext?
    private var tickFn: JSValue?
    private var frameObj: JSValue?
    private var fw = 0, fh = 0
    private var dataPtr: UnsafeMutableRawPointer?
    private var started = Date()
    private var endAt = Date.distantFuture
    private var lastT = 0.0
    private var frames = 0, recentFrames = 0, recentStart = Date(), fps = 0.0
    private var logs: [String] = []
    private var lastError: String?
    private var errorsInRow = 0, errorsTotal = 0
    private var statusJSON = "{}"
    private var held = Set<String>()
    private var mouseDown = false
    private var paused = false
    private var lastBounds = Date.distantPast
    private var summary = "nothing has run yet"
    private var running = false
    private var finishing = false   // done / time's up: stop is on its way, run no more ticks
    private var appName = ""

    var isRunning: Bool { jsQ.sync { running } }

    static let prelude = #"""
    var ollie = { status: {} };
    function __fmt(a) { return typeof a === 'string' ? a : JSON.stringify(a); }
    function log() { __log(Array.prototype.map.call(arguments, __fmt).join(' ')); }
    var console = { log: log, warn: log, error: log, info: log };
    var frame = { w: 0, h: 0, data: null, t: 0, dt: 0, n: 0, lag: 0 };
    // [r,g,b] at frame pixel x,y ([0,0,0] outside).
    function px(x, y) {
      x = x | 0; y = y | 0;
      if (x < 0 || y < 0 || x >= frame.w || y >= frame.h) return [0, 0, 0];
      var i = (y * frame.w + x) * 4, d = frame.data; return [d[i], d[i + 1], d[i + 2]];
    }
    function bright(x, y) { var c = px(x, y); return (c[0] + c[1] + c[2]) / 3; }
    function __pred(color, tol) {
      if (typeof color === 'function') return color;
      if (tol == null) tol = 30;
      var r = color[0], g = color[1], b = color[2];
      return function (R, G, B) { return Math.abs(R - r) <= tol && Math.abs(G - g) <= tol && Math.abs(B - b) <= tol; };
    }
    // Pixels matching a color [r,g,b] (opt.tol, default 30) or a test function(r,g,b) inside opt.box [x,y,w,h]
    // (step opt.step): {n, x, y (center), box:[x,y,w,h]} or null.
    function find(color, opt) {
      opt = opt || {}; var test = __pred(color, opt.tol), b = opt.box || [0, 0, frame.w, frame.h], s = opt.step || 1;
      var d = frame.data, w = frame.w, n = 0, sx = 0, sy = 0, x0 = 1e9, y0 = 1e9, x1 = -1, y1 = -1;
      var xe = Math.min(frame.w, b[0] + b[2]), ye = Math.min(frame.h, b[1] + b[3]);
      for (var y = Math.max(0, b[1] | 0); y < ye; y += s) for (var x = Math.max(0, b[0] | 0); x < xe; x += s) {
        var i = (y * w + x) * 4;
        if (test(d[i], d[i + 1], d[i + 2])) { n++; sx += x; sy += y; if (x < x0) x0 = x; if (x > x1) x1 = x; if (y < y0) y0 = y; if (y > y1) y1 = y; }
      }
      return n ? { n: n, x: sx / n, y: sy / n, box: [x0, y0, x1 - x0 + 1, y1 - y0 + 1] } : null;
    }
    // Separate groups of matching pixels, biggest first: [{n, x, y, box}]. opt as find (step default 2), opt.min size.
    function blobs(color, opt) {
      opt = opt || {}; var test = __pred(color, opt.tol), s = opt.step || 2, b = opt.box || [0, 0, frame.w, frame.h];
      var gx0 = Math.max(0, b[0] | 0), gy0 = Math.max(0, b[1] | 0);
      var gw = Math.ceil((Math.min(frame.w, b[0] + b[2]) - gx0) / s), gh = Math.ceil((Math.min(frame.h, b[1] + b[3]) - gy0) / s);
      if (gw <= 0 || gh <= 0) return [];
      var m = new Uint8Array(gw * gh), d = frame.data, w = frame.w;
      for (var gy = 0; gy < gh; gy++) for (var gx = 0; gx < gw; gx++) {
        var i = ((gy0 + gy * s) * w + gx0 + gx * s) * 4; if (test(d[i], d[i + 1], d[i + 2])) m[gy * gw + gx] = 1;
      }
      var out = [], stack = [];
      for (var k = 0; k < m.length; k++) {
        if (m[k] !== 1) continue;
        var n = 0, sx = 0, sy = 0, x0 = 1e9, y0 = 1e9, x1 = -1, y1 = -1; m[k] = 2; stack.push(k);
        while (stack.length) {
          var c = stack.pop(), cx = c % gw, cy = (c / gw) | 0; n++; sx += cx; sy += cy;
          if (cx < x0) x0 = cx; if (cx > x1) x1 = cx; if (cy < y0) y0 = cy; if (cy > y1) y1 = cy;
          if (cx > 0 && m[c - 1] === 1) { m[c - 1] = 2; stack.push(c - 1); }
          if (cx < gw - 1 && m[c + 1] === 1) { m[c + 1] = 2; stack.push(c + 1); }
          if (cy > 0 && m[c - gw] === 1) { m[c - gw] = 2; stack.push(c - gw); }
          if (cy < gh - 1 && m[c + gw] === 1) { m[c + gw] = 2; stack.push(c + gw); }
        }
        if (n >= (opt.min || 1)) out.push({ n: n * s * s, x: gx0 + (sx / n) * s, y: gy0 + (sy / n) * s,
          box: [gx0 + x0 * s, gy0 + y0 * s, (x1 - x0 + 1) * s, (y1 - y0 + 1) * s] });
      }
      out.sort(function (a, b) { return b.n - a.n; });
      return out;
    }
    // How fast a value changes, per second, smoothed: call it every frame for a thing you follow, e.g.
    // speed('block', b.x) → px/s (negative = moving left). maxJump: a bigger jump than this means it's a different
    // thing (the next obstacle), so the old speed is kept. 0 until it has seen it twice.
    var __sp = {};
    function speed(key, v, maxJump) {
      var s = __sp[key], t = frame.t;
      if (!s || t - s.t > 0.5) { __sp[key] = { v: v, t: t, r: s ? s.r : 0 }; return s ? s.r : 0; }
      var dt = t - s.t; if (dt <= 0) return s.r;
      if (maxJump != null && Math.abs(v - s.v) > maxJump) { s.v = v; s.t = t; return s.r; }
      var r = (v - s.v) / dt; s.r = s.r ? s.r * 0.6 + r * 0.4 : r; s.v = v; s.t = t; return s.r;
    }
    // Average [r,g,b] over a box [x,y,w,h].
    function avg(box, step) {
      step = step || 2; var r = 0, g = 0, b = 0, n = 0;
      for (var y = box[1] | 0; y < box[1] + box[3]; y += step) for (var x = box[0] | 0; x < box[0] + box[2]; x += step) {
        var c = px(x, y); r += c[0]; g += c[1]; b += c[2]; n++;
      }
      return n ? [r / n, g / n, b / n] : [0, 0, 0];
    }
    """#

    // MARK: start / stop

    /// POST /play. Throws with a useful message (compile errors, no window, no permission).
    func start(app: String, js: String, fps: Int, width: Int, seconds: Double, focus: String? = nil, window: String? = nil) throws -> String {
        guard AXIsProcessTrusted() else { throw PlayError.msg("Ollie needs Accessibility permission to press keys") }
        stop("replaced by a new policy")
        let t = try Tracker.resolve(app, wait: 4, title: window)
        let w = max(64, min(1280, width))
        let h = max(32, Int(CGFloat(w) * t.frame.height / max(1, t.frame.width)))

        // Compile first, so a typo comes back right away.
        let compileError: String? = jsQ.sync {
            guard let c = JSContext() else { return "couldn't start JavaScript" }
            var err: String?
            c.exceptionHandler = { _, e in err = "\(e?.toString() ?? "error")" + Self.line(e) }
            let logFn: @convention(block) (String) -> Void = { [weak self] s in self?.addLog(s) }
            c.setObject(logFn, forKeyedSubscript: "__log" as NSString)
            Self.limitTime(c)
            c.evaluateScript(Self.prelude)
            c.evaluateScript(js)
            if let err { return "your script has an error: \(err)" }
            guard let tick = c.objectForKeyedSubscript("tick"), !tick.isUndefined, tick.isObject else {
                return "define function tick(f) { … return {keys:{…}} } in the script"
            }
            // The frame's pixels: one RGBA byte array, refilled in place every frame.
            let arr = JSObjectMakeTypedArray(c.jsGlobalContextRef, kJSTypedArrayTypeUint8Array, w * h * 4, nil)
            let frame = c.objectForKeyedSubscript("frame")!
            frame.setObject(JSValue(jsValueRef: arr, in: c), forKeyedSubscript: "data" as NSString)
            frame.setObject(w, forKeyedSubscript: "w" as NSString)
            frame.setObject(h, forKeyedSubscript: "h" as NSString)
            dataPtr = JSObjectGetTypedArrayBytesPtr(c.jsGlobalContextRef, arr, nil)
            c.exceptionHandler = { [weak self] _, e in self?.noteError("\(e?.toString() ?? "error")" + Self.line(e)) }
            ctx = c; tickFn = tick; frameObj = frame; fw = w; fh = h
            started = Date(); endAt = seconds > 0 ? Date().addingTimeInterval(seconds) : .distantFuture
            lastT = 0; frames = 0; recentFrames = 0; recentStart = Date(); self.fps = 0
            logs = []; lastError = nil; errorsInRow = 0; errorsTotal = 0; statusJSON = "{}"
            held = []; mouseDown = false; paused = false; running = true; finishing = false; appName = t.name
            return nil
        }
        if let compileError { jsQ.sync { teardownJS() }; throw PlayError.msg(compileError) }

        RealInput.front(pid: t.pid, title: window)
        // One click on the game first, so it has the keyboard (after `open`, a browser's address bar has it and every
        // key goes there). focus=x,y in frame pixels, or focus=center.
        var focused = ""
        if let f = focus?.trimmed, !f.isEmpty {
            let n = f.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            let p = n.count == 2 ? CGPoint(x: n[0], y: n[1]) : CGPoint(x: Double(w) / 2, y: Double(h) / 2)
            let sp = CGPoint(x: t.frame.minX + p.x * t.frame.width / CGFloat(w), y: t.frame.minY + p.y * t.frame.height / CGFloat(h))
            RealInput.click(sp)
            usleep(150_000)
            focused = "Clicked the game at \(Int(p.x)),\(Int(p.y)) first. "
        }
        let cfg = SCStreamConfiguration()
        cfg.width = w; cfg.height = h
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(5, min(60, fps))))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = false
        cfg.queueDepth = 3
        let s = SCStream(filter: t.filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: capQ)
        lock.lock()
        gen += 1
        stream = s; target = t
        frontPid = onMain { NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0 }
        lock.unlock()
        observer = onMain {
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                              object: nil, queue: .main) { [weak self] n in
                let pid = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier ?? 0
                self?.lock.lock(); self?.frontPid = pid; self?.lock.unlock()
            }
        }
        let sem = DispatchSemaphore(value: 0)
        var err: Error?
        s.startCapture { e in err = e; sem.signal() }
        if sem.wait(timeout: .now() + 5) == .timedOut || err != nil {
            stop("capture failed")
            throw PlayError.msg("screen capture failed: \(err?.localizedDescription ?? "timed out")")
        }
        olog("play: \(t.name) at \(w)x\(h), \(fps) fps, \(seconds > 0 ? "\(Int(seconds)) s" : "until stopped")")
        return "playing \(t.name): your tick(f) runs on every frame (\(w)x\(h) px, up to \(fps) fps) " +
            (seconds > 0 ? "for \(Int(seconds)) s" : "until stopped") +
            ". Frame px → screen: x*\(String(format: "%.3f", t.frame.width / CGFloat(w))) + \(Int(t.frame.minX)), " +
            "y*\(String(format: "%.3f", t.frame.height / CGFloat(h))) + \(Int(t.frame.minY)). " +
            focused + (focused.isEmpty ? "No focus click: if keys seem to do nothing, the game may not have the keyboard; run again with &focus=x,y on the game. " : "") +
            "Wait for the run: GET /play?wait=1. Status now: GET /play. What it sees: /play?shot=1. Stop: /play?stop=1."
    }

    /// A script stuck in a loop must not hang Ollie: JavaScriptCore stops any call that runs over 0.5 s.
    /// (JSContextGroupSetExecutionTimeLimit is exported but not in the public headers.)
    private static func limitTime(_ c: JSContext) {
        typealias SetLimit = @convention(c) (JSContextGroupRef?, Double, OpaquePointer?, UnsafeMutableRawPointer?) -> Void
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupSetExecutionTimeLimit") else { return }
        unsafeBitCast(sym, to: SetLimit.self)(JSContextGetGroup(c.jsGlobalContextRef), 0.5, nil, nil)
    }

    private static func line(_ e: JSValue?) -> String {
        if let l = e?.objectForKeyedSubscript("line"), l.isNumber { return " (line \(l.toInt32()))" }
        return ""
    }

    /// Stops the loop and lets go of every key and the mouse button. Safe from any thread.
    func stop(_ reason: String) {
        lock.lock()
        let s = stream
        stream = nil
        gen += 1
        let obs = observer
        observer = nil
        lock.unlock()
        if let obs { DispatchQueue.main.async { NSWorkspace.shared.notificationCenter.removeObserver(obs) } }
        s?.stopCapture { _ in }
        let wasRunning: Bool = jsQ.sync {
            let was = running
            if was {
                releaseAll()
                summary = "stopped (\(reason)) after \(String(format: "%.0f", Date().timeIntervalSince(started))) s, \(frames) frames" +
                    (lastError.map { "; last error: \($0)" } ?? "")
                running = false
            }
            teardownJS()
            return was
        }
        if wasRunning { olog("play: \(summary)") }
    }

    private func teardownJS() {   // jsQ
        ctx = nil; tickFn = nil; frameObj = nil; dataPtr = nil
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock(); let mine = self.stream === stream; lock.unlock()
        if mine { DispatchQueue.global().async { self.stop("the window went away: \(error.localizedDescription)") } }
    }

    // MARK: frames

    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !jsBusy else { return }
        lock.lock(); let live = stream === s, g = gen; lock.unlock()
        guard live,
              let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = atts.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        jsBusy = true
        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
        jsQ.async {
            self.process(pb, gen: g, pts: pts)
            self.capQ.async { self.jsBusy = false }
        }
    }

    private func process(_ pb: CVPixelBuffer, gen g: Int, pts: Double) {   // jsQ
        lock.lock(); let current = gen == g; let front = frontPid; let t = target; lock.unlock()
        guard current, running, !finishing, let ctx, let tickFn, let frameObj, let dst = dataPtr, let t else { return }
        if Date() > endAt {
            finishing = true
            DispatchQueue.global().async { self.stop("time's up") }
            return
        }
        refreshBounds()
        // BGRA (padded rows) → RGBA, straight into the JS array.
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        let pw = min(fw, CVPixelBufferGetWidth(pb)), ph = min(fh, CVPixelBufferGetHeight(pb))
        if let base = CVPixelBufferGetBaseAddress(pb) {
            let rb = CVPixelBufferGetBytesPerRow(pb)
            let src = base.assumingMemoryBound(to: UInt8.self)
            let out = dst.assumingMemoryBound(to: UInt8.self)
            for y in 0..<ph {
                let srow = src + y * rb, drow = out + y * fw * 4
                for x in 0..<pw {
                    let si = x * 4
                    drow[si] = srow[si + 2]; drow[si + 1] = srow[si + 1]; drow[si + 2] = srow[si]; drow[si + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)

        let now = Date().timeIntervalSince(started)
        frames += 1; recentFrames += 1
        let el = Date().timeIntervalSince(recentStart)
        if el >= 1 { fps = Double(recentFrames) / el; recentFrames = 0; recentStart = Date() }
        frameObj.setObject(now, forKeyedSubscript: "t" as NSString)
        frameObj.setObject(now - lastT, forKeyedSubscript: "dt" as NSString)
        // How old this picture is by the time tick sees it (screen → capture → here), in seconds.
        let host = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
        let lag = pts.isFinite && host >= pts && host - pts < 1 ? host - pts : 0.03
        frameObj.setObject(lag, forKeyedSubscript: "lag" as NSString)
        frameObj.setObject(frames, forKeyedSubscript: "n" as NSString)
        lastT = now

        // Only touch the keyboard while the game is in front. Switching away pauses (and lets go of keys).
        let inFront = front == t.pid || t.pid == 0
        if !inFront {
            if !paused { paused = true; releaseAll(); addLog("paused: \(appName) isn't in front") }
            return
        }
        if paused { paused = false; addLog("resumed") }

        lastError = nil
        let r = tickFn.call(withArguments: [frameObj])
        if lastError != nil {
            errorsInRow += 1
            if errorsInRow >= 90 { finishing = true; DispatchQueue.global().async { self.stop("tick kept throwing: \(self.lastErrorSafe())") } }
            return
        }
        errorsInRow = 0
        if let st = ctx.objectForKeyedSubscript("ollie")?.objectForKeyedSubscript("status"), !st.isUndefined,
           let d = try? JSONSerialization.data(withJSONObject: st.toObject() ?? [:]), d.count < 2000 {
            statusJSON = String(decoding: d, as: UTF8.self)
        }
        guard let r, r.isObject, let o = r.toDictionary() as? [String: Any] else { return }
        apply(o, t)
    }

    private func lastErrorSafe() -> String { lastError ?? "?" }

    private func toScreen(_ p: CGPoint, _ t: Tracker.Target) -> CGPoint {
        CGPoint(x: t.frame.minX + p.x * t.frame.width / CGFloat(max(1, fw)),
                y: t.frame.minY + p.y * t.frame.height / CGFloat(max(1, fh)))
    }

    private func apply(_ o: [String: Any], _ t: Tracker.Target) {   // jsQ
        if let keys = o["keys"] as? [String: Any] {
            let want = Set(keys.compactMap { k, v -> String? in
                ((v as? Bool) == true || ((v as? NSNumber)?.doubleValue ?? 0) != 0) ? k.lowercased() : nil
            })
            for k in held.subtracting(want) { _ = RealInput.key(k, down: false) }
            for k in want.subtracting(held) {
                if !RealInput.key(k, down: true) { addLog("unknown key \"\(k)\""); continue }
            }
            held = want.filter { RealInput.code($0) != nil }
        }
        if let tap = o["tap"] {
            for k in (tap as? [String]) ?? [(tap as? String) ?? ""] where !k.isEmpty {
                if !RealInput.combo(k) { addLog("unknown key \"\(k)\"") }
            }
        }
        if let p = point(o["mouse"]) { RealInput.move(toScreen(p, t), dragging: mouseDown ? .left : nil) }
        if let d = o["mouseDown"] as? Bool, d != mouseDown {
            let at = point(o["mouse"]).map { toScreen($0, t) } ?? (CGEvent(source: nil)?.location ?? .zero)
            RealInput.button(.left, down: d, at: at)
            mouseDown = d
        }
        if let p = point(o["click"]) { RealInput.click(toScreen(p, t)) }
        if let s = o["log"] as? String { addLog(s) }
        if let st = o["status"], let d = try? JSONSerialization.data(withJSONObject: st), d.count < 2000 {
            statusJSON = String(decoding: d, as: UTF8.self)
        }
        if let msg = o["done"] as? String {
            let say = msg.trimmed
            addLog("done: \(say)")
            finishing = true
            releaseAll()
            DispatchQueue.global().async {
                self.stop("done: \(say)")
                if !say.isEmpty { DispatchQueue.main.async { Ollie.shared.sayWhenFree(String(say.prefix(200))) } }
            }
        }
    }

    private func releaseAll() {   // jsQ
        for k in held { _ = RealInput.key(k, down: false) }
        held = []
        if mouseDown { RealInput.button(.left, down: false, at: CGEvent(source: nil)?.location ?? .zero); mouseDown = false }
    }

    private func refreshBounds() {   // jsQ
        guard Date().timeIntervalSince(lastBounds) > 0.5 else { return }
        lastBounds = Date()
        lock.lock(); guard var t = target, t.windowID != 0 else { lock.unlock(); return }; lock.unlock()
        guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], t.windowID) as? [[String: Any]])?.first,
              let b = info[kCGWindowBounds as String] as? [String: CGFloat] else { return }
        let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        guard r != t.frame else { return }
        t.frame = r
        lock.lock(); target = t; lock.unlock()
    }

    private func addLog(_ s: String) {   // jsQ (JS calls and our own)
        let line = String(format: "%5.1fs ", Date().timeIntervalSince(started)) + String(s.prefix(300))
        logs.append(line)
        if logs.count > 40 { logs.removeFirst(logs.count - 40) }
    }

    private func noteError(_ e: String) {   // jsQ
        lastError = e
        errorsTotal += 1
        if errorsTotal <= 5 || errorsTotal % 50 == 0 { addLog("error: \(e)") }
    }

    // MARK: status

    func status() -> String {
        jsQ.sync {
            guard running else { return "not playing; last run: \(summary)\n" + logs.suffix(12).joined(separator: "\n") }
            let el = Date().timeIntervalSince(started)
            var s = "playing \(appName) for \(Int(el)) s: \(frames) frames, \(Int(fps.rounded())) fps" +
                (paused ? ", PAUSED (the game isn't in front)" : "") +
                ", held: \(held.isEmpty ? "nothing" : held.sorted().joined(separator: " "))" +
                (endAt != .distantFuture ? ", \(max(0, Int(endAt.timeIntervalSinceNow))) s left" : "") +
                "\nstatus: \(statusJSON)"
            if errorsTotal > 0 { s += "\nerrors: \(errorsTotal)" + (lastError.map { ", last: \($0)" } ?? "") }
            if !logs.isEmpty { s += "\nlog:\n" + logs.suffix(15).joined(separator: "\n") }
            return s
        }
    }

    /// What the policy sees right now, upscaled, with a grid in frame pixels. Returns the PNG's path.
    func shot(app: String?, width: Int, window: String? = nil) throws -> String {
        var img: CGImage? = jsQ.sync {
            guard running, let p = dataPtr, fw > 0, fh > 0 else { return nil }
            let data = Data(bytes: p, count: fw * fh * 4)
            guard let prov = CGDataProvider(data: data as CFData) else { return nil }
            return CGImage(width: fw, height: fh, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: fw * 4,
                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                           provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
        var note = "the policy's view"
        if img == nil {
            // Not playing yet: grab one frame at the size a policy would get, so colors and spots can be picked first.
            let t = try Tracker.resolve(app ?? "", wait: 3, title: window)
            img = try Shot.capture(t, maxScale: 2, exactWidth: max(64, min(1280, width))).0
            note = "what a policy for \(t.name) would see (not playing yet)"
        }
        guard let img else { throw PlayError.msg("no frame") }
        let up: CGFloat = max(1, min(4, 1100 / CGFloat(max(img.width, img.height))))
        guard let g = Shot.gridded(img, units: CGRect(x: 0, y: 0, width: img.width, height: img.height), upscale: up) else {
            throw PlayError.msg("couldn't draw the grid")
        }
        let path = try Shot.save(g, prefix: "play")
        return "saved \(path): \(note) (\(img.width)x\(img.height) frame px, shown \(Int(up))x); grid labels are frame pixels, " +
            "the same x,y px()/find() use. Look at it with the Read tool."
    }

    // MARK: HTTP

    static func http(_ method: String, _ path: String, _ body: Data) -> (String, String) {
        let q = ScreenServer.query(path)
        do {
            if q["stop"] != nil { shared.stop("asked to stop"); return ("200 OK", "stopped. " + shared.status()) }
            if q["shot"] != nil { return ("200 OK", try shared.shot(app: q["app"], width: Int(q["width"] ?? "") ?? 320, window: q["window"])) }
            if q["wait"] != nil {
                // Block until the run ends (time's up, done, stopped) or the timeout, then report. Replaces sleep loops.
                let limit = Date().addingTimeInterval(max(1, min(1800, Double(q["timeout"] ?? "") ?? 100)))
                let gen = Shot.waitGen
                while shared.isRunning && Date() < limit && Shot.waitGen == gen { usleep(250_000) }
                return ("200 OK", (shared.isRunning ? "still playing (wait again): " : "") + shared.status())
            }
            let js = String(decoding: body, as: UTF8.self)
            if method == "POST", !js.trimmed.isEmpty {
                guard Tracker.hasPermission() else { Tracker.askPermission(); return ("403 Forbidden", Tracker.permissionError) }
                let text = try shared.start(app: q["app"] ?? "", js: js,
                                            fps: Int(q["fps"] ?? "") ?? 30,
                                            width: Int(q["width"] ?? "") ?? 320,
                                            seconds: min(3600, Double(q["seconds"] ?? "") ?? 120), focus: q["focus"],
                                            window: q["window"])
                return ("200 OK", text)
            }
            return ("200 OK", shared.status())
        } catch {
            return ("400 Bad Request", "error: \(error.localizedDescription)")
        }
    }
}
