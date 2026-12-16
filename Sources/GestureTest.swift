// GestureTest: `Ollie --eyes-selftest` runs the whole gesture pipeline on a made-up hand, no camera needed:
// a pretend user goes through the onboarding, the model learns from that recording, and then scripted clips check
// that each gesture fires once and that ordinary movement (a hand coming into view, dropping away, a fist opening,
// a wave, fidgeting) fires nothing. `Ollie --eyes-fit` re-learns from the real saved onboarding recording.
// `Ollie --eyes-video <file.mp4> [--expect N]` plays a real camera (or Photo Booth screen) recording through the same
// Vision + engine path as the live camera and lists what fired, e.g. the user's own eye-flick video.

import Foundation
import CoreGraphics
import AVFoundation
import Vision

enum GestureTest {
    struct RNG {
        var s: UInt64
        mutating func next() -> Double {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Double((s >> 33) & 0xFFFFFF) / Double(0x1000000)
        }
        mutating func gauss() -> CGFloat { CGFloat((-2 * log(max(1e-9, next()))).squareRoot() * cos(2 * .pi * next())) }
        mutating func range(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * CGFloat(next()) }
    }

    // MARK: a made-up hand (wrist at 0,0, palm length 1, fingers toward -y)

    static let mcp: [CGPoint] = [CGPoint(x: -0.27, y: -0.95), CGPoint(x: 0, y: -1), CGPoint(x: 0.23, y: -0.94), CGPoint(x: 0.43, y: -0.82)]
    static let bone: [[CGFloat]] = [[0.42, 0.26, 0.20], [0.47, 0.30, 0.21], [0.43, 0.28, 0.20], [0.33, 0.20, 0.18]]
    static let lean: [CGFloat] = [-8, 0, 8, 18]
    static let thumbBase = CGPoint(x: -0.32, y: -0.28)

    /// Fingers by how curled they are (0 straight … 1 closed), thumb by how far it's folded across the palm.
    static func hand(curl: [CGFloat], thumb: CGFloat, fan: CGFloat = 1) -> [CGPoint] {
        var p = [CGPoint](repeating: .zero, count: HJ.count)
        let ta = (-50 + 95 * thumb) * .pi / 180
        var at = thumbBase
        p[1] = at
        for (i, len) in [0.36, 0.30, 0.26].enumerated() {
            let l = CGFloat(len) * (1 - 0.35 * thumb)
            at = CGPoint(x: at.x + sin(ta) * l, y: at.y - cos(ta) * l)
            p[2 + i] = at
        }
        for f in 0..<4 {
            let a = lean[f] * fan * .pi / 180
            let c = curl[f]
            var q = mcp[f]
            p[5 + 4 * f] = q
            var bend: CGFloat = 0
            for (i, add) in [90, 100, 70].enumerated() {
                bend += CGFloat(add) * c * .pi / 180
                let l = bone[f][i] * cos(bend)
                q = CGPoint(x: q.x + sin(a) * l, y: q.y - cos(a) * l)
                p[6 + 4 * f + i] = q
            }
        }
        return p
    }

    /// The eye-flick hand: index finger out, turned `deg` toward the hand's +x side (seen with the hand turned
    /// sideways, that's up), the other fingers half curled and hanging down.
    static func eyeHand(_ deg: CGFloat) -> [CGPoint] {
        var p = hand(curl: [0, 0.3, 0.3, 0.3], thumb: 1)
        func turn(_ f: Int, _ a: CGFloat) {
            let o = p[5 + 4 * f], c = cos(a * .pi / 180), sn = sin(a * .pi / 180)
            for i in 1...3 {
                let v = CGPoint(x: p[5 + 4 * f + i].x - o.x, y: p[5 + 4 * f + i].y - o.y)
                p[5 + 4 * f + i] = CGPoint(x: o.x + v.x * c - v.y * sn, y: o.y + v.x * sn + v.y * c)
            }
        }
        turn(0, deg)
        for f in 1...3 { turn(f, -60) }
        return p
    }

