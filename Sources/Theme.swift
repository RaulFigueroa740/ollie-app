import SwiftUI
import AppKit

// MARK: - Themes
//
// Every surface is black and white (Ink.swift); a theme colors the orb (in the notch, on cards and as the cursor), the
// voice bars and a faint wash and particles at the bottom of the notch panel. Pick it with the arrow in the open
// notch panel, the menu bar's Theme menu, or by saying "<name> theme". Stored in UserDefaults `ollie.theme`.

enum ThemeParticles { case none, snow, embers, bubbles, stars, fireflies, hearts, hud }

struct Theme: Identifiable, Equatable {
    let id: String
    let name: String
    let symbol: String          // SF Symbol shown in the theme row
    let idle, listening, thinking, working, speaking: [UInt32]
    var error: [UInt32] = [0xF43F5E, 0xF97316, 0xFB7185]
    let accent: UInt32          // send button, "on" chips, cursor label edge
    var panel: UInt32 = 0x000000 // the notch panel fades from black (at the notch) to this at the bottom
    var particles: ThemeParticles = .none
    var particleColors: [UInt32] = [0xFFFFFF]
    var glass = false           // Liquid Glass panel, chips and cards
    var hat = false             // Santa hat on the orb
    var title: [UInt32]? = nil  // card title gradient (default: the idle palette)

    static func == (a: Theme, b: Theme) -> Bool { a.id == b.id }

    func hex(_ s: OllieState) -> [UInt32] {
        switch s {
        case .idle: return idle
        case .listening: return listening
        case .thinking: return thinking
        case .working: return working
        case .speaking: return speaking
        case .error: return error
        }
    }
    func palette(_ s: OllieState) -> [Color] { hex(s).map { Color(hex: $0) } }
    var accentColor: Color { Color(hex: accent) }
    var panelColor: Color { Color(hex: panel) }
    var titleColors: [Color] { (title ?? idle).map { Color(hex: $0) } }
    var particleColorList: [Color] { particleColors.map { Color(hex: $0) } }

    static var current: Theme { ThemeStore.shared.theme }

