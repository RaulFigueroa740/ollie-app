// Eyes: Ollie watches the camera for hand gestures. Triple-tap Fn (or say "eyes on") to turn them on or off.
//   🤌 → 🖐  fingertips together, then throw it at the screen   opens Google Chrome
//   ✋ ↔︎   open hand: hold still, swipe sideways, stop          next / previous Mac window (or desktop, in full screen)
//   ✋/☝️ ↕︎  hold still, swipe (or flick a finger) up / down      next / previous on Shorts, TikTok, Reels; scrolls elsewhere
//   🤏       pinch and let go                                    YouTube's comments, open / closed
//   🤏 ↕︎    pinch, hold, move up / down                         volume
//   🤘       rock on, held a moment                              play / pause
//   ✊       a clear fist, close to the camera, held still ~1 s  quits every app with a window on screen (Finder is hidden)
//   🫰       snap your fingers                                   turns the eyes off
//   ☝️👁     point sideways at your eye, snap the finger up      next post on X (next video on Shorts/TikTok/Reels)
// X mode ("x mode", menu, /eyes?x=1): eyes on with the eye flick as the only gesture (no onboarding needed).
// This file is the camera, the onboarding's plumbing and what each gesture does. Recognizing them is in Gestures.swift
// (`GestureEngine`), learned from the user's own hand by a ~2 min onboarding (`GestureTrainer` → `GestureFit`):
// every shape, then real swipes, throws and snaps, then ten seconds of just moving around so it knows what to ignore.
// Saved in gestures.json; the raw recording is kept in gestures-recording.json so `Ollie --eyes-fit` can re-learn from it.

import AppKit
import AVFoundation
import Vision

