import AppKit
import SwiftUI
import ScreenCaptureKit

// MARK: - Become Ollie (your cursor is Ollie's orb; drag a box to ask about it)

/// What the overlay draws. Rects and points are global, top-left origin (Cua Driver's space).
final class BoxModel: ObservableObject {
    enum Phase { case none, dragging, thinking, answered }
    @Published var phase: Phase = .none
    @Published var box: CGRect = .zero
    @Published var answer = ""
    /// The tag by the box while Ollie works on it ("Hold Fn to ask…", "Listening…", "Looking…").
    @Published var hint = ""
}

/// "Become Ollie": the user's own cursor turns into Ollie's orb, on a full-screen overlay (one per screen)
/// that takes the mouse. Dragging a box captures that part of the screen (Ollie's own windows left out)
/// and hands it to `onBox`; `Ollie` sends it to the agent with what the user says, or asks "what's this?".
/// Esc, right-click, switching apps or saying "become me" leaves.
final class BecomeOllie {
    static let shared = BecomeOllie()
    let model = BoxModel()
    private(set) var isOn = false

    /// A box was captured: PNG data, its global top-left rect, and where the PNG was saved.
    var onBox: ((Data, CGRect, URL) -> Void)?
    /// The mode turned on or off (off: also by Esc, right-click or switching apps).
    var onChange: ((Bool) -> Void)?
    /// Something went wrong (no Screen Recording permission, capture failed): say it.
    var onError: ((String) -> Void)?

    private var windows: [NSWindow] = []
    private var prevApp: NSRunningApplication?
    private var observers: [Any] = []
    private var cursorHidden = false
    private var dragStart: CGPoint?
    private var fadeWork: DispatchWorkItem?