    static let all: [Theme] = [
        Theme(id: "mono", name: "Mono", symbol: "circle.lefthalf.filled",      // the default: black and white
              idle: [0xF2F2F4, 0xA9A9B0, 0xFFFFFF], listening: [0xFFFFFF, 0xC4C4CB, 0xFFFFFF],
              thinking: [0xE6E6EA, 0x8A8A92, 0xFFFFFF], working: [0xE6E6EA, 0x8A8A92, 0xFFFFFF],
              speaking: [0xFFFFFF, 0xBDBDC4, 0xFFFFFF], accent: 0xFFFFFF, title: [0xFFFFFF, 0xFFFFFF]),
        Theme(id: "aurora", name: "Aurora", symbol: "sparkles",
              idle: [0x6366F1, 0xA855F7, 0x22D3EE], listening: [0x22D3EE, 0x3B82F6, 0x2DD4BF],
              thinking: [0xA855F7, 0xEC4899, 0x6366F1], working: [0xFB923C, 0xF472B6, 0x8B5CF6],
              speaking: [0x34D399, 0x22D3EE, 0x60A5FA], accent: 0xA78BFA,
              title: [0xC4B5FD, 0x67E8F9, 0xF9A8D4]),
        Theme(id: "christmas", name: "Christmas", symbol: "tree.fill",
              idle: [0xEF4444, 0x22C55E, 0xFACC15], listening: [0x22C55E, 0x16A34A, 0xFDE68A],
              thinking: [0xDC2626, 0xFACC15, 0x15803D], working: [0xF59E0B, 0xEF4444, 0x22C55E],
              speaking: [0x4ADE80, 0xFDE047, 0xF87171], accent: 0xF87171, panel: 0x0F2E1A,
              particles: .snow, hat: true, title: [0xFCA5A5, 0xFDE68A, 0x86EFAC]),
        Theme(id: "glass", name: "Liquid Glass", symbol: "drop.fill",
              idle: [0xBAE6FD, 0xC4B5FD, 0xF0F9FF], listening: [0x67E8F9, 0xBAE6FD, 0xFFFFFF],
              thinking: [0xC4B5FD, 0xF0ABFC, 0xBFDBFE], working: [0xFDE68A, 0xFBCFE8, 0xBAE6FD],
              speaking: [0xA7F3D0, 0xBAE6FD, 0xFFFFFF], accent: 0x7DD3FC, glass: true,
              title: [0xFFFFFF, 0xBAE6FD, 0xE9D5FF]),
        Theme(id: "sunset", name: "Sunset", symbol: "sun.horizon.fill",
              idle: [0xFB923C, 0xF472B6, 0xA855F7], listening: [0xFDBA74, 0xF97316, 0xFDE68A],
              thinking: [0xF472B6, 0xC026D3, 0xFB7185], working: [0xF59E0B, 0xEF4444, 0xEC4899],
              speaking: [0xFCD34D, 0xFB923C, 0xF9A8D4], accent: 0xFB923C, panel: 0x2E0F22,
              title: [0xFDBA74, 0xF9A8D4, 0xD8B4FE]),
        Theme(id: "ocean", name: "Ocean", symbol: "water.waves",
              idle: [0x0EA5E9, 0x14B8A6, 0x3B82F6], listening: [0x22D3EE, 0x06B6D4, 0x67E8F9],
              thinking: [0x3B82F6, 0x6366F1, 0x0EA5E9], working: [0x2DD4BF, 0x0EA5E9, 0x818CF8],
              speaking: [0x5EEAD4, 0x7DD3FC, 0x38BDF8], accent: 0x38BDF8, panel: 0x052436,
              particles: .bubbles, particleColors: [0x7DD3FC, 0x5EEAD4], title: [0x7DD3FC, 0x5EEAD4, 0xA5B4FC]),
        Theme(id: "forest", name: "Forest", symbol: "leaf.fill",
              idle: [0x22C55E, 0x84CC16, 0x14B8A6], listening: [0x4ADE80, 0xA3E635, 0x2DD4BF],
              thinking: [0x16A34A, 0x65A30D, 0x0D9488], working: [0xEAB308, 0x84CC16, 0x22C55E],
              speaking: [0x86EFAC, 0xBEF264, 0x5EEAD4], accent: 0x4ADE80, panel: 0x0A2410,
              particles: .fireflies, particleColors: [0xD9F99D, 0xFDE68A], title: [0x86EFAC, 0xD9F99D, 0x5EEAD4]),
        Theme(id: "neon", name: "Neon", symbol: "bolt.fill",
              idle: [0xFF00E5, 0x00F0FF, 0x7C3AED], listening: [0x00F0FF, 0x00FF9C, 0x3B82F6],
              thinking: [0xFF00E5, 0x7C3AED, 0xFF2E63], working: [0xFFE600, 0xFF00E5, 0x00F0FF],
              speaking: [0x00FF9C, 0x00F0FF, 0xFFE600], accent: 0xFF00E5, panel: 0x1A0026,
              title: [0xFF00E5, 0x00F0FF, 0x00FF9C]),
        Theme(id: "halloween", name: "Halloween", symbol: "moon.stars.fill",
              idle: [0xF97316, 0x7C3AED, 0x84CC16], listening: [0xFB923C, 0xA3E635, 0xFDBA74],
              thinking: [0x7C3AED, 0xF97316, 0x4C1D95], working: [0xEA580C, 0x84CC16, 0xA855F7],
              speaking: [0xFDBA74, 0xBEF264, 0xC4B5FD], accent: 0xF97316, panel: 0x1F0B2E,
              particles: .embers, particleColors: [0xF97316, 0xFBBF24], title: [0xFDBA74, 0xD8B4FE, 0xBEF264]),
        Theme(id: "midnight", name: "Midnight", symbol: "moon.fill",
              idle: [0xCBD5E1, 0x818CF8, 0x94A3B8], listening: [0xF8FAFC, 0x94A3B8, 0xE2E8F0],
              thinking: [0xA5B4FC, 0xCBD5E1, 0x64748B], working: [0xFDE68A, 0xE5E7EB, 0x94A3B8],
              speaking: [0xFFFFFF, 0xCBD5E1, 0xA5B4FC], accent: 0xC7D2FE, panel: 0x0B1028,
              particles: .stars, title: [0xFFFFFF, 0xC7D2FE, 0xCBD5E1]),
        Theme(id: "candy", name: "Candy", symbol: "heart.fill",
              idle: [0xF9A8D4, 0xA7F3D0, 0xC4B5FD], listening: [0x99F6E4, 0xF9A8D4, 0xBFDBFE],
              thinking: [0xF0ABFC, 0xFBCFE8, 0xC4B5FD], working: [0xFDE68A, 0xFDA4AF, 0xA7F3D0],
              speaking: [0xA7F3D0, 0xFBCFE8, 0xFEF08A], accent: 0xF9A8D4, panel: 0x2E1028,
              particles: .hearts, particleColors: [0xF9A8D4, 0xFDA4AF, 0xC4B5FD], title: [0xF9A8D4, 0xC4B5FD, 0xA7F3D0]),
        Theme(id: "gold", name: "Gold", symbol: "crown.fill",
              idle: [0xFACC15, 0xD97706, 0xFDE68A], listening: [0xFEF08A, 0xFBBF24, 0xFFFBEB],
              thinking: [0xF59E0B, 0xB45309, 0xFCD34D], working: [0xFB923C, 0xFACC15, 0xD97706],
              speaking: [0xFDE68A, 0xFFFFFF, 0xFBBF24], accent: 0xFBBF24, panel: 0x241803,
              particles: .stars, particleColors: [0xFDE68A, 0xFBBF24], title: [0xFDE68A, 0xFBBF24, 0xFFFBEB]),
        Theme(id: "yellow", name: "Yellow", symbol: "sun.max.fill",
              idle: [0xFDE047, 0xFACC15, 0xFEF08A], listening: [0xFEF08A, 0xFDE047, 0xFEFCE8],
              thinking: [0xFACC15, 0xEAB308, 0xFDE047], working: [0xFDE047, 0xFACC15, 0xEAB308],
              speaking: [0xFEF9C3, 0xFDE047, 0xFACC15], accent: 0xFDE047, panel: 0x262100,
              title: [0xFEF08A, 0xFDE047, 0xFACC15]),
        Theme(id: "jarvis", name: "Jarvis", symbol: "scope",
              idle: [0x22D3EE, 0x0EA5E9, 0x38BDF8], listening: [0x67E8F9, 0x22D3EE, 0xE0F2FE],
              thinking: [0x3B82F6, 0x22D3EE, 0x1E40AF], working: [0x22D3EE, 0x38BDF8, 0xFBBF24],
              speaking: [0xA5F3FC, 0x22D3EE, 0xFFFFFF], accent: 0x22D3EE, panel: 0x031A26,
              particles: .hud, particleColors: [0x22D3EE, 0x7DD3FC], title: [0xA5F3FC, 0x22D3EE, 0x7DD3FC]),
    ]

