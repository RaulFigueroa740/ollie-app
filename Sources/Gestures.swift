// Gestures: the part of Eyes that has no camera in it. Hand frames go in, gestures come out, so the same code runs
// live, over the onboarding's recording (to tune itself) and in `Ollie --eyes-selftest`.
//   HandFrame      one camera frame's 21 hand joints
//   Hand           what's measured from a frame (shape features, fingertip spread, pinch distance…)
//   HandModel      the user's own hand shapes + thresholds, learned by the onboarding (gestures.json)
//   GestureEngine  frames → events. Every gesture needs a deliberate start, so ordinary movement fires nothing:
//                    swipe      open hand held still → fast stroke → stops, still in view (not a hand coming or going)
//                    throw      all five fingertips together, held → burst open
//                    close all  a close-up fist held still for a second
//                    pinch      pinch and let go = tap; pinch and move up/down = volume
//                    rock       index + pinky up, held = play / pause
//                    snap       thumb + middle together → snapped apart
//                    eye flick  index finger pointing sideways at the eye snaps up about its knuckle (next post on X)
//   GestureFit     builds a HandModel from a recording, then replays the recording through the engine and tightens
//                  whatever fired where it shouldn't have (above all in the "just be normal" part)
//   GestureTrainer the onboarding's steps: what to ask for, when a step has enough, live rep counting

import Foundation
import CoreGraphics

enum HandPose: String, Codable { case none, open, fist, thumbsUp, point, pinch, snapReady, bud, rock, other }

/// Joint indexes, in `Tracker.handJoints` order.
enum HJ {
    static let count = 21
    static let wrist = 0, thumbTip = 4, indexMCP = 5, indexTip = 8, middleMCP = 9, middleTip = 12
    static let ringMCP = 13, ringTip = 16, littleMCP = 17, littleTip = 20
    static let tips = [4, 8, 12, 16, 20]
    static let bones: [(Int, Int)] = [(0, 1), (1, 2), (2, 3), (3, 4), (0, 5), (5, 6), (6, 7), (7, 8), (5, 9), (9, 10), (10, 11), (11, 12),
                                      (9, 13), (13, 14), (14, 15), (15, 16), (13, 17), (17, 18), (18, 19), (19, 20), (0, 17)]
}

/// One camera frame. Joints are x,y pairs in frame heights (x runs 0…aspect), mirrored so +x is the user's right,
/// y down. An unseen joint is -9,-9; an empty `j` is a frame with no hand.
struct HandFrame: Codable {
    var t: Double
    var j: [Float]
    /// The biggest face in view (x, y, w, h, same units, mirrored too), or nil. Only the eye flick uses it.
    var face: [Float]? = nil
    /// The wrist was out of view and its spot is Vision's guess. Only the eye flick uses such a hand.
    var wristGuessed: Bool? = nil
    var seen: Bool { j.count == HJ.count * 2 }
    static func none(_ t: Double) -> HandFrame { HandFrame(t: t, j: []) }
}

private func gdist(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

struct Hand {
    let t: Double
    let p: [CGPoint?]
    let wrist: CGPoint
    /// Palm length in frame heights: wrist → middle knuckle, or the knuckle row when the hand points at the camera.
    let scale: CGFloat
    let palm: CGPoint
    /// Every joint relative to the wrist, in palm lengths, turned so the palm points up. NaN where unseen.
    let feat: [Float]
    /// The fingertips' mean distance from their own centre, palm lengths (tiny when they touch, big when spread).
    let spread: CGFloat?
    /// The four fingers' tips, mean distance from the wrist, palm lengths.
    let reach: CGFloat?
    let thumbIndex: CGFloat, thumbMiddle: CGFloat, midReach: CGFloat   // 9 when unseen
    let pinchAt: CGPoint?

    init?(_ f: HandFrame) {
        guard f.seen else { return nil }
        var p = [CGPoint?](repeating: nil, count: HJ.count)
        var n = 0
        for i in 0..<HJ.count where f.j[2 * i] > -8 {
            p[i] = CGPoint(x: CGFloat(f.j[2 * i]), y: CGFloat(f.j[2 * i + 1]))
            n += 1
        }
        guard n >= 8, let w = p[HJ.wrist], let m = p[HJ.middleMCP] ?? p[HJ.indexMCP] else { return nil }
        var s = gdist(w, m)
        var up = CGVector(dx: m.x - w.x, dy: m.y - w.y)
        if let a = p[HJ.indexMCP], let b = p[HJ.littleMCP] {
            let row = gdist(a, b) * 1.3
            if row > s {
                // Fingers toward the camera: the wrist→knuckle line is too short to trust. Use the knuckle row.
                if s < 0.45 * row {
                    var nrm = CGVector(dx: -(b.y - a.y), dy: b.x - a.x)
                    if nrm.dx * up.dx + nrm.dy * up.dy < 0 { nrm = CGVector(dx: -nrm.dx, dy: -nrm.dy) }
                    up = nrm
                }
                s = row
            }
        }
        s = max(s, 0.01)
        let turn = -CGFloat.pi / 2 - atan2(up.dy, up.dx)
        let cs = cos(turn), sn = sin(turn)
        var feat = [Float](repeating: .nan, count: HJ.count * 2)
        for i in 0..<HJ.count {
            if let q = p[i] {
                let x = (q.x - w.x) / s, y = (q.y - w.y) / s
                feat[2 * i] = Float(x * cs - y * sn); feat[2 * i + 1] = Float(x * sn + y * cs)
            }
        }
        let tips = HJ.tips.compactMap { p[$0] }
        if tips.count >= 4, p[HJ.thumbTip] != nil {
            let c = CGPoint(x: tips.map(\.x).reduce(0, +) / CGFloat(tips.count), y: tips.map(\.y).reduce(0, +) / CGFloat(tips.count))
            spread = tips.map { gdist($0, c) }.reduce(0, +) / CGFloat(tips.count) / s
        } else { spread = nil }
        let fingers = [HJ.indexTip, HJ.middleTip, HJ.ringTip, HJ.littleTip].compactMap { p[$0] }
        reach = fingers.count >= 3 ? fingers.map { gdist($0, w) }.reduce(0, +) / CGFloat(fingers.count) / s : nil
        let th = p[HJ.thumbTip]
        if let th, let ix = p[HJ.indexTip] {
            thumbIndex = gdist(th, ix) / s
            pinchAt = CGPoint(x: (th.x + ix.x) / 2, y: (th.y + ix.y) / 2)
        } else { thumbIndex = 9; pinchAt = nil }
        if let th, let md = p[HJ.middleTip] { thumbMiddle = gdist(th, md) / s } else { thumbMiddle = 9 }
        midReach = p[HJ.middleTip].map { gdist($0, w) / s } ?? 9
        let pc = [HJ.wrist, HJ.indexMCP, HJ.middleMCP, HJ.ringMCP, HJ.littleMCP].compactMap { p[$0] }
        palm = CGPoint(x: pc.map(\.x).reduce(0, +) / CGFloat(pc.count), y: pc.map(\.y).reduce(0, +) / CGFloat(pc.count))
        self.t = f.t; self.p = p; wrist = w; scale = s; self.feat = feat
    }
}

// MARK: - The learned model

/// The user's own hand shapes and motion thresholds, from the onboarding. A frame's shape is the vote of its
/// 7 nearest recorded samples.
struct HandModel: Codable {
    struct Sample: Codable {
        let label: String
        let f: [Float]
        var t: Double = 0     // when it was recorded, and in which step: near-identical neighbours are skipped
        var s: Int = 0        // when the model checks itself
    }
    struct Tuning: Codable {
        // Swipes: travel from where the hand stood still (frame heights) and the stroke's top speed (frame heights / s).
        var side: CGFloat = 0.16, vert: CGFloat = 0.15, flick: CGFloat = 0.13
        var sideSpeed: CGFloat = 0.9, vertSpeed: CGFloat = 0.9
        /// Close-all fist: wrist→knuckle at least this big (frame heights), so it's close to the camera.
        var fistSize: CGFloat = 0.15
        var snapTouch: CGFloat = 0.35, snapDrop: CGFloat = 0.25
        // Throw: fingertips together (spread ≤ bud, reach ≥ budReach if set), then within burstSecs spread ≥ burst
        // (and the hand bigger by throwGrow, if the recorded throws all came toward the camera).
        var budSpread: CGFloat = 0.22, burstSpread: CGFloat = 0.45, burstSecs: Double = 0.4
        var budReach: CGFloat = 0, throwGrow: CGFloat = 0
        var pinchTouch: CGFloat = 0.35
        /// How much stricter than learned each gesture had to be made so nothing fired by accident (1 = as learned).
        var strict: [String: CGFloat] = [:]
        func k(_ g: String) -> CGFloat { strict[g] ?? 1 }
    }
    /// Bumped when the features or the onboarding change: an older gestures.json fails to load, so the onboarding runs again.
    static let currentVersion = 3
    var version = HandModel.currentVersion
    var samples: [Sample]
    var reject: [String: Float] = [:]
    var tuning = Tuning()
    /// What the onboarding found, for the log and the menu.
    var notes: [String] = []

    static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Variant.name + "/gestures.json")
    }
    static var recordingURL: URL { url.deletingLastPathComponent().appendingPathComponent("gestures-recording.json") }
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

    func has(_ label: String) -> Bool { samples.contains { $0.label == label } }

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

    /// The 7 nearest samples, nearest first. `skip` leaves out a sample's own neighbours in time (self-check).
    private func near(_ f: [Float], skip: (s: Int, t: Double)? = nil) -> [(d: Float, label: String)] {
        var near: [(d: Float, label: String)] = []
        for s in samples {
            if let skip, s.s == skip.s, abs(s.t - skip.t) < 0.35 { continue }
            guard let d = Self.distance(f, s.f) else { continue }
            if near.count < 7 { near.append((d, s.label)); near.sort { $0.d < $1.d } }
            else if d < near[6].d { near[6] = (d, s.label); near.sort { $0.d < $1.d } }
        }
        return near
    }

    private func verdict(_ n: [(d: Float, label: String)]) -> (pose: HandPose, votes: Int, d: Float) {
        guard let first = n.first else { return (.other, 0, 9) }
        var votes: [String: Int] = [:]
        for x in n { votes[x.label, default: 0] += 1 }
        let top = votes.max { ($0.value, $1.key) < ($1.value, $0.key) }!
        guard top.value >= 4, let nearest = n.first(where: { $0.label == top.key }),
              nearest.d < (reject[top.key] ?? 0.4) else { return (.other, 0, first.d) }
        return (HandPose(rawValue: top.key) ?? .other, top.value, nearest.d)
    }

    /// The shape, how many of the 7 nearest samples voted for it, and how far the nearest one is.
    /// Tried as recorded and mirrored, so the other hand works too.
    func classify(_ h: Hand) -> (pose: HandPose, votes: Int, d: Float) {
        let a = near(h.feat)
        var fm = h.feat
        var i = 0
        while i < fm.count { fm[i] = -fm[i]; i += 2 }
        let b = near(fm)
        func score(_ n: [(d: Float, label: String)]) -> Float {
            n.isEmpty ? .greatestFiniteMagnitude : n.prefix(3).map(\.d).reduce(0, +) / Float(min(3, n.count))
        }
        return verdict(score(a) <= score(b) ? a : b)
    }

    func classify(sample s: Sample) -> HandPose { verdict(near(s.f, skip: (s.s, s.t))).pose }
}

