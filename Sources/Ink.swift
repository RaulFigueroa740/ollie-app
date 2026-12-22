import AppKit
import SwiftUI

// MARK: - Ink: the one look every Ollie surface shares (Dec 22 redesign)
//
// Black surfaces, white type, one size of everything. "On" is inversion (white with black ink), never a tint, so the
// only color on screen is the theme's orb and the few signals that mean something (red = error/live/down, amber = needs
// you, green = up). Pull sizes, radii, text shades and motion from here instead of writing new ones in a view.

enum Ink {
    // surfaces
    static let card = Color(white: 0.055)              // floating cards and windows
    static let well = Color(white: 0.02)               // a sunken area inside a card (camera, chart)
    static let fill = 0.075                            // a control at rest (white at this opacity)
    static let fillHover = 0.125
    static let fillPress = 0.18
    static let line = Color.white.opacity(0.09)        // hairlines and card edges

    // text (all readable on `card`: 0.5 is about 5:1)
    static let text = Color.white.opacity(0.96)
    static let text2 = Color.white.opacity(0.68)
    static let text3 = Color.white.opacity(0.5)

    // signals: only where the color is the information
    static let red = Color(hex: 0xFF5A52)
    static let amber = Color(hex: 0xFFB938)
    static let green = Color(hex: 0x3DD68C)

    // corners
    static let rCard: CGFloat = 18
    static let rGroup: CGFloat = 12
    static let rControl: CGFloat = 10

    static func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight) }

    // motion: quick, settles without bouncing
    static let quick = Animation.easeOut(duration: 0.16)
    static let settle = Animation.spring(response: 0.36, dampingFraction: 0.88)
}

/// Every button: a soft fill that brightens under the mouse and dips when pressed. `on` inverts it.
struct InkButton: ButtonStyle {
    var radius: CGFloat = Ink.rControl
    var on = false
    var bare = false            // no fill until the mouse is over it (× buttons, quiet links)
    func makeBody(configuration c: Configuration) -> some View { Face(c: c, radius: radius, on: on, bare: bare) }

    private struct Face: View {
        let c: Configuration
        let radius: CGFloat
        let on: Bool
        let bare: Bool
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            let k = !enabled ? (bare ? 0 : 0.04) : c.isPressed ? Ink.fillPress : hover ? Ink.fillHover : (bare ? 0 : Ink.fill)
            c.label
                .foregroundStyle(on ? Color.black : enabled ? Ink.text : Ink.text3)
                .background {
                    if on { shape.fill(.white.opacity(c.isPressed ? 0.8 : hover ? 0.92 : 1)) }
                    else { ThemedFill(shape: shape, strength: k) }
                }
                .contentShape(shape)
                .scaleEffect(c.isPressed ? 0.97 : 1)
                .animation(Ink.quick, value: hover)
                .animation(Ink.quick, value: c.isPressed)
                .onHover { hover = $0 }
        }
    }
}

/// A small switch: white track with a black knob when on.
struct InkSwitch: View {
    var on: Bool
    var body: some View {
        Capsule().fill(.white.opacity(on ? 1 : 0.16))
            .frame(width: 26, height: 15)
            .overlay(alignment: on ? .trailing : .leading) {
                Circle().fill(on ? Color.black : .white.opacity(0.75)).frame(width: 11, height: 11).padding(2)
            }
            .animation(Ink.settle, value: on)
    }
}

/// A setting with several choices: small caption, current value, and the up/down mark that says it steps.
struct InkTile<Leading: View>: View {
    var caption: String
    var value: String
    var action: () -> Void
    @ViewBuilder var leading: () -> Leading
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Text(caption).font(Ink.font(10)).foregroundStyle(Ink.text3)
                HStack(spacing: 5) {
                    leading()
                    Text(value).font(Ink.font(12, .medium)).lineLimit(1).minimumScaleFactor(0.8).contentTransition(.opacity)
                    Spacer(minLength: 0)
                }
            }
            .padding(.leading, 11).padding(.trailing, 6)
            .frame(maxWidth: .infinity).frame(height: 46)
            .overlay(alignment: .topTrailing) {
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 7.5, weight: .bold)).foregroundStyle(Ink.text3)
                    .padding(9)
            }
        }
        .buttonStyle(InkButton(radius: Ink.rGroup))
        .accessibilityLabel(caption).accessibilityValue(value)
    }
}
extension InkTile where Leading == EmptyView {
    init(caption: String, value: String, action: @escaping () -> Void) {
        self.init(caption: caption, value: value, action: action) { EmptyView() }
    }
}

