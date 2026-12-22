import AppKit
import ApplicationServices
import ScreenCaptureKit
import Vision

/// Looking everywhere before saying "it's not there" (Dec 18).
///
/// The incident: the user said "hit X on that agent call notification". The brain ran `/notify?press=Close&match=agent+call`,
/// got "no notification is on screen", and told the user it had already slid away. Twice. It was still there: a pill at
/// the top right ("agent call  ✕  Take notes") drawn by another app's own floating window, not a Notification Center
/// banner, so /notify (Notification Center only) honestly saw nothing. The user then had to make it take a screenshot,
/// and the click at the ✕ worked.
///
/// `Seek.search` checks every place Ollie can see, in order: the named app's Accessibility tree, Notification Center's
/// banners, every other app's on-screen windows (floating pills and panels included), the menu bar and its status items,
/// and the words on every display (Vision text recognition, tolerant of OCR slips). It always saves a fresh screenshot
/// and a zoomed crop (around what it found, else the top-right corner where banners and pills land), so the brain can
/// look itself before it says anything. `GET /find?find=<words>` is the same as a call; /click and /notify fall back
/// to it. Close buttons are found over Accessibility and by reading the screen (an ✕ glyph next to the thing).
/// `press` is the click ladder shared by those: Accessibility, real mouse, keyboard, each checked by looking again.
enum Seek {

    struct Hit {
        var label: String
        var rect: CGRect               // global top-left points
        var source: String             // where it was found, for the reply
        var app: String
        var pid: pid_t
        var el: AXUIElement?
        var score: Int
        var window: CGRect? = nil      // the window it's in, when known (close-button search)
    }

    struct Report {
        var hits: [Hit] = []
        var tried: [String] = []
        var shot: String?
        var zoom: String?
    }

    static func pt(_ p: CGPoint) -> String { "\(Int(p.x)),\(Int(p.y))" }
    static func box(_ r: CGRect) -> String { "\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height))" }

    // MARK: the screen itself

    struct Screen {
        var filter: SCContentFilter
        var frame: CGRect              // global top-left points
        var scale: CGFloat
    }

    /// Every display, as a capture filter without Ollie's own windows. `noCua` also leaves out Cua Driver's overlay
    /// (its agent cursor glides to every click and would look like a change).
    static func screens(noCua: Bool = false) throws -> [Screen] {
        let c = try Tracker.content()
        let me = ProcessInfo.processInfo.processIdentifier
        let skip = c.applications.filter {
            $0.processID == me || noCua && ($0.bundleIdentifier.lowercased().contains("cua") || $0.applicationName.lowercased().contains("cua"))
        }
        let scales: [(CGRect, CGFloat)] = onMain {
            let h = NSScreen.screens.first?.frame.height ?? 0
            return NSScreen.screens.map { s in
                (CGRect(x: s.frame.minX, y: h - s.frame.maxY, width: s.frame.width, height: s.frame.height), s.backingScaleFactor)
            }
        }
        return c.displays.map { d in
            let k = scales.first { $0.0.contains(CGPoint(x: d.frame.midX, y: d.frame.midY)) }?.1 ?? 2
            return Screen(filter: SCContentFilter(display: d, excludingApplications: skip, exceptingWindows: []), frame: d.frame, scale: k)
        }
    }

    static func screen(for p: CGPoint, in all: [Screen]) -> Screen? {
        all.first { $0.frame.contains(p) } ?? all.first
    }

    /// One picture of `rect` (global points, clipped to the screen) at `scale` pixels per point.
    static func grab(_ s: Screen, _ rect: CGRect, scale: CGFloat) throws -> (CGImage, CGRect) {
        let r = rect.intersection(s.frame)
        guard !r.isNull, r.width >= 4, r.height >= 4 else { throw PlayError.msg("that area is off screen") }
        // Never past the display's own pixels: ScreenCaptureKit then leaves the picture in a corner of a bigger
        // canvas, and every point read off it lands in the wrong place (a 3x ask on a 2x screen put the ✕ 50 pt off).
        let k = min(scale, s.scale, 4000 / max(r.width, r.height))
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = r.offsetBy(dx: -s.frame.minX, dy: -s.frame.minY)
        cfg.width = max(8, Int(r.width * k))
        cfg.height = max(8, Int(r.height * k))
        cfg.showsCursor = false
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        let sem = DispatchSemaphore(value: 0)
        var img: CGImage?, err: Error?
        SCScreenshotManager.captureImage(contentFilter: s.filter, configuration: cfg) { i, e in img = i; err = e; sem.signal() }
        if sem.wait(timeout: .now() + 4) == .timedOut { throw PlayError.msg("screenshot timed out") }
        if let err { throw PlayError.msg("screenshot failed: \(err.localizedDescription)") }
        guard let img else { throw PlayError.msg("screenshot failed") }
        return (img, r)
    }

    // MARK: reading words on screen

    private static let visQ = DispatchQueue(label: "ollie.seek.vision", qos: .userInitiated)