// MARK: - Engine

final class GestureEngine {
    enum Kind: String, CaseIterable {
        case swipeLeft, swipeRight, swipeUp, swipeDown, throwOpen, closeAll, pinchTap, volumeUp, volumeDown, playPause, snap, eyeFlick
        /// Gestures that are tightened together when one of them fires by accident.
        var group: String {
            switch self {
            case .swipeLeft, .swipeRight, .swipeUp, .swipeDown: return "swipe"
            case .throwOpen: return "throw"
            case .closeAll: return "fist"
            case .pinchTap, .volumeUp, .volumeDown: return "pinch"
            case .playPause: return "rock"
            case .snap: return "snap"
            case .eyeFlick: return "eyeflick"
            }
        }
    }
    struct Event { let kind: Kind; let t: Double }

    var model: HandModel
    var aspect: CGFloat = 4.0 / 3.0
    /// X mode: the eye flick is the only gesture; nothing else is even looked for (so nothing else can misfire or
    /// put the engine in a quiet spell). Works without a learned model.
    var onlyEyeFlick = false
    var log: ((String) -> Void)?

    private(set) var pose: HandPose = .none      // steady shape
    private(set) var hint = "Show me your hand"

    static let presentSecs = 0.4      // a hand has to be in view this long before anything counts
    static let edge: CGFloat = 0.04   // …and not at the very edge of the picture
    static let fistHoldSecs = 1.0
    static let fistMaxDrift: CGFloat = 0.1
    static let fistSureShare = 0.8
    static let rockSecs = 0.35

    private var lastSeen = -1e9, seenSince = -1e9
    private var raw: [(pose: HandPose, votes: Int)] = []
    private var poseSince = 0.0, poseFrames = 0, poseSure = 0
    private var firedPose: HandPose = .none
    private var quietUntil = -1e9
    private var trail: [(t: Double, palm: CGPoint, tip: CGPoint?, pose: HandPose)] = []
    private var rest: (t: Double, p: CGPoint, kind: Int)?
    private var stroke: (axis: Int, dir: Int, t: Double, peak: CGFloat, kind: Int, from: CGPoint, need: CGFloat, lowSince: Double?)?
    private var lastSwipe: (axis: Int, dir: Int, t: Double)?
    private var bud: (since: Double, last: Double, frames: Int, scale: CGFloat)?
    private var burst = 0, burstOpen = false
    private struct FistHold { var start: Double; var at: CGPoint; var last: Double; var frames = 0; var sure = 0 }
    private var fistHold: FistHold?
    private var fistSmall = false
    private var pinchRun: (since: Double, frames: Int)?
    private var pinch: (since: Double, start: CGPoint, anchor: CGPoint, dragged: Bool, open: Int, vol: Int, off: Int)?
    private var snapReady = 0
    private var snapReach: CGFloat = 0
    private var snapArmed: (t: Double, reach: CGFloat)?
    private var face: (t: Double, box: CGRect)?
    private var flickTrail: [(t: Double, ix: CGFloat, mcp: CGPoint, len: CGFloat, near: Bool)] = []
    private var flickArmed = true, lastFlick = -1e9
    private var flickPoseUntil = -1e9   // the eye-flick hand was just seen: the plain fingertip flick stands down
    private var flickReady = false

    // Eye flick, measured on the user's own video (Dec 16): the index finger points sideways at the eye (−10…−45°
    // from level), the other fingers hang curled (−40…−70°), the fingertip by the eye. Then the finger snaps up about
    // its knuckle to +40…+70° in 2–4 frames, holds a moment and drifts back down. One snap = one post.
    static let flickLow: CGFloat = 10      // the finger was at most this high (deg) a moment ago, by the face…
    static let flickUp: CGFloat = 35       // …and is now at least this high,
    static let flickRise: CGFloat = 45     // …having risen at least this much within flickSecs,
    static let flickAlone: CGFloat = 45    // …above the middle and ring fingers by this much (only the index went up)
    static let flickBack: CGFloat = 15     // it has to come back down to this before the next one
    static let flickSecs = 0.35

    init(model: HandModel) { self.model = model }

    func reset() {
        lastSeen = -1e9; seenSince = -1e9; quietUntil = -1e9; lastSwipe = nil; bud = nil; burst = 0; burstOpen = false
        face = nil; lastFlick = -1e9; flickPoseUntil = -1e9
        clearHand()
    }

    private func clearHand() {
        raw = []; pose = .none; poseFrames = 0; poseSure = 0; firedPose = .none; trail = []; rest = nil; stroke = nil
        fistHold = nil; fistSmall = false; pinchRun = nil; pinch = nil; snapReady = 0; snapReach = 0; snapArmed = nil
        flickTrail = []; flickArmed = true; flickReady = false
    }