/// The × in every window's corner.
struct InkClose: View {
    var help = "Close (Esc)"
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 9.5, weight: .bold)).foregroundStyle(Ink.text2)
                .frame(width: 22, height: 22)
        }
        .buttonStyle(InkButton(radius: 11, bare: true))
        .help(help)
        .accessibilityLabel("Close")
    }
}

extension View {
    /// The card every floating window sits on. `shadow: false` when the window draws its own.
    func inkCard(_ radius: CGFloat = Ink.rCard, shadow: Bool = true) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background {
            shape.fill(Ink.card)
                .overlay(shape.strokeBorder(Ink.line, lineWidth: 1))
                .shadow(color: .black.opacity(shadow ? 0.38 : 0), radius: 18, y: 8)
        }
    }
}

// MARK: - The notch's outline

/// Hangs from the top edge of the screen: small inward curves where it meets the edge (like the camera notch itself),
/// smooth corners at the bottom.
struct NotchShape: InsettableShape {
    var flare: CGFloat = NotchShape.flare
    var radius: CGFloat = 22
    var inset: CGFloat = 0
    static let flare: CGFloat = 8

    func inset(by amount: CGFloat) -> NotchShape { var s = self; s.inset += amount; return s }

    func path(in r: CGRect) -> Path {
        let l = r.minX + flare + inset, e = r.maxX - flare - inset, b = r.maxY - inset
        // A continuous corner starts a little before a round one would, and turns in more gently.
        let s = max(0, min((radius - inset) * 1.28, (e - l) / 2, b - r.minY - flare)), k = s * 0.36
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: l, y: r.minY + flare), control: CGPoint(x: l, y: r.minY))
        p.addLine(to: CGPoint(x: l, y: b - s))
        p.addCurve(to: CGPoint(x: l + s, y: b), control1: CGPoint(x: l, y: b - k), control2: CGPoint(x: l + k, y: b))
        p.addLine(to: CGPoint(x: e - s, y: b))
        p.addCurve(to: CGPoint(x: e, y: b - s), control1: CGPoint(x: e - k, y: b), control2: CGPoint(x: e, y: b - k))
        p.addLine(to: CGPoint(x: e, y: r.minY + flare))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY), control: CGPoint(x: e, y: r.minY))
        p.closeSubpath()
        return p
    }
}

// MARK: - The orb