    /// The thumb laid in a line from its base to `to` (its tip touches something).
    static func thumb(_ p: inout [CGPoint], to: CGPoint) {
        for i in 1...3 { p[1 + i] = CGPoint(x: thumbBase.x + (to.x - thumbBase.x) * CGFloat(i) / 3, y: thumbBase.y + (to.y - thumbBase.y) * CGFloat(i) / 3) }
    }

    static func shape(_ name: String, _ rng: inout RNG) -> [CGPoint] {
        switch name {
        case "open": return hand(curl: [0, 0, 0, 0], thumb: 0, fan: 1.6)
        case "fist": return hand(curl: [1, 1, 1, 1], thumb: 1)
        case "point": return hand(curl: [0, 1, 1, 1], thumb: 1)
        case "rock": return hand(curl: [0, 1, 1, 0], thumb: 1)
        case "thumbsUp": return hand(curl: [1, 1, 1, 1], thumb: -0.25)
        case "pinch":
            var p = hand(curl: [0.35, 0.9, 0.9, 0.9], thumb: 0.5)
            thumb(&p, to: p[HJ.indexTip])
            return p
        case "snapReady":
            var p = hand(curl: [0.05, 0.4, 0.9, 0.9], thumb: 0.5)
            thumb(&p, to: p[HJ.middleTip])
            return p
        case "snapDone": return hand(curl: [0.1, 1, 0.9, 0.9], thumb: 0.1)
        case "bud":
            var p = hand(curl: [0, 0, 0, 0], thumb: 0)
            let tip = CGPoint(x: 0.03, y: -1.85)
            for f in 0..<4 {
                let m = mcp[f], end = CGPoint(x: tip.x + (CGFloat(f) - 1.5) * 0.03, y: tip.y + abs(CGFloat(f) - 1.5) * 0.02)
                for (i, k) in [0.42, 0.74, 1.0].enumerated() {
                    p[6 + 4 * f + i] = CGPoint(x: m.x + (end.x - m.x) * CGFloat(k), y: m.y + (end.y - m.y) * CGFloat(k))
                }
            }
            thumb(&p, to: CGPoint(x: tip.x - 0.04, y: tip.y + 0.06))
            return p
        default:   // "relaxed": a loose, half-curled hand, different every time
            return hand(curl: (0..<4).map { _ in rng.range(0.3, 0.65) }, thumb: rng.range(0.35, 0.7), fan: 0.9)
        }
    }

    /// A scripted piece of camera footage.
    struct Clip {
        var rng: RNG
        var t = 100.0
        var frames: [HandFrame] = []
        var at = CGPoint(x: 0.66, y: 0.55), size: CGFloat = 0.17, tilt: CGFloat = 0
        var mirror = false
        var face: CGRect?                        // a face in view, in frame units (for the eye flick)
        var pts: [CGPoint]
        var noise: CGFloat = Clip.jitter
        static var dt = 1.0 / 30                 // the camera's frame time
        static var jitter: CGFloat = 0.012       // how shaky the tracked joints are (palm lengths)

        init(seed: UInt64, shape s: String = "open") {
            rng = RNG(s: seed)
            pts = GestureTest.shape(s, &rng)
        }

        private mutating func emit(_ p: [CGPoint], at: CGPoint, size: CGFloat, tilt: CGFloat) {
            var j = [Float](repeating: -9, count: HJ.count * 2)
            let cs = cos(tilt), sn = sin(tilt)
            for i in 0..<HJ.count {
                var x = p[i].x + rng.gauss() * noise, y = p[i].y + rng.gauss() * noise
                if mirror { x = -x }
                (x, y) = (x * cs - y * sn, x * sn + y * cs)
                j[2 * i] = Float(at.x + x * size); j[2 * i + 1] = Float(at.y + y * size)
            }
            frames.append(HandFrame(t: t, j: j, face: face.map { [Float($0.minX), Float($0.minY), Float($0.width), Float($0.height)] }))
            t += Self.dt
        }

