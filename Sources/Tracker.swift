// Tracker: watches one window (Photo Booth, a video, anything) or the whole screen, live, and finds
// hands (with finger counts), faces and bodies in it with Apple Vision. Points are mapped to the
// drawing overlay's coordinates and pushed into its page as `window.ollie`, so what the agent draws
// follows the user. Endpoints (ScreenServer): POST /track?app=…&seconds=N (HTML body), GET /look?app=….

import AppKit
import ScreenCaptureKit
import Vision
import CoreMedia
import CoreVideo

struct TrackError: LocalizedError {
    let msg: String
    init(_ m: String) { msg = m }
    var errorDescription: String? { msg }
}

final class Tracker: NSObject, SCStreamOutput, SCStreamDelegate {
    static let shared = Tracker()

    /// What to watch: one window (by id) or a whole display. `frame` is in global top-left coordinates.
    struct Target {
        var name: String
        var pid: Int32 = 0
        var windowID: CGWindowID
        var frame: CGRect
        var filter: SCContentFilter
        var screen: NSScreen
    }

    private let lock = NSLock()
    private var stream: SCStream?
    private var session = 0
    private(set) var target: Target?
    private var origin = CGPoint.zero          // overlay's top-left, global coordinates
    private var busy = false                   // capQ only
    private var loggedFrame = false
    private var lastBounds = Date.distantPast  // visQ only
    private var hands: [Tracked] = []          // visQ only (smoothing / identity)
    private var faces: [Tracked] = []
    private var bodies: [Tracked] = []
    private var frames = 0, fpsStart = Date(), fps = 0.0
    private var latestJSON = "{}"
    private var lastLog = Date.distantPast

    private let capQ = DispatchQueue(label: "ollie.track.capture", qos: .userInteractive)
    private let visQ = DispatchQueue(label: "ollie.track.vision", qos: .userInteractive)
    private let handReq: VNDetectHumanHandPoseRequest = {
        let r = VNDetectHumanHandPoseRequest()
        r.maximumHandCount = 4
        return r
    }()
    private let faceReq = VNDetectFaceLandmarksRequest()
    private let bodyReq = VNDetectHumanBodyPoseRequest()
    private let classifyReq = VNClassifyImageRequest()