    /// "christmas theme", "theme ocean", "switch to the liquid glass theme" → that theme.
    /// "Christmas theme", "next theme", "switch to Christmas mode", "liquid glass mode".
    /// With "mode" (no "theme") only a theme's own name counts, so "normal mode" or "x mode" stay theirs.
    static func spoken(_ norm: String) -> Theme? {
        let words = norm.split(whereSeparator: { !$0.isLetter }).map(String.init)
        let themeWord = words.contains("theme") || words.contains("themes")
        guard themeWord || words.contains("mode"), words.count <= 7 else { return nil }
        let filler: Set<String> = ["theme", "themes", "switch", "to", "the", "use", "set", "change", "make", "it", "ollie",
                                   "mode", "please", "turn", "on", "go", "put", "into", "in", "a", "my", "your",
                                   "hey", "okay", "ok", "can", "you", "i", "want", "lets", "let", "s", "do", "now", "enable"]
        let said = words.filter { !filler.contains($0) }.joined(separator: " ")
        if themeWord {
            if said == "next" || said == "another" || said == "new" { return ThemeStore.shared.neighbor(1) }
            if said == "default" || said == "normal" { return all[0] }
            if said == "original" { return all.first { $0.id == "aurora" } }
        }
        if ["black and white", "black white", "monochrome", "plain", "minimal"].contains(said) { return all.first { $0.id == "mono" } }
        if said == "glass" || said == "liquid" || said == "liquid glass" { return all.first { $0.glass } }
        if ["xmas", "holiday", "santa", "christmas", "christmasy", "festive"].contains(said) { return all.first { $0.id == "christmas" } }
        if ["iron man", "ironman", "stark", "tony stark", "jarvis", "hud", "high tech", "hightech"].contains(said) {
            return all.first { $0.id == "jarvis" }
        }
        return all.first { $0.name.lowercased() == said || $0.id == said }
    }
}