        /// No hand in view.
        mutating func gone(_ secs: Double) {
            for _ in 0..<Int(secs / Self.dt) { frames.append(.none(t)); t += Self.dt }
        }

        /// Stay in the current shape. `wander` drifts the hand around slowly (position, tilt, distance).
        mutating func hold(_ secs: Double, wander: CGFloat = 0) {
            let n = Int(secs / Self.dt)
            let ph = rng.range(0, 6)
            for i in 0..<n {
                let u = CGFloat(i) * CGFloat(Self.dt)
                let o = CGPoint(x: at.x + wander * sin(u * 1.3 + ph), y: at.y + wander * 0.7 * sin(u * 1.7 + ph))
                emit(pts, at: o, size: size * (1 + wander * 2 * sin(u * 0.9 + ph)), tilt: tilt + wander * 5 * sin(u * 1.1 + ph))
            }
        }

        /// Move and/or change shape, easing in and out.
        mutating func go(_ secs: Double, to: CGPoint? = nil, shape s: String? = nil, size z: CGFloat? = nil,
                         points: [CGPoint]? = nil, tilt tz: CGFloat? = nil) {
            let n = max(1, Int(secs / Self.dt))
            let a = at, b = to ?? at, p0 = pts, z0 = size, z1 = z ?? size, t0 = tilt, t1 = tz ?? tilt
            let p1 = points ?? s.map { GestureTest.shape($0, &rng) } ?? pts
            for i in 1...n {
                let u = CGFloat(i) / CGFloat(n), e = u * u * (3 - 2 * u)
                let p = (0..<HJ.count).map { CGPoint(x: p0[$0].x + (p1[$0].x - p0[$0].x) * e, y: p0[$0].y + (p1[$0].y - p0[$0].y) * e) }
                emit(p, at: CGPoint(x: a.x + (b.x - a.x) * e, y: a.y + (b.y - a.y) * e), size: z0 + (z1 - z0) * e, tilt: t0 + (t1 - t0) * e)
            }
            at = b; pts = p1; size = z1; tilt = t1
        }

        /// The eye-flick hand comes up beside the face (right of it, or left with `mirror`) and rests, finger at the eye.
        mutating func eyeStart(mirror m: Bool = false) {
            mirror = m
            tilt = m ? .pi / 2 : -.pi / 2
            face = m ? CGRect(x: 0.73, y: 0.32, width: 0.32, height: 0.4) : CGRect(x: 0.28, y: 0.32, width: 0.32, height: 0.4)
            pts = GestureTest.eyeHand(-12)
            let spot = m ? CGPoint(x: 0.38, y: 0.62) : CGPoint(x: 0.95, y: 0.62)
            at = CGPoint(x: spot.x, y: 1.2)
            go(0.3, to: spot)
            hold(0.7)
        }

        /// The user's move: a little dip, the finger snaps up, holds, and drifts back to the eye.
        mutating func eyeFlick(secs: Double = 0.1) {
            go(0.25, points: GestureTest.eyeHand(-35))
            go(secs, points: GestureTest.eyeHand(55))
            hold(0.3)
            go(0.45, points: GestureTest.eyeHand(-10))
            hold(0.3)
        }

        /// The hand comes up into view from below.
        mutating func enter(_ s: String, at p: CGPoint = CGPoint(x: 0.66, y: 0.55), secs: Double = 0.3) {
            pts = GestureTest.shape(s, &rng)
            at = CGPoint(x: p.x, y: 1.15)
            go(secs, to: p)
        }

        mutating func swipe(dx: CGFloat = 0, dy: CGFloat = 0, secs: Double = 0.2) { go(secs, to: CGPoint(x: at.x + dx, y: at.y + dy)) }