    /// Every camera frame goes in, with or without a hand. Out comes whatever was just gestured (usually nothing).
    func feed(_ f: HandFrame) -> [Event] {
        let t = f.t
        if let b = f.face, b.count == 4, b[2] > 0, b[3] > 0 {
            face = (t, CGRect(x: CGFloat(b[0]), y: CGFloat(b[1]), width: CGFloat(b[2]), height: CGFloat(b[3])))
        }
        guard let h = Hand(f) else {
            if t - lastSeen > 0.3, pose != .none || !trail.isEmpty || pinch != nil { clearHand() }
            if let b = bud, t - b.last > model.tuning.burstSecs { bud = nil; burst = 0; burstOpen = false }
            if t - lastSeen > 0.3 { hint = "Show me your hand" }
            return []
        }
        if t - lastSeen > 0.3 { clearHand(); seenSince = t }
        lastSeen = t
        if f.wristGuessed == true {
            // The wrist is out of the picture (a hand low at the edge, finger at the eye): only the eye flick, which
            // needs just the index finger, looks at it. Everything else waits for a whole hand.
            var out: [Event] = []
            if eyeFlicked(h, t, presented: t - seenSince >= Self.presentSecs) {
                out.append(Event(kind: .eyeFlick, t: t))
                quietUntil = t + 0.3; rest = nil; stroke = nil; pinch = nil; pinchRun = nil; fistHold = nil
            }
            hint = flickReady ? "☝️ Flick up for the next post" : "Hand seen"
            return out
        }
        let c = model.classify(h)
        raw.append((c.pose, c.votes))
        if raw.count > 5 { raw.removeFirst() }
        steady(t)
        if c.pose == pose { poseFrames += 1; if c.votes >= 6 { poseSure += 1 } }
        trail.append((t, h.palm, h.p[HJ.indexTip], c.pose))
        trail.removeAll { t - $0.t > 1.0 }

        let inFrame = h.palm.x > Self.edge && h.palm.x < aspect - Self.edge && h.palm.y > Self.edge && h.palm.y < 1 - Self.edge
        let presented = t - seenSince >= Self.presentSecs && inFrame
        var out: [Event] = []
        func fire(_ k: Kind, quiet: Double) {
            out.append(Event(kind: k, t: t))
            quietUntil = t + quiet
            rest = nil; stroke = nil
        }

        if onlyEyeFlick {
            if eyeFlicked(h, t, presented: presented) { fire(.eyeFlick, quiet: 0.3) }
            hint = flickReady ? "☝️ Flick up for the next post" : "Finger at your eye, flick up"
            return out
        }
        if snapped(h, t), presented { fire(.snap, quiet: 1); makeHint(h, t); return out }
        if eyeFlicked(h, t, presented: presented) {
            fire(.eyeFlick, quiet: 0.3)
            pinch = nil; pinchRun = nil; fistHold = nil
            makeHint(h, t)
            return out
        }
        if thrown(h, c, t), presented, t >= quietUntil { fire(.throwOpen, quiet: 0.8) }
        pinching(h, c, t, presented: presented, out: &out)
        if out.isEmpty, pinch == nil {
            if let k = swiped(h, t, presented: presented, inFrame: inFrame) {
                fire(k, quiet: 0.45)
                lastSwipe = (k == .swipeLeft || k == .swipeRight ? 0 : 1, k == .swipeRight || k == .swipeUp ? 1 : -1, t)
                fistHold = nil
            } else if closedAll(h, c, t, presented: presented) {
                fire(.closeAll, quiet: 2)
            } else if rocked(h, t, presented: presented) {
                fire(.playPause, quiet: 0.8)
            }
        }
        makeHint(h, t)
        return out
    }

    /// The steady shape: three of the last four frames agree. It holds through a stray frame.
    private func steady(_ t: Double) {
        let last = raw.suffix(4)
        var n: [HandPose: Int] = [:]
        for r in last { n[r.pose, default: 0] += 1 }
        var next = pose
        if let top = n.max(by: { $0.value < $1.value }), top.value >= 3 { next = top.key }
        else if n[pose] == nil { next = .other }
        if next != pose {
            pose = next; poseSince = t; poseFrames = 0; poseSure = 0
            if pose != firedPose { firedPose = .none }
        }
    }

    // Snap: thumb and middle fingertip held together (index apart, so it isn't the pinch), then within 0.3 s far
    // apart with the middle tip dropped toward the wrist (it hit the palm). Opening the hand from the same start
    // moves the middle tip away from the wrist instead.
    private func snapped(_ h: Hand, _ t: Double) -> Bool {
        let tu = model.tuning, k = tu.k("snap")
        if h.thumbMiddle < tu.snapTouch, h.thumbIndex > max(0.45, tu.snapTouch + 0.1), h.thumbIndex < 8 {
            snapReady += 1
            snapReach = max(snapReach, h.midReach)
            if snapReady >= Int((2 * k).rounded(.up)) { snapArmed = (t, snapReach) }
            return false
        }
        snapReady = 0; snapReach = 0
        guard let a = snapArmed, t - a.t <= 0.3 else { snapArmed = nil; return false }
        if h.thumbMiddle > max(0.6, tu.snapTouch + 0.3), h.thumbMiddle < 8, h.midReach < a.reach - tu.snapDrop * k {
            snapArmed = nil
            return true
        }
        return false
    }

    private var budArmed: Bool {
        guard let b = bud else { return false }
        return b.frames >= 3 && b.last - b.since >= 0.12 * Double(model.tuning.k("throw"))
    }

    // Throw: the fingertips-together shape held for a moment, then the hand bursts open. A fist that opens isn't it
    // (wrong starting shape), and neither is a hand that drifts open slowly (too late).
    private func thrown(_ h: Hand, _ c: (pose: HandPose, votes: Int, d: Float), _ t: Double) -> Bool {
        let tu = model.tuning, k = tu.k("throw")
        let sp = h.spread ?? 9
        if c.pose == .bud, c.votes >= 4, sp <= tu.budSpread, tu.budReach <= 0 || (h.reach ?? 0) >= tu.budReach {
            if bud == nil { bud = (t, t, 0, h.scale) }
            bud!.last = t; bud!.frames += 1
            bud!.scale = bud!.scale * 0.7 + h.scale * 0.3
            burst = 0; burstOpen = false
            return false
        }
        guard let b = bud else { return false }
        if t - b.last > tu.burstSecs / Double(k) { bud = nil; burst = 0; burstOpen = false; return false }
        guard budArmed else { return false }
        if sp < 8, sp >= tu.burstSpread * min(k, 1.25), tu.throwGrow <= 0 || h.scale >= b.scale * tu.throwGrow {
            burst += 1
            if c.pose == .open { burstOpen = true }
            if burst >= 2, burstOpen {
                bud = nil; burst = 0; burstOpen = false
                return true
            }
        } else { burst = 0 }
        return false
    }

    // Pinch: thumb and index together for a moment grabs. Letting go without moving is a tap; moving up or down
    // while holding turns the volume, a notch for every bit of travel.
    private func pinching(_ h: Hand, _ c: (pose: HandPose, votes: Int, d: Float), _ t: Double, presented: Bool, out: inout [Event]) {
        let tu = model.tuning, k = tu.k("pinch")
        if var p = pinch {
            // Let go: the fingertips came apart, or the hand has clearly become some other shape.
            p.off = c.pose == .pinch ? 0 : p.off + 1
            let at = h.palm     // the whole hand has to move, not just the fingers letting go
            if h.thumbIndex <= tu.pinchTouch * 1.7, p.off < 5 {
                p.open = 0
                let first = 0.07 * k, step: CGFloat = 0.04
                if !p.dragged {
                    let dy = p.anchor.y - at.y, dx = at.x - p.anchor.x
                    if abs(dy) >= first, abs(dy) > abs(dx) * 1.3 {
                        p.dragged = true; p.anchor = at; p.vol = dy > 0 ? 1 : -1
                        out.append(Event(kind: dy > 0 ? .volumeUp : .volumeDown, t: t))
                    }
                } else {
                    var n = 0
                    while abs(p.anchor.y - at.y) >= step, n < 3 {
                        let up = p.anchor.y - at.y > 0
                        out.append(Event(kind: up ? .volumeUp : .volumeDown, t: t))
                        p.anchor.y += up ? -step : step
                        p.vol = up ? 1 : -1
                        n += 1
                    }
                }
                pinch = p
            } else {
                p.open += 1
                if p.open >= 2 || p.off >= 5 {
                    if !p.dragged, t - p.since <= 1.0, gdist(at, p.start) < 0.08, t >= quietUntil {
                        out.append(Event(kind: .pinchTap, t: t))
                    }
                    pinch = nil; pinchRun = nil
                    quietUntil = max(quietUntil, t + 0.5); rest = nil; stroke = nil
                } else { pinch = p }
            }
            return
        }
        let like = c.pose == .pinch && c.votes >= 4 && h.thumbIndex <= tu.pinchTouch && h.pinchAt != nil
            && t >= flickPoseUntil     // the eye-flick hand at rest can look like a pinch (thumb against the index)
        guard like, presented, t >= quietUntil, bud == nil else { if !like { pinchRun = nil }; return }
        if pinchRun == nil { pinchRun = (t, 0) }
        pinchRun!.frames += 1
        if pinchRun!.frames >= 3, t - pinchRun!.since >= 0.12 * Double(k * k) {
            pinch = (t, h.palm, h.palm, false, 0, 0, 0)
            pinchRun = nil; rest = nil; stroke = nil
        }
    }

