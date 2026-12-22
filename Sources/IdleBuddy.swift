import SwiftUI

/// While Ollie is idle, the orb slides down out of its spot at the top left of the notch strip into the line under
/// the notch, with a little face, and plays: wanders, rolls and bounces off the edges, hops, spins (then gets dizzy),
/// smiles, winks, looks around, naps. Replaces the last reply text there. Click-through.
struct IdleBuddy: View {
    static let size: CGFloat = 16
    @State private var brain = BuddyBrain()

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 1.0 / 60)) { tl in
                let p = brain.step(t: tl.date.timeIntervalSinceReferenceDate, width: geo.size.width)
                let s = IdleBuddy.size
                ZStack {
                    ZStack {
                        OrbView(state: .idle, level: 0, size: s)
                        BuddyFace(pose: p).frame(width: s, height: s)
                    }
                    .rotationEffect(.radians(p.angle))
                    .scaleEffect(x: 1 + p.squash, y: 1 - p.squash, anchor: .bottom)
                    .scaleEffect(p.scale)
                    if let z = p.z {
                        ForEach(0..<2, id: \.self) { i in
                            let ph = (z / 1.6 + Double(i) * 0.5).truncatingRemainder(dividingBy: 1)
                            Text("z")
                                .font(.system(size: 6 + 3 * ph, weight: .bold))
                                .foregroundStyle(.white.opacity(0.75 * (1 - ph)))
                                .offset(x: s * 0.55 + 5 * ph, y: -s * 0.4 - 10 * ph)
                        }
                    }
                }
                .position(x: p.x, y: p.y)
            }
        }
        .allowsHitTesting(false)
    }
}

struct BuddyPose {
    enum Eyes { case dots, happy, closed, wink, dizzy }
    enum Mouth { case smile, grin, o, flat }
    var x: CGFloat = 0, y: CGFloat = 0  // center, in the strip's coordinates
    var angle = 0.0                    // radians
    var squash: CGFloat = 0            // > 0 flattened, < 0 stretched
    var scale: CGFloat = 1
    var eyes = Eyes.dots
    var eyeOpen: CGFloat = 1
    var look = CGSize.zero             // -1…1 each way
    var mouth = Mouth.smile
    var z: Double?                     // nap: "z"s floating, time since the nap began
}

/// Eyes and mouth, drawn over the orb.
struct BuddyFace: View {
    var pose: BuddyPose
    var body: some View {
        Canvas { ctx, size in
            let s = size.width, c = CGPoint(x: s / 2, y: s / 2)
            let ink = GraphicsContext.Shading.color(.black.opacity(0.8))
            let lw = s * 0.075
            let lx = pose.look.width * s * 0.08, ly = pose.look.height * s * 0.06
            let ex = s * 0.19, ey = -s * 0.06
            func eye(_ side: CGFloat, _ kind: BuddyPose.Eyes) {
                let p = CGPoint(x: c.x + side * ex + lx, y: c.y + ey + ly)
                switch kind {
                case .dots:
                    let w = s * 0.13, h = max(s * 0.035, s * 0.19 * pose.eyeOpen)
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h)), with: ink)
                case .happy:  // ^
                    var a = Path()
                    a.move(to: CGPoint(x: p.x - s * 0.08, y: p.y + s * 0.04))
                    a.addQuadCurve(to: CGPoint(x: p.x + s * 0.08, y: p.y + s * 0.04), control: CGPoint(x: p.x, y: p.y - s * 0.09))
                    ctx.stroke(a, with: ink, style: StrokeStyle(lineWidth: lw, lineCap: .round))
                case .closed, .wink:  // ‿
                    var a = Path()
                    a.move(to: CGPoint(x: p.x - s * 0.08, y: p.y))
                    a.addQuadCurve(to: CGPoint(x: p.x + s * 0.08, y: p.y), control: CGPoint(x: p.x, y: p.y + s * 0.07))
                    ctx.stroke(a, with: ink, style: StrokeStyle(lineWidth: lw, lineCap: .round))
                case .dizzy:  // x
                    let d = s * 0.06
                    var a = Path()
                    a.move(to: CGPoint(x: p.x - d, y: p.y - d)); a.addLine(to: CGPoint(x: p.x + d, y: p.y + d))
                    a.move(to: CGPoint(x: p.x + d, y: p.y - d)); a.addLine(to: CGPoint(x: p.x - d, y: p.y + d))
                    ctx.stroke(a, with: ink, style: StrokeStyle(lineWidth: lw * 0.9, lineCap: .round))
                }
            }
            eye(-1, pose.eyes == .wink ? .dots : pose.eyes)
            eye(1, pose.eyes)
            let m = CGPoint(x: c.x + lx * 0.6, y: c.y + s * 0.17 + ly * 0.5)
            switch pose.mouth {
            case .smile, .flat:
                let w = s * 0.13, d = pose.mouth == .smile ? s * 0.08 : 0
                var a = Path()
                a.move(to: CGPoint(x: m.x - w, y: m.y))
                a.addQuadCurve(to: CGPoint(x: m.x + w, y: m.y), control: CGPoint(x: m.x, y: m.y + d * 2))
                ctx.stroke(a, with: ink, style: StrokeStyle(lineWidth: lw, lineCap: .round))
            case .grin:  // D, on its side
                let w = s * 0.16
                var a = Path()
                a.move(to: CGPoint(x: m.x - w, y: m.y - s * 0.02))
                a.addLine(to: CGPoint(x: m.x + w, y: m.y - s * 0.02))
                a.addQuadCurve(to: CGPoint(x: m.x - w, y: m.y - s * 0.02), control: CGPoint(x: m.x, y: m.y + s * 0.24))
                ctx.fill(a, with: ink)
            case .o:
                let r = s * 0.05
                ctx.fill(Path(ellipseIn: CGRect(x: m.x - r, y: m.y - r * 0.8, width: r * 2, height: r * 2.2)), with: ink)
            }
        }
    }
}

