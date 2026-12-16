import SwiftUI

/// Ollie's orb, as on the Mac (`OrbView` in Sources/main.swift): the talk button. Its colors follow the Mac's theme
/// (sent with every chat update) and its state: listening while you talk, thinking, working, speaking.
struct OrbView: View {
    var state: String
    var level: CGFloat
    var palette: [Color]
    var size: CGFloat

    private var busy: Bool { state == "thinking" || state == "working" }

    var body: some View {
        TimelineView(.animation) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            let pal = palette.count >= 3 ? palette : OrbView.aurora[state] ?? OrbView.aurora["idle"]!
            let speed: Double = busy ? 2.4 : (state == "listening" ? 1.5 : (state == "speaking" ? 1.2 : 0.55))
            let lvl: CGFloat = state == "speaking" ? 0.3 + 0.35 * CGFloat(abs(sin(t * 7.3)) * abs(sin(t * 3.1))) : level
            let breathe = 1 + 0.035 * CGFloat(sin(t * 2)) + lvl * 0.2

            ZStack {
                Circle()
                    .fill(RadialGradient(colors: [pal[0].opacity(0.6), pal[1].opacity(0.25), .clear],
                                         center: .center, startRadius: size * 0.15, endRadius: size * 0.9))
                    .frame(width: size * 1.8, height: size * 1.8)
                    .blur(radius: size * 0.1)
                    .opacity(0.55 + Double(lvl) * 0.45)
                    .scaleEffect(breathe)

                if state == "listening" {
                    ForEach(0..<3, id: \.self) { i in
                        let p = (t * 0.7 + Double(i) / 3).truncatingRemainder(dividingBy: 1)
                        Circle()
                            .stroke(pal[0].opacity(0.55 * (1 - p)), lineWidth: 1.5)
                            .frame(width: size * (1 + CGFloat(p) * 0.75), height: size * (1 + CGFloat(p) * 0.75))
                    }
                }

                ZStack {
                    Circle().fill(AngularGradient(gradient: Gradient(colors: pal + [pal[0]]), center: .center, angle: .radians(t * speed)))
                    ForEach(0..<3, id: \.self) { i in
                        let a = t * speed * (0.8 + Double(i) * 0.4) + Double(i) * 2.1
                        Circle()
                            .fill(pal[(i + 1) % pal.count])
                            .frame(width: size * 0.72, height: size * 0.72)
                            .offset(x: CGFloat(cos(a)) * size * 0.3, y: CGFloat(sin(a * 1.3)) * size * 0.3)
                            .blur(radius: size * 0.17)
                            .opacity(0.85)
                    }
                    Circle().fill(RadialGradient(colors: [Color.black.opacity(0), Color.black.opacity(0.45)],
                                                 center: .center, startRadius: size * 0.28, endRadius: size * 0.55))
                    Circle().fill(RadialGradient(colors: [.white.opacity(0.75), .white.opacity(0)],
                                                 center: UnitPoint(x: 0.32, y: 0.26), startRadius: 0, endRadius: size * 0.24))
                    Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.65), .white.opacity(0.04)],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing),
                                          lineWidth: max(1, size * 0.018))
                }
                .compositingGroup()
                .frame(width: size, height: size)
                .clipShape(Circle())
                .scaleEffect(breathe)
                .shadow(color: pal[0].opacity(0.7), radius: size * 0.12)

                if busy {
                    Circle()
                        .trim(from: 0, to: 0.3)
                        .stroke(AngularGradient(gradient: Gradient(colors: [.clear, pal[1], .white]), center: .center),
                                style: StrokeStyle(lineWidth: max(2, size * 0.035), lineCap: .round))
                        .frame(width: size * 1.3, height: size * 1.3)
                        .rotationEffect(.radians(t * 3.2))
                    Circle()
                        .trim(from: 0, to: 0.18)
                        .stroke(pal[2].opacity(0.8), style: StrokeStyle(lineWidth: max(1.5, size * 0.022), lineCap: .round))
                        .frame(width: size * 1.45, height: size * 1.45)
                        .rotationEffect(.radians(-t * 2.1))
                }
            }
            .frame(width: size * 1.8, height: size * 1.8)
            .animation(.easeInOut(duration: 0.5), value: state)
        }
    }

    /// The Aurora theme (the Mac's default), until the Mac has sent its own.
    static let aurora: [String: [Color]] = [
        "idle": [0x6366F1, 0xA855F7, 0x22D3EE], "listening": [0x22D3EE, 0x3B82F6, 0x2DD4BF],
        "thinking": [0xA855F7, 0xEC4899, 0x6366F1], "working": [0xFB923C, 0xF472B6, 0x8B5CF6],
        "speaking": [0x34D399, 0x22D3EE, 0x60A5FA], "error": [0xF43F5E, 0xF97316, 0xFB7185],
    ].mapValues { $0.map { Color(hex: $0) } }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}