final class ThemeStore: ObservableObject {
    static let shared = ThemeStore()
    @Published var theme: Theme {
        didSet { UserDefaults.standard.set(theme.id, forKey: "ollie.theme") }
    }
    init() {
        let id = UserDefaults.standard.string(forKey: "ollie.theme")
        theme = Theme.all.first { $0.id == id } ?? Theme.all[0]
    }
    var index: Int { Theme.all.firstIndex(of: theme) ?? 0 }
    func neighbor(_ step: Int) -> Theme {
        let n = Theme.all.count
        return Theme.all[((index + step) % n + n) % n]
    }
    func next(_ step: Int = 1) {
        withAnimation(.easeInOut(duration: 0.35)) { theme = neighbor(step) }
    }
}

// MARK: - Themed surfaces

/// A themed rounded fill: Liquid Glass when the theme has it (macOS 26+), else a soft white wash.
struct ThemedFill<S: InsettableShape>: View {
    var shape: S
    var strength: Double = 0.07
    @ObservedObject private var store = ThemeStore.shared
    var body: some View {
        if store.theme.glass {
            GlassSurface(shape: shape, tint: 0.12)
        } else {
            shape.fill(.white.opacity(strength))
        }
    }
}

/// Liquid Glass in `shape` (macOS 26+), falling back to a behind-window blur with a bright rim.
struct GlassSurface<S: InsettableShape>: View {
    var shape: S
    var tint: Double = 0.28
    var body: some View {
        if #available(macOS 26.0, *) {
            Color.clear.glassEffect(.regular.tint(.black.opacity(tint)), in: shape)
        } else {
            VisualEffect().clipShape(shape)
                .overlay(shape.fill(.black.opacity(tint)))
                .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.08)],
                                                           startPoint: .top, endPoint: .bottom), lineWidth: 1))
        }
    }
}