    private func speed(_ kind: Int, _ t: Double) -> CGFloat {
        guard let last = trail.last, let prev = trail.dropLast().last(where: { last.t - $0.t >= 0.045 }) ?? trail.dropLast().last else { return 0 }
        let a = kind == 1 ? (prev.tip ?? prev.palm) : prev.palm, b = kind == 1 ? (last.tip ?? last.palm) : last.palm
        let dt = last.t - prev.t
        return dt > 0 && dt < 0.25 ? gdist(a, b) / CGFloat(dt) : 0
    }

    // Swipe: the hand stands still in its shape (open, or pointing for a fingertip flick), makes one fast stroke along
    // an axis, and stops while still in view. A hand coming into view never stood still; a hand leaving never stops.
    private func swiped(_ h: Hand, _ t: Double, presented: Bool, inFrame: Bool) -> Kind? {
        let tu = model.tuning, k = tu.k("swipe")
        let kind = pose == .point ? 1 : 0
        if t < flickPoseUntil, kind == 1 || stroke?.kind == 1 || rest?.kind == 1 { stroke = nil; rest = nil; return nil }
        let cur = kind == 1 ? (h.p[HJ.indexTip] ?? h.palm) : h.palm
        let shapes: Set<HandPose> = kind == 1 ? [.point] : [.open]

        if var s = stroke {
            // The stroke is long enough. It counts once the hand has really stopped (not a wave's turnaround),
            // still out where the stroke took it, still in its shape.
            let v = speed(s.kind, t)
            s.peak = max(s.peak, v)
            if v < s.peak * 0.35, inFrame { if s.lowSince == nil { s.lowSince = t } } else { s.lowSince = nil }
            stroke = s
            if t - s.t > 0.5 { stroke = nil; rest = nil; return nil }          // never stopped: the hand was leaving
            let at = s.kind == 1 ? (h.p[HJ.indexTip] ?? h.palm) : h.palm
            let gone = abs(s.axis == 0 ? at.x - s.from.x : at.y - s.from.y)
            guard let low = s.lowSince, t - low >= 0.06 else { return nil }
            guard gone >= s.need * 0.6 else { stroke = nil; return nil }       // it came straight back
            guard raw.suffix(3).contains(where: { s.kind == 1 ? $0.pose == .point || $0.pose == .pinch : $0.pose == .open }) else { return nil }
            stroke = nil
            if let l = lastSwipe, l.axis == s.axis, l.dir != s.dir, t - l.t < 1.0 { return nil }   // the hand going back
            return s.axis == 0 ? (s.dir > 0 ? .swipeRight : .swipeLeft) : (s.dir > 0 ? .swipeUp : .swipeDown)
        }

        // Standing still, in shape: this is where a swipe may start from.
        if shapes.contains(pose), presented, let first = trail.first, t - first.t >= 0.15 {
            let win = trail.filter { t - $0.t <= 0.2 }
            let far = win.map { gdist(kind == 1 ? ($0.tip ?? $0.palm) : $0.palm, cur) }.max() ?? 0
            if far <= (kind == 1 ? 0.04 : 0.03) { rest = (t, cur, kind) }
        }
        guard let r = rest, r.kind == kind, presented, t >= quietUntil, t > r.t else { return nil }
        if t - r.t > 0.5 { rest = nil; return nil }                            // too slow to be a swipe
        let dx = cur.x - r.p.x, dy = cur.y - r.p.y
        var axis = -1
        if kind == 0, abs(dx) >= tu.side * k, abs(dx) > abs(dy) * 1.6 { axis = 0 }
        else if kind == 0, abs(dy) >= tu.vert * k, abs(dy) > abs(dx) * 1.6 { axis = 1 }
        else if kind == 1, abs(dy) >= tu.flick * k, abs(dy) > abs(dx) * 1.6 { axis = 1 }
        guard axis >= 0 else { return nil }
        let since = trail.filter { $0.t >= r.t }
        var peak: CGFloat = 0
        for i in since.indices.dropFirst() {
            let j = since.index(i, offsetBy: -min(2, since.distance(from: since.startIndex, to: i)))
            let a = kind == 1 ? (since[j].tip ?? since[j].palm) : since[j].palm
            let b = kind == 1 ? (since[i].tip ?? since[i].palm) : since[i].palm
            let dt = since[i].t - since[j].t
            if dt > 0 { peak = max(peak, abs(axis == 0 ? b.x - a.x : b.y - a.y) / CGFloat(dt)) }
        }
        guard peak >= (axis == 0 ? tu.sideSpeed : tu.vertSpeed) * k else { return nil }
        let ok: Set<HandPose> = kind == 1 ? [.point, .pinch] : [.open]
        guard Double(since.filter { ok.contains($0.pose) }.count) >= 0.5 * Double(since.count) else { rest = nil; return nil }
        let dir = axis == 0 ? (dx > 0 ? 1 : -1) : (dy < 0 ? 1 : -1)
        stroke = (axis, dir, t, max(peak, speed(kind, t)), kind, r.p, axis == 0 ? tu.side * k : (kind == 1 ? tu.flick : tu.vert) * k, nil)
        rest = nil
        return nil
    }

    /// How far up a finger points, in degrees (0 level, 90 straight up, −90 down), whichever way it faces.
    private func elevation(_ h: Hand, _ base: Int, _ tip: Int) -> CGFloat? {
        guard let a = h.p[base], let b = h.p[tip], gdist(a, b) > 1e-4 else { return nil }
        return atan2(a.y - b.y, abs(b.x - a.x)) * 180 / .pi
    }

    // Eye flick: see the constants above. It's measured from where the knuckle was at rest to where the fingertip is
    // now: in the fastest snaps motion blur makes Vision misplace the knuckle for a few frames, while the fingertip
    // stays sharp. Only the index moves: the tip stays about a finger's length from that knuckle (the hand didn't move
    // or turn) and the middle and ring fingers stay down. It starts by the face, and it's fast: raising a finger
    // slowly, the whole hand turning up, or pointing up anywhere away from the face does nothing.
    private func eyeFlicked(_ h: Hand, _ t: Double, presented: Bool) -> Bool {
        let k = model.tuning.k("eyeflick")
        flickTrail.removeAll { t - $0.t > Self.flickSecs }
        guard let tip = h.p[HJ.indexTip] else { flickReady = false; return false }
        let others = [elevation(h, HJ.middleMCP, HJ.middleTip), elevation(h, HJ.ringMCP, HJ.ringTip)].compactMap { $0 }
        let down = others.max() ?? -90
        var near = false
        if let f = face, t - f.t < 1.5 {
            let dx = abs(tip.x - f.box.midX) / f.box.width, dy = (tip.y - f.box.minY) / f.box.height
            near = dx <= 1.1 && dy >= -0.3 && dy <= 1.2
        }
        let ix = elevation(h, HJ.indexMCP, HJ.indexTip)
        if let ix, let m = h.p[HJ.indexMCP] {
            if near, ix - down >= 30 { flickPoseUntil = t + 0.8 }
            if ix <= Self.flickBack { flickArmed = true }
            flickReady = flickArmed && near && ix <= Self.flickLow && ix - down >= 30
            flickTrail.append((t, ix, m, gdist(m, tip), near))   // (can't match itself: it hasn't risen)
        }
        guard flickArmed, presented, t >= quietUntil, t - lastFlick > 0.3 else { return false }
        for s in flickTrail where s.near && s.ix <= Self.flickLow && s.len > 1e-3 {
            let a = atan2(s.mcp.y - tip.y, abs(tip.x - s.mcp.x)) * 180 / .pi
            let reach = gdist(s.mcp, tip) / s.len
            guard a >= Self.flickUp * k, a - s.ix >= Self.flickRise * k, a - down >= Self.flickAlone * k,
                  reach >= 0.6, reach <= 1.5 else { continue }
            log?(String(format: "eye flick: %.0f° → %.0f° in %.2f s", Double(s.ix), Double(a), t - s.t))
            flickArmed = false; flickReady = false; lastFlick = t
            return true
        }
        return false
    }