    /// Pushed (on the main queue) with each frame's JSON while tracking.
    var onFrame: ((String) -> Void)?

    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return stream != nil }

    // MARK: permission

    static func hasPermission() -> Bool { CGPreflightScreenCaptureAccess() }

    static let permissionError = "error: Ollie needs Screen Recording permission to see the screen. macOS just asked; " +
        "the user must turn on Ollie in System Settings → Privacy & Security → Screen & System Audio Recording, then quit and reopen Ollie."

    static func askPermission() {
        DispatchQueue.main.async {
            if !CGRequestScreenCaptureAccess() {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
            }
        }
    }

    // MARK: finding what to watch (call off the main thread)

    static func content() throws -> SCShareableContent {
        let sem = DispatchSemaphore(value: 0)
        var out: SCShareableContent?, err: Error?
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { c, e in
            out = c; err = e; sem.signal()
        }
        if sem.wait(timeout: .now() + 5) == .timedOut { throw TrackError("timed out listing windows") }
        if let err { throw TrackError("can't list windows: \(err.localizedDescription)") }
        guard let out else { throw TrackError("can't list windows") }
        return out
    }

    private static func norm(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func primaryHeight() -> CGFloat {
        DispatchQueue.main.sync { NSScreen.screens.first?.frame.height ?? 0 }
    }

    /// The NSScreen holding a global top-left rect's center.
    static func screen(for r: CGRect) -> NSScreen? {
        DispatchQueue.main.sync {
            let ph = NSScreen.screens.first?.frame.height ?? 0
            let c = CGPoint(x: r.midX, y: r.midY)
            return NSScreen.screens.first { s in
                let f = s.frame
                return CGRect(x: f.minX, y: ph - f.maxY, width: f.width, height: f.height).contains(c)
            } ?? NSScreen.main
        }
    }

    /// `app`: an app name ("Photo Booth"), "screen" for the whole display, or empty for the frontmost app.
    /// Waits up to `wait` seconds for the app's window to show up (it may still be opening).
    /// `title`: only a window whose title contains these words (one browser window out of several).
    static func resolve(_ app: String, wait: Double = 5, title: String? = nil) throws -> Target {
        let want = norm(app)
        let wantTitle = norm(title ?? "")
        let me = ProcessInfo.processInfo.processIdentifier
        if want == "screen" || want == "wholescreen" || want == "display" {
            let c = try content()
            let mouseScreen = DispatchQueue.main.sync { ScreenShow.targetScreen() }
            guard let ns = mouseScreen,
                  let id = ns.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let d = c.displays.first(where: { $0.displayID == id }) ?? c.displays.first else {
                throw TrackError("no display found")
            }
            let mine = c.applications.filter { $0.processID == me }
            let f = SCContentFilter(display: d, excludingApplications: mine, exceptingWindows: [])
            return Target(name: "screen", windowID: 0, frame: CGDisplayBounds(d.displayID), filter: f, screen: ns)
        }

        let deadline = Date().addingTimeInterval(wait)
        while true {
            // Front-to-back list of normal windows: the first match is the app's front window.
            var frontApp = want
            if want.isEmpty {
                let front = DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication }
                if let front, front.processIdentifier != me { frontApp = norm(front.localizedName ?? "") }
            }
            let infos = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
            var pick: (CGWindowID, CGRect, String, Int32)?
            for w in infos {
                guard (w[kCGWindowLayer as String] as? Int) == 0,
                      let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != me,
                      let owner = w[kCGWindowOwnerName as String] as? String,
                      let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                      let id = w[kCGWindowNumber as String] as? CGWindowID else { continue }
                let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
                guard r.width > 150, r.height > 120 else { continue }
                let o = norm(owner)
                if !wantTitle.isEmpty, !norm(w[kCGWindowName as String] as? String ?? "").contains(wantTitle) { continue }
                if frontApp.isEmpty || o == frontApp || o.contains(frontApp) || (frontApp.count >= 4 && frontApp.contains(o)) {
                    pick = (id, r, owner, pid); break
                }
            }
            if let (id, r, owner, pid) = pick {
                let c = try content()
                if let w = c.windows.first(where: { $0.windowID == id }) {
                    guard let s = screen(for: r) else { throw TrackError("no screen for that window") }
                    return Target(name: owner, pid: pid, windowID: id, frame: r, filter: SCContentFilter(desktopIndependentWindow: w), screen: s)
                }
            }
            if Date() > deadline {
                if !wantTitle.isEmpty {
                    throw TrackError("no on-screen \(app.isEmpty ? "" : app + " ")window titled \"\(title ?? "")\" (it may be on another desktop or minimized)")
                }
                throw TrackError(app.isEmpty ? "no window to watch" : "no open window for \"\(app)\". Open it first (open -a \"\(app)\")")
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    // MARK: live tracking

    private func captureConfig(for size: CGSize, fps: Int32 = 30) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        let k = min(1.5, 1280 / max(size.width, size.height, 1))
        cfg.width = max(64, Int(size.width * k))
        cfg.height = max(64, Int(size.height * k))
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: fps)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = false
        cfg.queueDepth = 4
        return cfg
    }

    /// Starts watching `t`. Blocks until capture has started (call off the main thread).
    func start(_ t: Target) throws {
        stop()
        let ph = Self.primaryHeight()
        let sf = DispatchQueue.main.sync { t.screen.frame }
        let s = SCStream(filter: t.filter, configuration: captureConfig(for: t.frame.size), delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: capQ)
        lock.lock()
        session += 1
        stream = s
        target = t
        origin = CGPoint(x: sf.minX, y: ph - sf.maxY)
        loggedFrame = false
        lock.unlock()
        visQ.async { self.hands = []; self.faces = []; self.bodies = []; self.frames = 0; self.fpsStart = Date() }

        let sem = DispatchSemaphore(value: 0)
        var err: Error?
        s.startCapture { e in err = e; sem.signal() }
        if sem.wait(timeout: .now() + 5) == .timedOut { stop(); throw TrackError("screen capture didn't start") }
        if let err {
            stop()
            throw TrackError("screen capture failed: \(err.localizedDescription)")
        }
        olog("tracker: watching \(t.name) \(Int(t.frame.width))x\(Int(t.frame.height)) at \(Int(t.frame.minX)),\(Int(t.frame.minY))")
    }

    func stop() {
        lock.lock()
        let s = stream
        stream = nil
        target = nil
        session += 1
        lock.unlock()
        if let s {
            s.stopCapture { _ in }
            olog("tracker: stopped")
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        olog("tracker: stream stopped: \(error.localizedDescription)")
        lock.lock()
        if self.stream === stream { self.stream = nil; target = nil }
        lock.unlock()
    }

    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !busy else { return }
        lock.lock()
        let live = stream === s, sess = session
        lock.unlock()
        guard live,
              let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let att = atts.first,
              let raw = att[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        if !loggedFrame {
            loggedFrame = true
            olog("tracker: first frame \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) contentRect=\(att[.contentRect] ?? "-") contentScale=\(att[.contentScale] ?? "-") scale=\(att[.scaleFactor] ?? "-")")
        }
        busy = true
        visQ.async {
            self.process(pb, session: sess, stream: s)
            self.capQ.async { self.busy = false }
        }
    }

    /// Keeps the watched window's position current (it can be moved or resized while we watch).
    private func refreshBounds(_ s: SCStream) {
        guard Date().timeIntervalSince(lastBounds) > 0.2 else { return }
        lastBounds = Date()
        lock.lock()
        guard var t = target, t.windowID != 0 else { lock.unlock(); return }
        lock.unlock()
        guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], t.windowID) as? [[String: Any]])?.first,
              let b = info[kCGWindowBounds as String] as? [String: CGFloat] else { return }
        let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        guard r != t.frame else { return }
        let resized = abs(r.width - t.frame.width) > 1 || abs(r.height - t.frame.height) > 1
        t.frame = r
        lock.lock()
        if stream === s { target = t }
        lock.unlock()
        if resized { s.updateConfiguration(captureConfig(for: r.size)) { _ in } }
    }

    private func process(_ pb: CVPixelBuffer, session sess: Int, stream s: SCStream) {
        refreshBounds(s)
        lock.lock()
        guard session == sess, let t = target else { lock.unlock(); return }
        let o = origin
        lock.unlock()
        let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up, options: [:])
        let dict = analyze(handler, frame: t.frame, origin: o, smooth: true, classify: false)
        frames += 1
        let el = Date().timeIntervalSince(fpsStart)
        if el > 1 { fps = Double(frames) / el; frames = 0; fpsStart = Date() }
        var d = dict
        d["fps"] = Int(fps.rounded())
        if Date().timeIntervalSince(lastLog) > 5 {
            lastLog = Date()
            olog("tracker: \(Int(fps.rounded())) fps, \(hands.count) hands, \(faces.count) faces, \(bodies.count) bodies")
        }
        guard let data = try? JSONSerialization.data(withJSONObject: d),
              let json = String(data: data, encoding: .utf8) else { return }
        latestJSON = json
        lock.lock()
        let still = session == sess
        lock.unlock()
        if still { DispatchQueue.main.async { [weak self] in self?.onFrame?(json) } }
    }

    /// One look, no drawing: what's in the window right now (hands, fingers, faces, bodies, labels).
    /// Call off the main thread.
    func look(_ app: String) throws -> String {
        let t = try Self.resolve(app, wait: 4)
        let ph = Self.primaryHeight()
        let sf = DispatchQueue.main.sync { t.screen.frame }
        let o = CGPoint(x: sf.minX, y: ph - sf.maxY)
        let sem = DispatchSemaphore(value: 0)
        var img: CGImage?, err: Error?
        SCScreenshotManager.captureImage(contentFilter: t.filter, configuration: captureConfig(for: t.frame.size)) { i, e in
            img = i; err = e; sem.signal()
        }
        if sem.wait(timeout: .now() + 5) == .timedOut { throw TrackError("screenshot timed out") }
        if let err { throw TrackError("screenshot failed: \(err.localizedDescription)") }
        guard let img else { throw TrackError("screenshot failed") }
        var d: [String: Any] = [:]
        visQ.sync {
            d = analyze(VNImageRequestHandler(cgImage: img, orientation: .up, options: [:]), frame: t.frame, origin: o, smooth: false, classify: true)
        }
        d["app"] = t.name
        if t.windowID != 0 { d["pid"] = Int(t.pid); d["window_id"] = Int(t.windowID) }
        // Keep it short for the agent: no point lists.
        let keepHand: Set = ["fingers", "up", "center", "top", "box"]
        let keepFace: Set = ["center", "box", "size", "angle", "eyes", "mouth"]
        d["hands"] = ((d["hands"] as? [[String: Any]]) ?? []).map { $0.filter { keepHand.contains($0.key) } }
        d["faces"] = ((d["faces"] as? [[String: Any]]) ?? []).map { $0.filter { keepFace.contains($0.key) } }
        d["bodies"] = ((d["bodies"] as? [[String: Any]]) ?? []).map { $0.filter { $0.key == "center" } }
        let hs = (d["hands"] as? [[String: Any]]) ?? []
        let fs = (d["faces"] as? [[String: Any]]) ?? []
        let bs = (d["bodies"] as? [[String: Any]]) ?? []
        var sum: [String] = []
        sum.append(hs.isEmpty ? "no hands" : hs.map { "a hand holding up \($0["fingers"] ?? 0) finger(s)" }.joined(separator: ", "))
        sum.append("\(fs.count) face(s)")
        sum.append("\(bs.count) person/people")
        d["summary"] = sum.joined(separator: "; ")
        let data = try JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    // MARK: Vision → overlay points

    /// One tracked thing between frames: its named point lists (single points are one-element lists).
    struct Tracked {
        var pts: [String: [CGPoint]]
        var counts: [Int] = []
        var center: CGPoint
    }

    static let handJoints: [(VNHumanHandPoseObservation.JointName, String)] = [
        (.wrist, "wrist"),
        (.thumbCMC, "thumbCMC"), (.thumbMP, "thumbMP"), (.thumbIP, "thumbIP"), (.thumbTip, "thumbTip"),
        (.indexMCP, "indexMCP"), (.indexPIP, "indexPIP"), (.indexDIP, "indexDIP"), (.indexTip, "indexTip"),
        (.middleMCP, "middleMCP"), (.middlePIP, "middlePIP"), (.middleDIP, "middleDIP"), (.middleTip, "middleTip"),
        (.ringMCP, "ringMCP"), (.ringPIP, "ringPIP"), (.ringDIP, "ringDIP"), (.ringTip, "ringTip"),
        (.littleMCP, "littleMCP"), (.littlePIP, "littlePIP"), (.littleDIP, "littleDIP"), (.littleTip, "littleTip"),
    ]

    static let bodyJoints: [(VNHumanBodyPoseObservation.JointName, String)] = [
        (.nose, "nose"), (.leftEye, "leftEye"), (.rightEye, "rightEye"), (.leftEar, "leftEar"), (.rightEar, "rightEar"),
        (.neck, "neck"), (.leftShoulder, "leftShoulder"), (.rightShoulder, "rightShoulder"),
        (.leftElbow, "leftElbow"), (.rightElbow, "rightElbow"), (.leftWrist, "leftWrist"), (.rightWrist, "rightWrist"),
        (.root, "root"), (.leftHip, "leftHip"), (.rightHip, "rightHip"),
        (.leftKnee, "leftKnee"), (.rightKnee, "rightKnee"), (.leftAnkle, "leftAnkle"), (.rightAnkle, "rightAnkle"),
    ]

    private func analyze(_ handler: VNImageRequestHandler, frame: CGRect, origin o: CGPoint, smooth: Bool, classify: Bool) -> [String: Any] {
        var reqs: [VNRequest] = [handReq, faceReq, bodyReq]
        if classify { reqs.append(classifyReq) }
        do { try handler.perform(reqs) } catch { olog("tracker: vision failed: \(error)") }

        // Vision: normalized, origin bottom-left of the image (= the window). Overlay: points, origin top-left.
        func map(_ p: CGPoint) -> CGPoint {
            CGPoint(x: frame.minX + p.x * frame.width - o.x, y: frame.minY + (1 - p.y) * frame.height - o.y)
        }

        var newHands: [Tracked] = []
        for h in handReq.results ?? [] where h.confidence > 0.3 {
            guard let rp = try? h.recognizedPoints(.all) else { continue }
            var pts: [String: [CGPoint]] = [:]
            for (j, name) in Self.handJoints {
                if let p = rp[j], p.confidence > 0.3 { pts[name] = [map(p.location)] }
            }
            guard pts.count >= 8 else { continue }
            newHands.append(Tracked(pts: pts, center: Self.mean(pts.values.flatMap { $0 })))
        }

        var newFaces: [Tracked] = []
        for f in faceReq.results ?? [] where f.confidence > 0.5 {
            let bb = f.boundingBox
            if bb.width * frame.width < max(40, frame.width * 0.06) { continue }
            func region(_ r: VNFaceLandmarkRegion2D?) -> [CGPoint] {
                guard let r else { return [] }
                return r.normalizedPoints.map { map(CGPoint(x: bb.minX + $0.x * bb.width, y: bb.minY + $0.y * bb.height)) }
            }
            let tl = map(CGPoint(x: bb.minX, y: bb.maxY)), br = map(CGPoint(x: bb.maxX, y: bb.minY))
            var pts: [String: [CGPoint]] = ["box": [tl, br]]
            let lm = f.landmarks
            var eyeA = region(lm?.leftEye), eyeB = region(lm?.rightEye)
            var browA = region(lm?.leftEyebrow), browB = region(lm?.rightEyebrow)
            var pupA = region(lm?.leftPupil), pupB = region(lm?.rightPupil)
            // Name sides as seen on screen (Photo Booth mirrors the camera).
            if !eyeA.isEmpty, !eyeB.isEmpty, Self.mean(eyeA).x > Self.mean(eyeB).x {
                swap(&eyeA, &eyeB); swap(&browA, &browB); swap(&pupA, &pupB)
            }
            pts["leftEye"] = eyeA; pts["rightEye"] = eyeB
            pts["leftBrow"] = browA; pts["rightBrow"] = browB
            pts["leftPupil"] = pupA; pts["rightPupil"] = pupB
            pts["contour"] = region(lm?.faceContour)
            pts["lips"] = region(lm?.outerLips)
            pts["innerLips"] = region(lm?.innerLips)
            pts["noseLine"] = region(lm?.noseCrest)
            pts["nose"] = region(lm?.nose)
            pts = pts.filter { !$0.value.isEmpty }
            newFaces.append(Tracked(pts: pts, center: CGPoint(x: (tl.x + br.x) / 2, y: (tl.y + br.y) / 2)))
        }

        var newBodies: [Tracked] = []
        for b in bodyReq.results ?? [] where b.confidence > 0.3 {
            guard let rp = try? b.recognizedPoints(.all) else { continue }
            var pts: [String: [CGPoint]] = [:]
            for (j, name) in Self.bodyJoints {
                if let p = rp[j], p.confidence > 0.2 { pts[name] = [map(p.location)] }
            }
            guard pts.count >= 4 else { continue }
            newBodies.append(Tracked(pts: pts, center: Self.mean(pts.values.flatMap { $0 })))
        }

        // Live: ease toward last frame's spots. A one-off look leaves the live state alone.
        let reach = max(frame.width, frame.height) * 0.25
        var hs = newHands, fs = newFaces, bs = newBodies
        if smooth {
            hs = Self.follow(hands, newHands, reach: reach)
            fs = Self.follow(faces, newFaces, reach: reach)
            bs = Self.follow(bodies, newBodies, reach: reach)
        }
        // Steady finger counts: the most common count over the last few frames.
        for i in hs.indices {
            hs[i].counts.append(Self.fingers(Self.single(hs[i].pts)).count)
            if hs[i].counts.count > 5 { hs[i].counts.removeFirst() }
        }
        if smooth { hands = hs; faces = fs; bodies = bs }

        var out: [String: Any] = [
            "hands": hs.map(handJSON),
            "faces": fs.map(faceJSON),
            "bodies": bs.map { ["points": Self.single($0.pts).mapValues(Self.pt), "center": Self.pt($0.center)] },
            "window": ["x": Self.r1(frame.minX - o.x), "y": Self.r1(frame.minY - o.y), "w": Self.r1(frame.width), "h": Self.r1(frame.height)],
            "t": Int(Date().timeIntervalSince1970 * 1000),
        ]
        if classify {
            out["labels"] = (classifyReq.results ?? []).filter { $0.confidence > 0.3 }.prefix(10).map { $0.identifier }
        }
        return out
    }

    /// Matches this frame's things to last frame's (nearest center) and eases points toward the new spot.
    private static func follow(_ prev: [Tracked], _ now: [Tracked], reach: CGFloat) -> [Tracked] {
        var used = Set<Int>()
        return now.map { n in
            var best: Int?, bestD = reach
            for (i, p) in prev.enumerated() where !used.contains(i) {
                let d = dist(p.center, n.center)
                if d < bestD { bestD = d; best = i }
            }
            guard let b = best else { return n }
            used.insert(b)
            let p = prev[b]
            var out = n
            out.counts = p.counts
            for (k, v) in n.pts {
                guard let pv = p.pts[k], pv.count == v.count else { continue }
                out.pts[k] = zip(pv, v).map { a, c in CGPoint(x: a.x + (c.x - a.x) * 0.6, y: a.y + (c.y - a.y) * 0.6) }
            }
            out.center = CGPoint(x: p.center.x + (n.center.x - p.center.x) * 0.6, y: p.center.y + (n.center.y - p.center.y) * 0.6)
            return out
        }
    }

    /// Which fingers are extended.
    static func fingers(_ p: [String: CGPoint]) -> [String] {
        var up: [String] = []
        guard let w = p["wrist"] else { return up }
        if let tip = p["thumbTip"], let ip = p["thumbIP"], let lm = p["littleMCP"] ?? p["ringMCP"], let im = p["indexMCP"] {
            let palm = p["middleMCP"].map { dist(w, $0) } ?? dist(w, im)
            if dist(tip, lm) > dist(ip, lm) * 1.05, dist(tip, im) > palm * 0.55 { up.append("thumb") }
        }
        for f in ["index", "middle", "ring", "little"] {
            guard let tip = p[f + "Tip"], let pip = p[f + "PIP"] else { continue }
            let mcp = p[f + "MCP"] ?? pip
            if dist(tip, w) > dist(pip, w) * 1.08, dist(tip, mcp) > dist(pip, mcp) * 1.4 { up.append(f) }
        }
        return up
    }

    private func handJSON(_ h: Tracked) -> [String: Any] {
        let p = Self.single(h.pts)
        let up = Set(Self.fingers(p))
        let all = Array(p.values)
        let minX = all.map(\.x).min() ?? 0, maxX = all.map(\.x).max() ?? 0
        let minY = all.map(\.y).min() ?? 0, maxY = all.map(\.y).max() ?? 0
        let top = all.min { $0.y < $1.y } ?? h.center
        let order = ["wrist", "thumbCMC", "thumbMP", "thumbIP", "thumbTip",
                     "indexMCP", "indexPIP", "indexDIP", "indexTip", "indexDIP", "indexPIP",
                     "middlePIP", "middleDIP", "middleTip", "middleDIP", "middlePIP",
                     "ringPIP", "ringDIP", "ringTip", "ringDIP", "ringPIP",
                     "littlePIP", "littleDIP", "littleTip", "littleDIP", "littlePIP", "littleMCP", "wrist"]
        let counts = h.counts
        let mode = counts.isEmpty ? up.count : Dictionary(grouping: counts, by: { $0 }).max { a, b in
            a.value.count != b.value.count ? a.value.count < b.value.count : a.key < b.key
        }!.key
        var upMap: [String: Bool] = [:]
        for f in ["thumb", "index", "middle", "ring", "little"] { upMap[f] = up.contains(f) }
        return [
            "fingers": mode,
            "up": upMap,
            "center": Self.pt(h.center),
            "top": Self.pt(top),
            "box": ["x": Self.r1(minX), "y": Self.r1(minY), "w": Self.r1(maxX - minX), "h": Self.r1(maxY - minY)],
            "size": Self.r1(max(maxX - minX, maxY - minY)),
            "tips": ["thumbTip", "indexTip", "middleTip", "ringTip", "littleTip"].compactMap { p[$0] }.map(Self.pt),
            "outline": order.compactMap { p[$0] }.map(Self.pt),
            "points": p.mapValues(Self.pt),
        ]
    }

    private func faceJSON(_ f: Tracked) -> [String: Any] {
        let box = f.pts["box"] ?? [f.center, f.center]
        let tl = box[0], br = box.count > 1 ? box[1] : box[0]
        let w = br.x - tl.x, h = br.y - tl.y
        let le = (f.pts["leftPupil"]?.first) ?? f.pts["leftEye"].map(Self.mean)
        let re = (f.pts["rightPupil"]?.first) ?? f.pts["rightEye"].map(Self.mean)
        var angle = 0.0
        if let le, let re { angle = Double(atan2(re.y - le.y, re.x - le.x)) }
        var d: [String: Any] = [
            "box": ["x": Self.r1(tl.x), "y": Self.r1(tl.y), "w": Self.r1(w), "h": Self.r1(h)],
            "center": Self.pt(f.center),
            "size": Self.r1(w),
            "angle": NSDecimalNumber(string: String(format: "%.3f", angle)),
        ]
        var eyes: [String: Any] = [:]
        if let le { eyes["left"] = Self.pt(le) }
        if let re { eyes["right"] = Self.pt(re) }
        d["eyes"] = eyes
        if let n = f.pts["noseLine"]?.last ?? f.pts["nose"].map(Self.mean) { d["nose"] = Self.pt(n) }
        if let m = f.pts["lips"].map(Self.mean) { d["mouth"] = Self.pt(m) }
        for k in ["contour", "lips", "innerLips", "leftEye", "rightEye", "leftBrow", "rightBrow", "noseLine"] {
            d[k] = (f.pts[k] ?? []).map(Self.pt)
        }
        return d
    }

    // MARK: helpers

    static func single(_ p: [String: [CGPoint]]) -> [String: CGPoint] { p.compactMapValues { $0.first } }
    static func dist(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
    static func mean(_ ps: [CGPoint]) -> CGPoint {
        guard !ps.isEmpty else { return .zero }
        return CGPoint(x: ps.map(\.x).reduce(0, +) / CGFloat(ps.count), y: ps.map(\.y).reduce(0, +) / CGFloat(ps.count))
    }
    static func r1(_ v: CGFloat) -> Int { Int(v.rounded()) }
    static func pt(_ p: CGPoint) -> [String: Int] { ["x": r1(p.x), "y": r1(p.y)] }
}