/// Ollie's orb: one lit sphere in the theme's colors. The light says what it's doing: it rests high on the left when
/// idle, swells with your voice, circles round the orb while Ollie thinks or works, and pulses while it talks.
/// Flat drawing (no blurs), so it stays crisp at 14 pt and cheap to run.
struct OrbView: View {
    var state: OllieState
    var level: CGFloat
    var size: CGFloat
    @State private var motion = OrbMotion()
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        TimelineView(.animation(minimumInterval: state.live ? nil : 1 / 30)) { tl in
            let m = motion.step(tl.date.timeIntervalSinceReferenceDate, state: state, level: level,
                                colors: Theme.current.hex(state), pace: Prefs.shared.orbEnergy.pace, still: still)
            Canvas { ctx, sz in Self.draw(ctx, sz, m) }
                .frame(width: size, height: size)
                .scaleEffect(m.scale)
                .overlay { if Theme.current.hat { SantaHat(size: size * m.scale) } }
        }
        .frame(width: size, height: size)
    }

    static func draw(_ base: GraphicsContext, _ sz: CGSize, _ m: OrbMotion.Pose) {
        var ctx = base
        let r = min(sz.width, sz.height) / 2, c = CGPoint(x: sz.width / 2, y: sz.height / 2)
        let ball = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        func at(_ a: Double, _ d: CGFloat) -> CGPoint { CGPoint(x: c.x + CGFloat(cos(a)) * r * d, y: c.y + CGFloat(sin(a)) * r * d) }
        let main = m.colors[0], side = m.colors[1], tip = m.colors[2]
        ctx.clip(to: ball)
        // The sphere: brightest at the light, falling off to a deep edge. `turn` (0…1) = how much it's a moon in motion.
        ctx.fill(ball, with: .radialGradient(
            Gradient(stops: [.init(color: tip.mix(.white, 0.7).color, location: 0),
                             .init(color: main.color, location: 0.34 - 0.08 * m.turn),
                             .init(color: main.mix(side, 0.85).color, location: 0.66 - 0.14 * m.turn),
                             .init(color: side.mix(.black, 0.6 + 0.24 * m.turn).color, location: 1)]),
            center: at(m.angle, 0.46 + 0.22 * m.turn), startRadius: 0, endRadius: r * 1.62))
        // A little light coming back off the far side gives it depth.
        ctx.fill(ball, with: .radialGradient(Gradient(colors: [tip.color.opacity(0.32), tip.color.opacity(0)]),
                                             center: at(m.angle + .pi, 1.02), startRadius: 0, endRadius: r * 0.62))
        ctx.stroke(Path(ellipseIn: ball.boundingRect.insetBy(dx: r * 0.03, dy: r * 0.03)),
                   with: .linearGradient(Gradient(colors: [.white.opacity(0.5), .white.opacity(0.05)]),
                                         startPoint: at(m.angle, 1), endPoint: at(m.angle + .pi, 1)), lineWidth: max(0.5, r * 0.05))
    }
}

/// Keeps the orb's light, colors and size moving smoothly from one state to the next.
final class OrbMotion {
    struct RGB {
        var r, g, b: Double
        static let white = RGB(r: 1, g: 1, b: 1), black = RGB(r: 0, g: 0, b: 0)
        init(r: Double, g: Double, b: Double) { self.r = r; self.g = g; self.b = b }
        init(_ h: UInt32) { self.init(r: Double((h >> 16) & 255) / 255, g: Double((h >> 8) & 255) / 255, b: Double(h & 255) / 255) }
        func mix(_ o: RGB, _ k: Double) -> RGB { RGB(r: r + (o.r - r) * k, g: g + (o.g - g) * k, b: b + (o.b - b) * k) }
        var color: Color { Color(.sRGB, red: r, green: g, blue: b) }
    }
    struct Pose { var colors: [RGB]; var angle: Double; var turn: Double; var scale: CGFloat }

    static let rest = -2.2                    // the light's resting spot: up and to the left
    private var last: Double?
    private var angle = OrbMotion.rest, speed = 0.0, turn = 0.0, swell = 0.0
    private var colors: [RGB] = []

    func step(_ t: Double, state: OllieState, level: CGFloat, colors hex: [UInt32], pace: Double, still: Bool) -> Pose {
        let first = last == nil
        let dt = min(0.05, max(0, t - (last ?? t)))
        last = t
        let want = hex.map(RGB.init)
        let ease = first ? 1 : 1 - exp(-dt * 7)
        if colors.count != want.count { colors = want } else { for i in want.indices { colors[i] = colors[i].mix(want[i], ease) } }
        turn += ((state.busy ? 1 : 0) - turn) * ease
        speed += ((state.busy && !still ? 3.4 * pace : 0) - speed) * ease
        angle += speed * dt
        if !state.busy {   // glide home the short way, then drift a little
            let home = Self.rest + (still ? 0 : 0.22 * sin(t * 0.7 * pace))
            angle += (home - angle).remainder(dividingBy: 2 * .pi) * (first ? 1 : 1 - exp(-dt * 4))
        }
        let voice = state == .speaking ? 0.25 + 0.45 * abs(sin(t * 7.3)) * abs(sin(t * 3.1)) : state == .listening ? Double(level) : 0
        swell += (voice - swell) * (first ? 1 : 1 - exp(-dt * 18))
        let breathe = still ? 0 : 0.02 * sin(t * 1.8 * pace)
        return Pose(colors: colors, angle: angle, turn: turn, scale: CGFloat(1 + breathe + min(1, swell) * 0.24))
    }
}