        mutating func throwIt() {
            go(0.25, shape: "bud"); hold(0.45)
            go(0.1, to: CGPoint(x: at.x, y: at.y - 0.03), shape: "open", size: size * 1.25); hold(0.4)
            go(0.4, to: CGPoint(x: at.x, y: at.y + 0.03), shape: "relaxed", size: size / 1.25)
        }

        mutating func snap() {
            go(0.25, shape: "snapReady"); hold(0.35)
            go(0.07, shape: "snapDone"); hold(0.3)
        }
    }

    // MARK: a pretend user doing the onboarding

    static func perform(_ id: String, seed: UInt64, from t: Double) -> [HandFrame] {
        var c = Clip(seed: seed)
        c.t = t
        switch id {
        case "side":
            c.enter("open")
            for i in 0..<5 {
                c.hold(0.5); c.swipe(dx: i % 2 == 0 ? 0.32 : -0.32); c.hold(0.5)
                c.go(0.9, to: CGPoint(x: 0.66, y: 0.55))
            }
        case "vert":
            c.enter("open")
            for i in 0..<5 {
                c.hold(0.5); c.swipe(dy: i % 2 == 0 ? -0.26 : 0.26); c.hold(0.5)
                c.go(0.9, to: CGPoint(x: 0.66, y: 0.55))
            }
        case "throw":
            c.enter("relaxed")
            for _ in 0..<6 { c.throwIt(); c.hold(0.2) }
        case "snap":
            c.enter("relaxed")
            for _ in 0..<4 { c.snap(); c.go(0.3, shape: "relaxed") }
        case "relaxed":
            c.enter("relaxed"); c.hold(1.2, wander: 0.05)
            c.go(0.25, to: CGPoint(x: 0.3, y: 0.4)); c.go(0.2, to: CGPoint(x: 0.9, y: 0.6))       // quick, loose moves
            c.go(0.5, shape: "fist"); c.hold(0.4); c.go(0.15, shape: "open"); c.hold(0.3)           // a fist opening
            c.go(0.3, to: CGPoint(x: c.at.x, y: 1.2)); c.gone(0.6)                                  // dropped out of view
            c.enter("open", secs: 0.25); c.go(0.2, to: CGPoint(x: 1.1, y: 0.5)); c.go(0.2, to: CGPoint(x: 0.4, y: 0.5))
            c.go(0.2, to: CGPoint(x: 1.0, y: 0.5)); c.go(0.2, to: CGPoint(x: 0.5, y: 0.5))         // a wave
            c.go(0.4, shape: "relaxed"); c.hold(1.5, wander: 0.06)
            c.go(0.3, shape: "point"); c.hold(0.5, wander: 0.03); c.go(0.3, shape: "relaxed")       // pointing at something
            c.go(0.3, to: CGPoint(x: 0.6, y: 0.3), shape: "pinch"); c.hold(0.15); c.go(0.2, shape: "relaxed")   // scratching
            c.hold(3, wander: 0.05)
        default:
            c.enter(id)
            if id == "fist" { c.go(0.3, size: 0.26) }
            c.hold(6, wander: 0.03)
        }
        c.gone(30)
        return c.frames
    }

    static func onboard(seed: UInt64, say: Bool) -> HandRecording {
        let tr = GestureTrainer()
        var rec: HandRecording?
        if say { tr.log = { print("  " + $0) } }
        tr.onFinish = { rec = $0 }
        var t = 100.0
        var playing: (step: Int, frames: [HandFrame], i: Int)?
        var guardN = 0
        while rec == nil, guardN < 200_000 {
            guardN += 1
            let v = tr.view
            var f = HandFrame.none(t)
            if v.phase == .recording, v.index < GestureTrainer.steps.count {
                if playing?.step != v.index {
                    playing = (v.index, perform(GestureTrainer.steps[v.index].id, seed: seed &+ UInt64(v.index) &* 977, from: t), 0)
                }
                if let p = playing, p.i < p.frames.count { f = p.frames[p.i]; f.t = t; playing!.i += 1 }
            } else { playing = nil }
            tr.feed(f)
            t += Clip.dt
        }
        return rec ?? tr.recording
    }