/// The notch panel's backdrop: black, with a faint wash of the theme's color at the very bottom, its particles kept
/// quiet behind the text, and a hairline edge that fades in below the notch so it reads on dark windows too.
/// Liquid Glass shows real glass instead.
struct ThemedPanelBackground: View {
    var width: CGFloat
    var height: CGFloat
    @ObservedObject private var store = ThemeStore.shared
    var body: some View {
        let th = store.theme
        ZStack {
            if th.glass {
                GlassSurface(shape: Notch.shape, tint: 0.3)
            } else {
                Notch.shape.fill(.black)
                Notch.shape.fill(LinearGradient(stops: [.init(color: th.panelColor.opacity(0), location: 0.45),
                                                        .init(color: th.panelColor.opacity(0.7), location: 1)],
                                                startPoint: .top, endPoint: .bottom))
                Notch.shape.strokeBorder(LinearGradient(stops: [.init(color: .white.opacity(0), location: 0),
                                                                .init(color: .white.opacity(0.13), location: 1)],
                                                        startPoint: .top, endPoint: .bottom), lineWidth: 1)
            }
            if th.particles != .none {
                ThemeParticlesView(kind: th.particles, colors: th.particleColorList, density: 0.4)
                    .opacity(0.45)
                    .clipShape(Notch.shape)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: width, height: height)
    }
}

/// Small ambient particles: snow falls, embers and bubbles rise, stars twinkle, fireflies drift, hearts float up.
struct ThemeParticlesView: View {
    var kind: ThemeParticles
    var colors: [Color]
    var density: Double = 1

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { tl in
            Canvas { ctx, size in
                let t = tl.date.timeIntervalSinceReferenceDate
                if kind == .hud { Self.hud(ctx, size, t, colors, spacing: 14); return }
                var r = SeededRandom(17)
                let count = Int(Double(max(8, Int(size.width * size.height / 900))) * density)
                for i in 0..<count {
                    let x0 = r.range(0, 1), y0 = r.range(0, 1), sp = r.range(0.5, 1.5), ph = r.range(0, 6.28), s = r.range(0.6, 1.4)
                    let col = colors[i % colors.count]
                    switch kind {
                    case .none, .hud: return
                    case .snow:
                        let h = size.height + 10
                        let y = (y0 * h + t * 14 * sp).truncatingRemainder(dividingBy: h) - 5
                        let x = x0 * size.width + 6 * sin(t * 0.8 + ph)
                        let rad = 0.8 + 1.2 * s
                        ctx.fill(Path(ellipseIn: CGRect(x: x - rad, y: y - rad, width: rad * 2, height: rad * 2)),
                                 with: .color(col.opacity(0.55 + 0.3 * s / 1.4)))
                    case .embers, .bubbles, .hearts:
                        let h = size.height + 16
                        let y = size.height + 8 - (y0 * h + t * 12 * sp).truncatingRemainder(dividingBy: h)
                        let x = x0 * size.width + 5 * sin(t * 1.3 + ph)
                        let fade = min(1, max(0, y / size.height)) * 0.8 + 0.1
                        if kind == .embers {
                            let rad = 0.7 + 0.9 * s
                            ctx.fill(Path(ellipseIn: CGRect(x: x - rad, y: y - rad, width: rad * 2, height: rad * 2)),
                                     with: .color(col.opacity(fade)))
                        } else if kind == .bubbles {
                            let rad = 1.5 + 2 * s
                            ctx.stroke(Path(ellipseIn: CGRect(x: x - rad, y: y - rad, width: rad * 2, height: rad * 2)),
                                       with: .color(col.opacity(0.5 * fade)), lineWidth: 0.8)
                        } else {
                            ctx.fill(Self.heart(CGPoint(x: x, y: y), 2.2 + 1.6 * s), with: .color(col.opacity(0.6 * fade)))
                        }
                    case .stars:
                        let tw = 0.5 + 0.5 * sin(t * 2.2 * sp + ph)
                        let rad = 0.5 + 0.8 * s * tw
                        let c = CGPoint(x: x0 * size.width, y: y0 * size.height)
                        ctx.fill(Path(ellipseIn: CGRect(x: c.x - rad, y: c.y - rad, width: rad * 2, height: rad * 2)),
                                 with: .color(col.opacity(0.25 + 0.65 * tw)))
                    case .fireflies:
                        let x = (x0 * size.width + 10 * sin(t * 0.5 * sp + ph))
                        let y = (y0 * size.height + 6 * cos(t * 0.6 * sp + ph * 1.7))
                        let glow = max(0, sin(t * 1.4 * sp + ph))
                        let rad = 1 + 2.5 * glow
                        ctx.fill(Path(ellipseIn: CGRect(x: x - rad, y: y - rad, width: rad * 2, height: rad * 2)),
                                 with: .color(col.opacity(0.15 * glow)))
                        ctx.fill(Path(ellipseIn: CGRect(x: x - 0.9, y: y - 0.9, width: 1.8, height: 1.8)),
                                 with: .color(col.opacity(0.2 + 0.8 * glow)))
                    }
                }
            }
        }
    }