/// What the buddy is doing, one activity at a time, picked at random.
final class BuddyBrain {
    enum Act: CaseIterable { case enter, wander, roll, hop, spin, dizzy, smile, look, wink, nap, rest }

    private var act = Act.enter
    private var start = -1.0, end = 0.0
    private var last: Double?
    private var x = NotchView.orbX, h: CGFloat = 0, vx: CGFloat = 0
    private var angle = 0.0, spinFrom = 0.0
    private var sq: CGFloat = 0, sqV: CGFloat = 0  // squash spring
    private var hopPhase = 0.0
    private var nextBlink = 0.0, blinkAt = -1.0
    private var lookNow = CGSize.zero

    private var ground: CGFloat { Notch.height + 11 }
    private var r: CGFloat { IdleBuddy.size / 2 }

    private func begin(_ a: Act, _ t: Double, _ d: Double) { act = a; start = t; end = t + d }

    private func pickNext(_ t: Double) {
        if act == .enter { begin(.smile, t, 1.4); return }
        if act == .spin { begin(.dizzy, t, 1.1); sqV += 2; return }
        let weights: [(Act, Int)] = [(.wander, 6), (.roll, 4), (.hop, 4), (.spin, 2), (.smile, 3), (.look, 3),
                                     (.wink, 2), (.nap, 1), (.rest, 4)]
        var a = act
        while a == act {
            var n = Int.random(in: 0..<weights.reduce(0) { $0 + $1.1 })
            for (w, k) in weights { if n < k { a = w; break }; n -= k }
        }
        let dir: CGFloat = Bool.random() ? 1 : -1
        switch a {
        case .wander: vx = 26 * dir; begin(a, t, .random(in: 3...6))
        case .roll: vx = .random(in: 80...130) * dir; begin(a, t, .random(in: 2.2...3.6))
        case .hop: vx = Bool.random() ? 0 : 32 * dir; hopPhase = 0; begin(a, t, 0.5 * Double(Int.random(in: 3...5)))
        case .spin: spinFrom = angle; vx = 0; begin(a, t, 1.3)
        case .smile: begin(a, t, 1.6)
        case .look: begin(a, t, 2.4)
        case .wink: begin(a, t, 1.1)
        case .nap: begin(a, t, .random(in: 4...7))
        default: begin(a, t, .random(in: 1...2.5))
        }
    }