    // MARK: checks

    static var verbose = CommandLine.arguments.contains("-v")

    static func events(_ m: HandModel, _ c: Clip, onlyX: Bool = false) -> [GestureEngine.Kind] {
        let e = GestureEngine(model: m)
        e.onlyEyeFlick = onlyX
        if verbose { e.log = { print("      " + $0) } }
        var out: [GestureEngine.Kind] = []
        var hint = ""
        for f in c.frames {
            let ev = e.feed(f).map(\.kind)
            out += ev
            if verbose, e.hint != hint || !ev.isEmpty {
                hint = e.hint
                print(String(format: "      %.2f  %@  %@", f.t - 100, hint, ev.map(\.rawValue).joined(separator: " ")))
            }
        }
        return out
    }

    /// A good camera, a slow one (it drops to ~18 fps when the Mac is busy), and a shaky one.
    static func run() -> Bool {
        var ok = true
        for (fps, jitter, seed) in [(30.0, 0.012, UInt64(7)), (18.0, 0.012, UInt64(21)), (30.0, 0.022, UInt64(33)), (24.0, 0.018, UInt64(48))] {
            Clip.dt = 1 / fps; Clip.jitter = CGFloat(jitter)
            print("=== \(Int(fps)) fps, joint jitter \(jitter), seed \(seed) ===")
            if !runOnce(seed: seed) { ok = false }
        }
        print(ok ? "ALL PASS" : "SOME FAILED")
        return ok
    }