    // Close everything: a fist that's big in view (close to the camera), clearly a fist, held still for a second.
    private func closedAll(_ h: Hand, _ c: (pose: HandPose, votes: Int, d: Float), _ t: Double, presented: Bool) -> Bool {
        let tu = model.tuning, k = Double(tu.k("fist"))
        fistSmall = pose == .fist && h.scale < tu.fistSize && firedPose != .fist
        if pose == .fist, presented, firedPose != .fist, t >= quietUntil, h.scale >= tu.fistSize, t - (lastSwipe?.t ?? -1e9) > 0.8 {
            var fh = fistHold ?? FistHold(start: t, at: h.palm, last: t)
            if gdist(h.palm, fh.at) > Self.fistMaxDrift { fh = FistHold(start: t, at: h.palm, last: t) }   // moving: start over
            fh.frames += 1; fh.last = t
            if c.pose == .fist, c.votes >= 5 { fh.sure += 1 }
            fistHold = fh
            if t - fh.start >= Self.fistHoldSecs * k {
                let share = Double(fh.sure) / Double(fh.frames)
                fistHold = nil
                firedPose = .fist                      // make a new fist to try again
                if share >= Self.fistSureShare { return true }
                log?("fist not clear enough (\(Int(share * 100))% sure), ignored")
            }
            return false
        }
        if let fh = fistHold, t - fh.last > 0.25 { fistHold = nil }
        return false
    }

    // Rock on (index + pinky up), held still for a moment: play / pause.
    private func rocked(_ h: Hand, _ t: Double, presented: Bool) -> Bool {
        guard pose == .rock, firedPose != .rock, presented, t >= quietUntil,
              t - poseSince >= Self.rockSecs * Double(model.tuning.k("rock")), poseFrames >= 6 else { return false }
        guard Double(poseSure) >= 0.7 * Double(poseFrames) else { return false }
        firedPose = .rock
        return true
    }

    private func makeHint(_ h: Hand, _ t: Double) {
        if let fh = fistHold {
            let n = min(5, Int((t - fh.start) / (Self.fistHoldSecs * Double(model.tuning.k("fist"))) * 5))
            hint = "✊ Keep holding to close everything " + String(repeating: "●", count: n) + String(repeating: "○", count: 5 - n)
        } else if let p = pinch {
            hint = p.dragged ? (p.vol > 0 ? "🔊 Volume up" : "🔉 Volume down") : "🤏 Got it: up or down for volume"
        } else if budArmed { hint = "🤌 Now throw it" }
        else if fistSmall { hint = "✊ Closer to the camera to close all" }
        else if flickReady { hint = "☝️ Flick up for the next post" }
        else if let r = rest, t - r.t < 0.1 { hint = r.kind == 1 ? "☝️ Ready to flick" : "✋ Ready to swipe" }
        else {
            switch pose {
            case .open: hint = "✋ Open hand"
            case .fist: hint = "✊ Fist"
            case .thumbsUp: hint = "👍"
            case .point: hint = "☝️ Pointing"
            case .pinch: hint = "🤏"
            case .snapReady: hint = "🫰"
            case .bud: hint = "🤌"
            case .rock: hint = "🤘"
            case .other, .none: hint = "Hand seen"
            }
        }
    }
}

// MARK: - Learning from a recording

/// What the onboarding recorded: every frame of every step, hand or no hand.
struct HandRecording: Codable {
    struct Step: Codable { var id: String; var frames: [HandFrame] }
    var aspect: Double = 4.0 / 3.0
    var steps: [Step] = []

    static func load(_ url: URL = HandModel.recordingURL) -> HandRecording? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(HandRecording.self, from: $0) }
    }
    func save(_ url: URL = HandModel.recordingURL) { try? JSONEncoder().encode(self).write(to: url, options: .atomic) }
}

struct FitReport {
    /// Motion gestures: how many of the asked-for reps the finished model catches in the recording.
    var caught: [(name: String, got: Int, want: Int)] = []
    var falseAlarms = 0
    var shapes: [(label: String, right: Int, of: Int)] = []
    var lines: [String] = []

    /// One or two short sentences for Ollie to say.
    var spoken: String {
        let weak = caught.filter { $0.got * 2 < $0.want }.map(\.name)
        let all = caught.allSatisfy { $0.got >= $0.want }
        var s = all ? "Got it. I caught every one." : weak.isEmpty ? "Got it. I caught most of them." : "Got it, but I'm shaky on your \(weak.joined(separator: " and "))."
        if falseAlarms > 0 { s += " A couple still look like normal moves to me, so I'll be careful." }
        s += weak.isEmpty ? " Gestures are on." : " Say redo gestures to try again."
        return s
    }
}

enum GestureFit {
    static let poseSteps = ["open", "fist", "point", "pinch", "bud", "rock", "thumbsUp", "snapReady"]
    /// In a step, these are what's being asked for, these are harmless, and anything else fired by accident.
    static let wanted: [String: Set<GestureEngine.Kind>] = [
        "side": [.swipeLeft, .swipeRight], "vert": [.swipeUp, .swipeDown], "throw": [.throwOpen], "snap": [.snap],
    ]
    static let harmless: [String: Set<GestureEngine.Kind>] = [
        "open": [.swipeLeft, .swipeRight, .swipeUp, .swipeDown], "point": [.swipeUp, .swipeDown], "fist": [.closeAll],
        "pinch": [.pinchTap, .volumeUp, .volumeDown], "bud": [.throwOpen], "rock": [.playPause], "snapReady": [.snap],
    ]
    static let names: [String: String] = ["side": "sideways swipe", "vert": "up and down swipe", "throw": "throw", "snap": "snap"]