    static var mainHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }
    static func mouse() -> CGPoint { let m = NSEvent.mouseLocation; return CGPoint(x: m.x, y: mainHeight - m.y) }
    /// A screen's frame in global top-left coordinates.
    static func frameTL(_ s: NSScreen) -> CGRect {
        CGRect(x: s.frame.minX, y: mainHeight - s.frame.maxY, width: s.frame.width, height: s.frame.height)
    }

    static let boxDir = URL(fileURLWithPath: Variant.dataDir + "/boxes", isDirectory: true)

    func toggle() { isOn ? stop() : start() }

    private var startedAt = Date.distantPast

    func start() {
        guard !isOn else { return }
        isOn = true
        startedAt = Date()
        let front = NSWorkspace.shared.frontmostApplication
        prevApp = front?.processIdentifier == getpid() ? nil : front
        model.phase = .none
        model.hint = ""
        buildWindows()
        // The overlay has to be the key window of the active app to own the cursor and hear Esc.
        NSApp.activate(ignoringOtherApps: true)
        focusWindowUnderMouse()
        hideCursor()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.isOn else { return }
            self.focusWindowUnderMouse()
            self.hideCursor()
        }
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.isOn else { return }
                // Right after starting, this is an activation that was already on its way (the app we just
                // handed back to on a quick off/on, or the one in front catching up), not you switching apps:
                // it used to end Become Ollie 0.02 s after it began. Take the focus back instead.
                if Date().timeIntervalSince(self.startedAt) < 0.8 {
                    NSApp.activate(ignoringOtherApps: true)
                    self.focusWindowUnderMouse()
                    return
                }
                olog("become ollie: another app came forward, leaving")
                self.stop(reactivate: false)
            },
            nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.isOn else { return }
                self.buildWindows()
                self.focusWindowUnderMouse()
            },
        ]
        olog("become ollie: on")
        onChange?(true)
    }

    func stop(reactivate: Bool = true) {
        guard isOn else { return }
        isOn = false
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        if cursorHidden { NSCursor.unhide(); cursorHidden = false }
        fadeWork?.cancel()
        dragStart = nil
        model.phase = .none
        model.hint = ""
        windows.forEach { $0.orderOut(nil) }
        windows = []
        if reactivate, let prevApp, !prevApp.isTerminated { prevApp.activate() }
        prevApp = nil
        olog("become ollie: off")
        onChange?(false)
    }

    // MARK: answers (from Ollie)

    /// Ollie's reply about the current box: show it in a bubble next to the box for a while.
    func answer(_ text: String) {
        guard isOn, model.phase == .thinking else { return }
        let t = text.trimmed
        guard !t.isEmpty else { model.phase = .none; return }
        model.answer = t
        model.hint = ""
        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { model.phase = .answered }
        fadeWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.model.phase == .answered else { return }
            withAnimation(.easeOut(duration: 0.3)) { self.model.phase = .none }
        }
        fadeWork = w
        let words = Double(t.split(separator: " ").count)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(8, 4 + words * 0.45), execute: w)
    }

    /// The ask was stopped or failed: drop the box.
    func cancelThinking() {
        guard model.phase == .thinking else { return }
        model.hint = ""
        model.phase = .none
    }

    // MARK: windows

    private func buildWindows() {
        windows.forEach { $0.orderOut(nil) }
        windows = NSScreen.screens.map { screen in
            let f = screen.frame
            let w = BoxWindow(contentRect: f, styleMask: [.borderless], backing: .buffered, defer: false)
            w.title = "Ollie"
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = false
            w.ignoresMouseEvents = false
            w.acceptsMouseMovedEvents = true
            // Above the menu bar, below Ollie's notch panel (mainMenu + 3) so it stays usable.
            w.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2)
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            w.isReleasedWhenClosed = false
            let catcher = BoxCatcherView(frame: NSRect(origin: .zero, size: f.size))
            catcher.owner = self
            catcher.autoresizingMask = [.width, .height]
            let host = NSHostingView(rootView: BoxOverlayView(m: model, screen: Self.frameTL(screen)))
            host.sizingOptions = []
            host.frame = catcher.bounds
            host.autoresizingMask = [.width, .height]
            catcher.addSubview(host)
            w.contentView = catcher
            w.setFrame(f, display: false)
            w.orderFrontRegardless()
            return w
        }
    }

    private func focusWindowUnderMouse() {
        let m = Self.mouse()
        let w = windows.first { $0.screen.map { Self.frameTL($0).contains(m) } ?? false } ?? windows.first
        w?.makeKeyAndOrderFront(nil)
        if let v = w?.contentView { w?.makeFirstResponder(v) }
        windows.forEach { $0.invalidateCursorRects(for: $0.contentView!) }
    }

    private func hideCursor() {
        guard !cursorHidden else { return }
        NSCursor.hide()
        cursorHidden = true
    }

    // MARK: dragging (from BoxCatcherView)

    fileprivate func down() {
        hideCursor()
        fadeWork?.cancel()
        let p = Self.mouse()
        dragStart = p
        model.answer = ""
        model.hint = ""
        model.box = CGRect(origin: p, size: .zero)
        model.phase = .dragging
    }

    fileprivate func dragged() {
        guard let s = dragStart else { return }
        let p = Self.mouse()
        model.box = CGRect(x: min(s.x, p.x), y: min(s.y, p.y), width: abs(p.x - s.x), height: abs(p.y - s.y))
    }

    fileprivate func up() {
        guard dragStart != nil else { return }
        dragged()
        dragStart = nil
        let r = model.box
        guard r.width >= 8, r.height >= 8 else { model.phase = .none; return }   // a click, not a box
        model.phase = .thinking
        model.hint = "Looking…"
        NSSound(named: "Tink")?.play()
        capture(r)
    }

    // MARK: capture

    /// Screenshot `r` (global top-left points) on the screen holding its center, without Ollie's windows.
    private func capture(_ r: CGRect) {
        guard Tracker.hasPermission() else {
            Tracker.askPermission()
            cancelThinking()
            onError?("I need Screen Recording permission to see that.")
            return
        }
        let c = CGPoint(x: r.midX, y: r.midY)
        guard let screen = NSScreen.screens.first(where: { Self.frameTL($0).contains(c) }) ?? NSScreen.main,
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            cancelThinking(); return
        }
        let sf = Self.frameTL(screen)
        let local = r.offsetBy(dx: -sf.minX, dy: -sf.minY).intersection(CGRect(origin: .zero, size: sf.size))
        guard !local.isNull, local.width >= 4, local.height >= 4 else { cancelThinking(); return }
        // Retina detail, but no side over 1600 px (the model scales bigger images down anyway).
        let scale = screen.backingScaleFactor
        let k = min(scale, 1600 / max(local.width, local.height))
        let me = getpid()
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, err in
            guard let content, let d = content.displays.first(where: { $0.displayID == id }) else {
                DispatchQueue.main.async { self?.captureFailed(err?.localizedDescription ?? "no display") }
                return
            }
            let mine = content.applications.filter { $0.processID == me }
            let filter = SCContentFilter(display: d, excludingApplications: mine, exceptingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.sourceRect = local
            cfg.width = max(1, Int((local.width * k).rounded()))
            cfg.height = max(1, Int((local.height * k).rounded()))
            cfg.showsCursor = false
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) { img, e in
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard let img, let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) else {
                        self.captureFailed(e?.localizedDescription ?? "no image")
                        return
                    }
                    let url = Self.save(png)
                    olog("become ollie: box \(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height)) → \(img.width)x\(img.height) px")
                    guard self.isOn, self.model.phase == .thinking else { return }
                    self.onBox?(png, r, url)
                }
            }
        }
    }

    private func captureFailed(_ why: String) {
        olog("become ollie: capture failed: \(why)")
        cancelThinking()
        onError?("I couldn't capture that box.")
    }

    /// Keep the box as a file too (the agent can copy, attach or open it). Only the newest 20 are kept.
    private static func save(_ png: Data) -> URL {
        let fm = FileManager.default
        try? fm.createDirectory(at: boxDir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let url = boxDir.appendingPathComponent("box-\(f.string(from: Date())).png")
        try? png.write(to: url)
        if let old = try? fm.contentsOfDirectory(at: boxDir, includingPropertiesForKeys: nil)
            .filter({ $0.pathExtension == "png" }).sorted(by: { $0.lastPathComponent > $1.lastPathComponent }), old.count > 20 {
            old.dropFirst(20).forEach { try? fm.removeItem(at: $0) }
        }
        return url
    }
}