    static func runOnce(seed: UInt64) -> Bool {
        print("Onboarding a made-up hand…")
        let rec = onboard(seed: seed, say: verbose)
        let t0 = Date()
        let (m, rep) = GestureFit.fit(rec, reps: GestureTrainer.reps) { print("  " + $0) }
        print("  studied in \(String(format: "%.2f", Date().timeIntervalSince(t0))) s: \(m.samples.count) samples")
        print("  says: \(rep.spoken)")
        var ok = true
        func check(_ name: String, _ got: [GestureEngine.Kind], _ want: [GestureEngine.Kind]) {
            let pass = got == want
            if !pass { ok = false }
            print("\(pass ? "PASS" : "FAIL")  \(name)\(pass ? "" : ": got \(got.map(\.rawValue)), wanted \(want.map(\.rawValue))")")
        }
        check("onboarding caught every rep", rep.caught.filter { $0.got < $0.want }.map { _ in .snap }, [])
        check("onboarding left no accidental triggers", rep.falseAlarms == 0 ? [] : [.snap], [])

        func clip(_ seed: UInt64, _ build: (inout Clip) -> Void) -> Clip {
            var c = Clip(seed: seed)
            build(&c)
            return c
        }
        for round in 0..<3 {
            let s = seed &* 31 &+ UInt64(1000 + round * 100)
            let spot = [CGPoint(x: 0.66, y: 0.55), CGPoint(x: 0.5, y: 0.45), CGPoint(x: 0.8, y: 0.6)][round]
            let size: CGFloat = [0.17, 0.14, 0.2][round]
            print("— round \(round + 1): hand at \(spot.x), \(spot.y), size \(size)")
            func start(_ c: inout Clip, _ shape: String) { c.size = size; c.enter(shape, at: spot); c.hold(0.6) }

            check("throw opens", events(m, clip(s + 1) { start(&$0, "relaxed"); $0.throwIt(); $0.hold(0.5) }), [.throwOpen])
            check("throw with the other hand", events(m, clip(s + 2) { $0.mirror = true; start(&$0, "relaxed"); $0.throwIt(); $0.hold(0.5) }), [.throwOpen])
            check("a fist opening is not a throw", events(m, clip(s + 3) { start(&$0, "fist"); $0.size = 0.1; $0.go(0.1, shape: "open"); $0.hold(0.6) }), [])
            check("fingertips drifting apart slowly is not a throw", events(m, clip(s + 4) { start(&$0, "bud"); $0.go(1.0, shape: "open"); $0.hold(0.5) }), [])
            check("hand coming into view fires nothing", events(m, clip(s + 5) { $0.size = size; $0.enter("open", at: spot, secs: 0.2); $0.hold(1) }), [])
            check("open hand dropped out of view fires nothing", events(m, clip(s + 6) { start(&$0, "open"); $0.go(0.25, to: CGPoint(x: spot.x, y: 1.25)); $0.gone(1) }), [])
            check("open hand pulled away sideways fires nothing", events(m, clip(s + 7) { start(&$0, "open"); $0.go(0.25, to: CGPoint(x: 1.6, y: spot.y)); $0.gone(1) }), [])
            check("swipe right, slow return", events(m, clip(s + 8) { start(&$0, "open"); $0.swipe(dx: 0.3); $0.hold(0.5); $0.go(0.9, to: spot); $0.hold(0.5) }), [.swipeRight])
            check("swipe left, quick return", events(m, clip(s + 9) { start(&$0, "open"); $0.swipe(dx: -0.3); $0.hold(0.2); $0.swipe(dx: 0.3); $0.hold(0.6) }), [.swipeLeft])
            check("swipe up then swipe down", events(m, clip(s + 10) {
                start(&$0, "open"); $0.swipe(dy: -0.25); $0.hold(0.4); $0.go(0.9, to: spot); $0.hold(0.6); $0.swipe(dy: 0.25); $0.hold(0.6)
            }), [.swipeUp, .swipeDown])
            check("two swipes right in a row", events(m, clip(s + 11) {
                start(&$0, "open"); $0.swipe(dx: 0.3); $0.hold(0.3); $0.go(0.7, to: spot); $0.hold(0.4); $0.swipe(dx: 0.3); $0.hold(0.5)
            }), [.swipeRight, .swipeRight])
            check("a wave is not a swipe", events(m, clip(s + 12) {
                start(&$0, "open")
                for _ in 0..<3 { $0.swipe(dx: 0.3, secs: 0.17); $0.swipe(dx: -0.3, secs: 0.17) }
                $0.go(0.3, shape: "relaxed"); $0.hold(0.5)
            }), [])
            check("open hand drifting slowly fires nothing", events(m, clip(s + 13) { start(&$0, "open"); $0.go(1.6, to: CGPoint(x: spot.x + 0.3, y: spot.y)); $0.hold(0.5) }), [])
            check("fingertip flick up", events(m, clip(s + 14) { start(&$0, "point"); $0.swipe(dy: -0.22, secs: 0.15); $0.hold(0.5) }), [.swipeUp])
            check("close-up fist held closes everything", events(m, clip(s + 15) { $0.size = 0.25; $0.enter("fist", at: spot); $0.hold(1.8) }), [.closeAll])
            check("a far-away fist does nothing", events(m, clip(s + 16) { $0.size = 0.09; $0.enter("fist", at: spot); $0.hold(2) }), [])
            check("a fist held briefly does nothing", events(m, clip(s + 17) { $0.size = 0.25; $0.enter("fist", at: spot); $0.hold(0.5); $0.go(0.2, shape: "relaxed"); $0.hold(0.5) }), [])
            check("pinch and let go", events(m, clip(s + 18) { start(&$0, "relaxed"); $0.go(0.2, shape: "pinch"); $0.hold(0.5); $0.go(0.15, shape: "relaxed"); $0.hold(0.5) }), [.pinchTap])
            let vol = events(m, clip(s + 19) { start(&$0, "relaxed"); $0.go(0.2, shape: "pinch"); $0.hold(0.3); $0.go(0.6, to: CGPoint(x: spot.x, y: spot.y - 0.22)); $0.hold(0.3); $0.go(0.15, shape: "relaxed"); $0.hold(0.4) })
            check("pinch and raise turns the volume up", vol.isEmpty || !vol.allSatisfy { $0 == .volumeUp } || vol.count < 3 ? vol + [.snap] : [], [])
            check("rock on plays / pauses once", events(m, clip(s + 20) { start(&$0, "relaxed"); $0.go(0.2, shape: "rock"); $0.hold(1.5) }), [.playPause])
            check("snap", events(m, clip(s + 21) { start(&$0, "relaxed"); $0.snap(); $0.hold(0.3) }), [.snap])
            check("eye flick ×3: a post each", events(m, clip(s + 24) { $0.eyeStart(); for _ in 0..<3 { $0.eyeFlick() } }), [.eyeFlick, .eyeFlick, .eyeFlick])
            check("eye flick with the other hand", events(m, clip(s + 25) { $0.eyeStart(mirror: true); $0.eyeFlick() }), [.eyeFlick])
            check("finger raised slowly by the eye does nothing", events(m, clip(s + 26) {
                $0.eyeStart(); $0.go(1.0, points: GestureTest.eyeHand(55)); $0.hold(0.5); $0.go(1.0, points: GestureTest.eyeHand(-10)); $0.hold(0.4)
            }), [])
            check("whole hand turned up by the eye is not an eye flick", events(m, clip(s + 27) {
                $0.eyeStart(); $0.go(0.12, tilt: $0.tilt - 1.2); $0.hold(0.4); $0.go(0.5, tilt: $0.tilt + 1.2); $0.hold(0.4)
            }).filter { $0 == .eyeFlick }, [])
            check("finger flicked up away from the face is not an eye flick", events(m, clip(s + 28) {
                $0.eyeStart(); $0.face = CGRect(x: 0.05, y: 0.05, width: 0.15, height: 0.2); $0.hold(0.5); $0.eyeFlick()
            }).filter { $0 == .eyeFlick }, [])
            check("finger flicked up with no face in view is not an eye flick", events(m, clip(s + 29) {
                $0.eyeStart(); $0.face = nil; $0.hold(1.6); $0.eyeFlick()
            }).filter { $0 == .eyeFlick }, [])
            check("hand arriving by the face, finger up, fires nothing", events(m, clip(s + 30) {
                $0.face = CGRect(x: 0.28, y: 0.32, width: 0.32, height: 0.4); $0.tilt = -.pi / 2; $0.pts = GestureTest.eyeHand(55)
                $0.at = CGPoint(x: 0.95, y: 1.2); $0.go(0.25, to: CGPoint(x: 0.95, y: 0.62)); $0.hold(0.8)
            }), [])
            check("thumbs up does nothing", events(m, clip(s + 22) { start(&$0, "thumbsUp"); $0.hold(1.5) }), [])
            check("fidgeting does nothing", events(m, clip(s + 23) {
                start(&$0, "relaxed"); $0.hold(1.5, wander: 0.06)
                $0.go(0.2, to: CGPoint(x: 0.3, y: 0.3)); $0.go(0.25, to: CGPoint(x: 1.0, y: 0.7)); $0.go(0.3, shape: "fist"); $0.go(0.2, shape: "relaxed")
                $0.go(0.25, to: CGPoint(x: 0.6, y: 0.4), shape: "open"); $0.go(0.3, shape: "relaxed"); $0.hold(1.5, wander: 0.05)
                $0.go(0.3, to: CGPoint(x: 0.6, y: 1.3)); $0.gone(0.5)
            }), [])
        }
        // X mode: no learned hand needed, the eye flick is the only thing that fires.
        let blank = HandModel(samples: [])
        check("X mode, no learned hand: eye flick ×2", events(blank, clip(seed &+ 501) { $0.eyeStart(); $0.eyeFlick(); $0.eyeFlick() }, onlyX: true), [.eyeFlick, .eyeFlick])
        check("X mode with the learned hand: eye flick", events(m, clip(seed &+ 502) { $0.eyeStart(); $0.eyeFlick() }, onlyX: true), [.eyeFlick])
        check("X mode: throw, swipe, snap, rock, fist do nothing", events(m, clip(seed &+ 503) {
            $0.enter("relaxed"); $0.hold(0.6); $0.throwIt(); $0.go(0.3, shape: "open"); $0.hold(0.6); $0.swipe(dx: 0.3); $0.hold(0.5)
            $0.snap(); $0.go(0.2, shape: "rock"); $0.hold(1.2); $0.size = 0.25; $0.go(0.3, shape: "fist"); $0.hold(1.8)
            $0.go(0.2, shape: "point"); $0.hold(0.5); $0.swipe(dy: -0.22, secs: 0.15); $0.hold(0.5)
        }, onlyX: true), [])
        return ok
    }

