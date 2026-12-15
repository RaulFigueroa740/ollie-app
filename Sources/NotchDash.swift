import AppKit
import SwiftUI

// MARK: - Notch dash
//
// Swiping to another window or desktop: the notch panel shrinks into its orb, the orb shoots off the side of the
// screen you swiped toward, flies back in from the other side as if it crossed onto the new screen, lands in its
// spot by the notch, and the panel opens again. Fired by the Eyes window swipe and by any desktop / full-screen
// space change (trackpad swipe, ⌃← / ⌃→, Mission Control).

@_silgen_name("CGSMainConnectionID") private func _CGSMainConnectionID() -> Int32
@_silgen_name("CGSCopyManagedDisplaySpaces") private func _CGSCopyManagedDisplaySpaces(_ cid: Int32) -> Unmanaged<CFArray>?

final class NotchDashModel: ObservableObject {
    @Published var live = false
    var start = Date.distantPast
    var home = CGPoint.zero     // the notch orb, in the overlay's top-left coordinates
    var width: CGFloat = 1500
    var dir: CGFloat = 1
    var slow: Double = 1        // > 1 plays it in slow motion (GET /dash?slow=5, for checking it)

    static let out = 0.3        // home → off the edge
    static let gap = 0.06       // off screen
    static let back = 0.36      // other edge → home
    static var total: Double { out + gap + back }

    /// Where the orb is `e` seconds into the dash, or nil while it's off screen.
    func position(_ e: Double) -> CGPoint? {
        let pad: CGFloat = 90, dip: CGFloat = 70
        func bez(_ a: CGPoint, _ c: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
            let u = 1 - t
            return CGPoint(x: u * u * a.x + 2 * u * t * c.x + t * t * b.x, y: u * u * a.y + 2 * u * t * c.y + t * t * b.y)
        }
        let exitX = dir > 0 ? width + pad : -pad, entryX = dir > 0 ? -pad : width + pad
        if e <= 0 { return home }
        if e < Self.out {                       // ease in: gathers speed toward the edge
            let t = CGFloat(e / Self.out)
            let end = CGPoint(x: exitX, y: home.y + dip * 0.6)
            return bez(home, CGPoint(x: (home.x + exitX) / 2, y: home.y + dip), end, t * t * t)
        }
        let b = e - Self.out - Self.gap
        if b < 0 { return nil }
        if b < Self.back {                      // ease out: brakes into place
            let t = 1 - pow(1 - CGFloat(b / Self.back), 3)
            let from = CGPoint(x: entryX, y: home.y + dip * 0.6)
            return bez(from, CGPoint(x: (home.x + entryX) / 2, y: home.y + dip), home, t)
        }
        return home
    }
}

struct NotchDashView: View {
    @ObservedObject var m: NotchDashModel
    @EnvironmentObject var o: Ollie
    @ObservedObject private var themes = ThemeStore.shared