/// The overlay window: borderless, but it can be key (for the cursor and Esc).
final class BoxWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Takes every mouse event on the overlay (the SwiftUI drawing on top never sees them).
final class BoxCatcherView: NSView {
    weak var owner: BecomeOllie?
    static let blank = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func resetCursorRects() { addCursorRect(bounds, cursor: Self.blank) }
    override func mouseDown(with e: NSEvent) { owner?.down() }
    override func mouseDragged(with e: NSEvent) { owner?.dragged() }
    override func mouseUp(with e: NSEvent) { owner?.up() }
    override func rightMouseDown(with e: NSEvent) { owner?.stop() }
    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53 { owner?.stop() } else { super.keyDown(with: e) }   // Esc
    }
}

/// One screen's overlay: a faint dim, the box (marching ants while dragging, glowing while Ollie looks),
/// Ollie's answer in a bubble by the box, a hint pill, and the orb where the mouse is.
struct BoxOverlayView: View {
    @ObservedObject var m: BoxModel
    let screen: CGRect   // this screen, global top-left
    @ObservedObject private var themes = ThemeStore.shared

    var body: some View {
        TimelineView(.animation) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            let mouse = BecomeOllie.mouse()
            let p = CGPoint(x: mouse.x - screen.minX, y: mouse.y - screen.minY)
            let box = m.box.offsetBy(dx: -screen.minX, dy: -screen.minY)
            let showBox = m.phase != .none && box.width > 0.5 && box.height > 0.5
            let accent = themes.theme.accentColor
            let pal = OllieState.thinking.palette
            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in
                    // Dim the screen a touch (more while boxing), with the box cut out.
                    var dim = Path(CGRect(origin: .zero, size: size))
                    if showBox { dim.addPath(Path(roundedRect: box, cornerRadius: 6)) }
                    ctx.fill(dim, with: .color(.black.opacity(showBox ? 0.25 : 0.08)), style: FillStyle(eoFill: true))
                    guard showBox else { return }
                    let edge = Path(roundedRect: box, cornerRadius: 6)
                    switch m.phase {
                    case .dragging:
                        ctx.stroke(edge, with: .color(.black.opacity(0.35)), lineWidth: 1.5)
                        ctx.stroke(edge, with: .color(.white), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4], dashPhase: CGFloat(-t * 30)))
                    case .thinking:
                        let pulse = 0.55 + 0.45 * sin(t * 5)
                        let g = Gradient(colors: pal + [pal[0]])
                        let shade = GraphicsContext.Shading.conicGradient(g, center: CGPoint(x: box.midX, y: box.midY), angle: .radians(t * 2.5))
                        var glow = ctx
                        glow.addFilter(.blur(radius: 6))
                        glow.stroke(edge, with: shade, lineWidth: 6 * pulse)
                        ctx.stroke(edge, with: shade, lineWidth: 2.5)
                    case .answered:
                        ctx.stroke(edge, with: .color(accent.opacity(0.9)), lineWidth: 2)
                    case .none:
                        break
                    }
                }

                if showBox, m.phase == .dragging {
                    Text("\(Int(m.box.width)) × \(Int(m.box.height))")
                        .font(.system(size: 10, weight: .medium, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Capsule().fill(.black.opacity(0.6)))
                        .fixedSize()
                        .position(x: p.x + 36, y: p.y + 38)
                }

                if showBox, m.phase == .thinking, !m.hint.isEmpty {
                    HStack(spacing: 6) {
                        OrbView(state: .thinking, level: 0, size: 16, mini: true)
                        Text(m.hint)
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                    }
                    .padding(.leading, 4).padding(.trailing, 9).padding(.vertical, 4)
                    .background(Capsule().fill(.black.opacity(0.7)))
                    .overlay(Capsule().strokeBorder(accent.opacity(0.5), lineWidth: 0.6))
                    .fixedSize()
                    .position(x: max(70, box.minX + 60), y: box.minY > 30 ? box.minY - 16 : box.maxY + 16)
                }

                if showBox, m.phase == .answered { bubble(box: box, size: screen.size, accent: accent) }

                hintPill(accent: accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 28)

                // Your cursor, as Ollie: the orb sits on the hotspot, with a crisp dot for aiming.
                if screen.size.width > 0, CGRect(origin: .zero, size: screen.size).insetBy(dx: -40, dy: -40).contains(p) {
                    OrbCursorHead(state: m.phase == .thinking ? .thinking : .working, size: 20)
                        .position(p)
                    Circle().fill(.white).frame(width: 4, height: 4)
                        .overlay(Circle().stroke(.black.opacity(0.4), lineWidth: 0.5))
                        .position(p)
                    OllieTag().position(x: p.x + 30, y: p.y + 20)
                }
            }
            .frame(width: screen.width, height: screen.height)
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder private func bubble(box: CGRect, size: CGSize, accent: Color) -> some View {
        let below = box.maxY + 150 < size.height || box.minY < 150
        let x = min(max(10, box.minX), size.width - 370)
        HStack(alignment: .top, spacing: 8) {
            OrbView(state: .idle, level: 0, size: 16, mini: true).padding(.top, 1)
            Text(m.answer)
                .font(.system(size: 14, weight: .medium, design: .rounded))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background {
            if themes.theme.glass { GlassSurface(shape: RoundedRectangle(cornerRadius: 14, style: .continuous), tint: 0.35) }
            else { RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.black.opacity(0.8)) }
        }
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(accent.opacity(0.55), lineWidth: 0.8))
        .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
        .frame(maxWidth: 360, alignment: .leading)
        .frame(width: size.width, height: below ? max(0, size.height - box.maxY - 10) : max(0, box.minY - 10),
               alignment: below ? .topLeading : .bottomLeading)
        .offset(x: x, y: below ? box.maxY + 10 : 0)
        .transition(.opacity.combined(with: .scale(scale: 0.95, anchor: below ? .top : .bottom)))
    }

    private func hintPill(accent: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "viewfinder").foregroundStyle(accent)
            Text("You're Ollie · drag a box to ask · hold \(TalkKey.current.name) to say what · double-tap \(TalkKey.current.name) or esc to leave")
                .foregroundStyle(.white.opacity(0.9))
        }
        .font(.system(size: 12, weight: .medium, design: .rounded))
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background(Capsule().fill(.black.opacity(0.65)))
        .overlay(Capsule().strokeBorder(accent.opacity(0.4), lineWidth: 0.6))
        .fixedSize()
        .opacity(m.phase == .dragging ? 0 : 1)
    }
}
