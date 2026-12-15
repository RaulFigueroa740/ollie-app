// Eyes: Ollie watches the camera for hand gestures and acts the instant one is recognized.
// Triple-tap Fn (or say "eyes on") to turn them on or off.
//   👍 thumbs up                    opens Chrome
//   ✊ make a fist (hold ~⅓ s)       quits every app with a window on screen (Finder is hidden)
//   ✋ open hand swiped left / right  previous / next Mac window (or desktop, in full screen)
//   ☝️ point with one finger         moves the mouse; pinch thumb to fingertip to click
//   ☝️/✋ flick up / down             next / previous on YouTube Shorts, TikTok, Reels; scrolls anywhere else
// Every gesture is its own shape, so none has to pass through another one to be made.
// Shapes are learned, not guessed: the first time, a ~25 s calibration records your own hand making each one
// (saved in gestures.json), and every frame is matched against those samples (nearest neighbours).

import AppKit
import AVFoundation
import Vision

final class Eyes: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let shared = Eyes()

    enum Pose { case none, open, fist, thumbsUp, point, pinch, other }

    /// Main queue: eyes on/off and a short status ("✋ Open hand", "Opened Chrome").
    var onStatus: ((Bool, String) -> Void)?
    /// Main queue: a gesture was acted on (for the chat).
    var onGesture: ((String, String) -> Void)?
    /// Main queue: something to say out loud (calibration steps).
    var onSay: ((String) -> Void)?

    private(set) var isOn = false              // main
    private var session: AVCaptureSession?     // q
    private let q = DispatchQueue(label: "ollie.eyes", qos: .userInteractive)
    private let work = DispatchQueue(label: "ollie.eyes.act", qos: .userInitiated)
    private let req: VNDetectHumanHandPoseRequest = {
        let r = VNDetectHumanHandPoseRequest()
        r.maximumHandCount = 1
        return r
    }()

    // Gesture state (q only)
    private var raw: [Pose] = []               // last two frames' poses
    private var pose: Pose = .none             // steady pose (two frames agree)
    private var poseSince = Date()
    private var fired: Pose = .none            // pose whose action already ran; re-arms once the pose changes
    private var cooldown = Date.distantPast    // no pose action before this
    private var handSince = Date.distantPast   // when the hand came into view
    private var trail: [(t: Date, p: CGPoint, pose: Pose)] = []   // tracked point, mirrored (your right = +x), units of frame height
    private var trailKind = 0                  // 0 palm center, 1 index fingertip
    private var lastSeen = Date.distantPast
    private var lastHand = Date()              // for the idle timeout
    private var lastSwipe: (axis: Int, dir: Int, t: Date)?
    private var flash: (text: String, until: Date)?
    private var hint = ""
    private var frames = 0, fpsStart = Date()
    private var visionMs = 0.0, camMs = 0.0, seenFrames = 0

    // Air pointer (q only)
    private var pointerOn = false
    private var lastPointer = Date.distantPast
    private var pinched = false
    private var fx = OneEuro(), fy = OneEuro()
    private var cursor: [(t: Date, p: CGPoint)] = []  // where the pointer was put, last ~0.5 s
    private var display = CGRect.zero

    // Learned shapes (q only)
    private var model: HandModel? = HandModel.load()
    private var calib: Calib?
    private struct Calib { var step = 0; var start = Date(); var got: [HandModel.Sample] = []; var count = 0; var retried = false }
    static let calibSteps: [(label: String, say: String, show: String, secs: Double)] = [
        ("open", "Open hand.", "✋  Open hand, fingers spread", 2.4),
        ("fist", "Make a fist.", "✊  Make a fist", 2.4),
        ("thumbsUp", "Thumbs up.", "👍  Thumbs up", 2.4),
        ("point", "Point one finger.", "☝️  Point with one finger", 2.4),
        ("pinch", "Pinch.", "🤏  Pinch thumb to fingertip", 2.4),
        ("other", "Now move your hand around, relaxed.", "🖐  Move your hand around, relaxed, no gesture", 4.0),
    ]

    static let idleTimeout: TimeInterval = 180

    // MARK: on / off

    func toggle() { if isOn { stop() } else { start() } }

    func start() {
        guard !isOn else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            begin()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async { ok ? self.begin() : self.denied() }
            }
        default:
            denied()
        }
    }

    func stop() {
        guard isOn else { return }
        isOn = false
        q.async {
            self.session?.stopRunning()
            self.session = nil
            self.reset()
        }
        olog("eyes: off")
        onStatus?(false, "")
    }

    private func denied() {
        olog("eyes: no camera permission")
        onStatus?(false, "")
        onGesture?("Ollie needs the camera: turn it on in Privacy settings", "video.slash")
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
    }

    private func begin() {
        guard !isOn else { return }
        isOn = true
        onStatus?(true, "Show me your hand")
        q.async {
            let s = AVCaptureSession()
            let found = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera], mediaType: .video, position: .unspecified).devices
            guard let dev = found.first ?? AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: dev), s.canAddInput(input) else {
                olog("eyes: no camera")
                DispatchQueue.main.async {
                    self.isOn = false
                    self.onStatus?(false, "")
                    self.onGesture?("No camera found", "video.slash")
                }
                return
            }
            s.beginConfiguration()
            if s.canSetSessionPreset(.vga640x480) { s.sessionPreset = .vga640x480 } else { s.sessionPreset = .medium }
            s.addInput(input)
            let out = AVCaptureVideoDataOutput()
            out.alwaysDiscardsLateVideoFrames = true
            out.setSampleBufferDelegate(self, queue: self.q)
            if s.canAddOutput(out) { s.addOutput(out) }
            if let c = out.connection(with: .video), c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = false   // raw camera view; mirrored in code so "right" is your right
            }
            s.commitConfiguration()
            self.reset()
            self.lastHand = Date()
            self.session = s
            s.startRunning()
            olog("eyes: on (\(dev.localizedName), running=\(s.isRunning)), \(self.model.map { "\($0.samples.count) learned samples" } ?? "not calibrated")")
            if self.model == nil { self.beginCalibration() }
        }
    }

    /// Main queue. Re-learn the hand shapes (turns the eyes on if needed).
    func calibrate() {
        if !isOn { start() }
        q.async { self.beginCalibration() }
    }

    private func beginCalibration() {
        calib = Calib()
        reset()
        olog("eyes: calibrating")
        announceStep(0, again: false)
    }

    private func announceStep(_ i: Int, again: Bool) {
        let st = Self.calibSteps[i]
        let spec = try? ScreenSpec(json: [
            "title": "Teach Ollie your hand",
            "subtitle": "\(i + 1) of \(Self.calibSteps.count): hold it in view and move it a little",
            "items": [st.show], "position": "center", "seconds": 0,
        ])
        DispatchQueue.main.async {
            if let spec { ScreenShow.shared.show(spec) }
            self.onSay?((again ? "I didn't see your hand. " : "") + st.say)
            if self.isOn { self.onStatus?(true, "Learning: " + st.show) }
        }
    }

    /// Runs every frame while calibrating: 1.6 s to get ready, then records each frame the hand is seen.
    private func calibTick(_ now: Date, _ feat: [Float]?) {
        guard var c = calib else { return }
        let st = Self.calibSteps[c.step]
        let t = now.timeIntervalSince(c.start)
        if t >= 1.6, t < 1.6 + st.secs, let feat {
            c.got.append(.init(label: st.label, f: feat)); c.count += 1
        }
        if t >= 1.6 + st.secs {
            if c.count < 20 && !c.retried {
                c.start = now; c.retried = true
                calib = c
                announceStep(c.step, again: true)
                return
            }
            olog("eyes: learned \(st.label) from \(c.count) frames")
            c.step += 1; c.count = 0; c.retried = false; c.start = now
            if c.step == Self.calibSteps.count {
                var m = HandModel(samples: c.got)
                m.tune()
                model = m
                calib = nil
                work.async { m.save() }
                olog("eyes: calibrated, \(m.samples.count) samples, reject > \(m.reject)")
                DispatchQueue.main.async {
                    ScreenShow.shared.clear()
                    self.onSay?("Got it. Gestures are on.")
                }
                reset()
                return
            }
            calib = c
            announceStep(c.step, again: false)
            return
        }
        calib = c
    }

    private func reset() {
        raw = []; pose = .none; trail = []; fired = .none
        handSince = .distantPast; lastSwipe = nil
        endPointer()
    }

    private func endPointer() {
        pointerOn = false; pinched = false
        fx = OneEuro(); fy = OneEuro(); cursor = []
    }

    // MARK: frames

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sb), session != nil else { return }
        let w = CGFloat(CVPixelBufferGetWidth(pb)), h = CGFloat(CVPixelBufferGetHeight(pb))
        let now = Date()
        frames += 1
        if now.timeIntervalSince(fpsStart) > 5 {
            let n = Double(max(1, frames))
            olog("eyes: \(Int(Double(frames) / now.timeIntervalSince(fpsStart))) fps, vision \(Int(visionMs / n)) ms, camera lag \(Int(camMs / n)) ms, hand in \(seenFrames) frames")
            frames = 0; fpsStart = now; visionMs = 0; camMs = 0; seenFrames = 0
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        camMs += (CMClockGetTime(CMClockGetHostTimeClock()).seconds - pts.seconds) * 1000
        let t0 = CACurrentMediaTime()
        do { try VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up, options: [:]).perform([req]) } catch { return }
        visionMs += (CACurrentMediaTime() - t0) * 1000

        // Low thresholds: a fast-moving hand is blurry, and dropping it mid-swipe loses the swipe.
        guard let obs = req.results?.first, obs.confidence > 0.3,
              let rp = try? obs.recognizedPoints(.all) else {
            if calib != nil { calibTick(now, nil); return }
            return noHand(now)
        }
        // Pixels, mirrored, y down (so distances are true and +x is your right).
        var p: [String: CGPoint] = [:]
        for (j, name) in Tracker.handJoints {
            if let v = rp[j], v.confidence > 0.25 { p[name] = CGPoint(x: (1 - v.location.x) * w, y: (1 - v.location.y) * h) }
        }
        guard p.count >= 8, let wrist = p["wrist"] else {
            if calib != nil { calibTick(now, nil); return }
            return noHand(now)
        }
        let feat = Self.features(p, wrist: wrist)
        if calib != nil { calibTick(now, feat); return }
        guard let model else { return }
        if now.timeIntervalSince(lastSeen) > 0.3 { handSince = now }
        seenFrames += 1
        lastSeen = now
        lastHand = now

        let f = feat.map { model.classify($0) } ?? .other
        raw.append(f)
        if raw.count > 2 { raw.removeFirst() }
        if raw.count == 2, raw[0] == raw[1], raw[1] != pose {
            pose = raw[1]
            poseSince = now
            if pose != fired { fired = .none }
        }

        // Air pointer: pointing with one finger turns it on; open hand, fist or thumbs up turns it off.
        switch pose {
        case .point: if !pointerOn { startPointer() }
        case .open, .fist, .thumbsUp, .none: if pointerOn { endPointer() }
        case .pinch, .other: break
        }

        // Swipes track the fingertip while pointing (a finger flick), else the palm.
        let kind = (pose == .point || pose == .pinch || f == .point) ? 1 : 0
        if kind != trailKind { trail = []; trailKind = kind }
        let palmPts = ["wrist", "indexMCP", "middleMCP", "ringMCP", "littleMCP"].compactMap { p[$0] }
        let tracked = kind == 1 ? (p["indexTip"] ?? Tracker.mean(palmPts)) : Tracker.mean(palmPts)
        trail.append((now, CGPoint(x: tracked.x / h, y: tracked.y / h), f))
        trail.removeAll { now.timeIntervalSince($0.t) > 0.3 }

        // 1) Swipes fire mid-motion, as soon as the hand has travelled far enough.
        if pose != .fist, pose != .thumbsUp, let s = swipe(now, kind: kind) {
            lastSwipe = (s.axis, s.dir, now)
            if pointerOn, let back = cursor.first(where: { now.timeIntervalSince($0.t) <= 0.35 })?.p {
                Self.moveMouse(back)   // the flick dragged the pointer along: put it back
            }
            trail = [trail.last!]
            if s.axis == 0 {
                act(now, flash: s.dir > 0 ? "Next window →" : "← Previous window", icon: "macwindow.on.rectangle") {
                    Self.switchWindow(s.dir)
                }
            } else {
                act(now, flash: s.dir > 0 ? "↑ Next" : "↓ Previous", icon: "hand.draw", chat: false) {
                    Self.flick(s.dir)
                }
            }
            return
        }

        if pointerOn {
            lastPointer = now
            pointer(p, wrist: wrist, w: w, h: h, now: now)
            return status(now)
        }

        // 2) Shapes: thumbs up and fist, each held for a moment so passing shapes don't count.
        guard pose != fired, now >= cooldown else { return status(now) }
        let held = now.timeIntervalSince(poseSince)
        if pose == .thumbsUp, held >= 0.15 {
            fired = .thumbsUp; cooldown = now.addingTimeInterval(1)
            act(now, flash: "Opening Chrome", icon: "hand.thumbsup") { DispatchQueue.main.async { Self.openChrome() } }
            return
        }
        if pose == .fist, held >= 0.3,
           poseSince.timeIntervalSince(handSince) >= 0.35,      // not a hand that came into view already closed
           now.timeIntervalSince(lastPointer) > 0.6,
           now.timeIntervalSince(lastSwipe?.t ?? .distantPast) > 0.5 {
            fired = .fist; cooldown = now.addingTimeInterval(1.5)
            act(now, flash: "Closing everything", icon: "hand.raised.slash") { DispatchQueue.main.async { Self.closeEverything() } }
            return
        }
        status(now)
    }

    private func noHand(_ now: Date) {
        if now.timeIntervalSince(lastSeen) > 0.3, pose != .none || !trail.isEmpty || pointerOn {
            raw = []; pose = .none; trail = []; fired = .none
            endPointer()
        }
        if now.timeIntervalSince(lastHand) > Self.idleTimeout {
            olog("eyes: no hand for \(Int(Self.idleTimeout)) s, turning off")
            DispatchQueue.main.async { self.stop() }
            return
        }
        status(now)
    }

    /// axis 0: sideways (open hand only), dir +1 = to your right. axis 1: up/down, dir +1 = up.
    /// Fingertip flicks must be quicker than ordinary pointing. A swipe back the other way right after
    /// one is the hand returning, not a new swipe.
    private func swipe(_ now: Date, kind: Int) -> (axis: Int, dir: Int)? {
        guard trail.count >= 3, let first = trail.first, let last = trail.last else { return nil }
        let dx = last.p.x - first.p.x, dy = last.p.y - first.p.y
        let span = last.t.timeIntervalSince(first.t)
        // Most of the motion has to be made in the gesture's shape, so moving the hand into view doesn't count.
        let share = { (ok: Set<Pose>) in Double(self.trail.filter { ok.contains($0.pose) }.count) / Double(self.trail.count) }
        var axis = -1
        if kind == 0, abs(dx) >= 0.16, abs(dx) > abs(dy) * 1.6, share([.open]) >= 0.5 { axis = 0 }
        else if kind == 1, abs(dy) >= 0.14, abs(dy) > abs(dx) * 1.6, span <= 0.25, share([.point, .pinch]) >= 0.5 { axis = 1 }
        guard axis >= 0 else { return nil }
        let dir = axis == 0 ? (dx > 0 ? 1 : -1) : (dy < 0 ? 1 : -1)
        if let s = lastSwipe, s.axis == axis {
            let since = now.timeIntervalSince(s.t)
            if s.dir != dir && since < 0.7 { trail = [trail.last!]; return nil }
            if since < 0.3 { return nil }
        }
        return (axis, dir)
    }

    // MARK: air pointer

    private func startPointer() {
        endPointer()
        pointerOn = true
        // The display the mouse is on.
        let at = CGEvent(source: nil)?.location ?? .zero
        var id: CGDirectDisplayID = CGMainDisplayID(), n: UInt32 = 0
        CGGetDisplaysWithPoint(at, 1, &id, &n)
        display = CGDisplayBounds(n > 0 ? id : CGMainDisplayID())
        olog("eyes: pointer on")
    }

    /// The fingertip steers the mouse across the middle of the camera's view. Pinching thumb to fingertip
    /// clicks where the pointer was just before the pinch began (pinching drags the fingertip a little).
    private func pointer(_ p: [String: CGPoint], wrist: CGPoint, w: CGFloat, h: CGFloat, now: Date) {
        guard let tip = p["indexTip"] else { return }
        let palm = max(1, Tracker.dist(wrist, p["middleMCP"] ?? p["indexMCP"] ?? tip))
        let pinch = p["thumbTip"].map { Tracker.dist($0, tip) / palm } ?? 9

        if !pinched, pinch < 0.3 {
            pinched = true
            let at = cursor.last(where: { now.timeIntervalSince($0.t) >= 0.12 })?.p ?? cursor.last?.p
            if let at {
                Self.moveMouse(at)
                Self.click(at)
                flash = ("Click", now.addingTimeInterval(0.6))
                olog("eyes: click at \(Int(at.x)),\(Int(at.y))")
            }
            return
        }
        if pinched {
            if pinch > 0.5 { pinched = false }
            return
        }
        guard pinch > 0.45 else { return }   // thumb closing in: hold the pointer still for the click

        let u = (tip.x / w - 0.2) / 0.6, v = (tip.y / h - 0.12) / 0.5
        let x = display.minX + min(1, max(0, u)) * display.width
        let y = display.minY + min(1, max(0, v)) * display.height
        let at = CGPoint(x: fx.filter(Double(x), now), y: fy.filter(Double(y), now))
        if let last = cursor.last?.p, hypot(at.x - last.x, at.y - last.y) < 0.6 { return }
        Self.moveMouse(at)
        cursor.append((now, at))
        cursor.removeAll { now.timeIntervalSince($0.t) > 0.5 }
    }

    // MARK: feedback

    private func act(_ now: Date, flash text: String, icon: String, chat: Bool = true, _ job: @escaping () -> Void) {
        flash = (text, now.addingTimeInterval(1.2))
        olog("eyes: \(text)")
        work.async(execute: job)
        if chat { DispatchQueue.main.async { self.onGesture?(text, icon) } }
        status(now)
    }

    private func status(_ now: Date) {
        var h: String
        if let f = flash, now < f.until { h = f.text }
        else if now.timeIntervalSince(lastSeen) > 0.3 { h = "Show me your hand" }
        else if pointerOn { h = pinched ? "🤏 Click" : "☝️ Pointing" }
        else {
            switch pose {
            case .open: h = "✋ Open hand"
            case .fist: h = "✊ Fist"
            case .thumbsUp: h = "👍"
            case .point: h = "☝️ Pointing"
            case .pinch: h = "🤏"
            case .other, .none: h = "Hand seen"
            }
        }
        guard h != hint else { return }
        hint = h
        DispatchQueue.main.async { if self.isOn { self.onStatus?(true, h) } }
    }

    // MARK: hand shape

    static let jointOrder = Tracker.handJoints.map(\.1)

    /// Every joint relative to the wrist, in palm lengths (NaN where Vision didn't see it).
    static func features(_ p: [String: CGPoint], wrist: CGPoint) -> [Float]? {
        guard let mid = p["middleMCP"] ?? p["indexMCP"] else { return nil }
        let palm = max(1, Tracker.dist(wrist, mid))
        var f = [Float](repeating: .nan, count: jointOrder.count * 2)
        for (i, n) in jointOrder.enumerated() {
            if let q = p[n] { f[2 * i] = Float((q.x - wrist.x) / palm); f[2 * i + 1] = Float((q.y - wrist.y) / palm) }
        }
        return f
    }

    /// RMS joint distance over joints both frames saw (nil if too few).
    static func distance(_ a: [Float], _ b: [Float]) -> Float? {
        var s: Float = 0, n = 0
        var i = 2
        while i < a.count {
            if !a[i].isNaN, !b[i].isNaN {
                let dx = a[i] - b[i], dy = a[i + 1] - b[i + 1]
                s += dx * dx + dy * dy; n += 1
            }
            i += 2
        }
        return n >= 12 ? (s / Float(n)).squareRoot() : nil
    }

    // MARK: actions (work queue unless noted)

    /// Main queue.
    static func openChrome() {
        let ws = NSWorkspace.shared
        guard let url = ws.urlForApplication(withBundleIdentifier: "com.google.Chrome") else {
            olog("eyes: Chrome isn't installed")
            return
        }
        // `open -a` also brings up a window if Chrome is running with none.
        let pr = Process()
        pr.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        pr.arguments = ["-a", url.path]
        try? pr.run()
    }

    /// Main queue. Quits every app that has a window on screen (they ask about unsaved work as usual). Finder is hidden.
    static func closeEverything() {
        let me = ProcessInfo.processInfo.processIdentifier
        let infos = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        var pids = Set<pid_t>()
        for w in infos where (w[kCGWindowLayer as String] as? Int) == 0 {
            if let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me { pids.insert(pid) }
        }
        var quit: [String] = []
        for app in NSWorkspace.shared.runningApplications where pids.contains(app.processIdentifier) && app.activationPolicy == .regular {
            if app.bundleIdentifier == "com.apple.finder" { app.hide(); continue }
            if app.terminate() { quit.append(app.localizedName ?? "?") }
        }
        olog("eyes: closed \(quit.joined(separator: ", "))")
    }

    static func moveMouse(_ at: CGPoint) {
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: at, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    static func click(_ at: CGPoint) {
        let src = CGEventSource(stateID: .hidSystemState)
        for t in [CGEventType.leftMouseDown, .leftMouseUp] {
            let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: at, mouseButton: .left)
            e?.setIntegerValueField(.mouseEventClickState, value: 1)
            e?.post(tap: .cghidEventTap)
        }
    }

    static func key(_ code: CGKeyCode, flags: CGEventFlags? = nil) {
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) else { continue }
            if let flags { e.flags = flags }
            e.post(tap: .cghidEventTap)
        }
    }

    private static func ax(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    private static func frame(_ el: AXUIElement) -> CGRect {
        var pt = CGPoint.zero, sz = CGSize.zero
        if let v = ax(el, kAXPositionAttribute), CFGetTypeID(v) == AXValueGetTypeID() { AXValueGetValue(v as! AXValue, .cgPoint, &pt) }
        if let v = ax(el, kAXSizeAttribute), CFGetTypeID(v) == AXValueGetTypeID() { AXValueGetValue(v as! AXValue, .cgSize, &sz) }
        return CGRect(origin: pt, size: sz)
    }

    /// Next / previous window on screen, in left-to-right order (stacked windows by app). In a full-screen
    /// app the other windows are on other desktops, so it moves a desktop over instead (⌃→ / ⌃←).
    static func switchWindow(_ dir: Int) {
        let me = ProcessInfo.processInfo.processIdentifier
        let front = NSWorkspace.shared.frontmostApplication
        if let f = front {
            let a = AXUIElementCreateApplication(f.processIdentifier)
            AXUIElementSetMessagingTimeout(a, 0.25)
            if let fw = ax(a, kAXFocusedWindowAttribute), (ax(fw as! AXUIElement, "AXFullScreen") as? Bool) == true {
                key(dir > 0 ? 124 : 123, flags: [.maskControl, .maskSecondaryFn, .maskNumericPad])
                olog("eyes: desktop \(dir > 0 ? "right" : "left")")
                return
            }
        }

        let infos = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        var pids = Set<pid_t>()
        for w in infos where (w[kCGWindowLayer as String] as? Int) == 0 {
            if let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me { pids.insert(pid) }
        }
        struct Win { let pid: pid_t; let app: AXUIElement; let el: AXUIElement; let frame: CGRect; let title: String; let name: String }
        var wins: [Win] = []
        for app in NSWorkspace.shared.runningApplications where pids.contains(app.processIdentifier) && app.activationPolicy == .regular && !app.isHidden {
            let a = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(a, 0.25)
            guard let list = ax(a, kAXWindowsAttribute) as? [AXUIElement] else { continue }
            for el in list {
                guard (ax(el, kAXSubroleAttribute) as? String) == (kAXStandardWindowSubrole as String),
                      (ax(el, kAXMinimizedAttribute) as? Bool) != true else { continue }
                let fr = frame(el)
                guard fr.width >= 120, fr.height >= 80 else { continue }
                wins.append(Win(pid: app.processIdentifier, app: a, el: el, frame: fr,
                                title: ax(el, kAXTitleAttribute) as? String ?? "", name: app.localizedName ?? "?"))
            }
        }
        guard wins.count >= 2 else {
            // Nothing else on this desktop: go to the next desktop instead.
            key(dir > 0 ? 124 : 123, flags: [.maskControl, .maskSecondaryFn, .maskNumericPad])
            olog("eyes: \(wins.count) window(s) here, desktop \(dir > 0 ? "right" : "left")")
            return
        }
        wins.sort {
            let a = (Int($0.frame.midX / 60), $0.pid, $0.title), b = (Int($1.frame.midX / 60), $1.pid, $1.title)
            return a < b
        }
        var idx: Int?
        if let f = front {
            let a = AXUIElementCreateApplication(f.processIdentifier)
            if let fw = ax(a, kAXFocusedWindowAttribute) { idx = wins.firstIndex { CFEqual($0.el, fw) } }
            if idx == nil { idx = wins.firstIndex { $0.pid == f.processIdentifier } }
        }
        let n = wins.count
        let i = idx.map { ($0 + dir + n) % n } ?? (dir > 0 ? 0 : n - 1)
        let t = wins[i]
        AXUIElementSetAttributeValue(t.el, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(t.el, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(t.app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        DispatchQueue.main.async { NSRunningApplication(processIdentifier: t.pid)?.activate() }
        olog("eyes: window → \(t.name) \"\(t.title.prefix(40))\"")
    }

    /// Flick up (+1) / down (-1). On short-video pages (YouTube Shorts, TikTok, Reels) it's ↓ / ↑ for the
    /// next / previous video; anywhere else it scrolls the window under the pointer by about a screenful.
    static func flick(_ dir: Int) {
        if let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier,
           let url = browserURL(id)?.lowercased(),
           ["youtube.com/shorts", "tiktok.com", "instagram.com/reel"].contains(where: { url.contains($0) }) {
            key(dir > 0 ? 125 : 126)
            olog("eyes: short-video \(dir > 0 ? "next" : "previous")")
            return
        }
        for _ in 0..<6 {
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                    wheel1: Int32(dir > 0 ? -90 : 90), wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
            usleep(12_000)
        }
    }

    /// The front tab's address in Safari or a Chromium browser, via AppleScript (macOS asks once).
    static func browserURL(_ bundleID: String) -> String? {
        let chromium = ["com.google.Chrome", "com.google.Chrome.canary", "com.brave.Browser",
                        "com.microsoft.edgemac", "company.thebrowser.Browser", "com.vivaldi.Vivaldi"]
        let script: String
        if chromium.contains(bundleID) { script = "tell application id \"\(bundleID)\" to get URL of active tab of front window" }
        else if bundleID == "com.apple.Safari" { script = "tell application id \"com.apple.Safari\" to get URL of current tab of front window" }
        else { return nil }
        let pr = Process(), out = Pipe()
        pr.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        pr.arguments = ["-e", script]
        pr.standardOutput = out
        pr.standardError = FileHandle.nullDevice
        guard (try? pr.run()) != nil else { return nil }
        let deadline = Date().addingTimeInterval(1)
        while pr.isRunning, Date() < deadline { usleep(10_000) }
        if pr.isRunning { pr.terminate(); return nil }
        return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The user's own hand shapes, recorded by the calibration. Classifies a frame by its 7 nearest samples.
struct HandModel: Codable {
    struct Sample: Codable { let label: String; let f: [Float] }
    var samples: [Sample]
    var reject: Float = 1

    static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ollie/gestures.json")
    }
    private static let nanSafe = JSONEncoder.NonConformingFloatEncodingStrategy.convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")

    static func load() -> HandModel? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return try? dec.decode(HandModel.self, from: d)
    }

    func save() {
        let enc = JSONEncoder()
        enc.nonConformingFloatEncodingStrategy = Self.nanSafe
        try? enc.encode(self).write(to: Self.url, options: .atomic)
    }

    /// A frame farther than this from every sample is no gesture: 3× the typical gap between a sample and its
    /// nearest same-shape neighbour.
    mutating func tune() {
        var gaps: [Float] = []
        for (i, s) in samples.enumerated() where i % 2 == 0 {
            var best = Float.greatestFiniteMagnitude
            for (j, o) in samples.enumerated() where j != i && o.label == s.label {
                if let d = Eyes.distance(s.f, o.f), d < best { best = d }
            }
            if best < .greatestFiniteMagnitude { gaps.append(best) }
        }
        gaps.sort()
        reject = max(0.3, 3 * (gaps.isEmpty ? 0.2 : gaps[gaps.count / 2]))
    }

    func classify(_ f: [Float]) -> Eyes.Pose {
        var near: [(d: Float, label: String)] = []
        for s in samples {
            guard let d = Eyes.distance(f, s.f) else { continue }
            if near.count < 7 { near.append((d, s.label)); near.sort { $0.d < $1.d } }
            else if d < near[6].d { near[6] = (d, s.label); near.sort { $0.d < $1.d } }
        }
        guard let first = near.first, first.d < reject else { return .other }
        var votes: [String: Int] = [:]
        for n in near { votes[n.label, default: 0] += 1 }
        guard let top = votes.max(by: { $0.value < $1.value }), top.value >= 4 else { return .other }
        switch top.key {
        case "open": return .open
        case "fist": return .fist
        case "thumbsUp": return .thumbsUp
        case "point": return .point
        case "pinch": return .pinch
        default: return .other
        }
    }
}

/// One Euro filter: smooth when the hand is still, quick when it moves.
struct OneEuro {
    var minCutoff = 1.5, beta = 0.02, dCutoff = 1.0
    private var x: Double?, dx = 0.0, t: Date?

    mutating func filter(_ v: Double, _ now: Date) -> Double {
        guard let px = x, let pt = t else { x = v; t = now; return v }
        let dt = max(0.001, now.timeIntervalSince(pt))
        t = now
        func alpha(_ c: Double) -> Double { let r = 2 * Double.pi * c * dt; return r / (r + 1) }
        dx += alpha(dCutoff) * ((v - px) / dt - dx)
        let nx = px + alpha(minCutoff + beta * abs(dx)) * (v - px)
        x = nx
        return nx
    }
}