    static func pct(_ v: [CGFloat], _ q: Double) -> CGFloat {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s[min(s.count - 1, max(0, Int(Double(s.count - 1) * q + 0.5)))]
    }
    static func clamp(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat { min(hi, max(lo, v)) }

    private static func hands(_ rec: HandRecording, _ id: String, trim: Double = 0) -> [Hand] {
        guard let st = rec.steps.last(where: { $0.id == id }), let t0 = st.frames.first?.t else { return [] }
        return st.frames.compactMap { $0.t - t0 >= trim ? Hand($0) : nil }
    }

    /// Fast strokes of the palm along one axis: how far each went and its top speed.
    static func strokes(_ h: [Hand], axis: Int) -> [(travel: CGFloat, speed: CGFloat)] {
        guard h.count >= 5 else { return [] }
        var v = [CGVector](repeating: .zero, count: h.count)
        for i in 1..<(h.count - 1) {
            let dt = h[i + 1].t - h[i - 1].t
            if dt > 0, dt < 0.25 { v[i] = CGVector(dx: (h[i + 1].palm.x - h[i - 1].palm.x) / dt, dy: (h[i + 1].palm.y - h[i - 1].palm.y) / dt) }
        }
        func along(_ i: Int) -> CGFloat { axis == 0 ? v[i].dx : v[i].dy }
        var out: [(travel: CGFloat, speed: CGFloat)] = []
        var i = 0
        while i < h.count {
            guard hypot(v[i].dx, v[i].dy) > 0.45 else { i += 1; continue }
            let sign = along(i) >= 0
            var j = i, end = i, gap = 0
            var peak: CGFloat = 0
            while j < h.count, gap <= 2 {
                if hypot(v[j].dx, v[j].dy) > 0.45 {
                    if abs(along(j)) > 0.45, (along(j) >= 0) != sign { break }
                    end = j; gap = 0; peak = max(peak, abs(along(j)))
                } else { gap += 1 }
                j += 1
            }
            let a = h[max(0, i - 1)].palm, b = h[min(h.count - 1, end + 1)].palm
            let far = abs(axis == 0 ? b.x - a.x : b.y - a.y), off = abs(axis == 0 ? b.y - a.y : b.x - a.x)
            if far >= 0.08, far > off * 1.3 { out.append((far, peak)) }
            i = max(end + 1, i + 1)
        }
        return out
    }

    /// Throws, by the fingertip spread alone: low for a moment, then high within 0.45 s.
    static func bursts(_ h: [Hand], low: CGFloat, high: CGFloat) -> [(pre: [Int], post: [Int], bud: CGFloat, peak: CGFloat, secs: Double, grow: CGFloat)] {
        var out: [(pre: [Int], post: [Int], bud: CGFloat, peak: CGFloat, secs: Double, grow: CGFloat)] = []
        var run: [Int] = []
        var i = 0
        while i < h.count {
            guard let sp = h[i].spread else { i += 1; continue }
            if sp <= low {
                if let l = run.last, h[i].t - h[l].t > 0.3 { run = [] }
                run.append(i)
            } else if sp >= high, run.count >= 3, let l = run.last, h[i].t - h[l].t <= 0.45 {
                let pre = run.filter { h[l].t - h[$0].t <= 0.4 }
                var post: [Int] = []
                var j = i
                while j < h.count, h[j].t - h[i].t <= 0.3, (h[j].spread ?? 0) >= high { post.append(j); j += 1 }
                let grow = pct(post.map { h[$0].scale }, 0.5) / max(0.001, pct(pre.map { h[$0].scale }, 0.5))
                out.append((pre, post, pct(pre.compactMap { h[$0].spread }, 0.5), post.compactMap { h[$0].spread }.max() ?? sp, h[i].t - h[l].t, grow))
                run = []
                i = j
                continue
            } else if let l = run.last, h[i].t - h[l].t > 0.45 { run = [] }
            i += 1
        }
        return out
    }

    /// Snaps: thumb + middle together (2+ frames), then within 0.35 s apart. `touch` is how close they were held,
    /// `drop` how far the middle tip came back toward the wrist from where it was held (palm lengths).
    static func snaps(_ h: [Hand]) -> [(touch: CGFloat, drop: CGFloat)] {
        var out: [(touch: CGFloat, drop: CGFloat)] = []
        var run: [Int] = []
        var i = 0
        while i < h.count {
            let e = h[i]
            if e.thumbMiddle < 0.5, e.thumbIndex > 0.35, e.thumbIndex < 8 { run.append(i); i += 1; continue }
            if run.count >= 2, let last = run.last {
                let top = run.map { h[$0].midReach }.max() ?? 0
                var best: CGFloat = 0, k = i
                while k < h.count, h[k].t - h[last].t <= 0.35 {
                    if h[k].thumbMiddle > 0.6, h[k].thumbMiddle < 8 { best = max(best, top - h[k].midReach) }
                    k += 1
                }
                if best > 0.05 { out.append((pct(run.map { h[$0].thumbMiddle }, 0.5), best)); i = k; run = []; continue }
            }
            run = []
            i += 1
        }
        return out
    }

    private static func every(_ h: [Hand], _ n: Int, cap: Int) -> [Hand] {
        let a = h.enumerated().filter { $0.offset % n == 0 }.map(\.element)
        guard a.count > cap else { return a }
        return (0..<cap).map { a[$0 * a.count / cap] }
    }

    /// The model before it has checked itself: shapes and thresholds straight from the recording.
    /// `loose` is for counting reps live during the onboarding, when the motions haven't been recorded yet.
    static func draft(_ rec: HandRecording, loose: Bool = false, log: (String) -> Void = { _ in }) -> HandModel {
        var samples: [HandModel.Sample] = []
        func add(_ label: String, _ hs: [Hand], step: Int) {
            for h in hs { samples.append(.init(label: label, f: h.feat, t: h.t, s: step)) }
        }
        let stepIndex = Dictionary(rec.steps.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { $1 })
        for id in poseSteps {
            add(id, every(hands(rec, id, trim: 0.35), 2, cap: 90), step: stepIndex[id] ?? 0)
        }
        add("other", every(hands(rec, "relaxed"), 2, cap: 160), step: stepIndex["relaxed"] ?? 0)

        var tu = HandModel.Tuning()
        let openSp = hands(rec, "open", trim: 0.35).compactMap(\.spread), budSp = hands(rec, "bud", trim: 0.35).compactMap(\.spread)
        var low: CGFloat = 0.22, high: CGFloat = 0.45
        if !openSp.isEmpty, !budSp.isEmpty {
            let b = pct(budSp, 0.8), o = pct(openSp, 0.2)
            if o > b * 1.3 { low = b + 0.25 * (o - b); high = b + 0.6 * (o - b) }
            tu.budSpread = min(low, max(0.06, b * 1.4))
            tu.burstSpread = high
        }
        // Mid-swipe open hands are blurry; the throws show what the hand looks like right before and after one.
        let openMin = pct(openSp, 0.2) * 0.85
        for id in ["side", "vert"] {
            add("open", every(hands(rec, id).filter { ($0.spread ?? 0) >= openMin && openMin > 0 }, 3, cap: 40), step: stepIndex[id] ?? 0)
        }
        let throwHands = hands(rec, "throw")
        let reps = bursts(throwHands, low: low, high: high)
        if !reps.isEmpty {
            // …unless a frame is plainly one of the other shapes (a fist made between throws must not become "ready to throw").
            var known = HandModel(samples: samples)
            rejects(&known)
            let pre = reps.flatMap { $0.pre.map { throwHands[$0] } }.filter { [.bud, .other].contains(known.classify($0).pose) }
            let post = reps.flatMap { $0.post.map { throwHands[$0] } }.filter { [.open, .other].contains(known.classify($0).pose) }
            add("bud", every(pre, 1, cap: 45), step: stepIndex["throw"] ?? 0)
            add("open", every(post, 1, cap: 30), step: stepIndex["throw"] ?? 0)
            tu.budSpread = min(low, max(tu.budSpread, pct(reps.map(\.bud), 0.8) * 1.4))
            let peak = pct(reps.map(\.peak), 0.5)
            tu.burstSpread = min(max(high, 0.7 * peak), 0.9 * peak)
            tu.burstSecs = Double(clamp(CGFloat(1.8 * Double(pct(reps.map { CGFloat($0.secs) }, 0.8)) + 0.1), 0.25, 0.5))
            let grow = pct(reps.map(\.grow), 0.5)
            tu.throwGrow = grow >= 1.12 ? 1 + 0.4 * (grow - 1) : 0
            log("throws \(reps.count): fingertips \(fmt(pct(reps.map(\.bud), 0.5))) → \(fmt(peak)) in \(fmt(pct(reps.map { CGFloat($0.secs) }, 0.5))) s, hand grew ×\(fmt(grow))")
        }
        let budReach = hands(rec, "bud", trim: 0.35).compactMap(\.reach), fistReach = hands(rec, "fist", trim: 0.35).compactMap(\.reach)
        if !budReach.isEmpty, !fistReach.isEmpty, pct(budReach, 0.1) > pct(fistReach, 0.9) * 1.15 {
            tu.budReach = (pct(budReach, 0.1) + pct(fistReach, 0.9)) / 2
        }
        let fist = hands(rec, "fist", trim: 0.35).map(\.scale)
        if !fist.isEmpty { tu.fistSize = clamp(pct(fist, 0.5) * 0.75, 0.07, 0.2) }
        let pinchD = hands(rec, "pinch", trim: 0.35).map(\.thumbIndex).filter { $0 < 8 }
        if !pinchD.isEmpty { tu.pinchTouch = clamp(pct(pinchD, 0.8) * 1.5, 0.22, 0.5) }

        for (id, axis) in [("side", 0), ("vert", 1)] {
            var st = strokes(hands(rec, id), axis: axis).sorted { $0.speed > $1.speed }
            guard st.count >= 2 else { continue }
            st = Array(st.prefix(max(2, st.count * 3 / 5)))    // the swipes, not the slower moves back
            let far = clamp(pct(st.map(\.travel), 0.5) * 0.5, 0.12, 0.3), fast = clamp(pct(st.map(\.speed), 0.5) * 0.45, 0.7, 3)
            log("\(id) swipes \(st.count): travel \(fmt(pct(st.map(\.travel), 0.5))), top speed \(fmt(pct(st.map(\.speed), 0.5))) → need \(fmt(far)) at \(fmt(fast))")
            if axis == 0 { tu.side = far; tu.sideSpeed = fast } else { tu.vert = far; tu.vertSpeed = fast; tu.flick = clamp(far * 0.85, 0.1, 0.25) }
        }
        let sn = snaps(hands(rec, "snap"))
        if !sn.isEmpty {
            tu.snapTouch = clamp(pct(sn.map(\.touch), 0.5) * 1.5, 0.25, 0.5)
            tu.snapDrop = clamp(pct(sn.map(\.drop), 0.5) * 0.6, 0.08, 0.4)
            log("snaps \(sn.count): touch \(fmt(pct(sn.map(\.touch), 0.5))), drop \(fmt(pct(sn.map(\.drop), 0.5)))")
        }
        if loose {
            tu.side = 0.1; tu.vert = 0.1; tu.flick = 0.09; tu.sideSpeed = 0.6; tu.vertSpeed = 0.6
            tu.snapTouch = 0.45; tu.snapDrop = 0.1
            tu.burstSpread = high * 0.9; tu.burstSecs = 0.5
        }

        var m = HandModel(samples: samples)
        m.tuning = tu
        prune(&m)
        rejects(&m)
        return m
    }

    /// A frame farther than this from a shape's samples isn't that shape: 3× the typical gap between a sample and
    /// its nearest same-shape neighbour (not counting the frames right next to it).
    private static func rejects(_ m: inout HandModel) {
        for label in Set(m.samples.map(\.label)) {
            let mine = m.samples.filter { $0.label == label }
            var gaps: [CGFloat] = []
            for (i, s) in mine.enumerated() where i % 2 == 0 {
                var best = Float.greatestFiniteMagnitude
                for o in mine where !(o.s == s.s && abs(o.t - s.t) < 0.35) {
                    if let d = HandModel.distance(s.f, o.f), d < best { best = d }
                }
                if best < .greatestFiniteMagnitude { gaps.append(CGFloat(best)) }
            }
            m.reject[label] = Float(clamp(3 * (gaps.isEmpty ? 0.12 : pct(gaps, 0.5)), 0.25, 0.55))
        }
    }

    /// Drops the frames that don't look like the rest of their own shape (the hand was still getting into it).
    private static func prune(_ m: inout HandModel) {
        var keep = [Bool](repeating: true, count: m.samples.count)
        for label in Set(m.samples.map(\.label)) where label != "other" {
            let idx = m.samples.indices.filter { m.samples[$0].label == label }
            guard idx.count >= 12 else { continue }
            var mean: [(Int, CGFloat)] = []
            for i in idx {
                var d: [CGFloat] = []
                for j in idx where j != i { if let x = HandModel.distance(m.samples[i].f, m.samples[j].f) { d.append(CGFloat(x)) } }
                mean.append((i, pct(d, 0.5)))
            }
            let typical = pct(mean.map(\.1), 0.5)
            for (i, v) in mean where v > typical * 2.2 + 0.05 { keep[i] = false }
        }
        m.samples = m.samples.enumerated().filter { keep[$0.offset] }.map(\.element)
    }

    static func fmt(_ v: CGFloat) -> String { String(format: "%.2f", Double(v)) }

    /// Plays every step back through the engine: what fired where.
    static func replay(_ rec: HandRecording, _ m: HandModel) -> [String: [GestureEngine.Kind: Int]] {
        var out: [String: [GestureEngine.Kind: Int]] = [:]
        for st in rec.steps {
            let e = GestureEngine(model: m)
            e.aspect = CGFloat(rec.aspect)
            var n: [GestureEngine.Kind: Int] = [:]
            for f in st.frames { for ev in e.feed(f) { n[ev.kind, default: 0] += 1 } }
            out[st.id] = n
        }
        return out
    }

    /// Per gesture group: what fired in a step that didn't ask for it ("relaxed: pinchTap ×1").
    private static func accidents(_ res: [String: [GestureEngine.Kind: Int]]) -> [String: (n: Int, what: [String])] {
        var bad: [String: (n: Int, what: [String])] = [:]
        for (step, n) in res.sorted(by: { $0.key < $1.key }) {
            let fine = (wanted[step] ?? []).union(harmless[step] ?? [])
            for (k, c) in n.sorted(by: { $0.key.rawValue < $1.key.rawValue }) where !fine.contains(k) {
                bad[k.group, default: (0, [])].n += c
                bad[k.group]!.what.append("\(k.rawValue) ×\(c) in \"\(step)\"")
            }
        }
        return bad
    }

    private static func hits(_ res: [String: [GestureEngine.Kind: Int]], group: String) -> Int {
        var n = 0
        for (step, w) in wanted { for k in w where k.group == group { n += res[step]?[k] ?? 0 } }
        return n
    }

    /// The whole study: shapes and thresholds from the recording, then replayed against the recording itself. Anything
    /// that fires where it wasn't asked for is made stricter, as long as the real ones are still caught.
    static func fit(_ rec: HandRecording, reps: [String: Int], log: (String) -> Void = { _ in }) -> (HandModel, FitReport) {
        var m = draft(rec, log: log)
        var res = replay(rec, m)
        let base = Dictionary(uniqueKeysWithValues: ["swipe", "throw", "snap"].map { ($0, hits(res, group: $0)) })
        var stuck = Set<String>()
        for _ in 0..<8 {
            let bad = accidents(res).filter { !stuck.contains($0.key) }
            if bad.isEmpty { break }
            for g in bad.keys.sorted() {
                let now = m.tuning.k(g)
                guard now < 1.9 else { stuck.insert(g); continue }
                var trial = m
                trial.tuning.strict[g] = now * 1.15
                let r = replay(rec, trial)
                let need = base[g].map { max(1, $0 * 6 / 10) } ?? 0
                if hits(r, group: g) >= need {
                    m = trial; res = r
                    log("by accident: \(bad[g]!.what.joined(separator: ", ")) → \(g) stricter ×\(fmt(now * 1.15))")
                } else {
                    stuck.insert(g)
                    log("by accident: \(bad[g]!.what.joined(separator: ", ")), but stricter would miss the real ones: \(g) left at ×\(fmt(now))")
                }
            }
        }

        var rep = FitReport()
        for id in ["throw", "side", "vert", "snap"] where rec.steps.contains(where: { $0.id == id }) {
            let got = (wanted[id] ?? []).reduce(0) { $0 + (res[id]?[$1] ?? 0) }
            let want = reps[id] ?? 3
            rep.caught.append((names[id] ?? id, min(got, want), want))
        }
        rep.falseAlarms = accidents(res).values.reduce(0) { $0 + $1.n }
        // Shapes: each sample judged by the others (not its own neighbours in time).
        var right: [String: Int] = [:], of: [String: Int] = [:], mixed: [String: Int] = [:]
        for (i, s) in m.samples.enumerated() where i % 2 == 0 && s.label != "other" {
            let got = m.classify(sample: s)
            of[s.label, default: 0] += 1
            if got.rawValue == s.label { right[s.label, default: 0] += 1 }
            else if got != .other { mixed["\(s.label) seen as \(got.rawValue)", default: 0] += 1 }
        }
        for l in poseSteps where of[l] != nil { rep.shapes.append((l, right[l] ?? 0, of[l]!)) }
        rep.lines = rep.caught.map { "\($0.name): caught \($0.got) of \($0.want)" }
        rep.lines.append(rep.falseAlarms == 0 ? "Nothing fired by accident, including while you were just moving around"
                                              : "\(rep.falseAlarms) accidental trigger(s) left in the recording")
        let weak = rep.shapes.filter { $0.right * 100 < $0.of * 85 }.map(\.label)
        if !weak.isEmpty { rep.lines.append("Shapes I'm less sure of: " + weak.joined(separator: ", ")) }
        m.notes = rep.lines + rep.shapes.map { "\($0.label) \($0.right)/\($0.of)" } + mixed.filter { $0.value >= 3 }.map { "\($0.key) ×\($0.value)" }.sorted()
            + m.tuning.strict.sorted { $0.key < $1.key }.map { "\($0.key) stricter ×\(fmt($0.value))" }
        for n in m.notes { log(n) }
        return (m, rep)
    }
}

// MARK: - Onboarding

/// The onboarding, frame by frame: asks for each shape and each real motion, records everything, counts reps live.
final class GestureTrainer {
    enum Kind { case pose, motion, relaxed }
    struct Step {
        let id: String, kind: Kind
        let say: String, show: String
        let secs: Double        // pose: seconds of hand to collect. motion: time allowed. relaxed: how long.
        var reps = 0
        var tip = ""
    }
    static let steps: [Step] = [
        Step(id: "open", kind: .pose, say: "Let's learn your hands. Hold up an open hand, fingers spread, and move it around slowly.", show: "✋  Open hand, fingers spread. Move it around slowly", secs: 4),
        Step(id: "fist", kind: .pose, say: "Make a fist, close to the camera. Turn it a little.", show: "✊  Fist, close to the camera. Turn it a little", secs: 4),
        Step(id: "point", kind: .pose, say: "Point up with one finger.", show: "☝️  Point up with one finger", secs: 3),
        Step(id: "pinch", kind: .pose, say: "Pinch your thumb and index finger together.", show: "🤏  Pinch thumb and index finger", secs: 3),
        Step(id: "bud", kind: .pose, say: "Now all five fingertips together, like you're holding something tiny.", show: "🤌  All five fingertips together", secs: 3.5),
        Step(id: "rock", kind: .pose, say: "Rock on. Index and pinky up.", show: "🤘  Rock on: index and pinky up", secs: 3),
        Step(id: "thumbsUp", kind: .pose, say: "Thumbs up.", show: "👍  Thumbs up", secs: 3),
        Step(id: "snapReady", kind: .pose, say: "Thumb and middle finger together, ready to snap. Don't snap yet.", show: "🫰  Thumb + middle finger together, don't snap yet", secs: 3),
        Step(id: "side", kind: .motion, say: "Now the real moves. Open hand, hold still, then swipe sideways and stop. Four times.", show: "✋ ↔︎  Hold still, swipe sideways, stop", secs: 16, reps: 4,
             tip: "Hold your open hand still for a beat, swipe, then stop."),
        Step(id: "vert", kind: .motion, say: "Same thing, up or down. Four times.", show: "✋ ↕︎  Hold still, swipe up or down, stop", secs: 16, reps: 4,
             tip: "Hold your open hand still for a beat, swipe, then stop."),
        Step(id: "throw", kind: .motion, say: "Now the throw. Fingertips together, then throw it at the screen and let your hand burst open. Five times.", show: "🤌 → 🖐  Fingertips together, then throw it at the screen", secs: 20, reps: 5,
             tip: "Hold your fingertips together for a beat, then burst your hand open fast."),
        Step(id: "snap", kind: .motion, say: "Snap your fingers. Three times.", show: "🫰  Snap your fingers", secs: 12, reps: 3,
             tip: "Hold your thumb and middle finger together for a beat before each snap."),
        Step(id: "relaxed", kind: .relaxed, say: "Last one. For ten seconds just be normal. Scratch your head, grab a drink, wave your hand around. No gestures.", show: "🙂  Just be normal: move around, no gestures", secs: 10),
    ]
    static var reps: [String: Int] { Dictionary(uniqueKeysWithValues: steps.filter { $0.reps > 0 }.map { ($0.id, $0.reps) }) }

