import AppKit
import ApplicationServices
import Combine
import Metal
import os
import QuartzCore
import ScreenCaptureKit

/// Wow Factor (Dec 22). Raul's ask: "add a mode to ollie settings called "wow factor" and it just makes everything that
/// ollie does look super cool". One switch (`Prefs.wowFactor`, off by default), looks only: no sounds, no other words,
/// nothing slower.
///
/// One idea everywhere: the orb is a light, and whatever Ollie does is done with it, in the theme's colors. It flies out
/// of the notch to the window it opens and runs round it; it hops from press to press, and the screen bends around each
/// one; typed letters come out of it glowing; it reads down a page it looks at; a closed window comes apart and streams
/// into the orb, and Ollie's own cards are put together the same way backwards. While you hold the key your voice runs
/// round the screen's rim; while Ollie thinks, works or talks, the line under the notch moves. A finished job sends one
/// wave down the whole screen.
///
/// This file says what plays when. WowEngine.swift draws it (Metal; HDR where the display has it). Rules:
/// - It never holds anything up. Every call returns at once, and pictures of the screen are taken on `q`. Only closing
///   waits (about 40 ms, 130 ms at most) for the window's last picture.
/// - It never takes a click, a key or focus, and Ollie's own captures leave Ollie's windows out, so /click's checks
///   can't see it.
/// - Off costs nothing. On, its windows are away unless something is playing or Ollie is busy (`tend`).
/// - Without Screen Recording there's no bending, reading or dust. With Reduce Motion only outlines fade in and out.
///
/// Test by hand, without touching the mouse: `curl '127.0.0.1:8180/wow?play=open&app=Notes'` (see `http`).
enum Wow {

    // MARK: on or off

    private static let flag = OSAllocatedUnfairLock(initialState: false)
    /// Asked before every effect, from any thread.
    static var on: Bool { flag.withLock { $0 } }
    private static let q = DispatchQueue(label: "ollie.wow", qos: .userInitiated, attributes: .concurrent)
    private static var now: Double { CACurrentMediaTime() }

    /// At launch. Main thread.
    static func start() {
        WowGPU.report = { olog("wow: \($0)") }
        watch()
        if Prefs.shared.wowFactor { set(true, show: false) }
    }

    /// The setting changed. `show`: you just turned it on, so it shows itself.
    static func set(_ want: Bool, show: Bool = true) {
        guard want != on else { return }
        flag.withLock { $0 = want }
        guard want else { clear(); return }
        q.async {
            guard WowGPU.shared.prepare() else { flag.withLock { $0 = false }; olog("wow: Metal isn't available, so nothing will show"); return }
            see()
            DispatchQueue.main.async {
                place()
                modeChanged()
                if show { demo() }
            }
        }
    }

    // MARK: the light, and where things are

    /// Guards everything below, and every effect while it's drawn (well under a millisecond a frame).
    private static let lock = NSLock()
    private static var displays: [WowDisplay] = []
    private static var orb = CGPoint.zero, panel = CGRect.zero, base: CGDirectDisplayID = 0
    private static var lights: [OllieState: WowLight] = [:]
    /// Reduce Motion is on.
    private static var calm = false
    /// Where the light last was, so the next press starts from there.
    private static var spot: (at: CGPoint, when: Double)?

    private static func locked<T>(_ work: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return work() }
    static func light(_ s: OllieState = .listening) -> WowLight { locked { lights[s] } ?? .white }
    /// The orb, or the notch while the panel is away.
    static var home: CGPoint { locked { orb } }

    /// Notes where the displays, the orb and the panel are. Main thread, whenever one of them moves.
    static func place() {
        guard on else { return }
        let H = NSScreen.screens.first?.frame.maxY ?? 0
        func flip(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: H - r.maxY, width: r.width, height: r.height) }
        func id(_ s: NSScreen) -> CGDirectDisplayID { (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0 }
        let o = Ollie.shared, s = Notch.screen, f = flip(s.frame)
        let w = NotchView.width(open: false), h = NotchView.height(open: false, chat: o.notchChat)
        let r = CGRect(x: f.midX - w / 2, y: f.minY, width: w, height: h)
        let slow = ProcessInfo.processInfo.isLowPowerModeEnabled
        let all = NSScreen.screens.map { s in
            WowDisplay(id: id(s), rect: flip(s.frame), scale: s.backingScaleFactor, hdr: s.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.3,
                       round: s.safeAreaInsets.top > 0, fps: Float(slow ? 60 : max(60, s.maximumFramesPerSecond)))
        }
        let t = ThemeStore.shared.theme
        locked {
            displays = all; base = id(s); panel = r
            orb = o.revealed ? CGPoint(x: r.midX - NotchView.stripWidth / 2 + NotchView.orbX, y: f.minY + Notch.height / 2)
                             : CGPoint(x: f.midX, y: f.minY + Notch.height - 2)
            for s in [OllieState.idle, .listening, .thinking, .working, .speaking] { lights[s] = t.id == "mono" ? .white : WowLight(t.hex(s)) }
            lights[.error] = .red
            calm = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            line.path = outline(r)
        }
    }

    /// The panel's outline (`NotchShape`) from its top left, round the bottom, to its top right.
    private static func outline(_ r: CGRect) -> [CGPoint] {
        let f = NotchShape.flare, l = r.minX + f, e = r.maxX - f, b = r.maxY, top = r.minY + f
        let s = min(NotchShape().radius * 1.28, (e - l) / 2, b - top), k = s * 0.36
        func curve(_ a: CGPoint, _ c: CGPoint, _ d: CGPoint, _ z: CGPoint) -> [CGPoint] {
            (0...10).map { i in
                let t = CGFloat(i) / 10, u = 1 - t, A = u * u * u, B = 3 * u * u * t, C = 3 * u * t * t, D = t * t * t
                return CGPoint(x: A * a.x + B * c.x + C * d.x + D * z.x, y: A * a.y + B * c.y + C * d.y + D * z.y)
            }
        }
        return [CGPoint(x: l, y: top)]
            + curve(CGPoint(x: l, y: b - s), CGPoint(x: l, y: b - k), CGPoint(x: l + k, y: b), CGPoint(x: l + s, y: b))
            + curve(CGPoint(x: e - s, y: b), CGPoint(x: e - k, y: b), CGPoint(x: e, y: b - k), CGPoint(x: e, y: b - s))
            + [CGPoint(x: e, y: top)]
    }

    // MARK: the canvases

    private static var stages: [CGDirectDisplayID: WowCanvas] = [:]     // one per display, over everything
    private static var strip: WowCanvas?                                // a small one round the panel, for the line under it
    private static let line = WowString(light: .white, t0: 0)
    private static var tender: Timer?
    /// Ollie is listening, busy or talking: the notch's display stays ready, so the next effect starts at once.
    private static var warm = false

    /// Shows effects on every display they reach (`at`: only the display holding that point). Any thread.
    static func play(_ fx: [WowFX], at: CGPoint? = nil) {
        guard on, !fx.isEmpty else { return }
        PhoneScreen.shared.lively()                                  // often watched from the iPhone app, too
        let missing: [(WowDisplay, [WowFX])] = locked {
            displays.compactMap { d in
                if let at, !d.rect.contains(at) { return nil }
                let mine = fx.filter { $0.area.intersects(d.rect) }
                if mine.isEmpty { return nil }
                if let s = stages[d.id], s.rect == d.rect { s.add(mine); return nil }
                return (d, mine)
            }
        }
        if !missing.isEmpty { DispatchQueue.main.async { for (d, mine) in missing { let s = stage(d); locked { s.add(mine) } } } }
    }