    /// Jarvis: a faint technical grid, a thin scan line sweeping slowly down, and a few short readout dashes
    /// that blink on the grid. Thin and quiet, so it stays clean.
    static func hud(_ ctx: GraphicsContext, _ size: CGSize, _ t: Double, _ colors: [Color], spacing: CGFloat) {
        let line = colors.first ?? .cyan, hi = colors.last ?? .white
        var grid = Path()
        var x: CGFloat = spacing / 2
        while x < size.width { grid.move(to: CGPoint(x: x, y: 0)); grid.addLine(to: CGPoint(x: x, y: size.height)); x += spacing }
        var y: CGFloat = spacing / 2
        while y < size.height { grid.move(to: CGPoint(x: 0, y: y)); grid.addLine(to: CGPoint(x: size.width, y: y)); y += spacing }
        ctx.stroke(grid, with: .color(line.opacity(0.06)), lineWidth: 0.5)
        // scan line: a hairline with a soft fade above it, top to bottom every 6 s
        let period = 6.0
        let sy = CGFloat((t.truncatingRemainder(dividingBy: period)) / period) * (size.height + 20) - 10
        let band = CGRect(x: 0, y: sy - spacing * 1.5, width: size.width, height: spacing * 1.5)
        ctx.fill(Path(band), with: .linearGradient(Gradient(colors: [line.opacity(0), line.opacity(0.10)]),
                                                   startPoint: CGPoint(x: 0, y: band.minY), endPoint: CGPoint(x: 0, y: band.maxY)))
        var scan = Path(); scan.move(to: CGPoint(x: 0, y: sy)); scan.addLine(to: CGPoint(x: size.width, y: sy))
        ctx.stroke(scan, with: .color(hi.opacity(0.35)), lineWidth: 0.6)
        // readout dashes on grid lines, each blinking on its own beat
        var r = SeededRandom(29)
        let cols = max(1, Int(size.width / spacing)), rows = max(1, Int(size.height / spacing))
        let count = max(3, cols * rows / 18)
        for _ in 0..<count {
            let cx = CGFloat(Int(r.range(0, Double(cols)))) * spacing + spacing / 2
            let cy = CGFloat(Int(r.range(0, Double(rows)))) * spacing + spacing / 2
            let len = spacing * CGFloat(r.range(0.4, 1.2)), sp = r.range(0.3, 0.9), ph = r.range(0, 6.28)
            let on = max(0, sin(t * sp + ph))
            guard on > 0.05 else { continue }
            var d = Path(); d.move(to: CGPoint(x: cx, y: cy)); d.addLine(to: CGPoint(x: cx + len, y: cy))
            ctx.stroke(d, with: .color(line.opacity(0.45 * on)), lineWidth: 0.8)
            ctx.fill(Path(ellipseIn: CGRect(x: cx - 1, y: cy - 1, width: 2, height: 2)), with: .color(hi.opacity(0.7 * on)))
        }
    }

    static func heart(_ c: CGPoint, _ s: CGFloat) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: c.x, y: c.y + s * 0.85))
        p.addCurve(to: CGPoint(x: c.x, y: c.y - s * 0.3), control1: CGPoint(x: c.x - s * 0.55, y: c.y + s * 0.5),
                   control2: CGPoint(x: c.x - s, y: c.y - s * 0.25))
        p.addCurve(to: CGPoint(x: c.x, y: c.y + s * 0.85), control1: CGPoint(x: c.x + s, y: c.y - s * 0.25),
                   control2: CGPoint(x: c.x + s * 0.55, y: c.y + s * 0.5))
        return p
    }
}