    /// `--eyes-video <file> [--expect N]`: a recording through Vision and the engine, frame by frame, as if live.
    static func video(_ path: String, expect: Int?) -> Bool {
        guard let m = HandModel.load() else { print("no gestures.json: do the eyes onboarding first"); return false }
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        guard let track = asset.tracks(withMediaType: .video).first, let reader = try? AVAssetReader(asset: asset) else {
            print("can't read \(path)"); return false
        }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(out)
        reader.startReading()
        let e = GestureEngine(model: m)
        e.onlyEyeFlick = CommandLine.arguments.contains("--x-mode")
        e.log = { print("     " + $0) }
        let hreq = VNDetectHumanHandPoseRequest()
        hreq.maximumHandCount = 2
        let freq = VNDetectFaceRectanglesRequest()
        var frames = 0, hands = 0, faces = 0, t0: Double?
        var fired: [GestureEngine.Kind] = []
        while let sb = out.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sb).seconds
            if t0 == nil { t0 = pts }
            let t = pts - t0!
            let aspect = CGFloat(CVPixelBufferGetWidth(pb)) / CGFloat(max(1, CVPixelBufferGetHeight(pb)))
            e.aspect = aspect
            try? VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up, options: [:]).perform([hreq, freq])
            var f = Eyes.hands(hreq.results ?? [], aspect: aspect).max { $0.size < $1.size }.map { HandFrame(t: t, j: $0.j, wristGuessed: $0.guessed ? true : nil) } ?? .none(t)
            f.face = Eyes.face(freq.results ?? [], aspect: aspect)
            frames += 1
            if f.seen { hands += 1 }
            if f.face != nil { faces += 1 }
            for ev in e.feed(f) {
                fired.append(ev.kind)
                print(String(format: "  %5.2f s  %@", t, ev.kind.rawValue))
            }
        }
        print("\(frames) frames, hand in \(hands), face in \(faces); fired: \(fired.isEmpty ? "nothing" : fired.map(\.rawValue).joined(separator: " "))")
        guard let expect else { return true }
        let n = fired.filter { $0 == .eyeFlick }.count
        let pass = n == expect && fired.count == n
        print(pass ? "PASS  \(n) eye flicks, nothing else" : "FAIL  wanted \(expect) eye flicks and nothing else")
        return pass
    }

    /// Learn again from the onboarding that's saved on disk.
    static func refit() -> Bool {
        guard let rec = HandRecording.load() else { print("no saved onboarding at \(HandModel.recordingURL.path)"); return false }
        let (m, rep) = GestureFit.fit(rec, reps: GestureTrainer.reps) { print($0) }
        guard m.has("open"), m.samples.count >= 60 else { print("not enough in the recording to use"); return false }
        m.save()
        print("saved \(m.samples.count) samples. \(rep.spoken)")
        return true
    }
}