    func step(t: Double, width: CGFloat) -> BuddyPose {
        if start < 0 { begin(.enter, t, 0.7); nextBlink = t + 2 }
        let dt = CGFloat(min(0.05, max(0, t - (last ?? t))))
        last = t
        if t >= end { pickNext(t) }
        let e = t - start, u = min(1, e / max(0.01, end - start))
        let minX = r + 13, maxX = width - r - 13   // clear of the rounded corners

        var p = BuddyPose()
        var upright = true, tilt = 0.0
        var y = ground

        func bounceEdges() {
            if x < minX { x = minX; vx = abs(vx); sqV -= 2.4 }
            if x > maxX { x = maxX; vx = -abs(vx); sqV -= 2.4 }
        }

        switch act {
        case .enter:
            // Slides straight down out of the orb's spot at the top left, then lands with a squish.
            let top = Notch.height / 2
            let k = min(1, e / 0.45)
            let ease = k * k * (3 - 2 * k)
            x = NotchView.orbX
            y = top + (ground - top) * ease
            if e >= 0.45 && hopPhase == 0 { hopPhase = 1; sqV += 2.8 }
            p.eyes = e < 0.45 ? .dots : .happy
            p.mouth = e < 0.45 ? .o : .smile
            p.look = CGSize(width: 0, height: e < 0.45 ? 1 : 0)
        case .wander:
            x += vx * dt; bounceEdges()
            h = abs(sin(e * 9)) * 1.6
            tilt = sin(e * 9) * 0.12
            p.look = CGSize(width: vx > 0 ? 0.8 : -0.8, height: 0)
        case .roll:
            x += vx * dt; bounceEdges()
            angle += Double(vx * dt / r)
            upright = false
            p.mouth = .grin
        case .hop:
            hopPhase += Double(dt) / 0.5
            if hopPhase >= 1 { hopPhase -= 1; sqV += 2.2 }
            h = sin(hopPhase * .pi) * 9
            x += vx * dt; bounceEdges()
            p.eyes = h > 4 ? .happy : .dots
            p.mouth = .grin
            p.look = CGSize(width: vx > 0 ? 0.6 : (vx < 0 ? -0.6 : 0), height: 0)
        case .spin:
            let k = u * u * (3 - 2 * u)
            angle = spinFrom + k * 4 * .pi * (vx >= 0 ? 1 : -1)
            h = sin(u * .pi) * 7
            upright = false
            p.eyes = .happy; p.mouth = .grin
        case .dizzy:
            tilt = sin(e * 13) * 0.3 * (1 - u)
            p.eyes = .dizzy; p.mouth = .flat
        case .smile:
            h = abs(sin(u * .pi * 2)) * 3
            p.eyes = .happy; p.mouth = .grin
        case .look:
            let target = u < 0.3 ? CGSize(width: -1, height: 0) : u < 0.6 ? CGSize(width: 1, height: 0) : CGSize(width: 0, height: -1)
            p.mouth = u > 0.6 ? .o : .flat
            lookNow.width += (target.width - lookNow.width) * min(1, dt * 14)
            lookNow.height += (target.height - lookNow.height) * min(1, dt * 14)
            p.look = lookNow
        case .wink:
            if u > 0.2 && u < 0.75 { p.eyes = .wink; p.mouth = .grin } else { p.mouth = .smile }
        case .nap:
            p.eyes = .closed; p.mouth = .o
            p.z = e
            p.scale = 1 + 0.04 * CGFloat(sin(e * 2.4))
        case .rest:
            break
        }
        if act != .look { lookNow = p.look }
        if act != .hop && act != .enter { hopPhase = 0 }

        // Settle back upright (nearest whole turn) after rolling or spinning.
        if upright {
            let target = (angle / (2 * .pi)).rounded() * 2 * .pi
            angle += (target - angle) * Double(min(1, dt * 10))
        }
        if ![.hop, .smile, .spin, .wander].contains(act) { h += (0 - h) * min(1, dt * 12) }

        // Squash spring: kicked on landings and wall bounces.
        sqV += (-180 * sq - 14 * sqV) * dt
        sq += sqV * dt
        sq = max(-0.3, min(0.3, sq))

        // Blinks, whenever the eyes are plain dots.
        if t >= nextBlink { blinkAt = t; nextBlink = t + .random(in: 2.2...5.5) }
        let b = t - blinkAt
        if p.eyes == .dots && b >= 0 && b < 0.14 { p.eyeOpen = CGFloat(abs(b - 0.07) / 0.07) }

        p.x = x
        p.y = (act == .enter ? y : ground - h)
        p.angle = angle + tilt
        p.squash = sq
        return p
    }
}