    var body: some View {
        if m.live {
            TimelineView(.animation) { tl in
                let e = tl.date.timeIntervalSince(m.start) / m.slow
                let pal = o.display.palette
                ZStack(alignment: .topLeading) {
                    // comet trail
                    Canvas { ctx, _ in
                        for i in stride(from: 18, through: 1, by: -1) {
                            guard let q = m.position(e - Double(i) * 0.012) else { continue }
                            let k = 1 - CGFloat(i) / 19
                            let r = 2 + 10 * k
                            ctx.fill(Path(ellipseIn: CGRect(x: q.x - r, y: q.y - r, width: r * 2, height: r * 2)),
                                     with: .color(pal[i % pal.count].opacity(0.5 * Double(k))))
                        }
                    }
                    .blur(radius: 3)

                    if let p = m.position(e) {
                        let q = m.position(e - 0.016) ?? p
                        let speed = hypot(p.x - q.x, p.y - q.y) / 0.016             // pt per second
                        let stretch = 1 + min(speed / 2600, 0.9)
                        let angle = Angle(radians: speed > 1 ? atan2(p.y - q.y, p.x - q.x) : 0)
                        // grows out of the notch orb at the start, settles back to its size at the end
                        let grow = e < 0.08 ? 0.75 + 0.25 * e / 0.08 : 1.0
                        OrbCursorHead(state: o.display, size: 20)
                            .scaleEffect(x: stretch * grow, y: grow / sqrt(stretch))
                            .rotationEffect(angle)
                            .position(p)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .allowsHitTesting(false)
        }
    }
}

final class NotchDash {
    static let shared = NotchDash()
    let model = NotchDashModel()

    /// Set by the AppDelegate: the panel and whether it's on screen.
    var panel: () -> NSPanel? = { nil }
    var isShown: () -> Bool = { false }

    private var window: NSPanel?
    private var busyUntil = Date.distantPast
    private var lastSpace: Int?
    private var watching = false
    private var gestureTap: CFMachPort?
    private var swipeFired = false              // this trackpad swipe already dashed
    private var leadAt = Date.distantPast       // a dash started with the swipe itself, ahead of the space change

    /// Follow desktop changes (trackpad swipes, ⌃← / ⌃→) so the orb dashes with them.
    func watchSpaces() {
        guard !watching else { return }
        watching = true
        lastSpace = Self.spaceIndex()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let now = Self.spaceIndex()
            defer { self.lastSpace = now }
            var d = 1
            if let a = self.lastSpace, let b = now {
                guard a != b else { return }
                d = b > a ? 1 : -1
            }
            olog("dash: desktop \(self.lastSpace.map(String.init) ?? "?") → \(now.map(String.init) ?? "?")")
            // A swipe already dashed when it started; this is just the switch landing.
            if Date().timeIntervalSince(self.leadAt) < 3 { self.leadAt = .distantPast; return }
            self.go(d)
        }
        watchSwipes()
    }

    /// Dash while a desktop switch is still sliding (Eyes' ⌃← / ⌃→): the space-change notice that follows is skipped.
    func lead(_ dir: Int) {
        if !Thread.isMainThread { DispatchQueue.main.async { self.lead(dir) }; return }
        leadAt = Date()
        go(dir)
    }

    /// Trackpad swipes between desktops come as Dock swipe gesture events (type 30, HID gesture type 23).
    /// The dash starts as soon as the fingers have moved the desktop a little, so it plays alongside the slide.
    private func watchSwipes() {
        guard gestureTap == nil else { return }
        let mask = CGEventMask((1 << 29) | (1 << 30))
        let cb: CGEventTapCallBack = { _, type, event, refcon in
            let me = Unmanaged<NotchDash>.fromOpaque(refcon!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = me.gestureTap { CGEvent.tapEnable(tap: t, enable: true) }
            } else if type.rawValue == 30 {
                me.dockGesture(event)
            }
            return Unmanaged.passUnretained(event)
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                        eventsOfInterest: mask, callback: cb,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            olog("dash: no gesture tap (needs Accessibility); desktop dashes follow the switch instead")
            return
        }
        gestureTap = t
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, t, 0), .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        olog("dash: gesture tap on")
    }

    private func dockGesture(_ e: CGEvent) {
        guard let fType = CGEventField(rawValue: 110), let fPhase = CGEventField(rawValue: 132),
              let fProg = CGEventField(rawValue: 124), let fMotion = CGEventField(rawValue: 123) else { return }
        let hid = e.getIntegerValueField(fType)
        guard hid == 23 else { return }                          // Dock swipe
        let phase = e.getIntegerValueField(fPhase)               // 1 began, 2 changed, 4 ended, 8 cancelled
        let motion = e.getIntegerValueField(fMotion)             // 1 horizontal
        let prog = e.getDoubleValueField(fProg)
        if phase == 1 { swipeFired = false; return }
        guard motion == 1, phase == 2, !swipeFired, abs(prog) > 0.04 else { return }
        swipeFired = true
        let dir = prog > 0 ? 1 : -1
        // At the first or last desktop the swipe only rubber-bands: no dash.
        if let i = Self.spaceIndex(), let n = Self.spaceCount() {
            if (dir > 0 && i >= n - 1) || (dir < 0 && i <= 0) { return }
        }
        olog("dash: swipe \(dir > 0 ? "right" : "left") (progress \(String(format: "%.2f", prog)))")
        lead(dir)
    }

    /// The panel turns into its orb, dashes off toward `dir` (+1 right, -1 left) and comes back in from the other side.
    func go(_ dir: Int, slow: Double = 1) {
        if !Thread.isMainThread { DispatchQueue.main.async { self.go(dir, slow: slow) }; return }
        let now = Date()
        guard now >= busyUntil, isShown(), let p = panel() else { return }
        let scr = p.screen ?? Notch.screen
        busyUntil = now.addingTimeInterval(NotchDashModel.total * slow + 0.55)
        model.slow = slow
        let o = Ollie.shared

        let w = overlay(on: scr)
        let f = scr.frame
        model.width = f.width
        model.home = CGPoint(x: p.frame.minX - f.minX + NotchView.orbX, y: f.maxY - p.frame.maxY + Notch.height / 2)
        model.dir = dir > 0 ? 1 : -1

        // 1) the panel folds back into the notch, leaving just the orb
        o.notchOpen = false
        withAnimation(.easeIn(duration: 0.16)) { o.revealed = false }
        model.start = now.addingTimeInterval(0.1)
        model.live = true
        w.orderFrontRegardless()

        // 2) the orb is home again: open the panel back up
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1 + NotchDashModel.total * slow) { [weak self] in
            guard let self else { return }
            self.model.live = false
            self.window?.orderOut(nil)
            guard p.isVisible, !o.revealed else { return }   // hidden (or already reopened) in the meantime
            withAnimation(.spring(response: 0.5, dampingFraction: 0.72)) { o.revealed = true }
            o.burst += 1
        }
    }

    private func overlay(on scr: NSScreen) -> NSPanel {
        let w: NSPanel
        if let x = window { w = x } else {
            w = NSPanel(contentRect: scr.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            w.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 4)   // above the notch panel
            w.backgroundColor = .clear
            w.isOpaque = false
            w.hasShadow = false
            w.ignoresMouseEvents = true
            w.hidesOnDeactivate = false
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            let host = NSHostingView(rootView: NotchDashView(m: model).environmentObject(Ollie.shared))
            host.sizingOptions = []
            w.contentView = host
            window = w
        }
        w.setFrame(scr.frame, display: false)
        return w
    }

    static func spaceCount() -> Int? {
        guard let arr = _CGSCopyManagedDisplaySpaces(_CGSMainConnectionID())?.takeRetainedValue() as? [[String: Any]] else { return nil }
        let disp = arr.first { ($0["Display Identifier"] as? String) == "Main" } ?? arr.first
        return (disp?["Spaces"] as? [[String: Any]])?.count
    }

    /// The current desktop's position among this display's desktops, left to right.
    static func spaceIndex() -> Int? {
        guard let arr = _CGSCopyManagedDisplaySpaces(_CGSMainConnectionID())?.takeRetainedValue() as? [[String: Any]] else { return nil }
        let disp = arr.first { ($0["Display Identifier"] as? String) == "Main" } ?? arr.first
        guard let d = disp,
              let cur = (d["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? Int,
              let spaces = d["Spaces"] as? [[String: Any]] else { return nil }
        return spaces.firstIndex { ($0["ManagedSpaceID"] as? Int) == cur }
    }
}