    /// A display's canvas, made the first time. Main thread.
    @discardableResult private static func stage(_ d: WowDisplay) -> WowCanvas {
        if let s = locked({ stages[d.id] }) {
            if s.rect == d.rect { return s }
            s.end()
        }
        let s = WowCanvas(d.rect, scale: d.scale, hdr: d.hdr, fps: d.fps, level: NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1), lock: lock)
        locked { stages[d.id] = s }
        tend()
        return s
    }

    /// Ten times a second while any canvas is around: how bright the display can go right now, and canvases with
    /// nothing to show are put away after 3 s and given back after 12.
    private static func tend() {
        if tender == nil {
            tender = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in tend() }
            tender?.tolerance = 0.03
        }
        let all = locked { Array(stages) }
        if all.contains(where: { $0.value.rested == 0 }) { q.async { float() } }      // a card that comes or goes meanwhile
        for (id, s) in all {
            let rested = s.rested
            if rested == 0 || warm && id == locked({ base }) { s.brighten(id) }
            else if rested > 12 { s.end(); locked { stages[id] = nil } }
            else if rested > 3 { s.away() }
        }
        if let s = strip {
            if !warm, s.rested > 12 { s.end(); locked { strip = nil } } else if s.rested > 3 { s.away() }
        }
        if locked({ stages.isEmpty && strip == nil }) { tender?.invalidate(); tender = nil }
    }

    /// Gets the notch's display ready. Main thread.
    private static func ready(_ want: Bool) {
        warm = want && on
        guard warm, let d = locked({ displays.first { $0.id == base } }) else { return }
        stage(d).come()
    }

    /// Everything goes dark now ("stop", or the setting going off).
    private static func clear() {
        DispatchQueue.main.async {
            rimWork?.cancel()
            let all = locked { () -> [WowCanvas] in rim = nil; spot = nil; line.set(.off); line.pulses = []; line.gauge = nil; return Array(stages.values) }
            for s in all { s.fade() }
            if !on { warm = false }
        }
    }

    // MARK: seeing the screen

    /// The window server's own picture of a list of windows: ~15 ms, where a ScreenCaptureKit screenshot takes ~180 (macOS
    /// 26.7, Dec 22), too slow for a ripple to follow a page that moves. The same colors, and the windows' shadows too. It's
    /// deprecated, so it's looked up while running: gone one day, ScreenCaptureKit does it.
    private typealias Snap = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?
    private static let snap: Snap? = {
        guard let lib = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW), let f = dlsym(lib, "CGWindowListCreateImageFromArray") else { return nil }
        return unsafeBitCast(f, to: Snap.self)
    }()

    private static var filters: [CGDirectDisplayID: SCContentFilter] = [:]
    private static var askedFilters = 0.0, sees = false

    /// The show's own window (WowShow): to every effect it's a window like any other app's.
    private static var extra: CGWindowID = 0
    static func stand(in w: NSWindow?) {
        locked { extra = w.map { CGWindowID($0.windowNumber) } ?? 0; askedFilters = 0 }
        q.async { see() }
    }

    /// Whether it may look at the screen, and what a picture needs, ahead of time (never on the main thread).
    private static func see() {
        let may = Tracker.hasPermission()
        locked { sees = may && (snap != nil || !filters.isEmpty) }
        guard may, snap == nil else { return }
        guard locked({ () -> Bool in let go = now - askedFilters > 2; if go { askedFilters = now }; return go }) else { return }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { c, _ in
            guard let c else { return }
            let me = c.applications.filter { $0.processID == getpid() }, x = locked { extra }
            let but = c.windows.filter { x != 0 && $0.windowID == x }
            var f: [CGDirectDisplayID: SCContentFilter] = [:]
            for d in c.displays { f[d.displayID] = SCContentFilter(display: d, excludingApplications: me, exceptingWindows: but) }
            locked { filters = f; sees = !f.isEmpty }
        }
    }

    /// What's on screen in `r` right now, without Ollie's own windows, and the part of `r` it covers. ~20–40 ms: never
    /// on the main thread.
    private static func picture(_ r: CGRect, within: Double = 0.4) -> (WowPicture, CGRect)? {
        guard let d = locked({ displays.max { a, b in a.rect.intersection(r).size.spread < b.rect.intersection(r).size.spread } }) else { return nil }
        let area = r.intersection(d.rect).integral.intersection(d.rect), asked = now, x = locked { extra }
        guard area.width > 8, area.height > 8 else { return nil }
        defer { let took = now - asked; locked { shots.n += 1; shots.sum += took; shots.most = max(shots.most, took) } }
        if let snap {
            guard locked({ sees }) else { return nil }
            let infos = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? [], pointer = Int(CGWindowLevelForKey(.cursorWindow))
            var ids: [UnsafeRawPointer?] = infos.compactMap { w in
                guard let id = w[kCGWindowNumber as String] as? UInt32, w[kCGWindowOwnerPID as String] as? Int32 != getpid() || id == x,
                      w[kCGWindowLayer as String] as? Int ?? 0 < pointer else { return nil }
                return UnsafeRawPointer(bitPattern: UInt(id))
            }
            guard let img = snap(area, CFArrayCreate(nil, &ids, ids.count, nil), 0)?.takeRetainedValue(), let p = WowGPU.shared.texture(img) else { return nil }
            return (p, area)
        }
        guard let filter = locked({ filters[d.id] }) else { see(); return nil }
        let c = SCStreamConfiguration()
        c.sourceRect = area.offsetBy(dx: -d.rect.minX, dy: -d.rect.minY)
        c.width = Int(area.width * d.scale); c.height = Int(area.height * d.scale)
        c.showsCursor = false
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.colorSpaceName = CGColorSpace.displayP3
        let done = DispatchSemaphore(value: 0)
        var out: CVPixelBuffer?
        SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: c) { b, e in
            out = b.flatMap(CMSampleBufferGetImageBuffer)
            if out == nil { locked { filters = [:] } }                  // a display came or went: look again next time
            done.signal()
        }
        guard done.wait(timeout: .now() + within) == .success, let out, let p = WowGPU.shared.texture(out) else { return nil }
        return (p, area)
    }

    private static var shots = (n: 0, sum: 0.0, most: 0.0)

    // MARK: ripples stay true

    private static let eyes = DispatchQueue(label: "ollie.wow.eyes", qos: .userInitiated)
    private static var ripples: [(fx: WowRipple, on: Win?)] = [], following = false, hush = 0

    /// Keeps the picture this one bends up to date (~30 a second) until it's over, one picture at a time for all that run.
    /// `w` is the window it's in: once that moves or goes, nothing stays drawn where it was.
    private static func follow(_ r: WowRipple, on w: Win? = nil) {
        guard locked({ () -> Bool in ripples.append((r, w)); defer { following = true }; return !following }) else { return }
        eyes.async {
            while true {
                let t = now
                let (all, wait, screens) = locked { () -> ([(fx: WowRipple, on: Win?)], Bool, [CGRect]) in
                    ripples.removeAll { !on || $0.fx.t0 + $0.fx.life * 0.86 < t }                       // it's flat again by then
                    if ripples.isEmpty { following = false }
                    return (ripples, hush > 0, displays.map(\.rect))
                }
                guard !all.isEmpty else { return }
                if all.contains(where: { $0.on != nil && $0.fx.adrift == nil }) {
                    let there = windows()
                    for x in all { if let w = x.on, x.fx.adrift == nil, !there.contains(where: { $0.id == w.id && alike($0.rect, w.rect) }) { locked { x.fx.adrift = now } } }
                }
                // A window that's about to close has its last picture taken: that one first.
                if !wait {
                    for d in screens {
                        let here = all.filter { r in screens.max { a, b in a.intersection(r.fx.area).size.spread < b.intersection(r.fx.area).size.spread } == d }
                        guard !here.isEmpty, let (p, a) = picture(here.reduce(CGRect.null) { $0.union($1.fx.area) }) else { continue }
                        locked { for r in here { r.fx.look(p, a) } }
                    }
                }
                usleep(UInt32(max(0.004, 0.03 - (now - t)) * 1_000_000))
            }
        }
    }

    /// The window at a point.
    private static func window(at p: CGPoint, in all: [Win]) -> Win? {
        let area = locked { displays.map(\.rect) }
        return all.first { w in w.rect.contains(p) && (w.layer == 0 || !area.contains { $0.width - w.rect.width < 4 && $0.height - w.rect.height < 80 }) }
    }

    private struct Win { var id: CGWindowID, pid: pid_t, rect: CGRect, layer: Int, normal: Bool, title: String }

    /// The windows on screen, front to back, without Ollie's.
    private static func windows() -> [Win] {
        let infos = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? [], x = locked { extra }
        return infos.compactMap { w in
            guard let id = w[kCGWindowNumber as String] as? UInt32, let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != getpid() || id == x,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat], (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.05 || id == x else { return nil }
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            guard layer < 1000 else { return nil }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            return Win(id: id, pid: pid, rect: r, layer: layer, normal: (layer == 0 || id == x) && r.width > 120 && r.height > 80, title: w[kCGWindowName as String] as? String ?? "")
        }
    }

    /// How much of a window can be seen, 0…1. Something as big as the display that floats above the ordinary windows (the
    /// Dock's window, a cursor overlay) is see-through.
    private static func seen(_ w: Win, in all: [Win]) -> Double {
        let area = locked { displays.map(\.rect) }
        let over = all.prefix { $0.id != w.id }.filter { o in o.layer == 0 || !area.contains { $0.width - o.rect.width < 4 && $0.height - o.rect.height < 80 } }.map(\.rect)
        var n = 0
        for i in 0..<5 { for j in 0..<5 {
            let p = CGPoint(x: w.rect.minX + w.rect.width * (CGFloat(i) + 0.5) / 5, y: w.rect.minY + w.rect.height * (CGFloat(j) + 0.5) / 5)
            if area.contains(where: { $0.contains(p) }), !over.contains(where: { $0.contains(p) }) { n += 1 }
        } }
        return Double(n) / 25
    }

    /// What each of Ollie's cards looks like inside its window: the room around it, and its corners.
    private static var cards: [Int: (room: NSEdgeInsets, radius: CGFloat)] = [:]
    /// The displays something of Ollie's fills whole (a game, a drawing, marks on a page): nothing bends or is read there.
    private static var filled: Set<CGDirectDisplayID> = []

    /// Notes where Ollie's own windows are. Pictures of the screen leave them out, so whatever is done with one stays
    /// clear of them: cards and the panel float above it all. Any thread, ~1 ms.
    private static func float() {
        let infos = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        let (all, looks, x) = locked { (displays, cards, extra) }
        var up: [WowCard] = [], whole = Set<CGDirectDisplayID>()
        for w in infos where w[kCGWindowOwnerPID as String] as? Int32 == getpid() && w[kCGWindowNumber as String] as? UInt32 != x {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat], (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  w[kCGWindowName as String] as? String != WowCanvas.title else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            let under = all.filter { $0.rect.intersection(r).size.spread > $0.rect.size.spread * 0.8 }
            if !under.isEmpty { whole.formUnion(under.map(\.id)); continue }
            if w[kCGWindowLayer as String] as? Int == NSWindow.Level.mainMenu.rawValue + 3 {        // the notch panel hangs from above the edge
                up.append(WowCard(rect: CGRect(x: r.minX + NotchShape.flare, y: r.minY - 40, width: r.width - 2 * NotchShape.flare, height: r.height + 40), radius: NotchShape().radius))
            } else if let c = looks[w[kCGWindowNumber as String] as? Int ?? 0] {
                up.append(WowCard(rect: CGRect(x: r.minX + c.room.left, y: r.minY + c.room.top, width: r.width - c.room.left - c.room.right,
                                               height: r.height - c.room.top - c.room.bottom), radius: c.radius))
            } else { up.append(WowCard(rect: r, radius: JarvisFX.windowRadius)) }
        }
        locked { WowCanvas.above = up.filter { $0.rect.width > 1 && $0.rect.height > 1 }; filled = whole }
    }

    /// Something of Ollie's fills the display this is on.
    private static func under(_ r: CGRect) -> Bool {
        locked { displays.contains { filled.contains($0.id) && $0.rect.intersects(r) } }
    }

    /// The outline to draw for a window: a full-screen one is traced just inside the display's edge.
    private static func shape(_ r: CGRect) -> (CGRect, CGFloat) {
        let full = locked { displays.contains { abs($0.rect.width - r.width) < 2 && r.height > $0.rect.height - 60 } }
        return full ? (r.insetBy(dx: 2, dy: 2), 12) : (r, JarvisFX.windowRadius)
    }

    /// By its name, or how the brain names it ("Chrome", "com.apple.Notes").
    private static func running(_ name: String) -> pid_t? {
        let n = name.lowercased(), all = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        return (all.first { $0.localizedName?.lowercased() == n } ?? all.first { ($0.bundleIdentifier ?? "").lowercased() == n }
            ?? all.first { ($0.bundleIdentifier ?? "").lowercased().hasSuffix("." + n) })?.processIdentifier
    }

    // MARK: you talk

    private static var rim: WowRim?
    private static var rimWork: DispatchWorkItem?

    /// The talk key is down: light runs down from the notch and round the screen, and your voice travels along it.
    /// It waits a beat, so a tap doesn't flash. Main thread.
    static func listen() {
        guard on else { return }
        WowShow.shared.end()
        ready(true)
        rimWork?.cancel()
        guard !locked({ calm }) else { return }
        let w = DispatchWorkItem {
            guard on, Ollie.shared.holding, let d = locked({ displays.first { $0.id == base } }) else { return }
            let r = WowRim(d.rect, panel: locked { panel }, light: light(.listening), t0: now)
            r.corner = d.round ? 11 : 2
            locked { rim = r }
            play([r])
        }
        rimWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: w)
    }

    /// The key is up. `heard`: there were words (or it was loud enough to be some), so all of it rushes back into the orb.
    /// `cancel`: the key was a shortcut, or the panel went away.
    static func listened(heard: Bool, cancel: Bool = false) {
        rimWork?.cancel()
        guard on else { return }
        let t = now
        guard locked({ () -> Bool in
            guard let r = rim else { return false }
            rim = nil
            let sent = !cancel && (heard || r.loudest > 0.42)
            r.leave(t, sent: sent)
            return sent
        }) else { return }
        play([WowFlare(home, light: light(.listening), t0: t + WowRim.back - 0.05, gain: 1.35, streak: 0.55)])
    }

    // MARK: Ollie thinks, works, talks

    private static var bag = Set<AnyCancellable>()
    /// When the current (or last) job began, and when Ollie last stopped being busy (infinity = busy now). Main thread.
    private static var began: Double?, rested = 0.0

    private static func watch() {
        let o = Ollie.shared
        o.$state.removeDuplicates().receive(on: DispatchQueue.main).sink { s in
            if s.busy { if now - rested > 1.5 { began = now }; rested = .infinity } else if rested == .infinity { rested = now }
            modeChanged()
        }.store(in: &bag)
        // Also when it folds away for a moment while you switch desktops (NotchDash).
        o.$revealed.removeDuplicates().receive(on: DispatchQueue.main).sink { _ in panelMoves() }.store(in: &bag)
        o.$hearing.removeDuplicates().receive(on: DispatchQueue.main).sink { _ in modeChanged() }.store(in: &bag)
        o.$level.sink { l in guard on else { return }; locked { rim?.level = Float(l); line.level = Float(l) } }.store(in: &bag)
        ThemeStore.shared.$theme.map(\.id).removeDuplicates().dropFirst().receive(on: DispatchQueue.main).sink { _ in themed() }.store(in: &bag)
        let nc = NotificationCenter.default, wc = NSWorkspace.shared.notificationCenter
        wc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { _ in locked { switched = now } }
        _ = nc.onDisplaysChanged {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { place(); q.async { see() } }
        }
        wc.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { _ in place() }
        // The brain brought an app forward that was already running (`open -a`, activate): that's opening it, too.
        wc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { n in
            guard on, now < expected, let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  a.processIdentifier != getpid(), a.activationPolicy == .regular else { return }
            open(pid: a.processIdentifier)
        }
    }

    /// The line under the notch follows what Ollie is doing. Main thread.
    private static func modeChanged() {
        guard on, !pretending else { return }
        let o = Ollie.shared
        ready(o.state != .idle || o.holding || o.hearing)
        let m: WowString.Mode
        switch o.state {
        case .thinking: m = .think
        case .working: m = .work
        case .speaking: m = .speak
        case .error: m = .work
        default: m = o.hearing && !o.holding ? .listen : .off      // listening without the key
        }
        let l = light(o.state == .idle ? .listening : o.state)
        guard m != .off else { locked { line.set(.off) }; return }
        locked { line.set(m); line.light = l }
        showLine()
    }

    /// To look at it: the line under the notch moves as if Ollie were in this state (nil = back to what it really does).
    /// Main thread.
    static func pretend(_ s: OllieState?) {
        pretending = s != nil && on
        guard on, let s else { modeChanged(); return }
        locked { line.voice = sentence; line.voiceAt = now; line.light = lights[s] ?? .white; line.set(s == .thinking ? .think : s == .speaking ? .speak : s == .working ? .work : .off) }
        ready(true)
        showLine()
    }
    private static var pretending = false
    /// How a sentence sounds, made up: syllables, louder and softer, 60 values a second for 4 s.
    private static let sentence: [Float] = {
        var v = [Float](repeating: 0, count: 240), t = 0.0
        for (gap, loud) in [(0.02, 0.8), (0.17, 1), (0.15, 0.55), (0.22, 0.95), (0.16, 0.7), (0.2, 1), (0.14, 0.5), (0.27, 0.95), (0.17, 0.75), (0.16, 1), (0.2, 0.6),
                            (0.24, 0.9), (0.15, 0.7), (0.17, 1), (0.2, 0.55), (0.3, 0.9), (0.17, 0.8), (0.2, 1), (0.16, 0.6), (0.22, 0.85)] {
            t += gap
            for i in v.indices { let x = Double(i) / 60 - t; if x > 0 { v[i] = max(v[i], Float(loud * min(1, x / 0.035) * exp(-max(0, x - 0.06) / 0.075))) } }
        }
        return v
    }()

    /// To look at it: light runs round the screen, moving to a made-up voice, and rushes home.
    static func pretendVoice(_ seconds: Double, at t: Double = CACurrentMediaTime()) {
        guard on, !locked({ calm }), let d = locked({ displays.first { $0.id == base } }) else { return }
        let l = light(.listening), r = WowRim(d.rect, panel: locked { panel }, light: l, t0: t)
        r.corner = d.round ? 11 : 2
        r.made = { x in Float(max(0, sin(x * 9.2) * 0.5 + sin(x * 14.7 + 1) * 0.32 + 0.28) * WowEase.smooth(0.12, 0.5, x)) }
        r.leave(t + seconds, sent: true)
        play([r, WowFlare(home, light: l, t0: t + seconds + WowRim.back - 0.05, gain: 1.5, streak: 0.8, life: 0.65)])
    }

    /// Puts the line's canvas up. Main thread.
    private static func showLine() {
        guard on else { return }
        let r = locked { panel }.insetBy(dx: -50, dy: 0), rect = CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height + 46)
        if let s = strip, s.rect != rect { s.end(); locked { strip = nil } }
        if strip == nil, let d = locked({ displays.first { $0.id == base } }) {
            // Always small and never HDR: it can run for minutes while Ollie works.
            let s = WowCanvas(rect, scale: d.scale, hdr: false, fps: 60, level: NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 4), lock: lock)
            locked { strip = s; s.add([line]) }
            tend()
        }
        if let s = strip { locked { s.wake() } }
    }

    private static var settled: DispatchWorkItem?
    /// The panel opens, closes or changes size: the line steps aside until it's still. Main thread.
    static func panelMoves(settles: Double = 0.5) {
        guard on else { return }
        locked { line.visible = false }
        place()
        settled?.cancel()
        let w = DispatchWorkItem {
            place()
            guard on, Ollie.shared.revealed, !Ollie.shared.notchOpen else { return }
            locked { line.visible = true }
            if locked({ line.mode != .off || line.gauge != nil }) { showLine() }
        }
        settled = w
        DispatchQueue.main.asyncAfter(deadline: .now() + settles, execute: w)
    }

    /// Ollie comes out of the notch. Main thread, once the panel is on its way.
    static func appear() {
        guard on else { return }
        panelMoves(settles: 0.42)
        guard !locked({ calm }) else { return }
        let t = now
        play([WowFlare(home, light: light(.listening), t0: t + 0.12, gain: 1.15, streak: 0.9, life: 0.6)])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
            guard on, Ollie.shared.revealed, !Ollie.shared.notchOpen else { return }
            locked { line.pulses.append(now); if line.mode == .off { line.light = lights[.listening] ?? .white } }
            showLine()
        }
    }

    /// One more step of the job is done: a pulse runs out along the line.
    static func step() {
        guard on else { return }
        locked { if line.pulses.last.map({ now - $0 > 0.12 }) ?? true { line.pulses.append(now) } }
    }

    /// A clip starts playing now: the line swings with it. nil = the system voice, which can't be measured ahead.
    static func says(_ wav: Data?) {
        guard on else { return }
        let t = now + 0.03
        guard let wav else { locked { line.voice = [] }; return }
        q.async {
            guard let b = Kokoro.pcm(fromWav: wav), let s = b.floatChannelData?[0] else { return }
            let hop = max(1, Int(b.format.sampleRate / 60)), n = Int(b.frameLength) / hop
            var v = (0..<n).map { i -> Float in
                var e: Float = 0
                for j in 0..<hop { let x = s[i * hop + j]; e += x * x }
                return (e / Float(hop)).squareRoot()
            }
            let top = max(0.02, v.sorted().suffix(max(1, n / 20)).first ?? 0.02)
            for i in v.indices { v[i] = min(1, pow(v[i] / top, 0.8)) }
            locked { line.voice = v; line.voiceAt = t }
        }
    }

    /// The volume (or another level) just changed: the line shows it for a moment.
    static func gauge(_ value: Double) {
        guard on else { return }
        DispatchQueue.main.async {
            locked { line.gauge = (value, now); if line.mode == .off { line.light = lights[.listening] ?? .white } }
            showLine()
        }
    }

    /// The volume keys were just pressed for you.
    static func volume() {
        guard on else { return }
        q.asyncAfter(deadline: .now() + 0.06) { if let v = MacControls.volume { gauge(MacControls.muted == true ? 0 : v) } }
    }

    // MARK: opening

    private static var opened: [String: Double] = [:], traced: [CGWindowID: Double] = [:], growing: [pid_t: Double] = [:]
    /// The brain is running something that opens or brings up an app; until then an app coming forward is Ollie's doing.
    private static var expected = 0.0

    /// Something is being pulled up. The light leaves the orb now; the moment the window is there it lands on it and
    /// runs round its edge.
    static func open(_ name: String = "", pid: pid_t? = nil) {
        guard on, !name.isEmpty || pid != nil else { return }
        let t0 = now
        q.async {
            func keys() -> [String] {
                let p = pid ?? running(name), n = p.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName }
                return ([name, n ?? ""].filter { !$0.isEmpty }.map { $0.lowercased() }) + (p.map { ["\($0)"] } ?? [])
            }
            // The same thing is often reported twice (the app launched, then the page in it).
            let k = keys()
            let twice = locked { () -> Bool in
                if k.contains(where: { opened[$0].map { t0 - $0 < 2.2 } ?? false }) { return true }
                if opened.count > 80 { opened = opened.filter { t0 - $0.value < 5 } }
                for x in k { opened[x] = t0 + 10 }      // until it has landed
                return false
            }
            guard !twice else { return }
            defer { let k = k + keys(), t = now; locked { for x in k { opened[x] = t } } }
            let l = light(), from = home, still = locked { calm }
            if !still { play([WowFlare(from, light: l, t0: t0, gain: 0.9)]) }
            var landing = 0.0, touch: CGPoint?, last: CGRect?, same = 0
            while on, now < t0 + 10 {
                defer { usleep(30_000) }
                guard let p = pid ?? running(name) else { continue }
                let all = windows()
                guard let w = all.first(where: { $0.pid == p && $0.normal }), seen(w, in: all) >= 0.55 else { continue }
                let (r, radius) = shape(w.rect)
                let again = locked { traced[w.id].map { now - $0 < 12 } ?? false }
                if touch == nil {
                    let p = WowTrace.touch(from, on: r, radius: radius)
                    touch = p; landing = now
                    if !still, !again { landing += 0.25; play([WowFlight(from, p, light: l, t0: now, time: 0.25)]) }
                }
                same = w.rect == last ? same + 1 : 0
                last = w.rect
                guard same >= 2 || now > landing + 0.2 else { continue }
                locked {
                    if traced.count > 80 { traced = traced.filter { now - $0.value < 12 } }
                    traced[w.id] = now
                    spot = (touch!, now)
                }
                if grows(p) { return }                                  // it's on its way to full screen, and gets its light there
                let ring = outlined(r, radius, l, at: max(now, landing - 0.03), from: touch, gain: again ? 0.65 : 1, run: again ? 0.42 : 0.5)
                play([ring])
                stay(ring, on: w)
                return
            }
        }
    }

    private static func grows(_ p: pid_t) -> Bool { locked { growing[p].map { now - $0 < 3 } ?? false } }

    /// Light round a window that moves or goes away lets go of it. Some apps put their window in its place a moment after
    /// opening it: then the light comes back round it there. On `q`.
    private static func stay(_ ring: WowTrace, on w: Win) {
        let end = now + 1.1
        var at = w.rect, moved = false, same = 0
        while on, now < end {
            usleep(40_000)
            guard let r = windows().first(where: { $0.id == w.id })?.rect, !grows(w.pid) else { locked { ring.letGo(now) }; return }
            if r != at {
                if !moved { locked { ring.letGo(now) } }
                at = r; moved = true; same = 0
            } else if moved {
                same += 1
                if same < 3 { continue }
                let (o, radius) = shape(r)
                play([outlined(o, radius, light(), at: now, from: CGPoint(x: o.midX, y: o.minY), gain: 0.8, run: 0.42)])
                return
            }
        }
    }

    /// Light round a window. With Reduce Motion it only fades in and out.
    private static func outlined(_ r: CGRect, _ radius: CGFloat, _ l: WowLight, at t: Double, from: CGPoint? = nil, gain: Float = 1, run: Double = 0.5) -> WowTrace {
        locked({ calm }) ? WowTrace(r, radius: radius, light: l, t0: t, run: 0.02, hold: 0.3, fade: 0.7, gain: 0.8 * gain)
                         : WowTrace(r, radius: radius, light: l, t0: t, from: from, run: run, gain: gain)
    }

    /// macOS is moving this app's window (nil = the front app's) with an animation of its own: into full screen or back,
    /// out of the Dock. Light runs round it once it's there.
    static func settles(_ pid: pid_t?, after wait: Double = 0.85) {
        guard on else { return }
        if let pid { locked { growing[pid] = now } }
        q.asyncAfter(deadline: .now() + wait) {
            guard let p = pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier, let w = windows().first(where: { $0.pid == p && $0.normal }) else { return }
            let (r, radius) = shape(w.rect)
            play([outlined(r, radius, light(), at: now, from: home, run: 0.55)])
        }
    }

    // MARK: pressing and typing

    private static var presses: [(rect: CGRect, at: Double)] = []

    private static func alike(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.midX - b.midX) < 8 && abs(a.midY - b.midY) < 8 && abs(a.width - b.width) < 12 && abs(a.height - b.height) < 12
    }

    static func press(_ el: AXUIElement) {
        guard on else { return }
        q.async { if let r = SmartClick.frame(el) { press(r) } }
    }

    /// A click at a point: whatever is there, else just the spot.
    static func press(at p: CGPoint) {
        guard on else { return }
        q.async { press(JarvisFX.elementAt(p) ?? CGRect(x: p.x - 7, y: p.y - 7, width: 14, height: 14)) }
    }

    /// Ollie presses this: the light hops over from where it last was, the thing lights up, and a wave in its shape
    /// bends the screen around it.
    static func press(_ r: CGRect) {
        guard on, r.width > 0, r.height > 0 else { return }
        let t = now, radius = JarvisFX.elementRadius(r)
        q.async {
            let c = CGPoint(x: r.midX, y: r.midY)
            let (go, from, fromHome, still) = locked { () -> (Bool, CGPoint, Bool, Bool) in
                presses.removeAll { t - $0.at > 0.25 }
                if presses.contains(where: { alike($0.rect, r) }) { return (false, c, false, calm) }     // two reports of one press
                presses.append((r, t))
                let near = spot.flatMap { t - $0.when < 3 ? $0.at : nil }
                spot = (c, t)
                return (true, near ?? orb, near == nil, calm)
            }
            guard go else { return }
            let l = light(), far = hypot(from.x - c.x, from.y - c.y)
            if r.width > 900 || r.height > 480 {                         // a whole pane, not a button
                play([outlined(r, radius, l, at: t, from: from, gain: 0.7, run: 0.4)])
                return
            }
            // A calculator's keys: it hops. Across the screen: it flies. It lands on the thing's edge, and that lights up.
            let fly = still || r.insetBy(dx: -6, dy: -6).contains(from) ? 0 : 0.06 + 0.10 * min(1, Double(far) / 900)
            let p = WowPress(r, radius: radius, light: l, t0: t + fly * 0.9)
            var fx: [WowFX] = [p]
            if fly > 0 { fx.append(WowFlight(from, WowTrace.touch(from, on: r, radius: radius), light: l, t0: t, time: fly, gain: 0.95)) }
            if fromHome, !still { fx.append(WowFlare(from, light: l, t0: t, gain: 0.7, life: 0.3)) }
            play(fx)
            guard !still else { return }
            float()
            let w = window(at: c, in: windows())
            guard !under(r), let (pic, area) = picture(p.area) else { return }
            locked { p.look(pic, area) }
            follow(p, on: w)
        }
    }

    /// A menu item is picked without its menu opening: its title in the menu bar lights up, if that's on screen.
    static func menu(_ title: AXUIElement, pid: pid_t) {
        guard on else { return }
        q.async {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, let r = SmartClick.frame(title),
                  windows().contains(where: { $0.layer == 24 && $0.rect.contains(CGPoint(x: r.midX, y: r.midY)) }) else { return }
            press(r.insetBy(dx: 1, dy: 4))
        }
    }

    private static var field: (rect: CGRect, trace: WowTrace, until: Double)?

    /// Ollie types into `el` (nil = whatever has the keyboard in `pid`, else in the front app), for about `seconds`: the
    /// field stays lit and the letters come out of the light at the caret. `keys`: a shortcut or Return, not words; it
    /// only shows when it goes into a field.
    /// `from`: where the caret was before the first letter, when that's known.
    static func typing(_ el: AXUIElement? = nil, pid: pid_t? = nil, seconds: Double = 0.8, keys: Bool = false, from start: CGRect? = nil) {
        guard on else { return }
        let t = now
        q.async {
            guard !Play.shared.isRunning, let el = el ?? focused(pid), let r = SmartClick.frame(el), r.width < 2400, r.height < 1500 else { return }
            if keys, r.height > 90 || r.width > 1000 { return }
            let l = light(), seconds = keys ? 0.2 : seconds
            let (fresh, from, still) = locked { () -> (WowTrace?, CGPoint, Bool) in
                let near = spot.flatMap { t - $0.when < 3 ? $0.at : nil } ?? orb
                spot = (CGPoint(x: r.minX + min(40, r.width / 2), y: r.midY), t + seconds)
                if let f = field, alike(f.rect, r), t < f.until + 0.4 {
                    field!.until = max(f.until, t + seconds)
                    f.trace.keep(until: field!.until)
                    return (nil, near, calm)
                }
                let small = r.height < 90
                let trace = WowTrace(r, radius: small ? min(8, r.height / 2) : JarvisFX.elementRadius(r), light: l, t0: t + (calm ? 0 : 0.1),
                                     from: WowTrace.touch(near, on: r, radius: 8), run: calm ? 0.02 : 0.32, hold: 0.3, fade: 0.5, gain: small ? 0.85 : 0.5)
                trace.keep(until: t + seconds)
                field = (r, trace, t + seconds)
                return (trace, near, calm)
            }
            guard let trace = fresh else { return }
            let touch = WowTrace.touch(from, on: r, radius: 8), far = hypot(from.x - touch.x, from.y - touch.y)
            play(still || far < 12 ? [trace] : [trace, WowFlight(from, touch, light: l, t0: t, time: 0.07 + 0.09 * min(1, Double(far) / 900), gain: 0.95)])
            guard !still, !keys else { return }

            // Follow the caret while the letters land. A field that can't say where it is, or is slow to, keeps its lit
            // edge only.
            AXUIElementSetMessagingTimeout(el, 0.15)
            var ink: WowInk?, last = start, blind = 0
            while on, blind < 4, locked({ field?.trace === trace && now < field!.until + 0.35 }) {
                let asked = now, c = caret(el), took = now - asked
                if took > 0.06 { return }
                if let c, r.insetBy(dx: -30, dy: -30).contains(CGPoint(x: c.midX, y: c.midY)) {
                    let n = now
                    if let last, last != c {
                        if let k = ink, !k.over(n) { locked { k.write(c, lineStart: r.minX + 6, now: n) } }
                        else {
                            let k = WowInk(last, light: l, t0: n)
                            k.write(c, lineStart: r.minX + 6, now: n)
                            ink = k
                            play([k], at: CGPoint(x: c.midX, y: c.midY))
                        }
                        // Words still landing keep it all lit.
                        locked { if field?.trace === trace { field!.until = max(field!.until, n + 0.3); trace.keep(until: field!.until) } }
                    }
                    last = c
                } else { blind += 1 }
                usleep(took > 0.012 ? 70_000 : 22_000)
            }
        }
    }

    /// The show types: a field with these edges, letters at these carets. Returns what to call at each letter.
    static func typing(in field: CGRect, radius: CGFloat, from: CGPoint, first: CGRect, seconds: Double) -> (CGRect) -> Void {
        guard on, !locked({ calm }) else { return { _ in } }
        let l = light(), t = now, p = WowTrace.touch(from, on: field, radius: radius), ink = WowInk(first, light: l, t0: t + 0.1)
        let trace = WowTrace(field, radius: radius, light: l, t0: t + 0.1, from: p, run: 0.32, hold: 0.3, fade: 0.5, gain: 0.85)
        trace.keep(until: t + seconds)
        play([trace, ink, WowFlight(from, p, light: l, t0: t, time: 0.12, gain: 0.95)])
        return { c in locked { ink.write(c, lineStart: first.minX, now: now) } }
    }

    /// The brain is about to type into this app, maybe after a click or two: waits for the first letters, then follows them.
    private static func typingSoon(_ pid: pid_t) {
        q.async {
            let end = now + 4
            var el: AXUIElement?, at: CGRect?
            while on, now < end {
                if let f = focused(pid) {
                    let c = caret(f)
                    if let e = el, CFEqual(e, f), let a = at, let c, c != a { typing(f, seconds: 0.6, from: a); return }
                    el = f; at = c
                }
                usleep(40_000)
            }
        }
    }

    /// The element with the keyboard in an app (nil = the front one).
    private static func focused(_ pid: pid_t?) -> AXUIElement? {
        guard let p = pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        let app = AXUIElementCreateApplication(p)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let f = AXQ.attr(app, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() else { return nil }
        return (f as! AXUIElement)
    }

    /// Where the caret is in a text field.
    private static func caret(_ el: AXUIElement) -> CGRect? {
        guard let v = AXQ.attr(el, kAXSelectedTextRangeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var c = CFRange()
        guard AXValueGetValue(v as! AXValue, .cfRange, &c) else { return nil }
        func bounds(_ at: Int, _ n: Int) -> CGRect? {
            var k = CFRange(location: at, length: n), out: CFTypeRef?, r = CGRect.zero
            guard at >= 0, let a = AXValueCreate(.cfRange, &k),
                  AXUIElementCopyParameterizedAttributeValue(el, kAXBoundsForRangeParameterizedAttribute as CFString, a, &out) == .success,
                  let out, CFGetTypeID(out) == AXValueGetTypeID(), AXValueGetValue(out as! AXValue, .cgRect, &r), r.height > 4, r.height < 200 else { return nil }
            return r
        }
        let end = c.location + c.length
        // The letter just before it: most fields can't measure an empty range.
        if let b = bounds(end - 1, 1), b.width < 160 { return CGRect(x: b.maxX, y: b.minY, width: 0, height: b.height) }
        return bounds(end, 0).map { CGRect(x: $0.minX, y: $0.minY, width: 0, height: $0.height) }
    }

    // MARK: scrolling, moving, reading

    /// A window scrolls: light runs along both its sides, the way it goes.
    static func scroll(_ w: CGRect, _ dir: String) {
        guard on, !locked({ reading?.left = now; return calm }) else { return }
        let l = light(), t = now, v = w.insetBy(dx: 7, dy: 30), h = w.insetBy(dx: 30, dy: 9), back = dir == "up" || dir == "left"
        let runs: [(CGPoint, CGPoint)] = dir == "left" || dir == "right"
            ? [(CGPoint(x: h.minX, y: h.minY), CGPoint(x: h.maxX, y: h.minY)), (CGPoint(x: h.minX, y: h.maxY), CGPoint(x: h.maxX, y: h.maxY))]
            : [(CGPoint(x: v.minX, y: v.minY), CGPoint(x: v.minX, y: v.maxY)), (CGPoint(x: v.maxX, y: v.minY), CGPoint(x: v.maxX, y: v.maxY))]
        play(runs.map { WowFlight(back ? $0.1 : $0.0, back ? $0.0 : $0.1, light: l, t0: t, time: 0.36, bow: 0, gain: 0.8) })
    }

    static func scroll(pid: pid_t, _ dir: String) {
        guard on else { return }
        q.async { if let w = windows().first(where: { $0.pid == pid && $0.normal }) { scroll(w.rect, dir) } }
    }

    /// A window went from one place to another: its outline glides there.
    static func move(_ from: CGRect, _ to: CGRect) {
        guard on, from != to else { return }
        let still = locked { () -> Bool in reading?.left = now; return calm }, (r, radius) = shape(to)
        let t = WowTrace(r, radius: radius, light: light(), t0: now, run: still ? 0.02 : 0.42, hold: 0.1, fade: 0.45)
        if !still { t.from = from }
        play([t])
        locked { spot = (CGPoint(x: r.midX, y: r.minY), now) }
    }

    private static var looked: [CGWindowID: Double] = [:]
    /// The latest look: it stops when what it reads scrolls, moves or closes.
    private static weak var reading: WowScan?

    /// Ollie looks at something: a line of light reads down it, and what's written there lights up as it passes.
    /// `pid` or a rectangle; neither = the whole screen the panel is on.
    static func look(pid: pid_t? = nil, rect: CGRect? = nil) {
        guard on, !locked({ calm }) else { return }
        q.async {
            guard !Play.shared.isRunning else { return }
            var r = rect ?? .zero, id: CGWindowID = 0
            if let pid {
                let all = windows()
                guard let w = all.first(where: { $0.pid == pid && $0.normal }), seen(w, in: all) >= 0.6 else { return }
                r = w.rect; id = w.id
            } else if rect == nil { r = locked { displays.first { $0.id == base }?.rect ?? .zero } }
            guard r.width > 60, r.height > 40 else { return }
            // Ollie often looks several times while it works on one thing: once is a moment, five times is a flicker.
            let ago = locked { () -> Double in defer { looked[id] = now }; return now - (looked[id] ?? 0) }
            guard ago > 3 else { return }
            float()
            guard !under(r) else { return }
            let l = light()
            // Slow while the screen is also being recorded or looked at (a journal): a late line still says it.
            guard let (pic, area) = picture(r, within: 1.5), let e = WowGPU.shared.edges(of: pic) else { return }
            let full = locked { displays.contains { $0.rect == area } }
            let s = WowScan(area, radius: full ? 0 : rect == nil ? shape(area).1 : 10, light: l, edges: e, t0: now, time: min(1.05, 0.6 + Double(area.height) / 2000), gain: ago < 25 ? 0.5 : 1)
            play([s])
            locked { reading = s }
        }
    }

    // MARK: closing

    /// Closes something of these apps. With Wow Factor on, their windows' last picture is taken first (about 40 ms, 130 ms at
    /// most), then `close` runs on the main thread, and once a window is really gone, that picture comes apart and streams into the
    /// orb. A window that stays (it asks to save) just stays. `sure`: false when it's a guess which window will go, so
    /// none is covered meanwhile.
    static func closing(_ pids: [pid_t], sure: Bool = true, patience: Double = 0.09, then close: @escaping () -> Void) {
        guard on, !pids.isEmpty, !locked({ calm || !sees }) else { onMain(close); return }
        q.async {
            float()
            let all = windows(), t0 = now
            let mine = all.filter { pids.contains($0.pid) && $0.normal && !under($0.rect) && seen($0, in: all) >= 0.8 }.prefix(6)
            var left: [(w: Win, hold: WowHold, pic: WowPicture, area: CGRect)] = []
            let keep = NSLock(), group = DispatchGroup()
            locked { hush += 1; reading?.left = now }
            for w in mine {
                group.enter()
                q.async {
                    if let (p, a) = picture(w.rect, within: patience) { keep.lock(); left.append((w, WowHold(a, picture: p, t0: now, life: 0.45), p, a)); keep.unlock() }
                    group.leave()
                }
            }
            _ = group.wait(timeout: .now() + patience)
            keep.lock(); var here = left; keep.unlock()
            locked { hush -= 1 }
            if here.count < mine.count { olog("wow: \(mine.count - here.count) of \(mine.count) closing window(s) had no picture in time") }
            // Until it's gone its picture lies over it, so an app's own closing animation doesn't show underneath.
            if sure, !here.isEmpty { play(here.map(\.hold)); shown() }
            DispatchQueue.main.async(execute: close)
            let end = now + 5, share = 220_000 / max(1, here.count)
            var n = 0
            while !here.isEmpty, now < end, on {
                usleep(10_000)
                let ids = Set(windows().map(\.id)), went = here.filter { !ids.contains($0.w.id) }
                if went.isEmpty { continue }
                here.removeAll { !ids.contains($0.w.id) }
                // Closed for good, or only out of sight? Some apps keep a closed window; switching desktops hides them all.
                if went.contains(where: { exists($0.w.id) && $0.w.id != locked { extra } }) {
                    usleep(60_000)
                    if locked({ switched > t0 }) { locked { for g in went + here { g.hold.life = 0 } }; return }
                }
                for g in went { ashes(g.pic, g.area, g.hold, at: now + Double(n) * 0.05, budget: min(150_000, share)); n += 1 }
            }
        }
    }

    /// The same for the page in front in a browser. `close` closes one or more tabs and returns; the page's picture comes
    /// apart only if the page in front really changed. Off the main thread.
    static func closingTab(then close: () -> Void) {
        guard on, !locked({ calm || !sees }) else { close(); return }
        let browsers = Set(["Safari", "Google Chrome"].compactMap(running)), all = windows()
        float()
        guard let w = all.first(where: { browsers.contains($0.pid) && $0.normal }), !under(w.rect), seen(w, in: all) >= 0.8 else { close(); return }
        // Only the page: the window and its tabs usually stay.
        let page = WebLoad.webArea(pid: w.pid).flatMap(SmartClick.frame).map { $0.intersection(w.rect) } ?? .null
        let r = page.width > 200 && page.height > 150 ? page : CGRect(x: w.rect.minX, y: w.rect.minY + 86, width: w.rect.width, height: w.rect.height - 86)
        locked { hush += 1; reading?.left = now }
        let last = picture(r, within: 0.09)
        locked { hush -= 1 }
        guard let (p, a) = last else { olog("wow: the closing page had no picture in time"); close(); return }
        let hold = WowHold(a, picture: p, t0: now, life: 1.5)
        play([hold])
        shown()
        close()
        let end = now + 0.5
        while now < end {
            let after = windows().first { $0.id == w.id }
            if after.map({ $0.title != w.title }) ?? !exists(w.id) { ashes(p, a, hold, at: now, budget: 150_000); return }
            usleep(15_000)
        }
        locked { hold.life = 0 }
    }

    /// Waits until what was just played is on screen (two frames, 40 ms at most). Not on the main thread.
    private static func shown() {
        let from = locked { WowCanvas.frames }, end = now + 0.04
        while now < end, locked({ WowCanvas.frames }) < from + 2 { usleep(2_000) }
    }

    /// When you last switched desktops.
    private static var switched = 0.0
    /// The window is still there, on screen or not.
    private static func exists(_ id: CGWindowID) -> Bool { !((CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [Any]) ?? []).isEmpty }

    private static func ashes(_ p: WowPicture, _ a: CGRect, _ hold: WowHold, at t: Double, budget: Int) {
        locked { hold.life = max(0, t - hold.t0 + 0.004) }
        let at = home, l = light()
        play([WowDust(a, picture: p, home: at, light: l, t0: t, under: true, budget: budget), WowFlare(at, light: l, t0: t + 1.0, gain: 0.8, streak: 0.3)])
    }

    // MARK: Ollie's own cards

    /// One of Ollie's cards comes up: dust of light out of the orb puts it together. `show` orders its window in (it always
    /// runs); `room` is what the window keeps free around the card. Main thread.
    static func arrive(_ w: NSWindow, room: NSEdgeInsets = .all(0), radius: CGFloat = Ink.rCard, show: () -> Void) {
        locked { if cards.count > 60 { cards = [:] }; cards[w.windowNumber] = (room, radius) }
        guard on, !locked({ calm }) else { show(); return }
        w.alphaValue = 0
        show()
        guard let (img, r) = portrait(w, room) else { w.alphaValue = 1; return }
        let t = now, l = light()
        q.async {
            guard let p = WowGPU.shared.texture(img) else { DispatchQueue.main.async { w.alphaValue = 1 }; return }
            let from = home
            play([WowFlare(from, light: l, t0: t, gain: 0.7), WowDust(r, picture: p, home: from, light: l, t0: t + 0.02, gathering: true),
                  WowTrace(r, radius: radius, light: l, t0: t + 0.44, from: WowTrace.touch(from, on: r, radius: radius), run: 0.34, hold: 0.06, fade: 0.42, gain: 0.8)])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                NSAnimationContext.runAnimationGroup { $0.duration = 0.16; w.animator().alphaValue = 1 }
            }
        }
    }

    /// A card goes: it comes apart and streams back into the orb. `then` puts the window away. Main thread; false = not
    /// now (off, or the card can't be seen), so it goes the usual way.
    @discardableResult static func leave(_ w: NSWindow, room: NSEdgeInsets = .all(0), then: @escaping () -> Void) -> Bool {
        guard on, w.isVisible, w.alphaValue > 0.5, !locked({ calm }), let (img, r) = portrait(w, room) else { return false }
        let l = light()
        q.async {
            guard let p = WowGPU.shared.texture(img) else { DispatchQueue.main.async(execute: then); return }
            play([WowDust(r, picture: p, home: home, light: l, t0: now, budget: 90_000, quick: 0.72)])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) { then() }
        }
        return true
    }

    /// The card as it looks now (also while its window can't be seen yet), and where it is.
    private static func portrait(_ w: NSWindow, _ m: NSEdgeInsets) -> (CGImage, CGRect)? {
        guard let v = w.contentView, let H = NSScreen.screens.first?.frame.maxY else { return nil }
        v.layoutSubtreeIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return nil }
        v.cacheDisplay(in: v.bounds, to: rep)
        let k = CGFloat(rep.pixelsWide) / max(1, v.bounds.width), f = w.frame
        let r = CGRect(x: f.minX + m.left, y: H - f.maxY + m.top, width: f.width - m.left - m.right, height: f.height - m.top - m.bottom)
        guard r.width > 20, r.height > 20, let img = rep.cgImage?.cropping(to: CGRect(x: m.left * k, y: m.top * k, width: r.width * k, height: r.height * k)) else { return nil }
        return (img, r)
    }

    // MARK: finishing

    /// A job is done: the light comes home, and one wave goes down the whole screen (a gentle one after a quick job).
    /// Main thread.
    static func done(seconds: Double? = nil) {
        guard on, seconds != nil || !WowShow.shared.running else { return }      // the show has its own ending
        let t = now, seconds = seconds ?? began.map { t - $0 } ?? 10
        q.async {
            let l = light(), at = home
            let (from, still, area, notch) = locked { (spot.flatMap { t - $0.when < 8 ? $0.at : nil }, calm, displays.first { $0.id == base }?.rect ?? .zero, panel) }
            locked { spot = nil }
            var fx: [WowFX] = [WowFlare(at, light: l, t0: t + 0.2, gain: 1.4, streak: still ? 0 : 1, life: 0.62)]
            if !still, let from { fx.append(WowFlight(from, at, light: l, t0: t, time: 0.24)) }
            play(fx)
            guard !still else { return }
            wave(from: notch, area, l, at: t + 0.24, strength: seconds < 4 ? 0.5 : seconds < 12 ? 0.75 : 1)
        }
    }

    /// One wave down a display. On `q`. Not under a game, a drawing or an answer's marks, unless it brings them in (`over`).
    private static func wave(from: CGRect, _ area: CGRect, _ l: WowLight, at t: Double, strength: Float = 1, glint: Float = 0.2, over: Bool = false) {
        float()
        guard over || !under(area), let (pic, r) = picture(area), r == area else { return }
        let w = WowWave(from: from, screen: area, light: l, picture: pic, t0: max(t, now), strength: strength, glint: glint)
        play([w])
        follow(w)
    }

    /// Something of Ollie's takes the screen (a game, the welcome): it arrives on a wave.
    static func entrance(strength: Float = 0.7) {
        guard on, !locked({ calm }) else { return }
        q.async {
            let (area, notch) = locked { (displays.first { $0.id == base }?.rect ?? .zero, panel) }, l = light(), t = now
            play([WowFlare(home, light: l, t0: t, gain: 1.2, streak: 0.8, life: 0.6)])
            wave(from: notch, area, l, at: t + 0.06, strength: strength, over: true)
        }
    }

    /// Something went out into the world (a text, a post, a prompt to Claude): the light leaves the screen with it.
    static func sent() {
        guard on, !locked({ calm }) else { return }
        let t = now, l = light(), a = locked { displays.first { $0.id == base }?.rect ?? .zero }, from = locked { spot.flatMap { t - $0.when < 4 ? $0.at : nil } ?? orb }
        play([WowFlare(from, light: l, t0: t, gain: 0.9), WowFlight(from, CGPoint(x: a.maxX + 60, y: a.minY + a.height * 0.22), light: l, t0: t + 0.03, time: 0.42, bow: 0.24, gain: 1.15)])
        locked { spot = nil }
    }

    /// The light goes from the orb to a point (your pointer when you become Ollie, what an answer points at), or home.
    static func fly(to p: CGPoint? = nil, from: CGPoint? = nil) {
        guard on, !locked({ calm }) else { return }
        let l = light(), t = now, a = from ?? home, b = p ?? home
        play([WowFlight(a, b, light: l, t0: t, time: 0.3), WowFlare(b, light: l, t0: t + 0.26, gain: 1, streak: 0)])
    }

    /// "Stop": everything goes dark at once.
    static func stop() { WowShow.shared.end(); if on { clear() } }

    /// Something went wrong: the orb flares red.
    static func fail() {
        guard on else { return }
        play([WowFlare(home, light: .red, t0: now, gain: 1.3, streak: 0.5, life: 0.7)])
    }

    /// A new theme: its color goes over the whole screen.
    private static func themed() {
        guard on else { return }
        place()
        modeChanged()
        guard !locked({ calm }) else { return }
        q.async {
            let (area, notch) = locked { (displays.first { $0.id == base }?.rect ?? .zero, panel) }, l = light(), t = now
            play([WowFlare(home, light: l, t0: t, gain: 1.4, streak: 1, life: 0.6)])
            wave(from: notch, area, l, at: t + 0.05, strength: 0.8, glint: 0.6)
        }
    }

    // MARK: the brain's own steps

    /// A tool call is on its way (`AgentBridge.noteTool`, before the CLI runs it): what it's about to do, from its words.
    static func tool(_ name: String, _ input: [String: Any]) {
        guard on else { return }
        let cmd = (input["command"] as? String ?? "").lowercased(), tool = name.components(separatedBy: "__").last ?? name
        let has = { (w: [String]) in w.contains { cmd.contains($0) } }
        if ["launch_app", "bring_to_front"].contains(tool) || has(["open -a", "open http", "open \"http", "open 'http", "to activate", "activate\n", "activate\""]) {
            DispatchQueue.main.async { expected = now + 5 }
        }
        let keys = Set("\(input["keys"] ?? input["key"] ?? "")".lowercased().split { !$0.isLetter }.map(String.init))
        let quits = tool == "kill_app" || has(["to quit", "quit app", "killall", "pkill", "close window", "close every window", "close front window", "cmd+w", "cmd+q"])
            || ["hotkey", "press_key"].contains(tool) && !keys.isDisjoint(with: ["cmd", "command", "meta"]) && !keys.isDisjoint(with: ["w", "q"])
        // Which window goes isn't known yet: every one that can be seen well is a candidate.
        if quits { q.async { closing(Array(Set(windows().filter(\.normal).prefix(4).map(\.pid))), sure: false) {} } }
    }

    /// What cua_cursor_proxy.py says about the brain's own Cua calls, where it isn't just a press: a call that is starting
    /// (`typing`, `look`, `front`, `menu`) or a scroll that worked. False = the usual handling (JarvisFX.handle).
    static func handle(_ o: [String: Any]) -> Bool {
        let kind = o["kind"] as? String ?? "", label = o["label"] as? String ?? "", pid = (o["pid"] as? NSNumber).map { pid_t($0.int32Value) }
        if ["typing", "look", "front", "menu"].contains(kind) {
            guard on, let pid else { return true }
            switch kind {
            case "typing": typingSoon(pid)
            case "look": look(pid: pid)
            case "menu":
                q.async {
                    guard let b = AXQ.attr(AXUIElementCreateApplication(pid), kAXMenuBarAttribute), CFGetTypeID(b) == AXUIElementGetTypeID(),
                          let t = AXQ.children(b as! AXUIElement).first(where: { AXQ.str($0, kAXTitleAttribute) == label }) else { return }
                    menu(t, pid: pid)
                }
            default: open(pid: pid)
            }
            return true
        }
        if on, o["tool"] as? String == "invoke_menu" { return true }      // lit when the call began
        guard on, let pid, let r = label.range(of: "SCROLL ") else { return false }
        scroll(pid: pid, label[r.upperBound...].lowercased())
        return true
    }

    // MARK: by voice

    enum Said { case on, off, show }
    /// "Wow factor", "turn off wow factor", "exit wow mode", "show me everything the wow factor can do". nil = something else.
    static func spoken(_ norm: String) -> Said? {
        var w = norm.replacingOccurrences(of: "[^a-z' ]", with: " ", options: .regularExpression).split(separator: " ").map(String.init)
        // How Whisper hears it now and then: "while factor", "wow vector", "wowfactor".
        if let i = w.firstIndex(of: "wowfactor") { w.replaceSubrange(i...i, with: ["wow", "factor"]) }
        for i in w.indices.dropLast() where ["factor", "factors", "vector", "factory"].contains(w[i + 1])
            && ["wow", "wows", "wowed", "while", "well", "wall", "wild", "whoa", "woah", "how"].contains(w[i]) { w[i] = "wow"; w[i + 1] = "factor" }
        guard let i = w.firstIndex(of: "wow"), i + 1 < w.count, w[i + 1] == "factor" || w[i + 1] == "mode" else { return nil }
        w.removeSubrange(i...i + 1)
        // Asked to see it (Raul, minutes after it was built: "I wanna see. I don't wanna list."). With anything else to do
        // in the same breath ("show me what it does, like pull up X") it's the brain's.
        let more: Set<String> = ["pull", "open", "close", "type", "click", "write", "make", "create", "build", "post", "text", "send", "email", "turn", "switch", "set", "add", "change",
                                 "video", "search", "code", "setting", "settings", "off", "stop", "don't", "not", "without", "x", "safari", "chrome"]
        let see = !Set(["show", "see", "demo", "demonstrate", "showcase", "demonstration"]).isDisjoint(with: w) || w.contains("look") && w.contains("like")
            || w.first == "what" && w.count <= 6 && !Set(["do", "does"]).isDisjoint(with: w)
        if see, more.isDisjoint(with: w) { return .show }
        w.removeAll { ["the", "my", "your", "a", "please", "now", "okay", "ok", "ollie", "hey", "mode", "setting", "ollie's", "just", "can", "you", "could", "for", "me", "in", "back", "again"].contains($0) }
        let on: Set<String> = ["", "on", "turn on", "turn it on", "enable", "start", "activate", "put on", "switch on", "switch to", "go to", "go into", "enter", "use", "give", "i want", "do", "set on"]
        let off: Set<String> = ["off", "turn off", "turn it off", "disable", "stop", "exit", "leave", "end", "quit", "deactivate", "switch off", "no", "no more", "get out of", "take off", "kill", "set off", "without"]
        let s = w.joined(separator: " ")
        return on.contains(s) ? .on : off.contains(s) ? .off : nil
    }

    /// `Ollie --wow-test`: the phrases, and that the shaders build on this Mac. Nothing is drawn.
    static func selfTest() -> Bool {
        let want: [(String, Said?)] = [
            ("wow factor", .on), ("turn on wow factor", .on), ("turn on the wow factor please", .on), ("ollie wow factor on", .on),
            ("put on wow factor", .on), ("can you turn the wow factor on for me", .on), ("wow mode", .on),
            ("while factor", .on), ("wow vector", .on), ("turn on wowfactor", .on), ("enable wow factor mode", .on),
            ("wow factor off", .off), ("turn off wow factor", .off), ("turn off the wow factor now", .off), ("exit wow mode", .off),
            ("stop the wow factor", .off), ("no more wow factor", .off), ("wow vector off", .off),
            // Raul's own words, Dec 22:
            ("show me everything that the wow factor can do", .show), ("show me what the wow factor does", .show),
            ("show me like every single feature of the wow factor, like all the animations, everything, everything you can do, show me it. like every single animation feature, cool thing i can do, show me it", .show),
            ("show me what the wow factor does. like, pull up x", nil),
            ("show me the wow factor", .show), ("let me see the wow factor", .show), ("i want to see the wow factor", .show), ("demo the wow factor", .show), ("wow factor demo", .show),
            ("what does wow factor do", .show), ("what can the wow factor do", .show), ("what does the wow factor look like", .show), ("ollie, show off the wow factor", nil),
            ("show me the wow factor setting", nil), ("make a video that shows the wow factor", nil), ("show me how to turn on the wow factor", nil),
            ("wow", nil), ("wow that's cool", nil), ("what's the wow factor", nil), ("wow factor in the cost", nil),
            ("make a video with a wow factor", nil), ("turn on christmas mode", nil), ("how factories work", nil), ("play world of warcraft", nil),
            ("write a post about the wow factor", nil), ("", nil), ("does wow factor slow you down", nil),
        ]
        var bad = 0
        func word(_ s: Said?) -> String { s.map { "\($0)" } ?? "nil" }
        for (s, w) in want where spoken(s) != w { bad += 1; print("✗ \"\(s)\" → \(word(spoken(s))), wanted \(word(w))") }
        print("wow phrases: \(want.count - bad)/\(want.count)")
        WowGPU.report = { print("  \($0)") }
        let gpu = WowGPU.shared.prepare()
        print("shaders: \(gpu ? "ok" : "failed")")
        return bad == 0 && gpu
    }

    // MARK: showing itself

    /// About three seconds of it, when it's turned on. All of it is `WowShow`.
    static func demo() {
        guard on else { return }
        let t = now, l = light(.listening)
        q.async {
            guard let d = locked({ displays.first { $0.id == base } }) else { return }
            let at = home, notch = locked { panel }
            guard !locked({ calm }) else { play([WowFlare(at, light: l, t0: t, gain: 1.4)]); return }
            // Light runs round the screen, moving to a voice, rushes home, and goes out again as one wave.
            play([WowFlare(at, light: l, t0: t, gain: 1.4, streak: 1, life: 0.65)])
            pretendVoice(1.6, at: t + 0.16)
            usleep(useconds_t(max(0, t + 1.98 - now) * 1_000_000))
            wave(from: notch, d.rect, l, at: t + 2.08)
            let all = windows()
            if let w = all.first(where: { $0.normal && d.rect.intersects($0.rect) }), seen(w, in: all) > 0.6 {
                let (r, radius) = shape(w.rect), p = WowTrace.touch(at, on: r, radius: radius)
                play([WowFlight(at, p, light: l, t0: t + 2.16, time: 0.28), WowTrace(r, radius: radius, light: l, t0: t + 2.41, from: p)])
            }
        }
    }

    /// `/wow`: its state. `?on=1|0`, `?demo=1` (WowShow: everything, 24 s), or one effect by hand: `?play=open|press|type|scan|scroll|move|close|done|
    /// stop|fail|sent|think|work|speak|listen|gauge|appear|theme|entrance` with `&app=`, `&x=&y=&w=&h=`, `&dir=`, `&seconds=`.
    /// Nothing is pressed, typed, moved or closed.
    static func http(_ q: [String: String]) -> String {
        if let v = q["on"] {
            let want = !["0", "off", "false", "no"].contains(v.lowercased())
            onMain { Prefs.shared.wowFactor = want }
            return "wow factor \(want ? "on" : "off")"
        }
        guard on else { return "wow factor is off (?on=1 turns it on)" }
        if q["demo"] == "1" {
            onMain { WowShow.shared.start() }
            return "Playing on the user's screen now, \(Int(WowShow.length.rounded())) s: \(WowShow.chapters). Each one's name shows in the notch and in the iPhone app. "
                + "Say one short line like \"Watch this.\" and end your turn: no list of effects, and don't add confetti or anything else."
        }
        if q["demo"] == "0" { onMain { WowShow.shared.end() }; return "ended" }
        guard let what = q["play"] else {
            let (n, s, f) = locked { (stages.values.reduce(0) { $0 + $1.count }, stages.count, sees) }
            return "wow factor is on; \(n) effects playing on \(s) display(s); \(f ? "sees the screen" : "no Screen Recording, so no bending, reading or dust")"
                + "; \(locked { WowCanvas.pace })"
                + locked { shots.n == 0 ? "" : String(format: "; %d pictures, %.0f ms each on average, %.0f ms at most", shots.n, shots.sum / Double(shots.n) * 1000, shots.most * 1000) }
        }
        let pid = q["app"].flatMap(running), all = windows()
        let win = all.first { $0.normal && (pid == nil || $0.pid == pid) }
        func n(_ k: String) -> CGFloat? { q[k].flatMap(Double.init).map { CGFloat($0) } }
        let r = n("x").flatMap { x in n("y").map { CGRect(x: x, y: $0, width: n("w") ?? 90, height: n("h") ?? 32) } }
        let secs = Double(q["seconds"] ?? "") ?? 4
        func mode(_ s: OllieState) {
            DispatchQueue.main.async {
                pretend(s)
                DispatchQueue.main.asyncAfter(deadline: .now() + secs) { pretend(nil) }
            }
        }
        switch what {
        case "open":
            guard let w = win else { return "error: no window to open" }
            locked { opened["\(w.pid)"] = nil; traced[w.id] = nil }
            open(pid: w.pid)
        case "press":
            guard let r = r ?? win.map({ CGRect(x: $0.rect.midX - 45, y: $0.rect.midY - 16, width: 90, height: 32) }) else { return "error: give x and y" }
            press(r)
        case "type": typing(seconds: secs)
        case "scan": locked { looked = [:] }; q["app"] == "screen" ? look() : look(pid: win?.pid, rect: r)
        case "scroll": if let w = win { scroll(w.rect, q["dir"] ?? "down") }
        case "move": if let w = win { move(w.rect.offsetBy(dx: -260, dy: 60).insetBy(dx: 90, dy: 70), w.rect) }
        case "close":
            // Only its picture goes; the window itself stays where it is.
            guard let w = win else { return "error: no window" }
            Wow.q.async { if let (p, a) = picture(w.rect) { play([WowDust(a, picture: p, home: home, light: light(), t0: now)]) } }
        case "done": done(seconds: secs * 5)
        case "stop": stop()
        case "fail": fail()
        case "sent": sent()
        case "think": mode(.thinking)
        case "work": mode(.working); for i in 0..<Int(secs) { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4 + Double(i)) { step() } }
        case "speak": mode(.speaking)
        case "listen": pretendVoice(secs)
        case "gauge": gauge(Double(q["value"] ?? "") ?? MacControls.volume ?? 0.5)
        case "appear": DispatchQueue.main.async { appear() }
        case "theme": DispatchQueue.main.async { themed() }
        case "entrance": entrance()
        default: return "error: play is open, press, type, scan, scroll, move, close, done, stop, fail, sent, think, work, speak, listen, gauge, appear, theme or entrance"
        }
        return "playing \(what)"
    }

    /// Added to the brain's prompt while it's on: what Ollie draws itself should match.
    static let prompt = """
    WOW FACTOR (the user turned this on in Ollie's settings)
    Everything you do on screen is lit up for you: opening, clicking, typing, scrolling, reading, closing, cards, finishing. \
    You don't do anything for that. It changes only how things look: never take extra steps for it, say more, or work \
    slower, and every rule above still holds, SAFETY first.
    What it looks like, if they ask: the light in your orb flies to what you open and runs round its edge, hops from press \
    to press (the screen ripples), lights up what you type, reads down pages; closed windows turn to dust that streams \
    into the orb, and your cards are put together the same way; while they talk it runs round the screen's rim; the line \
    under the notch moves while you think and work and wiggles with your voice while you talk (the "wiggling Dynamic \
    Island"); a finished job sends a wave down the screen.
    Asked to see it ("show me what it can do", "all the animations", "do it again"): they want to watch, not hear a list. \
    `curl -s 'localhost:8180/wow?demo=1'` plays every effect, each one named on screen; say "Watch this." and nothing more. \
    To see it on something real, just do that thing. Never fill in with confetti or fireworks.
    What you draw yourself (/draw, games, video scenes, a drawing asked for by voice) should look stunning too. This \
    replaces "simple by default" for those: think film title or Apple keynote. One clear idea with depth, light and weight; \
    motion at 60 fps that starts fast and settles softly (canvas, WebGL or CSS transforms, requestAnimationFrame); the \
    theme's colors on black or on the live screen; real perspective, soft shadows, light that reacts. Never clutter, emoji, \
    rainbow gradients, walls of text or a loop that never ends. A drawing over the screen says its thing in a few seconds \
    and leaves; it never covers what the user is working on for long. Lists and data stay plain cards with /show: they \
    already arrive in light.
    """
}