    enum Phase { case ready, recording, studying }
    struct View: Equatable {
        var index = 0, total = GestureTrainer.steps.count
        var show = ""
        var phase = Phase.ready
        var progress = 0.0
        var reps = 0, want = 0
        var handSeen = false
    }

    var onSay: ((String) -> Void)?
    var onView: ((View) -> Void)?
    var onRep: (() -> Void)?
    var log: ((String) -> Void)?
    /// All steps recorded.
    var onFinish: ((HandRecording) -> Void)?

    private(set) var recording = HandRecording()
    private(set) var view = View()
    private var index = 0, phase = Phase.ready
    private var phaseStart = 0.0, readySecs = 0.0, recStart = 0.0, lastT = 0.0, seenSecs = 0.0
    private var cur: [HandFrame] = []
    private var reps = 0, tail: Double?
    private var retried = false
    private var engine: GestureEngine?
    private var started = false
    var finished: Bool { index >= Self.steps.count }

    init(aspect: Double = 4.0 / 3.0) { recording.aspect = aspect }

    private func announce(_ t: Double, prefix: String = "") {
        let st = Self.steps[index]
        let say = prefix + st.say
        phase = .ready; phaseStart = t
        readySecs = 1.0 + 0.36 * Double(say.split(separator: " ").count)   // long enough to hear it and get into position
        onSay?(say)
        push(handSeen: false)
    }

