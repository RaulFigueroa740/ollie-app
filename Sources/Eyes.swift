// Eyes: Ollie watches the camera for hand gestures and acts the instant one is recognized.
// Triple-tap Fn (or say "eyes on") to turn them on or off.
//   fist → open hand (spread it)   opens Chrome
//   open hand swiped left / right  previous / next tab in the front app (⌃⇧Tab / ⌃Tab)
//   open hand → fist (squeeze)     quits every app with a window on screen (Finder is hidden)
// Nothing waits for a hold: each fires on the frame the change is seen (two matching frames, ~70 ms).

import AppKit
import AVFoundation
import Vision

final class Eyes: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let shared = Eyes()

    enum Pose { case none, open, fist, other }

    /// Main queue: eyes on/off and a short status ("✋ open hand", "Opened Chrome").
    var onStatus: ((Bool, String) -> Void)?
    /// Main queue: a gesture was acted on (for the chat).
    var onGesture: ((String, String) -> Void)?

    private(set) var isOn = false              // main
    private var session: AVCaptureSession?     // q
    private let q = DispatchQueue(label: "ollie.eyes", qos: .userInteractive)
    private let req: VNDetectHumanHandPoseRequest = {
        let r = VNDetectHumanHandPoseRequest()
        r.maximumHandCount = 1
        return r
    }()

    // Gesture state (q only)
    private var raw: [Pose] = []               // last two frames' poses
    private var pose: Pose = .none             // steady pose (two frames agree)
    private var lastFist = Date.distantPast    // last frame the steady pose was a fist
    private var lastOpen = Date.distantPast
    private var trail: [(t: Date, p: CGPoint)] = []   // palm center, mirrored (your right = +x), units of frame height
    private var lastSeen = Date.distantPast
    private var lastHand = Date()              // for the idle timeout
    private var movingUntil = Date.distantPast // fast motion: don't read pose changes as open/close
    private var lastSwipe: (dir: Int, t: Date)?
    private var consumed: Pose = .none         // the shape an open/close left behind; changing out of it fires nothing
    private var flash: (text: String, until: Date)?
    private var hint = ""
    private var frames = 0, fpsStart = Date()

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
            olog("eyes: on (\(dev.localizedName), running=\(s.isRunning))")
        }
    }

    private func reset() {
        raw = []; pose = .none; trail = []
        lastFist = .distantPast; lastOpen = .distantPast
        lastSwipe = nil; consumed = .none
        movingUntil = .distantPast
    }

    // MARK: frames

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sb), session != nil else { return }
        let w = CGFloat(CVPixelBufferGetWidth(pb)), h = CGFloat(CVPixelBufferGetHeight(pb))
        let now = Date()
        frames += 1
        if now.timeIntervalSince(fpsStart) > 10 {
            olog("eyes: \(Int(Double(frames) / now.timeIntervalSince(fpsStart))) fps")
            frames = 0; fpsStart = now
        }
        do { try VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up, options: [:]).perform([req]) } catch { return }

        guard let obs = req.results?.first, obs.confidence > 0.4,
              let rp = try? obs.recognizedPoints(.all) else { return noHand(now) }
        // Pixels, mirrored, y down (so distances are true and +x is your right).
        var p: [String: CGPoint] = [:]
        for (j, name) in Tracker.handJoints {
            if let v = rp[j], v.confidence > 0.3 { p[name] = CGPoint(x: (1 - v.location.x) * w, y: (1 - v.location.y) * h) }
        }
        guard p.count >= 10, let wrist = p["wrist"] else { return noHand(now) }
        lastSeen = now
        lastHand = now

        let f = Self.classify(p, wrist: wrist)
        raw.append(f)
        if raw.count > 2 { raw.removeFirst() }

        // Palm center, in units of the frame's height.
        let palmPts = ["wrist", "indexMCP", "middleMCP", "ringMCP", "littleMCP"].compactMap { p[$0] }
        let c = Tracker.mean(palmPts)
        trail.append((now, CGPoint(x: c.x / h, y: c.y / h)))
        trail.removeAll { now.timeIntervalSince($0.t) > 0.35 }

        // 1) Swipe: fires mid-motion, as soon as the hand has travelled far enough sideways.
        if pose != .fist, let dir = swipe(now) {
            act(now, flash: dir > 0 ? "Next tab →" : "← Previous tab") {
                Self.switchTab(dir)
            }
            lastSwipe = (dir, now)
            trail = [trail.last!]
            return
        }

        // 2) Open / close: fires on the frame the hand's shape flips (two matching frames).
        if pose == .fist { lastFist = now } else if pose == .open { lastOpen = now }
        guard raw.count == 2, raw[0] == raw[1], raw[1] != pose else { return status(now) }
        pose = raw[1]
        if pose == .open || pose == .fist {
            // Came from the opposite shape just now (it may pass through a half-open frame or two).
            let fromOther = now.timeIntervalSince(pose == .open ? lastFist : lastOpen) < 0.6
            if fromOther && consumed == .none && now >= movingUntil {
                consumed = pose   // the shape this action leaves can't start the opposite one
                if pose == .open {
                    lastOpen = now
                    act(now, flash: "Opening Chrome") { Self.openChrome() }
                } else {
                    lastFist = now
                    act(now, flash: "Closing everything") { Self.closeEverything() }
                }
                return
            }
            if pose != consumed { consumed = .none }
        }
        status(now)
    }

    private func noHand(_ now: Date) {
        if now.timeIntervalSince(lastSeen) > 0.3, pose != .none || !trail.isEmpty {
            raw = []; pose = .none; trail = []; consumed = .none
            lastFist = .distantPast; lastOpen = .distantPast
        }
        if now.timeIntervalSince(lastHand) > Self.idleTimeout {
            olog("eyes: no hand for \(Int(Self.idleTimeout)) s, turning off")
            DispatchQueue.main.async { self.stop() }
            return
        }
        status(now)
    }

    /// Sideways travel ≥ 0.16 frame-heights within 0.35 s, mostly horizontal. A swipe back the other way
    /// right after one is the hand returning, not a new swipe.
    private func swipe(_ now: Date) -> Int? {
        guard trail.count >= 3, let first = trail.first, let last = trail.last else { return nil }
        let dx = last.p.x - first.p.x, dy = last.p.y - first.p.y
        // Recent speed: fast motion blurs the hand, so its shape isn't trusted for a moment.
        if let r = trail.last(where: { now.timeIntervalSince($0.t) >= 0.1 }) {
            let v = hypot(last.p.x - r.p.x, last.p.y - r.p.y) / CGFloat(max(0.05, now.timeIntervalSince(r.t)))
            if v > 0.9 { movingUntil = now.addingTimeInterval(0.25) }
        }
        guard abs(dx) >= 0.16, abs(dx) > abs(dy) * 1.8 else { return nil }
        let dir = dx > 0 ? 1 : -1
        if let s = lastSwipe {
            let since = now.timeIntervalSince(s.t)
            if s.dir != dir && since < 0.7 { return nil }
            if since < 0.3 { return nil }
        }
        return dir
    }

    private func act(_ now: Date, flash text: String, _ work: @escaping () -> Void) {
        flash = (text, now.addingTimeInterval(1.2))
        olog("eyes: \(text)")
        let icon = text.contains("tab") ? "hand.draw" : (text.hasPrefix("Clos") ? "hand.raised.slash" : "hand.raised")
        DispatchQueue.main.async {
            work()
            self.onGesture?(text, icon)
        }
        status(now)
    }

    private func status(_ now: Date) {
        var h: String
        if let f = flash, now < f.until { h = f.text }
        else if now.timeIntervalSince(lastSeen) > 0.3 { h = "Show me your hand" }
        else {
            switch pose {
            case .open: h = "✋ Open hand"
            case .fist: h = "✊ Fist"
            case .other, .none: h = "Hand seen"
            }
        }
        guard h != hint else { return }
        hint = h
        DispatchQueue.main.async { if self.isOn { self.onStatus?(true, h) } }
    }

    // MARK: hand shape

    /// Open: four fingers out. Fist: all four curled. Scale-free (finger reach over palm length).
    static func classify(_ p: [String: CGPoint], wrist: CGPoint) -> Pose {
        guard let mid = p["middleMCP"] ?? p["indexMCP"] else { return .other }
        let palm = max(1, Tracker.dist(wrist, mid))
        var reach: [CGFloat] = []
        for f in ["index", "middle", "ring", "little"] {
            if let tip = p[f + "Tip"] { reach.append(Tracker.dist(tip, wrist) / palm) }
        }
        guard reach.count >= 3 else { return .other }
        let up = Tracker.fingers(p).filter { $0 != "thumb" }.count
        let out = reach.filter { $0 > 1.55 }.count
        let curled = reach.filter { $0 < 1.3 }.count
        if up >= 4 || out >= 4 || (up >= 3 && out >= 3) { return .open }
        if up == 0 && curled >= reach.count - 1 { return .fist }
        return .other
    }

    // MARK: actions (main queue)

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

    /// ⌃Tab / ⌃⇧Tab to the front app (Chrome, Safari, Terminal, Finder all use it for tabs).
    static func switchTab(_ dir: Int) {
        let src = CGEventSource(stateID: .hidSystemState)
        let tab: CGKeyCode = 48
        var flags: CGEventFlags = .maskControl
        if dir < 0 { flags.insert(.maskShift) }
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: tab, keyDown: down) else { continue }
            e.flags = flags
            e.post(tap: .cghidEventTap)
        }
    }

    /// Quits every app that has a window on screen (they ask about unsaved work as usual). Finder is hidden.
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
}