/// A little Santa hat, drawn in a box about the orb's size and perched on its top-right.
struct SantaHat: View {
    var size: CGFloat
    var body: some View {
        Canvas { ctx, sz in
            let w = sz.width, h = sz.height
            var cone = Path()
            cone.move(to: CGPoint(x: 0.12 * w, y: 0.78 * h))
            cone.addQuadCurve(to: CGPoint(x: 0.9 * w, y: 0.3 * h), control: CGPoint(x: 0.3 * w, y: -0.12 * h))
            cone.addQuadCurve(to: CGPoint(x: 0.88 * w, y: 0.78 * h), control: CGPoint(x: 0.72 * w, y: 0.36 * h))
            cone.closeSubpath()
            ctx.fill(cone, with: .linearGradient(Gradient(colors: [Color(hex: 0xF87171), Color(hex: 0xB91C1C)]),
                                                 startPoint: CGPoint(x: 0, y: 0), endPoint: CGPoint(x: w, y: h)))
            let brim = CGRect(x: 0.02 * w, y: 0.68 * h, width: 0.96 * w, height: 0.24 * h)
            ctx.fill(Path(roundedRect: brim, cornerRadius: 0.12 * h), with: .color(.white))
            let pr = 0.12 * w
            ctx.fill(Path(ellipseIn: CGRect(x: 0.9 * w - pr, y: 0.3 * h - pr, width: pr * 2, height: pr * 2)), with: .color(.white))
        }
        .frame(width: size * 0.78, height: size * 0.62)
        .shadow(color: .black.opacity(0.35), radius: size * 0.04, y: size * 0.02)
        .rotationEffect(.degrees(16))
        .offset(x: size * 0.14, y: -size * 0.44)
        .allowsHitTesting(false)
    }
}

/// The open notch panel's theme tile: tap for the next theme, right-click lists them all.
struct ThemePicker: View {
    @ObservedObject private var store = ThemeStore.shared
    var body: some View {
        InkTile(caption: "Theme", value: store.theme.name) { store.next() } leading: {
            OrbDot(theme: store.theme, size: 12)
        }
        .help("Next theme. Right-click for all of them")
        .contextMenu {
            ForEach(Theme.all) { t in
                Button((t == store.theme ? "✓ " : "    ") + t.name) { withAnimation { store.theme = t } }
            }
        }
    }
}

/// A theme's orb, standing still: a swatch.
struct OrbDot: View {
    var theme: Theme
    var size: CGFloat
    var body: some View {
        Canvas { ctx, sz in
            OrbView.draw(ctx, sz, .init(colors: theme.idle.map(OrbMotion.RGB.init), angle: OrbMotion.rest, turn: 0, scale: 1))
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Contact sheet (`Ollie --theme-sheet out.png`): every theme's open panel and cursor, for checking.

enum ThemeSheet {
    @MainActor static func render(to path: String) {
        let o = Ollie.shared
        o.notchOpen = true
        o.items = [ChatItem(kind: .ollie, text: "Eyes off.")]
        var rows: [AnyView] = []
        for th in Theme.all {
            ThemeStore.shared.theme = th
            let row = HStack(alignment: .top, spacing: 30) {
                NotchView().environmentObject(o)
                    .frame(width: NotchView.width(open: true), height: NotchView.height(open: true, chat: false))
                VStack(spacing: 14) {
                    ForEach(0..<3, id: \.self) { k in
                        let s = [OllieState.idle, .listening, .working][k]
                        OrbView(state: s, level: 0.3, size: 34).frame(width: 50, height: 50)
                    }
                }
                ZStack {
                    OrbView(state: .working, level: 0, size: 24)
                    Text("Ollie").font(.system(size: 10, weight: .semibold, design: .rounded)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.black.opacity(0.55)))
                        .overlay(Capsule().strokeBorder(th.accentColor.opacity(0.5), lineWidth: 0.6))
                        .offset(x: 30, y: 20)
                }.frame(width: 90, height: 90)
            }
            .padding(14)
            .background(Color(hex: 0x3B6FD8))
            let r = ImageRenderer(content: row)
            r.scale = 2
            if let img = r.nsImage { rows.append(AnyView(Image(nsImage: img).resizable().scaledToFit()
                .frame(width: img.size.width, height: img.size.height))) }
        }
        let sheet = VStack(spacing: 4) { ForEach(0..<rows.count, id: \.self) { rows[$0] } }.background(Color.white)
        let r = ImageRenderer(content: sheet)
        r.scale = 1
        guard let cg = r.cgImage else { print("render failed"); return }
        let rep = NSBitmapImageRep(cgImage: cg)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        print("wrote \(path)")
    }
}