final class Eyes: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let shared = Eyes()

    /// Main queue: eyes on/off and a short status ("✋ Open hand", "Opening Google").
    var onStatus: ((Bool, String) -> Void)?
    /// Main queue: a gesture was acted on (for the chat).
    var onGesture: ((String, String) -> Void)?
    /// Main queue: something to say out loud (onboarding steps).
    var onSay: ((String) -> Void)?

    private(set) var isOn = false              // main
    private(set) var xMode = false             // main: only the eye flick
    private var session: AVCaptureSession?     // q
    private let q = DispatchQueue(label: "ollie.eyes", qos: .userInteractive)
    private let work = DispatchQueue(label: "ollie.eyes.act", qos: .userInitiated)
    private let req: VNDetectHumanHandPoseRequest = {
        let r = VNDetectHumanHandPoseRequest()
        r.maximumHandCount = 2
        return r
    }()
    /// Where the face is, for the eye flick (it starts with the fingertip by the eye). A few ms a frame.
    private let faceReq = VNDetectFaceRectanglesRequest()

    // q only
    private var engine: GestureEngine? = HandModel.load().map(Eyes.makeEngine)
    private var onlyX = false                  // X mode, on q
    private var blankEngine = false            // the engine is X mode's, with no learned hand (none was taught yet)
    private var trainer: GestureTrainer?
    private var studying = false
    private var practiceUntil = 0.0            // until then gestures are only named, not run
    private var aspect: CGFloat = 4.0 / 3.0
    private var followed: (t: Double, wrist: CGPoint)?   // the hand being followed when two are in view
    private var lastHand = Date()              // for the idle timeout
    private var flash: (text: String, until: Double)?
    private var hint = ""
    private var frames = 0, fpsStart = Date()
    private var visionMs = 0.0, camMs = 0.0, seenFrames = 0

    static let idleTimeout: TimeInterval = 180
    static let xIdleTimeout: TimeInterval = 600   // X mode: reading a long post with the hand down is normal

    /// What each gesture does, for the "eyes on" line, the card after onboarding and `/eyes`.
    static let guide = [
        "🤌 → 🖐  Fingertips together, then throw it at the screen: opens Google Chrome",
        "✋ ↔︎  Hold still, swipe sideways, stop: next / previous window",
        "✋ ↕︎  Hold still, swipe up or down, stop: scroll, or the next Short",
        "🤏  Pinch and let go: YouTube comments",
        "🤏 ↕︎  Pinch, hold and move up or down: volume",
        "🤘  Rock on: play / pause",
        "✊  Close-up fist, held a second: closes everything",
        "🫰  Snap: eyes off",
        "☝️👁  Point at your eye, flick the finger up: next post on X",
    ]

    private static func makeEngine(_ m: HandModel) -> GestureEngine {
        let e = GestureEngine(model: m)
        e.log = { olog("eyes: " + $0) }
        return e
    }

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

    /// Main queue. X mode on (turns the eyes on if needed) or back to every gesture.
    func setXMode(_ on: Bool) {
        xMode = on
        q.async { self.onlyX = on; self.applyMode() }
        if on, !isOn { start() }
        olog("eyes: x mode \(on ? "on" : "off")")
    }

    /// q. Points the engine at X mode or at every gesture. X mode needs no learned hand; leaving it brings the learned
    /// one back (or starts the onboarding if there's none and the camera is on).
    private func applyMode() {
        if onlyX {
            if trainer != nil {   // X mode doesn't need the onboarding: stop it
                trainer = nil
                DispatchQueue.main.async { EyesCoach.shared.hide() }
            }
            if engine == nil, !studying {
                engine = Self.makeEngine(HandModel(samples: []))
                engine?.aspect = aspect
                blankEngine = true
            }
        } else if blankEngine {
            engine = HandModel.load().map(Self.makeEngine)
            engine?.aspect = aspect
            blankEngine = false
            if engine == nil, session != nil, trainer == nil, !studying { beginOnboarding() }
        }
        engine?.onlyEyeFlick = onlyX
        engine?.reset()
    }

    func stop() {
        guard isOn else { return }
        isOn = false
        xMode = false
        q.async {
            self.session?.stopRunning()
            self.session = nil
            self.trainer = nil
            self.practiceUntil = 0
            self.onlyX = false
            self.applyMode()
        }
        EyesCoach.shared.hide()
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
            self.engine?.reset()
            self.followed = nil
            self.lastHand = Date()
            self.session = s
            s.startRunning()
            olog("eyes: on (\(dev.localizedName), running=\(s.isRunning)), \(self.engine.map { "\($0.model.samples.count) learned samples" } ?? "not taught yet")")
            if !self.onlyX, self.engine == nil, self.trainer == nil, !self.studying { self.beginOnboarding() }
        }
    }

    // MARK: onboarding

    /// Main queue. Learn the user's hands again from scratch (turns the eyes on if needed).
    func calibrate() {
        if !isOn { start() }
        q.async { if !self.studying { self.beginOnboarding() } }
    }

    /// Main queue. For `seconds`, gestures are only named in the notch line, nothing is run.
    func practice(_ seconds: Double = 30) {
        if !isOn { start() }
        q.async {
            guard self.engine != nil else { return }   // not taught yet: the onboarding is starting instead
            self.practiceUntil = CACurrentMediaTime() + seconds
            olog("eyes: practice for \(Int(seconds)) s")
            DispatchQueue.main.async { self.onSay?("Practice. Try your gestures. Nothing will really happen for \(Int(seconds)) seconds.") }
        }
    }

    private func beginOnboarding() {
        let tr = GestureTrainer(aspect: Double(aspect))
        tr.log = { olog("eyes: " + $0) }
        tr.onSay = { text in DispatchQueue.main.async { self.onSay?(text) } }
        tr.onRep = { DispatchQueue.main.async { Self.tick() } }
        tr.onView = { v in
            DispatchQueue.main.async {
                guard self.isOn else { return }
                EyesCoach.shared.update(v)
                self.onStatus?(true, (v.phase == .recording ? "● " : "Learning: ") + v.show)
            }
        }
        tr.onFinish = { [weak self] rec in self?.study(rec) }
        trainer = tr
        practiceUntil = 0
        olog("eyes: onboarding")
        DispatchQueue.main.async { if self.isOn { ScreenShow.shared.clear(); EyesCoach.shared.show() } }
    }

    /// q. The onboarding is recorded: learn from it (a second or two), then gestures are on.
    private func study(_ rec: HandRecording) {
        trainer = nil
        studying = true
        work.async {
            rec.save()
            let t0 = Date()
            let (m, rep) = GestureFit.fit(rec, reps: GestureTrainer.reps) { olog("eyes: " + $0) }
            let usable = m.has("open") && m.samples.count >= 60
            if usable { m.save() }
            olog("eyes: studied \(rec.steps.reduce(0) { $0 + $1.frames.count }) frames in \(String(format: "%.1f", Date().timeIntervalSince(t0))) s, \(m.samples.count) samples\(usable ? "" : ", not enough to use")")
            self.q.async {
                self.studying = false
                if usable {
                    self.engine = Self.makeEngine(m); self.engine?.aspect = self.aspect
                    self.engine?.onlyEyeFlick = self.onlyX; self.blankEngine = false
                }
                DispatchQueue.main.async {
                    EyesCoach.shared.hide()
                    guard self.isOn else { return }
                    guard usable else {
                        self.onSay?("I couldn't see your hand well enough. Say redo gestures to try again.")
                        return
                    }
                    if let spec = try? ScreenSpec(json: ["title": "Your gestures", "subtitle": rep.lines.first ?? "",
                                                          "items": Self.guide + rep.lines.dropFirst(), "position": "center", "seconds": 16]) {
                        ScreenShow.shared.show(spec)
                    }
                    self.onSay?(rep.spoken)
                }
            }
        }
    }

    // MARK: frames

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sb), session != nil else { return }
        let w = CGFloat(CVPixelBufferGetWidth(pb)), h = CGFloat(CVPixelBufferGetHeight(pb))
        aspect = w / max(1, h)
        let now = Date()
        frames += 1
        if now.timeIntervalSince(fpsStart) > 5 {
            let n = Double(max(1, frames))
            olog("eyes: \(Int(Double(frames) / now.timeIntervalSince(fpsStart))) fps, vision \(Int(visionMs / n)) ms, camera lag \(Int(camMs / n)) ms, hand in \(seenFrames) frames")
            frames = 0; fpsStart = now; visionMs = 0; camMs = 0; seenFrames = 0
        }
        let t = CMSampleBufferGetPresentationTimeStamp(sb).seconds
        camMs += (CMClockGetTime(CMClockGetHostTimeClock()).seconds - t) * 1000
        let t0 = CACurrentMediaTime()
        let wantFace = trainer == nil
        do { try VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up, options: [:]).perform(wantFace ? [req, faceReq] : [req]) } catch { return }
        visionMs += (CACurrentMediaTime() - t0) * 1000

        let hands = Self.hands(req.results ?? [], aspect: aspect)
        // Two hands in view: stay with the one being followed, else take the bigger (nearer) one.
        var pick = hands.max { $0.size < $1.size }
        if let f = followed, t - f.t < 0.5,
           let near = hands.min(by: { Tracker.dist($0.wrist, f.wrist) < Tracker.dist($1.wrist, f.wrist) }),
           Tracker.dist(near.wrist, f.wrist) < 0.3 { pick = near }
        if let pick { followed = (t, pick.wrist) }
        var frame = pick.map { HandFrame(t: t, j: $0.j, wristGuessed: $0.guessed ? true : nil) } ?? .none(t)
        if wantFace { frame.face = Self.face(faceReq.results ?? [], aspect: aspect) }

        if let tr = trainer {
            if frame.wristGuessed == true { frame = .none(t) }   // the onboarding learns from whole hands only
            EyesCoach.shared.hand(frame, aspect: aspect)
            tr.feed(frame)
            return
        }
        guard !studying, let engine else { return }
        engine.aspect = aspect
        if frame.seen { seenFrames += 1; lastHand = now }
        else if now.timeIntervalSince(lastHand) > (onlyX ? Self.xIdleTimeout : Self.idleTimeout) {
            olog("eyes: no hand for \(Int(onlyX ? Self.xIdleTimeout : Self.idleTimeout)) s, turning off")
            DispatchQueue.main.async { self.stop() }
            return
        }
        for e in engine.feed(frame) { run(e, t) }
        status(t)
    }

    /// Vision's hands → joints in frame heights, mirrored, y down (so distances are true and +x is your right).
    /// Low thresholds: a fast-moving hand is blurry, and dropping it mid-swipe loses the swipe. Shared with `--eyes-video`.
    /// A hand whose wrist is out of the picture (Vision still guesses where) is kept, marked `guessed`, when most of it is
    /// clear: the eye flick only needs the index finger, and its hand often sits low at the edge.
    static func hands(_ found: [VNHumanHandPoseObservation], aspect: CGFloat) -> [(j: [Float], wrist: CGPoint, size: CGFloat, guessed: Bool)] {
        var hands: [(j: [Float], wrist: CGPoint, size: CGFloat, guessed: Bool)] = []
        for obs in found where obs.confidence > 0.3 {
            guard let rp = try? obs.recognizedPoints(.all) else { continue }
            var j = [Float](repeating: -9, count: HJ.count * 2)
            var n = 0
            for (i, joint) in Tracker.handJoints.enumerated() {
                if let v = rp[joint.0], v.confidence > 0.25 {
                    j[2 * i] = Float((1 - v.location.x) * aspect); j[2 * i + 1] = Float(1 - v.location.y)
                    n += 1
                }
            }
            var guessed = false
            if j[0] <= -8, n >= 10, let w = rp[.wrist] {
                j[0] = Float((1 - w.location.x) * aspect); j[1] = Float(1 - w.location.y)
                guessed = true
            }
            guard n >= 8, j[0] > -8 else { continue }
            let wrist = CGPoint(x: CGFloat(j[0]), y: CGFloat(j[1]))
            let k = j[2 * HJ.middleMCP] > -8 ? HJ.middleMCP : HJ.indexMCP
            let size = j[2 * k] > -8 ? hypot(CGFloat(j[2 * k]) - wrist.x, CGFloat(j[2 * k + 1]) - wrist.y) : 0
            hands.append((j, wrist, size, guessed))
        }
        return hands
    }

    /// The biggest face, as x, y, w, h in the same (mirrored) frame units, or nil.
    static func face(_ found: [VNFaceObservation], aspect: CGFloat) -> [Float]? {
        guard let b = found.max(by: { $0.boundingBox.width < $1.boundingBox.width })?.boundingBox else { return nil }
        return [Float((1 - b.maxX) * aspect), Float(1 - b.maxY), Float(b.width * aspect), Float(b.height)]
    }

    /// q. A gesture was made: do its thing (or, in practice, just name it).
    private func run(_ e: GestureEngine.Event, _ t: Double) {
        let practice = t < practiceUntil
        if onlyX, e.kind != .eyeFlick { return }   // X mode: nothing else does anything
        switch e.kind {
        case .snap:
            if practice { act(t, flash: "🫰 Snap: eyes off", icon: "hand.raised.fingers.spread") {}; return }
            olog("eyes: snap, turning off")
            DispatchQueue.main.async {
                self.onGesture?("Snap: eyes off", "hand.raised.fingers.spread")
                self.stop()
            }
        case .swipeRight: act(t, flash: "Next window →", icon: "macwindow.on.rectangle") { Self.switchWindow(1) }
        case .swipeLeft: act(t, flash: "← Previous window", icon: "macwindow.on.rectangle") { Self.switchWindow(-1) }
        case .swipeUp: act(t, flash: "↑ Next", icon: "hand.draw", chat: false) { Self.flick(1) }
        case .swipeDown: act(t, flash: "↓ Previous", icon: "hand.draw", chat: false) { Self.flick(-1) }
        case .throwOpen: act(t, flash: "Opening Google", icon: "globe") { DispatchQueue.main.async { Self.openChrome() } }
        case .closeAll: act(t, flash: "Closing everything", icon: "hand.raised.slash") { DispatchQueue.main.async { Self.closeEverything() } }
        case .pinchTap: act(t, flash: "🤏 Comments", icon: "text.bubble", chat: false) { Self.toggleComments() }
        case .playPause: act(t, flash: "⏯ Play / pause", icon: "playpause", chat: false) { Self.mediaKey(16) }
        case .eyeFlick: act(t, flash: "☝️ Next post", icon: "hand.point.up", chat: false) { Self.nextPost() }
        case .volumeUp, .volumeDown:
            if !practice { let up = e.kind == .volumeUp; work.async { Self.mediaKey(up ? 0 : 1) } }
        }
    }

    // MARK: feedback

    private static let tickSound: NSSound? = {
        let s = NSSound(named: "Pop")
        s?.volume = 0.3
        return s
    }()

    /// Main queue. The soft "saw that" pop when a gesture lands.
    static func tick() {
        guard !Ollie.shared.muted else { return }
        if Prefs.shared.gesturePop {
            tickSound?.stop()
            tickSound?.play()
        }
    }

    private func act(_ t: Double, flash text: String, icon: String, chat: Bool = true, _ job: @escaping () -> Void) {
        let practice = t < practiceUntil
        flash = (text, t + 1.2)
        olog("eyes: \(text)\(practice ? " (practice)" : "")")
        if !practice { work.async(execute: job) }
        DispatchQueue.main.async {
            Self.tick()
            if chat, !practice { self.onGesture?(text, icon) }
        }
    }

    private func status(_ t: Double) {
        var h = engine?.hint ?? ""
        if let f = flash, t < f.until { h = f.text }
        if t < practiceUntil { h = "Practice · " + h }
        if onlyX { h = "𝕏 " + h }
        guard h != hint else { return }
        hint = h
        DispatchQueue.main.async { if self.isOn { self.onStatus?(true, h) } }
    }

    // MARK: actions (work queue unless noted)

    /// Main queue.
    static func openChrome() {
        let ws = NSWorkspace.shared
        guard let url = ws.urlForApplication(withBundleIdentifier: "com.google.Chrome") else {
            olog("eyes: Chrome isn't installed")
            return
        }
        Wow.open("Google Chrome")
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
        Wow.closing(Array(pids)) {
            var quit: [String] = []
            for app in NSWorkspace.shared.runningApplications where pids.contains(app.processIdentifier) && app.activationPolicy == .regular {
                if app.bundleIdentifier == "com.apple.finder" { app.hide(); continue }
                if app.terminate() { quit.append(app.localizedName ?? "?") }
            }
            olog("eyes: closed \(quit.joined(separator: ", "))")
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
                NotchDash.shared.lead(dir)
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
            NotchDash.shared.lead(dir)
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
        NotchDash.shared.go(dir)   // the notch panel tucks away and reappears with the switch
        Wow.open(pid: t.pid)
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

    private static var toldAboutX = false

    /// Eye flick: the next post on X (its own j shortcut: the next post, scrolled to the top), or the next video on
    /// Shorts / TikTok / Reels. If a text box on X has the keyboard, j would be typed into it, so it scrolls instead.
    /// Anywhere else it does nothing (said once in the chat).
    static func nextPost() {
        guard let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier,
              let raw = browserURL(id) else { return notOnX(nil) }
        let url = raw.lowercased()
        let host = URL(string: raw)?.host?.lowercased() ?? ""
        if ["x.com", "twitter.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            if typing(in: app.processIdentifier) {
                for _ in 0..<6 {
                    CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -90, wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
                    usleep(12_000)
                }
                olog("eyes: X next post (scrolled: a text box has the keyboard)")
            } else {
                key(38)   // j
                olog("eyes: X next post")
            }
            return
        }
        if ["youtube.com/shorts", "tiktok.com", "instagram.com/reel"].contains(where: { url.contains($0) }) {
            key(125)
            olog("eyes: eye flick → next video")
            return
        }
        notOnX(host)
    }

    private static func notOnX(_ host: String?) {
        olog("eyes: eye flick, but X isn't the front tab (\(host ?? "no browser"))")
        guard !toldAboutX else { return }
        toldAboutX = true
        DispatchQueue.main.async { Eyes.shared.onGesture?("☝️ The eye flick scrolls X: open x.com in Safari or Chrome", "hand.point.up") }
    }

    /// Is a text field or text box focused in that app (a web page's too)?
    private static func typing(in pid: pid_t) -> Bool {
        let a = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(a, 0.2)
        guard let f = ax(a, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() else { return false }
        let el = f as! AXUIElement
        let role = ax(el, kAXRoleAttribute) as? String ?? ""
        if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) { return true }
        return (ax(el, "AXEditableAncestor") != nil)
    }

    /// Pinch: opens or closes the comments on YouTube. On Shorts it presses the video's comments button (or the open
    /// panel's close button); on a watch page it scrolls down to the comments, or back up to the video.
    static let commentsJS = """
    (() => {
      const vis = e => { if (!e) return false; const r = e.getBoundingClientRect();
        return r.width > 0 && r.height > 0 && r.bottom > 0 && r.top < innerHeight && r.right > 0 && r.left < innerWidth; };
      if (location.pathname.startsWith('/shorts')) {
        const panel = [...document.querySelectorAll('ytd-engagement-panel-section-list-renderer')]
          .find(p => p.getAttribute('visibility') === 'ENGAGEMENT_PANEL_VISIBILITY_EXPANDED' && vis(p));
        if (panel) {
          const x = panel.querySelector('#visibility-button button, button[aria-label="Close"], button[aria-label="close"]');
          if (x) { x.click(); return 'closed'; }
        }
        const cx = innerWidth / 2, cy = innerHeight / 2;
        const bs = [...document.querySelectorAll('button, [role="button"]')]
          .filter(b => /comment/i.test(b.getAttribute('aria-label') || '') && vis(b) && !b.closest('ytd-engagement-panel-section-list-renderer'));
        const d = b => { const r = b.getBoundingClientRect(); return Math.hypot(r.x - cx, r.y - cy); };
        bs.sort((a, b) => d(a) - d(b));
        if (bs[0]) { bs[0].click(); return panel ? 'closed' : 'opened'; }
        return 'none';
      }
      const c = document.querySelector('ytd-comments#comments') || document.querySelector('#comments');
      if (!c) return 'none';
      if (c.getBoundingClientRect().top < innerHeight * 0.6) { scrollTo({ top: 0, behavior: 'smooth' }); return 'closed'; }
      c.scrollIntoView({ behavior: 'smooth', block: 'start' });
      return 'opened';
    })()
    """

    static func toggleComments() {
        guard let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier,
              let url = browserURL(id)?.lowercased(), url.contains("youtube.com") else {
            olog("eyes: pinch, but YouTube isn't the front tab")
            return
        }
        // Accessibility first: page JavaScript needs "Allow JavaScript from Apple Events", which is off on this Mac
        // (every pinch failed, and the brain hit the same wall 13 times). The page's own buttons are in the AX tree.
        if let done = commentsAX(app) {
            olog("eyes: comments \(done) (Accessibility)")
            return
        }
        let line = id == "com.apple.Safari"
            ? "tell application id \"com.apple.Safari\" to do JavaScript (item 1 of argv) in current tab of front window"
            : "tell application id \"\(id)\" to execute active tab of front window javascript (item 1 of argv)"
        let pr = Process(), out = Pipe(), err = Pipe()
        pr.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        pr.arguments = ["-e", "on run argv", "-e", line, "-e", "end run", commentsJS]
        pr.standardOutput = out
        pr.standardError = err
        guard (try? pr.run()) != nil else { return }
        let deadline = Date().addingTimeInterval(2)
        while pr.isRunning, Date() < deadline { usleep(10_000) }
        if pr.isRunning { pr.terminate(); olog("eyes: comments timed out"); return }
        let said = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let problem = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        olog("eyes: comments \(said.isEmpty ? "-" : said)\(problem.isEmpty ? "" : " (\(problem.prefix(160)))")")
        if problem.localizedCaseInsensitiveContains("javascript") {
            let fix = id == "com.apple.Safari"
                ? "Safari: Develop menu → Allow JavaScript from Apple Events"
                : "Chrome: View → Developer → Allow JavaScript from Apple Events"
            DispatchQueue.main.async { Eyes.shared.onGesture?("Pinch needs one setting. " + fix, "text.bubble") }
        }
    }

    /// Pinch over Accessibility, no page JavaScript: on Shorts presses the comments button nearest the middle of the
    /// window (it opens the panel, and pressed again closes it); on a watch page scrolls the Comments heading into
    /// view. nil = nothing found (then the JavaScript route is tried).
    static func commentsAX(_ run: NSRunningApplication) -> String? {
        let app = AXQ.app(run)
        guard let win = AXQ.contentWindow(app), let wf = SmartClick.frame(win) else { return nil }
        let nodes = AXQ.walk(win, maxNodes: 9000, seconds: 1.5)
        let center = CGPoint(x: wf.midX, y: wf.midY)
        let buttons = nodes.compactMap { n -> (AXUIElement, CGFloat)? in
            guard ["AXButton", "AXLink", "AXToggle", "AXCheckBox"].contains(n.role) else { return nil }
            let label = AXQ.norm(n.name + " " + n.alt)
            guard label.contains("comment"), !label.contains("turn off"), let r = SmartClick.frame(n.el),
                  wf.intersects(r) else { return nil }
            return (n.el, hypot(r.midX - center.x, r.midY - center.y))
        }.sorted { $0.1 < $1.1 }
        if let b = buttons.first, AXQ.press(b.0) { return "pressed the comments button" }
        if let h = nodes.first(where: { $0.role == "AXHeading" && AXQ.norm($0.name).hasSuffix("comments") }),
           AXUIElementPerformAction(h.el, "AXScrollToVisible" as CFString) == .success {
            return "scrolled to the comments"
        }
        return nil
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

    /// A media key press: 0 volume up, 1 volume down, 16 play / pause (the system shows its own volume display).
    static func mediaKey(_ key: Int) {
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                               context: nil, subtype: 8, data1: (key << 16) | ((down ? 0xA : 0xB) << 8), data2: -1)?
                .cgEvent?.post(tap: .cghidEventTap)
        }
    }
}
