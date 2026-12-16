// Eyes: Ollie watches the camera for hand gestures and acts the instant one is recognized.
// Triple-tap Fn (or say "eyes on") to turn them on or off.
//   👍 thumbs up                    opens Chrome
//   ✊ a clear fist, close to the camera, held still ~1 s   quits every app with a window on screen (Finder is hidden)
//   ✋ open hand swiped left / right  previous / next Mac window (or desktop, in full screen)
//   ✋/☝️ swipe up / down              next / previous on YouTube Shorts, TikTok, Reels; scrolls anywhere else
//   🤏 pinch thumb to index finger    opens YouTube's comments; pinch again closes them
//   🫰 snap your fingers              turns the eyes off
// Every gesture is its own shape, so none has to pass through another one to be made.
// Learned, not guessed: the first time, a ~1 min onboarding records your own hand making every gesture: each shape
// (matched later by nearest neighbours), plus real swipes, a close-up fist and real snaps, which set how far a swipe
// must travel, how close the fist must be and how hard a snap must be. Saved in gestures.json.

import AppKit
import AVFoundation
import Vision

final class Eyes: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let shared = Eyes()

    enum Pose { case none, open, fist, thumbsUp, point, pinch, snapReady, other }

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

    // Snap = eyes off (q only): thumb and middle fingertip touching, then the middle finger snaps down into the palm.
    private var snapReady = 0                          // frames in a row with thumb + middle touching (index apart)
    private var snapArmed: (t: Date, reach: CGFloat)?  // last touching frame, and the middle tip's distance from the wrist then

    // Close-everything fist: it has to be made on purpose (q only)
    private struct FistHold { var start: Date; var at: CGPoint; var frames = 0; var sure = 0 }
    private var fistHold: FistHold?
    static let fistHoldSecs = 1.0        // held this long
    static let fistMaxDrift: CGFloat = 0.1   // palm moves less than this while held
    static let fistSureShare = 0.85      // share of held frames that are a clear fist (≥ 6 of 7 votes)

    // Learned shapes (q only)
    private var model: HandModel? = HandModel.load()
    private var calib: Calib?
    private struct Calib {
        var step = 0, start = Date(), count = 0, retried = false, recording = false
        var got: [HandModel.Sample] = []
        var tuning = HandModel.Tuning()
        var sizes: [CGFloat] = []                                         // fist step: wrist→knuckle, frame heights
        var moves: [(t: Date, p: CGPoint)] = []                           // swipe steps: palm, frame heights
        var snaps: [(t: Date, tm: CGFloat, ti: CGFloat, reach: CGFloat)] = []   // snap step, in palm lengths
    }
    enum StepKind { case pose, side, vert, snap }
    /// The onboarding. Pose steps record the shape; the others record real motion and set the thresholds.
    static let calibSteps: [(label: String, kind: StepKind, say: String, show: String, secs: Double)] = [
        ("open", .pose, "Let's learn your gestures. Hold up an open hand, fingers spread.", "✋  Open hand, fingers spread", 3),
        ("fist", .pose, "Make a fist, close to the camera. That one closes everything.", "✊  Fist, close to the camera", 3),
        ("thumbsUp", .pose, "Thumbs up.", "👍  Thumbs up", 3),
        ("point", .pose, "Point with one finger.", "☝️  Point with one finger", 3),
        ("pinch", .pose, "Pinch your thumb and index finger together.", "🤏  Pinch thumb and index finger", 3),
        ("snapReady", .pose, "Thumb and middle finger together, ready to snap. Don't snap yet.", "🫰  Thumb + middle finger together, don't snap yet", 3),
        ("open", .side, "Now swipe your open hand left and right, a few times.", "✋ ↔︎  Swipe left and right, a few times", 5),
        ("open", .vert, "Now swipe up and down, a few times.", "✋ ↕︎  Swipe up and down, a few times", 5),
        ("", .snap, "Now snap your fingers, three times.", "🫰  Snap your fingers, three times", 5),
        ("other", .pose, "Last one. Move your hand around, relaxed, no gesture.", "🖐  Move your hand around, relaxed", 4),
    ]
    static let calibReady = 2.6   // seconds to hear the step and get into position

    /// Thresholds set by the onboarding (defaults until then).
    private var tn: HandModel.Tuning { model?.tuning ?? HandModel.Tuning() }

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

    private func announceStep(_ i: Int, again: Bool, recording: Bool = false, why: String = "I didn't see your hand. ") {
        let st = Self.calibSteps[i]
        let how = st.kind == .pose ? "hold it in view and move it a little" : "do it now"
        let spec = try? ScreenSpec(json: [
            "title": "Teach Ollie your hand",
            "subtitle": "\(i + 1) of \(Self.calibSteps.count): " + (recording ? "● Recording, keep going" : "get ready, then " + how),
            "items": [st.show], "position": "center", "seconds": 0,
        ])
        DispatchQueue.main.async {
            if let spec { ScreenShow.shared.show(spec) }
            if !recording { self.onSay?((again ? why : "") + st.say) }
            if self.isOn { self.onStatus?(true, (recording ? "● " : "Learning: ") + st.show) }
        }
    }

    /// Runs every frame while calibrating: a moment to get ready, then records each frame the hand is seen.
    private func calibTick(_ now: Date, _ p: [String: CGPoint]?, h: CGFloat) {
        guard var c = calib else { return }
        let st = Self.calibSteps[c.step]
        let t = now.timeIntervalSince(c.start)
        let ready = Self.calibReady + (c.step == 0 && !c.retried ? 1.5 : 0)   // the first step's intro is longer
        if t >= ready, !c.recording {
            c.recording = true
            announceStep(c.step, again: false, recording: true)
        }
        if t >= ready, t < ready + st.secs {
            if let p, let wrist = p["wrist"], let mid = p["middleMCP"] ?? p["indexMCP"] {
                let palm = max(1, Tracker.dist(wrist, mid))
                let feat = Self.features(p, wrist: wrist)
                switch st.kind {
                case .pose:
                    if let feat { c.got.append(.init(label: st.label, f: feat)); c.count += 1 }
                    if st.label == "fist" { c.sizes.append(palm / h) }
                case .side, .vert:
                    let palmAt = Tracker.mean(["wrist", "indexMCP", "middleMCP", "ringMCP", "littleMCP"].compactMap { p[$0] })
                    c.moves.append((now, CGPoint(x: palmAt.x / h, y: palmAt.y / h)))
                    c.count += 1
                    if let feat, c.count % 2 == 0 { c.got.append(.init(label: st.label, f: feat)) }   // open hand, mid-swipe
                case .snap:
                    if let th = p["thumbTip"], let mt = p["middleTip"] {
                        let ti = p["indexTip"].map { Tracker.dist(th, $0) / palm } ?? 9
                        c.snaps.append((now, Tracker.dist(th, mt) / palm, ti, Tracker.dist(mt, wrist) / palm))
                        c.count += 1
                    }
                }
            }
            calib = c
            return
        }
        guard t >= ready + st.secs else { calib = c; return }

        // The step is over: check it and learn from it.
        var ok = c.count >= 20
        var why = "I didn't see your hand. "
        switch st.kind {
        case .pose:
            if ok, st.label == "fist" {
                let m = Self.median(c.sizes)
                c.tuning.fistSize = min(0.2, max(0.07, m * 0.75))
                olog("eyes: fist size \(String(format: "%.2f", m)) → close-all needs ≥ \(String(format: "%.2f", c.tuning.fistSize))")
            }
        case .side, .vert:
            let peaks = Self.strokePeaks(c.moves, axis: st.kind == .side ? 0 : 1)
            olog("eyes: \(st.kind == .side ? "sideways" : "up/down") swipes \(peaks.map { String(format: "%.2f", $0) })")
            if ok, peaks.count >= 2 {
                let v = min(0.22, max(0.07, Self.median(peaks) * 0.55))
                if st.kind == .side { c.tuning.side = v } else { c.tuning.vert = v; c.tuning.flick = min(0.2, max(0.07, v * 0.9)) }
            } else if ok { ok = false; why = "I didn't catch the swipes. " }
            c.moves = []
        case .snap:
            let ev = Self.snapEvents(c.snaps)
            olog("eyes: snaps \(ev.map { String(format: "touch %.2f drop %.2f", $0.touch, $0.drop) })")
            if !ev.isEmpty {
                c.tuning.snapTouch = min(0.5, max(0.25, Self.median(ev.map(\.touch)) * 1.5))
                c.tuning.snapDrop = min(0.4, max(0.08, Self.median(ev.map(\.drop)) * 0.6))
                ok = true
            } else { ok = false; why = "I didn't catch the snap. " }
            c.snaps = []
        }
        if !ok && !c.retried {
            c.start = now; c.retried = true; c.count = 0; c.recording = false
            calib = c
            announceStep(c.step, again: true, why: why)
            return
        }
        olog("eyes: learned \(st.label.isEmpty ? "snap" : st.label) (\(st.kind)) from \(c.count) frames\(ok ? "" : ", using defaults")")
        c.step += 1; c.count = 0; c.retried = false; c.recording = false; c.start = now
        if c.step == Self.calibSteps.count {
            var m = HandModel(samples: c.got)
            m.tuning = c.tuning
            m.tune()
            model = m
            calib = nil
            work.async { m.save() }
            let tu = c.tuning
            olog("eyes: calibrated, \(m.samples.count) samples, reject > \(m.reject), side \(tu.side) vert \(tu.vert) flick \(tu.flick) fist \(tu.fistSize) snap touch \(tu.snapTouch) drop \(tu.snapDrop)")
            DispatchQueue.main.async {
                ScreenShow.shared.clear()
                self.onSay?("Got it. Gestures are on.")
            }
            reset()
            return
        }
        calib = c
        announceStep(c.step, again: false)
    }

    static func median(_ v: [CGFloat]) -> CGFloat {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s[s.count / 2]
    }

    /// Each swipe's travel the way the detector sees it: the largest move along the axis within 0.3 s,
    /// one peak per stroke.
    static func strokePeaks(_ m: [(t: Date, p: CGPoint)], axis: Int) -> [CGFloat] {
        guard m.count >= 3 else { return [] }
        var d: [(t: Date, v: CGFloat)] = []
        var j = 0
        for i in m.indices {
            while m[i].t.timeIntervalSince(m[j].t) > 0.3 { j += 1 }
            let along = axis == 0 ? m[i].p.x - m[j].p.x : m[i].p.y - m[j].p.y
            let across = axis == 0 ? m[i].p.y - m[j].p.y : m[i].p.x - m[j].p.x
            d.append((m[i].t, abs(along) > abs(across) * 1.2 ? abs(along) : 0))
        }
        var peaks: [(t: Date, v: CGFloat)] = []
        for i in d.indices where d[i].v >= 0.04 {
            let lo = max(0, i - 3), hi = min(d.count - 1, i + 3)
            guard d[lo...hi].allSatisfy({ $0.v <= d[i].v }) else { continue }
            if let last = peaks.last, d[i].t.timeIntervalSince(last.t) < 0.25 {
                if d[i].v > last.v { peaks[peaks.count - 1] = d[i] }
                continue
            }
            peaks.append(d[i])
        }
        return peaks.map(\.v)
    }

    /// Snaps in the recording: thumb + middle together (2+ frames), then within 0.35 s apart. `touch` is how close they
    /// were, `drop` how far the middle tip came back toward the wrist (palm lengths).
    static func snapEvents(_ log: [(t: Date, tm: CGFloat, ti: CGFloat, reach: CGFloat)]) -> [(touch: CGFloat, drop: CGFloat)] {
        var out: [(touch: CGFloat, drop: CGFloat)] = []
        var run = 0
        var i = 0
        while i < log.count {
            let e = log[i]
            if e.tm < 0.5, e.ti > 0.35 { run += 1; i += 1; continue }
            if run >= 2 {
                let arm = log[i - 1]
                var best: CGFloat = 0, k = i
                while k < log.count, log[k].t.timeIntervalSince(arm.t) <= 0.35 {
                    if log[k].tm > 0.6 { best = max(best, arm.reach - log[k].reach) }
                    k += 1
                }
                if best > 0.05 { out.append((arm.tm, best)); i = k; run = 0; continue }
            }
            run = 0
            i += 1
        }
        return out
    }

    private func reset() {
        raw = []; pose = .none; trail = []; fired = .none
        handSince = .distantPast; lastSwipe = nil; fistHold = nil; snapReady = 0; snapArmed = nil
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
            if calib != nil { calibTick(now, nil, h: h); return }
            return noHand(now)
        }
        // Pixels, mirrored, y down (so distances are true and +x is your right).
        var p: [String: CGPoint] = [:]
        for (j, name) in Tracker.handJoints {
            if let v = rp[j], v.confidence > 0.25 { p[name] = CGPoint(x: (1 - v.location.x) * w, y: (1 - v.location.y) * h) }
        }
        guard p.count >= 8, let wrist = p["wrist"] else {
            if calib != nil { calibTick(now, nil, h: h); return }
            return noHand(now)
        }
        if calib != nil { calibTick(now, p, h: h); return }
        let feat = Self.features(p, wrist: wrist)
        guard let model else { return }
        if now.timeIntervalSince(lastSeen) > 0.3 { handSince = now }
        seenFrames += 1
        lastSeen = now
        lastHand = now

        let (f, votes) = feat.map { model.classify($0) } ?? (.other, 0)
        raw.append(f)
        if raw.count > 2 { raw.removeFirst() }
        if raw.count == 2, raw[0] == raw[1], raw[1] != pose {
            pose = raw[1]
            poseSince = now
            if pose != fired { fired = .none }
        }

        // Swipes track the fingertip while pointing, else the palm.
        let kind = (pose == .point || pose == .pinch || f == .point) ? 1 : 0
        if kind != trailKind { trail = []; trailKind = kind }
        let palmPts = ["wrist", "indexMCP", "middleMCP", "ringMCP", "littleMCP"].compactMap { p[$0] }
        let palmAt = Tracker.mean(palmPts)
        let tracked = kind == 1 ? (p["indexTip"] ?? palmAt) : palmAt
        trail.append((now, CGPoint(x: tracked.x / h, y: tracked.y / h), f))
        trail.removeAll { now.timeIntervalSince($0.t) > 0.3 }

        // 0) Snap → eyes off.
        if snapped(p, wrist: wrist, now: now) {
            olog("eyes: snap, turning off")
            DispatchQueue.main.async {
                self.onGesture?("Snap: eyes off", "hand.raised.fingers.spread")
                self.stop()
            }
            return
        }

        // 1) Swipes fire mid-motion, as soon as the hand has travelled far enough.
        if pose != .fist, pose != .thumbsUp, now.timeIntervalSince(handSince) >= 0.25, let s = swipe(now, kind: kind) {
            lastSwipe = (s.axis, s.dir, now)
            trail = [trail.last!]
            fistHold = nil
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

        // 2) The close-everything fist: big in view (close to the camera), clearly a fist, held still for a second.
        let size = Tracker.dist(wrist, p["middleMCP"] ?? p["indexMCP"] ?? wrist) / h
        let palmN = CGPoint(x: palmAt.x / h, y: palmAt.y / h)
        if pose == .fist, fired != .fist, now >= cooldown, size >= tn.fistSize,
           now.timeIntervalSince(lastSwipe?.t ?? .distantPast) > 0.8 {
            var fh = fistHold ?? FistHold(start: now, at: palmN)
            if hypot(palmN.x - fh.at.x, palmN.y - fh.at.y) > Self.fistMaxDrift {
                fh = FistHold(start: now, at: palmN)   // moving: start over
            }
            fh.frames += 1
            if f == .fist && votes >= 6 { fh.sure += 1 }
            fistHold = fh
            if fh.frames == 1 { olog("eyes: fist held (size \(String(format: "%.2f", size)))") }
            if now.timeIntervalSince(fh.start) >= Self.fistHoldSecs {
                let share = Double(fh.sure) / Double(fh.frames)
                fistHold = nil
                if share >= Self.fistSureShare {
                    fired = .fist; cooldown = now.addingTimeInterval(2)
                    act(now, flash: "Closing everything", icon: "hand.raised.slash") { DispatchQueue.main.async { Self.closeEverything() } }
                    return
                }
                olog("eyes: fist not clear enough (\(Int(share * 100))% sure), ignored")
                fired = .fist   // make a new fist to try again
            }
            return status(now)
        }
        if pose == .fist, fistHold == nil, size < tn.fistSize, fired != .fist {
            if flash == nil || now >= flash!.until { flash = ("✊ Closer to the camera to close all", now.addingTimeInterval(0.4)) }
        }
        fistHold = nil

        // 3) Shapes: thumbs up and pinch, each held for a moment so passing shapes don't count.
        guard pose != fired, now >= cooldown else { return status(now) }
        let held = now.timeIntervalSince(poseSince)
        if pose == .thumbsUp, held >= 0.15 {
            fired = .thumbsUp; cooldown = now.addingTimeInterval(1)
            act(now, flash: "Opening Chrome", icon: "hand.thumbsup") { DispatchQueue.main.async { Self.openChrome() } }
            return
        }
        if pose == .pinch, held >= 0.2, let tip = p["indexTip"], let thumb = p["thumbTip"],
           Tracker.dist(tip, thumb) / max(1, size * h) < 0.4 {
            fired = .pinch; cooldown = now.addingTimeInterval(0.8)
            act(now, flash: "🤏 Comments", icon: "text.bubble", chat: false) { Self.toggleComments() }
            return
        }
        status(now)
    }

    private func noHand(_ now: Date) {
        if now.timeIntervalSince(lastSeen) > 0.3, pose != .none || !trail.isEmpty {
            raw = []; pose = .none; trail = []; fired = .none; fistHold = nil
        }
        if now.timeIntervalSince(lastHand) > Self.idleTimeout {
            olog("eyes: no hand for \(Int(Self.idleTimeout)) s, turning off")
            DispatchQueue.main.async { self.stop() }
            return
        }
        status(now)
    }

    /// A finger snap: thumb and middle fingertip held together (index not touching, so it isn't the pinch) for 2+ frames,
    /// then within 0.3 s the two are far apart and the middle tip has dropped toward the wrist (it hit the palm).
    /// How close and how far come from the snaps recorded in the onboarding.
    /// Opening the hand from the same start moves the middle tip away from the wrist instead, so it doesn't count.
    private func snapped(_ p: [String: CGPoint], wrist: CGPoint, now: Date) -> Bool {
        guard let thumb = p["thumbTip"], let mid = p["middleTip"] else { snapReady = 0; return false }
        let palm = max(1, Tracker.dist(wrist, p["middleMCP"] ?? p["indexMCP"] ?? mid))
        let tm = Tracker.dist(thumb, mid) / palm
        let ti = p["indexTip"].map { Tracker.dist(thumb, $0) / palm } ?? 9
        let reach = Tracker.dist(mid, wrist) / palm
        let tu = tn
        if tm < tu.snapTouch, ti > max(0.45, tu.snapTouch + 0.1) {
            snapReady += 1
            if snapReady >= 2 { snapArmed = (now, reach) }
            return false
        }
        snapReady = 0
        guard let a = snapArmed, now.timeIntervalSince(a.t) <= 0.3 else { snapArmed = nil; return false }
        if tm > max(0.6, tu.snapTouch + 0.3), reach < a.reach - tu.snapDrop {
            snapArmed = nil
            return true
        }
        return false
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
        let tu = tn   // travel set by the swipes recorded in the onboarding
        var axis = -1
        if kind == 0, abs(dx) >= tu.side, abs(dx) > abs(dy) * 1.6, share([.open]) >= 0.5 { axis = 0 }
        else if kind == 0, abs(dy) >= tu.vert, abs(dy) > abs(dx) * 1.6, share([.open]) >= 0.6 { axis = 1 }
        else if kind == 1, abs(dy) >= tu.flick, abs(dy) > abs(dx) * 1.6, span <= 0.25, share([.point, .pinch]) >= 0.5 { axis = 1 }
        guard axis >= 0 else { return nil }
        let dir = axis == 0 ? (dx > 0 ? 1 : -1) : (dy < 0 ? 1 : -1)
        if let s = lastSwipe, s.axis == axis {
            let since = now.timeIntervalSince(s.t)
            if s.dir != dir && since < 0.7 { trail = [trail.last!]; return nil }
            if since < 0.3 { return nil }
        }
        return (axis, dir)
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
        else if fistHold != nil { h = "✊ Keep holding to close everything" }
        else {
            switch pose {
            case .open: h = "✋ Open hand"
            case .fist: h = "✊ Fist"
            case .thumbsUp: h = "👍"
            case .point: h = "☝️ Pointing"
            case .pinch: h = "🤏"
            case .snapReady: h = "🫰"
            case .other, .none: h = "Hand seen"
            }
        }
        guard h != hint else { return }
        hint = h
        DispatchQueue.main.async { if self.isOn { self.onStatus?(true, h) } }
    }

    // MARK: hand shape

    static let jointOrder = Tracker.handJoints.map(\.1)

    /// Every joint relative to the wrist, in palm lengths, turned so the wrist→middle knuckle line points up
    /// (a tilted hand is the same shape). NaN where Vision didn't see the joint.
    static func features(_ p: [String: CGPoint], wrist: CGPoint) -> [Float]? {
        guard let mid = p["middleMCP"] ?? p["indexMCP"] else { return nil }
        let palm = max(1, Tracker.dist(wrist, mid))
        let turn = -CGFloat.pi / 2 - atan2(mid.y - wrist.y, mid.x - wrist.x)
        let cs = cos(turn), sn = sin(turn)
        var f = [Float](repeating: .nan, count: jointOrder.count * 2)
        for (i, n) in jointOrder.enumerated() {
            if let q = p[n] {
                let x = (q.x - wrist.x) / palm, y = (q.y - wrist.y) / palm
                f[2 * i] = Float(x * cs - y * sn); f[2 * i + 1] = Float(x * sn + y * cs)
            }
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
    /// Thresholds from the onboarding: swipe travel (frame heights within 0.3 s), how close the close-all fist must be
    /// (wrist→knuckle, frame heights), and the snap (thumb–middle touch, middle tip drop; palm lengths).
    struct Tuning: Codable {
        var side: CGFloat = 0.16, vert: CGFloat = 0.16, flick: CGFloat = 0.14
        var fistSize: CGFloat = 0.15
        var snapTouch: CGFloat = 0.35, snapDrop: CGFloat = 0.25
    }
    /// Bumped when the features or the onboarding change: an older gestures.json fails to load, so the onboarding runs again.
    static let currentVersion = 2
    var version = HandModel.currentVersion
    var samples: [Sample]
    var reject: Float = 1
    var tuning = Tuning()

    static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Variant.name + "/gestures.json")
    }
    private static let nanSafe = JSONEncoder.NonConformingFloatEncodingStrategy.convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")

    static func load() -> HandModel? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        guard let m = try? dec.decode(HandModel.self, from: d), m.version == currentVersion else {
            olog("eyes: gestures.json is from an older version, onboarding will run again")
            return nil
        }
        return m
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

    /// The pose and how many of the 7 nearest samples voted for it.
    func classify(_ f: [Float]) -> (Eyes.Pose, Int) {
        var near: [(d: Float, label: String)] = []
        for s in samples {
            guard let d = Eyes.distance(f, s.f) else { continue }
            if near.count < 7 { near.append((d, s.label)); near.sort { $0.d < $1.d } }
            else if d < near[6].d { near[6] = (d, s.label); near.sort { $0.d < $1.d } }
        }
        guard let first = near.first, first.d < reject else { return (.other, 0) }
        var votes: [String: Int] = [:]
        for n in near { votes[n.label, default: 0] += 1 }
        guard let top = votes.max(by: { $0.value < $1.value }), top.value >= 4 else { return (.other, 0) }
        let pose: Eyes.Pose
        switch top.key {
        case "open": pose = .open
        case "fist": pose = .fist
        case "thumbsUp": pose = .thumbsUp
        case "point": pose = .point
        case "pinch": pose = .pinch
        case "snapReady": pose = .snapReady
        default: pose = .other
        }
        return (pose, top.value)
    }
}