    private func push(handSeen: Bool, progress: Double = 0) {
        guard index < Self.steps.count else { return }
        let st = Self.steps[index]
        let v = View(index: index, show: st.show, phase: phase, progress: min(1, max(0, progress)), reps: reps, want: st.reps, handSeen: handSeen)
        if v != view { view = v; onView?(v) }
    }

    func feed(_ f: HandFrame) {
        let t = f.t
        guard !finished else { return }
        if !started { started = true; announce(t) }
        let st = Self.steps[index]
        let seen = Hand(f) != nil
        if phase == .ready {
            guard t - phaseStart >= readySecs else { push(handSeen: seen); return }
            phase = .recording; recStart = t; lastT = t; seenSecs = 0; reps = 0; tail = nil; cur = []
            if st.kind == .motion {
                if engine == nil {
                    let e = GestureEngine(model: GestureFit.draft(recording, loose: true))
                    e.aspect = CGFloat(recording.aspect)
                    engine = e
                }
                engine?.reset()
            }
        }
        cur.append(f)
        let dt = min(0.1, max(0, t - lastT))
        lastT = t
        if seen { seenSecs += dt }
        var done = false, failed = false, progress = 0.0
        switch st.kind {
        case .pose:
            progress = seenSecs / st.secs
            done = seenSecs >= st.secs
            failed = t - recStart > st.secs * 3 + 4
        case .relaxed:
            progress = (t - recStart) / st.secs
            done = progress >= 1
        case .motion:
            let want = GestureFit.wanted[st.id] ?? []
            for ev in engine?.feed(f) ?? [] where want.contains(ev.kind) { reps += 1; onRep?() }
            if reps >= st.reps, tail == nil { tail = t + 0.7 }
            progress = Double(reps) / Double(max(1, st.reps))
            done = tail.map { t >= $0 } ?? false
            failed = t - recStart > st.secs
        }
        push(handSeen: seen, progress: progress)
        guard done || failed else { return }

        let poor = st.kind == .pose ? seenSecs < st.secs * 0.5 : st.kind == .motion && reps < max(2, st.reps / 2)
        if !done, poor, !retried {
            retried = true
            log?("step \(st.id): too little (\(st.kind == .pose ? String(format: "%.1f s of hand", seenSecs) : "\(reps) reps")), asking again")
            announce(t, prefix: st.kind == .pose ? "I couldn't see your hand. Keep it in the camera's view. " : "I only caught \(reps). \(st.tip) ")
            return
        }
        log?("step \(st.id): \(cur.count) frames, \(String(format: "%.1f", seenSecs)) s of hand" + (st.kind == .motion ? ", \(reps) of \(st.reps) counted live" : ""))
        recording.steps.append(.init(id: st.id, frames: cur))
        cur = []; retried = false; index += 1
        if finished {
            phase = .studying
            var v = view
            v.phase = .studying; v.show = "Studying your hands…"; v.progress = 1
            view = v; onView?(v)
            onFinish?(recording)
        } else {
            announce(t)
        }
    }
}