// MARK: - Canvas

struct WowDisplay {
    var id: CGDirectDisplayID
    var rect: CGRect            // global points, top-left origin
    var scale: CGFloat
    var hdr: Bool, round: Bool
    var fps: Float
}

extension NSEdgeInsets {
    static func all(_ v: CGFloat) -> NSEdgeInsets { NSEdgeInsets(top: v, left: v, bottom: v, right: v) }
}

private extension CGSize { var spread: CGFloat { max(0, width) * max(0, height) } }

/// A clear window nothing can touch, drawn by Metal on its own thread: over a whole display, or just round the panel.
/// Its display link stops the moment there's nothing to draw.
final class WowCanvas: NSObject, CAMetalDisplayLinkDelegate {
    let rect: CGRect
    private let panel: NSPanel, layer = CAMetalLayer(), scale: CGFloat, hdr: Bool, lock: NSLock
    private var link: CAMetalDisplayLink!
    // Guarded by `lock`:
    private var fx: [WowFX] = [], resting = true, since = CACurrentMediaTime(), bright: Float = 1, up = false
    static let title = "Ollie Wow"
    /// Ollie's own windows (`Wow.float`).
    static var above: [WowCard] = []
    /// How long a frame takes to put together, for /wow.
    private static var spent = 0.0, worst = 0.0
    private(set) static var frames = 0
    static var pace: String { String(format: "%d frames, %.2f ms each on average, %.1f ms at most", frames, spent / Double(max(1, frames)) * 1000, worst * 1000) }