    /// Text lines in `img`, which shows `area` (global points). `literal` turns language correction off, so a lone
    /// "x" or "×" is kept as it is.
    static func ocr(_ img: CGImage, area: CGRect, literal: Bool = false) -> [Pointer.OCRLine] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = !literal
        req.minimumTextHeight = 0
        var out: [Pointer.OCRLine] = []
        visQ.sync {
            guard (try? VNImageRequestHandler(cgImage: img, orientation: .up, options: [:]).perform([req])) != nil else { return }
            for o in req.results ?? [] {
                guard let c = o.topCandidates(1).first else { continue }
                out.append(Pointer.OCRLine(text: c.string, obs: c, frame: area))
            }
        }
        return out
    }

    /// Screen rect of characters `range` in an OCR line.
    static func rect(_ l: Pointer.OCRLine, _ range: Range<String.Index>) -> CGRect? {
        guard let bb = (try? l.obs.boundingBox(for: range))?.boundingBox else { return nil }
        let f = l.frame
        return CGRect(x: f.minX + bb.minX * f.width, y: f.minY + (1 - bb.maxY) * f.height,
                      width: bb.width * f.width, height: bb.height * f.height)
    }

    /// Words of `s` with their ranges (letters and digits; anything else splits).
    static func words(_ s: String) -> [(String, Range<String.Index>)] {
        var out: [(String, Range<String.Index>)] = []
        var start: String.Index?
        var i = s.startIndex
        while i < s.endIndex {
            let ch = s[i]
            if ch.isLetter || ch.isNumber { if start == nil { start = i } }
            else if let a = start { out.append((s[a..<i].lowercased(), a..<i)); start = nil }
            i = s.index(after: i)
        }
        if let a = start { out.append((s[a..<s.endIndex].lowercased(), a..<s.endIndex)) }
        return out
    }

    static func distance(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var prev = Array(0...y.count)
        for i in 1...x.count {
            var cur = [i] + Array(repeating: 0, count: y.count)
            for j in 1...y.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[y.count]
    }

    /// Close enough for an OCR slip: "agent cal" for "agent call", "Notificaton" for "Notification".
    static func similar(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let n = max(a.count, b.count)
        guard n >= 4 else { return false }
        return distance(a, b) <= (n >= 8 ? 2 : 1)
    }

    /// Where `want` is in the OCR lines: exact (Pointer.locate: case, punctuation and line breaks don't matter), else
    /// word by word with small slips allowed. Score 82 exact, 64 near.
    static func locate(_ want: String, in lines: [Pointer.OCRLine]) -> [(CGRect, String, Int)] {
        var out: [(CGRect, String, Int)] = []
        for r in Pointer.locate(want, in: lines, all: true) { out.append((r, want, 82)) }
        if !out.isEmpty { return out }
        let w = words(want).map(\.0)
        guard !w.isEmpty, w.joined().count >= 3 else { return [] }
        for l in lines {
            let lw = words(l.text)
            guard lw.count >= w.count else { continue }
            for i in 0...(lw.count - w.count) {
                var ok = true
                for j in 0..<w.count where !similar(w[j], lw[i + j].0) { ok = false; break }
                guard ok, let r = rect(l, lw[i].1.lowerBound..<lw[i + w.count - 1].1.upperBound) else { continue }
                out.append((r, String(l.text[lw[i].1.lowerBound..<lw[i + w.count - 1].1.upperBound]), 64))
            }
        }
        return out
    }

    // MARK: who's on screen

    struct OnScreen {
        var pid: pid_t
        var owner: String
        var frame: CGRect
        var layer: Int
        var title: String
    }

    /// Every visible window front to back, Ollie's left out (menu bar strips and desktop pictures too).
    static func windows() -> [OnScreen] {
        let me = ProcessInfo.processInfo.processIdentifier
        let infos = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        var out: [OnScreen] = []
        for w in infos {
            guard let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != me,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.05 else { continue }
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            let owner = w[kCGWindowOwnerName as String] as? String ?? ""
            guard layer < 1000, owner != "Window Server" else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            guard r.width >= 8, r.height >= 8 else { continue }
            out.append(OnScreen(pid: pid, owner: owner, frame: r, layer: layer, title: w[kCGWindowName as String] as? String ?? ""))
        }
        return out
    }

    /// Small windows floating near the top of a screen that aren't menu bar items: banners and pills from any app
    /// (a meeting app's "agent call ✕ Take notes", a recorder's "Stop", a "Move mouse to resume" bar).
    static func floaters() -> [OnScreen] {
        windows().filter { w in
            let f = w.frame
            guard w.owner != "Dock", w.owner != "Control Center" || f.height > 40 else { return false }
            let small = f.height <= 220 && f.width <= 900
            let nearTop = (f.minY - (screenTop(f) ?? f.minY)) < 260
            // Desktop widgets sit below every window (negative layers): not banners.
            return small && nearTop && w.layer >= 0 && (w.layer != 0 || w.title.isEmpty)
        }
    }

    /// Top edge (global points) of the screen a rect is on.
    static func screenTop(_ r: CGRect) -> CGFloat? {
        let c = CGPoint(x: r.midX, y: r.midY)
        let frames: [CGRect] = onMain {
            let h = NSScreen.screens.first?.frame.height ?? 0
            return NSScreen.screens.map { CGRect(x: $0.frame.minX, y: h - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height) }
        }
        return frames.first { $0.contains(c) }?.minY
    }

    static func appAX(_ pid: pid_t, timeout: Float = 0.6) -> AXUIElement {
        if let run = NSRunningApplication(processIdentifier: pid) {
            let a = AXQ.app(run)
            AXUIElementSetMessagingTimeout(a, timeout)
            return a
        }
        let a = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(a, timeout)
        return a
    }

    // MARK: the search

    /// Looks for `want` everywhere. `app` = the app the user meant, searched first; `skipApp` leaves it out because
    /// the caller just read it. `images` saves the fresh screenshot and zoomed crop.
    static func search(_ want: String, app: String? = nil, skipApp: Bool = false, images: Bool = true, budget: Double = 7) -> Report {
        var rep = Report()
        let deadline = Date().addingTimeInterval(budget)
        Wow.look()   // it looks everywhere, and it shows
        let w = want.trimmingCharacters(in: .whitespaces)
        var donePids = Set<pid_t>()

        // 1. The named app's windows, sheets and open menus.
        if let name = app, !name.isEmpty, !["screen", "notification", "notifications"].contains(AXQ.norm(name)),
           let run = try? AXQ.running(name) {
            donePids.insert(run.processIdentifier)
            if !skipApp {
                let ax = AXQ.app(run)
                var nodes: [AXQ.Node] = []
                for root in (AXQ.windows(ax) + AXQ.children(ax).filter { AXQ.str($0, kAXRoleAttribute) == "AXMenu" }).prefix(8) {
                    nodes += AXQ.walk(root, maxNodes: 9000, seconds: 2)
                }
                for h in SmartClick.matches(nodes, w, roles: nil, area: nil).prefix(6) where h.visible {
                    rep.hits.append(Hit(label: h.node.name.isEmpty ? h.node.value : h.node.name, rect: h.frame ?? .zero,
                                        source: "\(run.localizedName ?? name)'s window (Accessibility)",
                                        app: run.localizedName ?? name, pid: run.processIdentifier, el: h.node.el, score: h.score))
                }
                rep.tried.append("\(run.localizedName ?? name)'s Accessibility tree (\(nodes.count) items)")
            }
        }

        // 2. Notification Center's banners.
        let banners = SmartClick.banners()
        let nw = AXQ.norm(w)
        for b in banners where AXQ.norm(b.text).contains(nw) || locateText(w, in: b.text) {
            rep.hits.append(Hit(label: b.text, rect: b.frame ?? .zero, source: "notification banner", app: "Notification Center",
                                pid: 0, el: b.el, score: 120, window: b.frame))
        }
        rep.tried.append("Notification Center banners (\(banners.count) on screen)")

        // 3. Every other app's windows on screen: floating pills, panels, palettes, other apps' windows.
        let wins = windows()
        var order: [pid_t] = []
        for x in wins where !order.contains(x.pid) && !donePids.contains(x.pid) && x.owner != "Notification Center" { order.append(x.pid) }
        var read = 0, apps: [String] = []
        for pid in order where Date() < deadline {
            let mine = wins.filter { $0.pid == pid }
            let owner = mine.first?.owner ?? "?"
            let ax = appAX(pid)
            var axWins = (AXQ.attr(ax, kAXWindowsAttribute) as? [AXUIElement]) ?? []
            if axWins.isEmpty { axWins = AXQ.children(ax).filter { AXQ.str($0, kAXRoleAttribute) != "AXMenuBar" } }
            for aw in axWins.prefix(8) where Date() < deadline {
                guard let f = SmartClick.frame(aw), mine.contains(where: { $0.frame.intersects(f) }) else { continue }
                let nodes = AXQ.walk(aw, maxNodes: 3000, seconds: 0.8)
                read += nodes.count
                let cg = mine.first { $0.frame.intersects(f) }
                let floating = (cg?.layer ?? 0) != 0 || (f.height <= 220 && f.width <= 900)
                for h in SmartClick.matches(nodes, w, roles: nil, area: nil).prefix(4) where h.visible {
                    rep.hits.append(Hit(label: h.node.name.isEmpty ? h.node.value : h.node.name, rect: h.frame ?? f,
                                        source: floating ? "floating window of \(owner) (Accessibility)" : "\(owner)'s window (Accessibility)",
                                        app: owner, pid: pid, el: h.node.el, score: h.score - (owner == "Dock" ? 20 : 0), window: f))
                }
            }
            if !apps.contains(owner) { apps.append(owner) }
        }
        rep.tried.append("every other window on screen over Accessibility (\(apps.count) apps: \(apps.prefix(8).joined(separator: ", "))\(apps.count > 8 ? "…" : ""); \(read) items)")

        // 4. The menu bar: the front app's menus and every status item.
        var menuItems = 0
        let front = onMain { NSWorkspace.shared.frontmostApplication }
        if let f = front, Date() < deadline {
            let ax = appAX(f.processIdentifier)
            if let mb = AXQ.attr(ax, kAXMenuBarAttribute), CFGetTypeID(mb) == AXUIElementGetTypeID() {
                let nodes = AXQ.walk(mb as! AXUIElement, maxNodes: 1500, seconds: 0.8)
                menuItems += nodes.count
                for h in SmartClick.matches(nodes, w, roles: ["AXMenuBarItem", "AXMenuItem"], area: nil).prefix(3) {
                    rep.hits.append(Hit(label: h.node.name, rect: h.frame ?? .zero, source: "\(f.localizedName ?? "the front app")'s menu bar",
                                        app: f.localizedName ?? "", pid: f.processIdentifier, el: h.node.el,
                                        score: h.score - (h.visible ? 0 : 10)))
                }
            }
        }
        let everyone: [NSRunningApplication] = onMain { NSWorkspace.shared.runningApplications }
        for run in everyone where Date() < deadline && run.activationPolicy != .prohibited || run.bundleIdentifier == "com.apple.controlcenter" {
            guard Date() < deadline else { break }
            let ax = AXUIElementCreateApplication(run.processIdentifier)
            AXUIElementSetMessagingTimeout(ax, 0.25)
            guard let ex = AXQ.attr(ax, "AXExtrasMenuBar"), CFGetTypeID(ex) == AXUIElementGetTypeID() else { continue }
            let nodes = AXQ.walk(ex as! AXUIElement, maxNodes: 40, seconds: 0.2)
            menuItems += nodes.count
            for h in SmartClick.matches(nodes, w, roles: nil, area: nil).prefix(2) where h.visible {
                rep.hits.append(Hit(label: h.node.name, rect: h.frame ?? .zero, source: "menu bar status item of \(run.localizedName ?? "?")",
                                    app: run.localizedName ?? "", pid: run.processIdentifier, el: h.node.el, score: h.score))
            }
        }
        rep.tried.append("the menu bar and its status items (\(menuItems) items)")

        // 5. The words on every display.
        var all: [Screen] = []
        if Tracker.hasPermission() {
            all = (try? screens()) ?? []
            var nLines = 0
            for s in all.prefix(3) {
                guard let (img, r) = try? grab(s, s.frame, scale: s.scale) else { continue }
                let lines = ocr(img, area: r)
                nLines += lines.count
                for (rr, text, score) in locate(w, in: lines) {
                    // Already found there over Accessibility: that hit is better (it can be pressed).
                    if rep.hits.contains(where: { $0.rect.insetBy(dx: -8, dy: -8).intersects(rr) }) { continue }
                    let c = CGPoint(x: rr.midX, y: rr.midY)
                    let ownerPid = SmartClick.ownerAt(c) ?? 0
                    let owner = wins.first { $0.pid == ownerPid && $0.frame.contains(c) }
                    rep.hits.append(Hit(label: text, rect: rr, source: "words on screen" + (owner.map { " (\($0.owner)'s window)" } ?? ""),
                                        app: owner?.owner ?? "", pid: ownerPid, el: nil, score: score, window: owner?.frame))
                }
            }
            rep.tried.append("the words on \(all.count == 1 ? "the screen" : "all \(all.count) screens") (text recognition, \(nLines) lines)")
        } else {
            Tracker.askPermission()
            rep.tried.append("the words on screen: NOT checked, Ollie has no Screen Recording permission (macOS just asked)")
        }

        rep.hits.sort { $0.score > $1.score }

        // 6. A fresh screenshot and a zoomed crop, for the brain to look at itself.
        if images, !all.isEmpty {
            (rep.shot, rep.zoom) = Self.images(focus: rep.hits.first?.rect, screens: all)
            if rep.shot != nil { rep.tried.append("a fresh screenshot and a zoomed crop (saved for you to look at)") }
        }
        return rep
    }

    /// A fresh gridded screenshot of the screen `focus` is on (else the one with the mouse) and a zoomed crop around
    /// `focus` (else the top-right corner, where banners and pills land). Paths for the brain's Read tool.
    static func images(focus: CGRect?, screens given: [Screen]? = nil) -> (String?, String?) {
        guard Tracker.hasPermission(), let all = given ?? (try? screens()), !all.isEmpty else { return (nil, nil) }
        let s = focus.flatMap { f in all.first { $0.frame.intersects(f) } } ?? screen(for: mouseScreenCenter(), in: all) ?? all[0]
        var shot: String?, zoom: String?
        if let (img, r) = try? grab(s, s.frame, scale: 1), let g = Shot.gridded(img, units: r) {
            shot = try? Shot.save(g, prefix: "find")
        }
        let zoomRect: CGRect
        if let f = focus, f.width > 0 {
            zoomRect = f.insetBy(dx: -max(160, f.width * 0.6), dy: -max(70, f.height * 2))
        } else {
            zoomRect = CGRect(x: s.frame.maxX - 620, y: s.frame.minY, width: 620, height: 260)
        }
        if let (img, r) = try? grab(s, zoomRect, scale: 2) {
            let up = max(1, min(3, 1400 / CGFloat(max(img.width, img.height))))
            if let g = Shot.gridded(img, units: r, upscale: up, smooth: true) { zoom = try? Shot.save(g, prefix: "zoom") }
        }
        return (shot, zoom)
    }

    static func locateText(_ want: String, in text: String) -> Bool {
        let a = words(want).map(\.0), b = words(text).map(\.0)
        guard !a.isEmpty, b.count >= a.count else { return false }
        for i in 0...(b.count - a.count) where (0..<a.count).allSatisfy({ similar(a[$0], b[i + $0]) }) { return true }
        return false
    }

    static func mouseScreenCenter() -> CGPoint {
        let p = CGEvent(source: nil)?.location ?? .zero
        return p
    }

    /// The reply's lines for a report.
    static func describe(_ rep: Report, want: String, limit: Int = 6) -> String {
        var s = ""
        if rep.hits.isEmpty {
            s = "not found yet: no \"\(want)\" in any place Ollie checked. That is NOT proof it isn't there."
        } else {
            s = "found \"\(want)\" \(rep.hits.count == 1 ? "once" : "\(rep.hits.count) times"):\n" + rep.hits.prefix(limit).enumerated().map { i, h in
                "\(i + 1). \"\(h.label.prefix(80))\" in the \(h.source) at \(box(h.rect)) (center \(pt(CGPoint(x: h.rect.midX, y: h.rect.midY))))"
            }.joined(separator: "\n")
        }
        s += "\nChecked: " + rep.tried.joined(separator: "; ") + "."
        if let p = rep.shot { s += "\nScreenshot: \(p)" }
        if let z = rep.zoom { s += "\nZoomed crop: \(z)" }
        if rep.hits.isEmpty, rep.shot != nil {
            s += "\nLook at both with the Read tool before saying anything. If you see it there, click it with " +
                "/click?at=x,y (the grid labels are screen points). If you still can't see it, say you couldn't find it and " +
                "what you checked; never say it's gone or doesn't exist."
        }
        return s
    }

    /// GET /find?find=<words>[&app=…][&close=1]
    static func http(_ q: [String: String]) throws -> String {
        let want = (q["find"] ?? q["text"] ?? q["q"] ?? "").trimmingCharacters(in: .whitespaces)
        guard !want.isEmpty else {
            // No words: list what floats near the top (banners and pills), with their text.
            return floatersReport()
        }
        let t0 = Date()
        let rep = search(want, app: q["app"])
        var out = describe(rep, want: want)
        if q["close"] == "1", let h = rep.hits.first {
            if let c = closeButton(near: h) {
                out += "\nIts close button: \(c.how) at \(pt(c.point)). /notify?press=Close&match=\(want.replacingOccurrences(of: " ", with: "+")) clicks it."
            } else {
                out += "\nNo close button found next to it (Accessibility or an ✕ on screen); look at the zoomed crop."
            }
        }
        olog("find: \"\(want)\" → \(rep.hits.count) hit(s) in \(String(format: "%.1f", Date().timeIntervalSince(t0))) s")
        return out + String(format: "\n(%.1f s)", Date().timeIntervalSince(t0))
    }

    /// The small floating windows near the top of the screens, with what they say.
    static func floatersReport() -> String {
        let fl = floaters()
        guard !fl.isEmpty else { return "no floating banners or pills near the top of the screen (Notification Center: \(SmartClick.banners().count))" }
        let all = (try? screens()) ?? []
        return "floating near the top:\n" + fl.prefix(10).map { w in
            var text = floaterText(w)
            if text.isEmpty, let s = screen(for: CGPoint(x: w.frame.midX, y: w.frame.midY), in: all),
               let (img, r) = try? grab(s, w.frame, scale: s.scale) {
                text = ocr(img, area: r).map(\.text).joined(separator: " · ")
            }
            return "- \(w.owner) at \(box(w.frame)): \(text.isEmpty ? "(no text)" : String(text.prefix(140)))"
        }.joined(separator: "\n")
    }

    /// Text of a window over Accessibility.
    static func floaterText(_ w: OnScreen) -> String {
        let ax = appAX(w.pid)
        for aw in (AXQ.attr(ax, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
            guard let f = SmartClick.frame(aw), f.intersects(w.frame) else { continue }
            return AXQ.walk(aw, maxNodes: 200, seconds: 0.3)
                .compactMap { n in
                    let t = n.role == "AXStaticText" ? (n.value.isEmpty ? n.name : n.value) : (AXQ.pressable.contains(n.role) ? n.name : "")
                    return t.isEmpty ? nil : t
                }.joined(separator: " · ")
        }
        return ""
    }

    // MARK: close buttons

    static let closeWords: Set<String> = ["close", "dismiss", "clear", "hide", "x", "close notification", "dismiss notification",
                                          "close banner", "not now", "cancel", "remove", "close window", "×", "✕"]
    static let xGlyphs: Set<String> = ["x", "×", "✕", "✖", "⨯", "⊗", "ⓧ", "⊠", "(x)", "⊗"]

    struct Spot {
        var point: CGPoint
        var how: String
        var el: AXUIElement?
    }

    /// The close button that belongs to `h`: a labeled one in its window over Accessibility, else an ✕ read off the
    /// screen next to it, else a small unlabeled button right beside it.
    static func closeButton(near h: Hit) -> Spot? {
        let c = CGPoint(x: h.rect.midX, y: h.rect.midY)
        func dist(_ r: CGRect) -> CGFloat { hypot(r.midX - c.x, r.midY - c.y) }

        // Accessibility: the window the hit is in.
        var win: AXUIElement?
        if let el = h.el {
            var cur: AXUIElement? = el
            for _ in 0..<14 {
                guard let x = cur else { break }
                if AXQ.str(x, kAXRoleAttribute) == "AXWindow" { win = x; break }
                cur = SmartClick.parent(x)
            }
        }
        if win == nil {
            var e: AXUIElement?
            if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(c.x), Float(c.y), &e) == .success, let e {
                var cur: AXUIElement? = e
                for _ in 0..<14 {
                    guard let x = cur else { break }
                    if AXQ.str(x, kAXRoleAttribute) == "AXWindow" { win = x; break }
                    cur = SmartClick.parent(x)
                }
            }
        }
        var unlabeled: Spot?
        if let win {
            let wf = SmartClick.frame(win)
            let small = (wf?.height ?? 999) <= 260
            var best: (CGFloat, Spot)?
            for n in AXQ.walk(win, maxNodes: 800, seconds: 0.6) {
                let isBtn = AXQ.pressable.contains(n.role) || n.subrole == "AXCloseButton"
                guard isBtn, let f = SmartClick.frame(n.el) else { continue }
                let labels = [n.name, n.alt, n.id].map(AXQ.norm).filter { !$0.isEmpty }
                let named = n.subrole == "AXCloseButton" || labels.contains { closeWords.contains($0) || $0.hasPrefix("close ") || $0.hasPrefix("dismiss") }
                    || [n.name, n.alt].contains { xGlyphs.contains($0.trimmingCharacters(in: .whitespaces)) }
                // A big window's own red close button only counts when the hit is the window itself.
                if n.subrole == "AXCloseButton", !small { continue }
                if named {
                    let d = dist(f)
                    if best == nil || d < best!.0 {
                        best = (d, Spot(point: CGPoint(x: f.midX, y: f.midY), how: "its \"\(n.name.isEmpty ? "close" : n.name)\" button (Accessibility)", el: n.el))
                    }
                } else if labels.isEmpty, f.width <= 44, f.height <= 44, abs(f.midY - c.y) <= 40, abs(f.midX - c.x) <= h.rect.width / 2 + 260 {
                    if unlabeled == nil || dist(f) < hypot(unlabeled!.point.x - c.x, unlabeled!.point.y - c.y) {
                        unlabeled = Spot(point: CGPoint(x: f.midX, y: f.midY), how: "the small unlabeled button beside it (Accessibility)", el: n.el)
                    }
                }
            }
            if let b = best { return b.1 }
        }

        // Looking at the screen: an ✕ glyph near it.
        if Tracker.hasPermission(), let all = try? screens(), let s = screen(for: c, in: all) {
            let area: CGRect
            if let wf = h.window, wf.height <= 260, wf.width <= 900 { area = wf.insetBy(dx: -8, dy: -8) }
            else { area = h.rect.insetBy(dx: -max(260, h.rect.width), dy: -40) }
            if let (img, r) = try? grab(s, area, scale: 3) {
                let lines = ocr(img, area: r, literal: true)
                if let p = xGlyph(in: lines, near: c) {
                    return Spot(point: p, how: "the ✕ seen on screen next to it", el: nil)
                }
                let textBoxes = lines.filter { !xGlyphs.contains($0.text.lowercased()) }.compactMap { l in rect(l, l.text.startIndex..<l.text.endIndex) }
                if let p = xShape(in: img, area: r, near: c, avoid: textBoxes) {
                    return Spot(point: p, how: "the ✕ icon seen on screen next to it", el: nil)
                }
            }
        }
        return unlabeled
    }

    /// The ✕-like token nearest `c` in OCR lines.
    static func xGlyph(in lines: [Pointer.OCRLine], near c: CGPoint) -> CGPoint? {
        var best: (CGFloat, CGPoint)?
        for l in lines {
            for tok in tokens(l.text) where xGlyphs.contains(tok.0.lowercased()) {
                guard let r = rect(l, tok.1) else { continue }
                let p = CGPoint(x: r.midX, y: r.midY)
                let d = hypot(p.x - c.x, p.y - c.y)
                if best == nil || d < best!.0 { best = (d, p) }
            }
        }
        return best?.1
    }

    /// An ✕ drawn as a shape (a close button's icon, which text recognition skips: the Dec 18 pill's ✕ in a gray
    /// circle was never read as text). Light or dark strokes, 4–24 points across, both diagonals covered and little
    /// else, not inside a line of text. Returns the one nearest `c`, in the points of `area` (what `img` shows).
    static func xShape(in img: CGImage, area: CGRect, near c: CGPoint, avoid: [CGRect]) -> CGPoint? {
        let w = img.width, h = img.height
        guard w > 8, h > 8 else { return nil }
        let g = Shot.gray(img)
        let kx = CGFloat(w) / area.width, ky = CGFloat(h) / area.height
        var best: (CGFloat, CGPoint)?
        for bright in [true, false] {
            var label = [Int32](repeating: 0, count: w * h)
            var next: Int32 = 0
            for start in 0..<(w * h) {
                let v = g[start]
                guard label[start] == 0, bright ? v >= 190 : v <= 60 else { continue }
                next += 1
                var stack = [start], px: [Int] = []
                label[start] = next
                var x0 = w, y0 = h, x1 = 0, y1 = 0
                while let i = stack.popLast() {
                    px.append(i)
                    let x = i % w, y = i / w
                    x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
                    if px.count > 4000 { break }
                    for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1), (1, 1), (-1, -1), (1, -1), (-1, 1)] {
                        let nx = x + dx, ny = y + dy
                        guard nx >= 0, ny >= 0, nx < w, ny < h else { continue }
                        let j = ny * w + nx
                        let u = g[j]
                        if label[j] == 0, bright ? u >= 190 : u <= 60 { label[j] = next; stack.append(j) }
                    }
                }
                let bw = x1 - x0 + 1, bh = y1 - y0 + 1
                let ptsW = CGFloat(bw) / kx, ptsH = CGFloat(bh) / ky
                guard px.count <= 4000, ptsW >= 4, ptsW <= 24, ptsH >= 4, ptsH <= 24,
                      Double(bw) / Double(bh) > 0.6, Double(bw) / Double(bh) < 1.6 else { continue }
                let fill = Double(px.count) / Double(bw * bh)
                guard fill > 0.08, fill < 0.6 else { continue }
                // Distance of each pixel to the nearer diagonal, in units of the box size.
                let fw = Double(bw), fh = Double(bh)
                var near = 0
                var mask = Set<Int>(px)
                for i in px {
                    let u = (Double(i % w - x0) + 0.5) / fw, v = (Double(i / w - y0) + 0.5) / fh
                    if min(abs(u - v), abs(u + v - 1)) < 0.2 { near += 1 }
                }
                guard Double(near) / Double(px.count) > 0.85 else { continue }
                func covered(_ anti: Bool) -> Double {
                    var hit = 0
                    let r = max(1, Int(fw * 0.12))
                    for k in 0..<20 {
                        let t = (Double(k) + 0.5) / 20
                        let x = x0 + Int(t * fw), y = anti ? y1 - Int(t * fh) : y0 + Int(t * fh)
                        var ok = false
                        for dy in -r...r where !ok { for dx in -r...r where mask.contains((y + dy) * w + (x + dx)) { ok = true; break } }
                        if ok { hit += 1 }
                    }
                    return Double(hit) / 20
                }
                guard covered(false) >= 0.75, covered(true) >= 0.75 else { mask.removeAll(); continue }
                let p = CGPoint(x: area.minX + (CGFloat(x0) + CGFloat(bw) / 2) / kx, y: area.minY + (CGFloat(y0) + CGFloat(bh) / 2) / ky)
                if avoid.contains(where: { $0.insetBy(dx: -1, dy: -1).contains(p) }) { continue }
                let d = hypot(p.x - c.x, p.y - c.y)
                if best == nil || d < best!.0 { best = (d, p) }
            }
        }
        return best?.1
    }

    /// Whitespace-separated tokens with their ranges.
    static func tokens(_ s: String) -> [(String, Range<String.Index>)] {
        var out: [(String, Range<String.Index>)] = []
        var start: String.Index?
        var i = s.startIndex
        while i < s.endIndex {
            if s[i].isWhitespace { if let a = start { out.append((String(s[a..<i]), a..<i)); start = nil } }
            else if start == nil { start = i }
            i = s.index(after: i)
        }
        if let a = start { out.append((String(s[a..<s.endIndex]), a..<s.endIndex)) }
        return out
    }

    // MARK: looking again (did it take?)

    struct Before {
        var screen: Screen?
        var region: CGRect = .zero
        var pixels: [UInt8] = []
        var elFrame: CGRect?
    }

    /// A small gray picture around `p` (Ollie's windows and Cua's cursor left out), to compare after a click.
    static func before(_ p: CGPoint, el: AXUIElement?, around: CGRect? = nil) -> Before {
        var b = Before()
        b.elFrame = el.flatMap(SmartClick.frame)
        guard Tracker.hasPermission(), let all = try? screens(noCua: true), let s = screen(for: p, in: all) else { return b }
        b.screen = s
        b.region = (around ?? CGRect(x: p.x - 160, y: p.y - 80, width: 320, height: 160)).union(CGRect(x: p.x - 60, y: p.y - 30, width: 120, height: 60))
        if let (img, _) = try? grab(s, b.region, scale: 1) { b.pixels = Shot.gray(img) }
        return b
    }

    /// What changed since `b`, polled up to `settle` seconds ("" = nothing). `gone`: the words that should disappear.
    static func changed(since b: Before, el: AXUIElement?, settle: Double, gone: String? = nil) -> String {
        let end = Date().addingTimeInterval(settle)
        var sawPixels = ""
        repeat {
            usleep(80_000)
            if let el, b.elFrame != nil {
                let f = SmartClick.frame(el)
                if f == nil { return "it's gone from the screen (Accessibility)" }
                if let f, let o = b.elFrame, abs(f.minX - o.minX) + abs(f.minY - o.minY) > 6 { return "it moved" }
            }
            if let s = b.screen, !b.pixels.isEmpty, sawPixels.isEmpty, let (img, _) = try? grab(s, b.region, scale: 1) {
                let d = SmartClick.diff(b.pixels, Shot.gray(img))
                if d > 0.01 { sawPixels = String(format: "the spot changed (%.0f%% of the area around it)", d * 100) }
            }
            if !sawPixels.isEmpty, gone == nil { return sawPixels }
        } while Date() < end
        // A close only counts once the words are gone from that spot.
        if let g = gone, let s = b.screen, let (img, r) = try? grab(s, b.region, scale: s.scale) {
            if locate(g, in: ocr(img, area: r)).isEmpty { return "\"\(g)\" is gone from that spot" }
            return ""
        }
        return sawPixels
    }

    // MARK: the click ladder

    /// Clicks with every route until a look shows it took: Accessibility press (when there's an element), the real
    /// mouse at `p`, then the keyboard (the element focused + Space, or Escape for a close when its app is in front).
    /// Returns (how it finally took or "", every route tried with what was seen).
    static func press(el: AXUIElement?, action: String? = nil, at p: CGPoint, pid: pid_t, settle: Double = 0.9,
                      gone: String? = nil, keyboardClose: Bool = false) -> (String, [String]) {
        var tried: [String] = []
        SmartClick.showCursor(at: p)
        let b0 = el.flatMap(SmartClick.frame)

        // 1. Accessibility.
        if let el {
            let b = before(p, el: el)
            let acts = SmartClick.actions(el)
            let use = action.map { [$0] } ?? ["AXPress", "AXConfirm", "AXPick", "AXOpen"]
            if let a = use.first(where: { acts.contains($0) || $0 == action }) {
                let r = AXUIElementPerformAction(el, a as CFString)
                // Look even when macOS calls it a failure: a window that closes (or an app that quits) while
                // answering the press reports an error although the press took. Clicking on after that would hit
                // whatever is underneath.
                let c = changed(since: b, el: el, settle: settle, gone: gone)
                if !c.isEmpty { return ("Accessibility press; \(c)", tried + ["Accessibility press: \(c)"]) }
                tried.append(r == .success ? "Accessibility press: no change seen" : "Accessibility press: refused (\(r.rawValue)), no change seen")
            } else {
                tried.append("Accessibility press: it takes no press")
            }
        }

        // 2. The real mouse, only while the target is still there.
        if let el, b0 != nil, SmartClick.frame(el) == nil {
            return ("Accessibility press; it's gone from the screen", tried + ["it was gone before the mouse"])
        }
        let b2 = before(p, el: el)
        if let run = NSRunningApplication(processIdentifier: pid), pid > 0 {
            if let why = SmartClick.mouse(p, run: run, right: false, count: 1, stay: false) {
                tried.append("mouse at \(pt(p)): couldn't (\(why))")
            } else {
                let c = changed(since: b2, el: el, settle: settle, gone: gone)
                if !c.isEmpty { return ("the mouse at \(pt(p)); \(c)", tried + ["mouse at \(pt(p)): \(c)"]) }
                tried.append("mouse at \(pt(p)): no change seen")
            }
        } else {
            let back = CGEvent(source: nil)?.location
            RealInput.click(p)
            if let back { usleep(40_000); CGWarpMouseCursorPosition(back); CGAssociateMouseAndMouseCursorPosition(1) }
            let c = changed(since: b2, el: el, settle: settle, gone: gone)
            if !c.isEmpty { return ("the mouse at \(pt(p)); \(c)", tried + ["mouse at \(pt(p)): \(c)"]) }
            tried.append("mouse at \(pt(p)): no change seen")
        }

        // 3. The keyboard.
        if let el, SmartClick.frame(el) != nil {
            let b3 = before(p, el: el)
            if pid > 0 { RealInput.front(pid: pid) }
            if AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success {
                let role = AXQ.str(el, kAXRoleAttribute)
                _ = RealInput.combo(role == "AXLink" || SmartClick.fields.contains(role) ? "return" : "space")
                let c = changed(since: b3, el: el, settle: settle, gone: gone)
                if !c.isEmpty { return ("the keyboard (focused it, then \(role == "AXLink" ? "Return" : "Space")); \(c)", tried + ["keyboard: \(c)"]) }
                tried.append("keyboard (focus + key): no change seen")
            } else {
                tried.append("keyboard: it wouldn't take keyboard focus")
            }
        } else if keyboardClose, pid > 0, onMain({ NSWorkspace.shared.frontmostApplication?.processIdentifier }) == pid {
            let b3 = before(p, el: nil)
            _ = RealInput.combo("escape")
            let c = changed(since: b3, el: nil, settle: settle, gone: gone)
            if !c.isEmpty { return ("the keyboard (Escape); \(c)", tried + ["keyboard Escape: \(c)"]) }
            tried.append("keyboard Escape: no change seen")
        } else {
            tried.append("keyboard: skipped (no element to focus, and its app isn't in front for Escape)")
        }
        return ("", tried)
    }

    // MARK: self-test (`Ollie --seek-test [png]`)

    /// The matching helpers on made-up text; with a PNG, reads it like the screen (words + ✕ glyphs).
    static func selfTest(png: String?) -> Bool {
        var ok = true
        func check(_ name: String, _ v: Bool) { print((v ? "ok   " : "FAIL ") + name); if !v { ok = false } }
        check("similar slip", similar("call", "cal") && similar("notification", "notificaton") && !similar("cat", "car"))
        check("locateText", locateText("agent call", in: "A · agent cal · Take notes") && !locateText("agent call", in: "agent smith"))
        check("tokens", tokens("agent call × Take").map(\.0) == ["agent", "call", "×", "Take"])
        check("words", words("Hi, there!").map(\.0) == ["hi", "there"])
        if let png, let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: png) as CFURL, nil),
           let img = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            let area = CGRect(x: 0, y: 0, width: img.width, height: img.height)
            let lines = ocr(img, area: area)
            print("lines: " + lines.map(\.text).joined(separator: " | "))
            let hits = locate("agent call", in: lines)
            print("agent call: \(hits.map { box($0.0) })")
            let lit = ocr(img, area: area, literal: true)
            print("literal: " + lit.map(\.text).joined(separator: " | "))
            if let h = hits.first, let x = xGlyph(in: lit, near: CGPoint(x: h.0.midX, y: h.0.midY)) { print("✕ read at \(pt(x))") }
            else { print("no ✕ glyph read") }
            let boxes = lit.filter { !xGlyphs.contains($0.text.lowercased()) }.compactMap { l in rect(l, l.text.startIndex..<l.text.endIndex) }
            if let h = hits.first ?? (CGRect(x: area.midX, y: area.midY, width: 1, height: 1), "", 0) as (CGRect, String, Int)? {
                // The image's own pixels are its points here; scale the size limits like a 2x screen.
                let x = xShape(in: img, area: CGRect(x: 0, y: 0, width: area.width / 2.5, height: area.height / 2.5),
                               near: CGPoint(x: h.0.midX / 2.5, y: h.0.midY / 2.5), avoid: boxes.map {
                                   CGRect(x: $0.minX / 2.5, y: $0.minY / 2.5, width: $0.width / 2.5, height: $0.height / 2.5) })
                print("✕ shape: \(x.map { pt(CGPoint(x: $0.x * 2.5, y: $0.y * 2.5)) + " (image px)" } ?? "none")")
            }
        }
        return ok
    }
}