    /// Main thread.
    init(_ rect: CGRect, scale: CGFloat, hdr: Bool, fps: Float, level: NSWindow.Level, lock: NSLock) {
        self.rect = rect; self.scale = scale; self.hdr = hdr; self.lock = lock
        let H = NSScreen.screens.first?.frame.maxY ?? 0
        let f = NSRect(x: rect.minX, y: H - rect.maxY, width: rect.width, height: rect.height)
        panel = NSPanel(contentRect: f, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.title = Self.title
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = level
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        layer.device = WowGPU.shared.device
        layer.pixelFormat = WowGPU.format
        layer.colorspace = WowGPU.space
        layer.isOpaque = false
        layer.contentsScale = scale
        layer.drawableSize = CGSize(width: rect.width * scale, height: rect.height * scale)
        layer.wantsExtendedDynamicRangeContent = hdr
        let v = NSView(frame: NSRect(origin: .zero, size: f.size))
        v.layer = layer
        v.wantsLayer = true
        panel.contentView = v
        panel.setFrame(f, display: false)
        link = CAMetalDisplayLink(metalLayer: layer)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, fps), maximum: fps, preferred: fps)
        link.preferredFrameLatency = 1
        link.isPaused = true
        link.delegate = self
        let link = link!
        WowLoop.shared.run { link.add(to: .current, forMode: .common) }
    }

    // MARK: with the lock held

    func add(_ more: [WowFX]) {
        fx.append(contentsOf: more.filter { m in !fx.contains { $0 === m } })
        // Far too much at once (it can't happen in normal use): the oldest go.
        if fx.count > 60 { fx.removeFirst(fx.count - 60) }
        wake()
    }

    func wake() {
        guard resting else { return }
        resting = false
        let link = link!, was = up
        up = true
        if !was { DispatchQueue.main.async { [weak self] in self?.panel.orderFrontRegardless() } }
        WowLoop.shared.run { link.isPaused = false }
    }

    var count: Int { fx.filter { !$0.idle }.count }

    // MARK: main thread

    /// Seconds since it last had something to draw (0 while it does).
    var rested: Double { lock.lock(); defer { lock.unlock() }; return resting ? CACurrentMediaTime() - since : 0 }

    /// In place, ready for the next effect.
    func come() {
        lock.lock(); let was = up; up = true; if resting { since = CACurrentMediaTime() }; lock.unlock()
        if !was { panel.orderFrontRegardless() }
    }

    func away() {
        lock.lock(); let was = up; if resting { up = false }; let gone = resting; lock.unlock()
        if was, gone { panel.orderOut(nil) }
    }

    func end() {
        lock.lock(); fx = []; resting = true; up = false; lock.unlock()
        let link = link!
        WowLoop.shared.run { link.isPaused = true; link.invalidate() }
        panel.orderOut(nil)
    }

    /// How far above white this display goes right now (macOS turns it up over half a second once something asks).
    func brighten(_ id: CGDirectDisplayID) {
        guard hdr, let s = panel.screen else { return }
        let b = Float(min(2.4, max(1, s.maximumExtendedDynamicRangeColorComponentValue)))
        lock.lock(); bright = b; lock.unlock()
    }

    /// Everything on it goes dark in a blink.
    func fade() {
        lock.lock(); let old = resting ? [] : fx; lock.unlock()
        guard !old.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        CATransaction.setCompletionBlock { [self] in
            lock.lock(); fx.removeAll { f in old.contains { $0 === f } }; lock.unlock()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {      // after a clear frame has gone out
                CATransaction.begin(); CATransaction.setDisableActions(true); self.layer.opacity = 1; CATransaction.commit()
            }
        }
        layer.opacity = 0
        CATransaction.commit()
    }

    // MARK: the drawing thread

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate u: CAMetalDisplayLink.Update) {
        let began = CACurrentMediaTime(), gpu = WowGPU.shared, now = u.targetPresentationTimestamp
        guard let cb = gpu.queue.makeCommandBuffer() else { return }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = u.drawable.texture
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].storeAction = .store
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        lock.lock()
        fx.removeAll { $0.over(now) }
        let live = fx.filter { now >= $0.t0 && !$0.idle }.sorted { $0.layer < $1.layer }
        let pass = WowPass(enc: enc, gpu: gpu, view: rect, scale: scale, bright: bright, now: now, above: Self.above)
        for f in live { f.draw(pass, now - f.t0) }
        if live.isEmpty, !fx.contains(where: { now < $0.t0 }) {
            resting = true
            since = began
            link.isPaused = true
        }
        let took = CACurrentMediaTime() - began
        Self.spent += took; Self.worst = max(Self.worst, took); Self.frames += 1
        lock.unlock()
        enc.endEncoding()
        cb.present(u.drawable)
        cb.commit()
    }
}

/// The thread everything is drawn on.
private final class WowLoop {
    static let shared = WowLoop()
    private var loop: CFRunLoop!
    private init() {
        let up = DispatchSemaphore(value: 0)
        let t = Thread { [unowned self] in
            loop = CFRunLoopGetCurrent()
            RunLoop.current.add(NSMachPort(), forMode: .common)          // keeps it going with no display link on it
            up.signal()
            while true { autoreleasepool { _ = RunLoop.current.run(mode: .default, before: .distantFuture) } }
        }
        t.name = "ollie.wow"
        t.qualityOfService = .userInteractive
        t.start()
        up.wait()
    }
    func run(_ work: @escaping () -> Void) {
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(loop)
    }
}
