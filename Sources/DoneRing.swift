import AppKit
import SwiftUI

/// "Done" pop-up: when Ollie finishes a task it worked on, a small orb pops in just under the notch,
/// a ring sweeps around it, flashes outward, and the whole thing pops away (about 2 s).
/// Click-through, never takes focus, follows the current theme. `GET /done` on 127.0.0.1:8180 fires it (for testing).
final class DoneRing {
    static let shared = DoneRing()
    static let side: CGFloat = 130
    let model = DoneRingModel()
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    func pop() {
        guard Thread.isMainThread else { DispatchQueue.main.async { self.pop() }; return }
        guard Prefs.shared.doneRing else { return }
        let p = panel ?? make()
        panel = p
        // Just below the notch strip (or below the open panel).
        let f = Notch.screen.frame
        let strip = NotchView.height(open: Ollie.shared.notchOpen, chat: Ollie.shared.notchChat)
        let s = Self.side
        p.setFrame(NSRect(x: f.midX - s / 2, y: f.maxY - strip - s + 18, width: s, height: s), display: false)
        p.orderFrontRegardless()
        model.fire += 1
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.panel?.orderOut(nil) }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: w)
    }

    private func make() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.title = "Ollie Done"
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2)
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = NSHostingView(rootView: DoneRingView(m: model))
        host.wantsLayer = true
        host.layer?.backgroundColor = .clear
        p.contentView = host
        return p
    }
}

final class DoneRingModel: ObservableObject {
    @Published var fire = 0
}

struct DoneRingView: View {
    @ObservedObject var m: DoneRingModel
    @ObservedObject private var themes = ThemeStore.shared
    @State private var shown = false
    @State private var sweep: CGFloat = 0
    @State private var flash: CGFloat = 1
    @State private var flashAlpha: Double = 0
    @State private var glow: Double = 0
    private let ring: CGFloat = 62

    var body: some View {
        let pal = OllieState.idle.palette
        ZStack {
            // soft glow behind the orb
            Circle()
                .fill(RadialGradient(colors: [pal[0].opacity(0.55), pal[1].opacity(0.18), .clear],
                                     center: .center, startRadius: 6, endRadius: 52))
                .frame(width: 110, height: 110)
                .opacity(0.6 + glow * 0.4)
            // faint track
            Circle()
                .stroke(Color.white.opacity(0.12), lineWidth: 3)
                .frame(width: ring, height: ring)
            // the ring sweeping round
            Circle()
                .trim(from: 0, to: sweep)
                .stroke(AngularGradient(gradient: Gradient(colors: pal + [pal[0]]), center: .center),
                        style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: ring, height: ring)
                .shadow(color: pal[0], radius: 6)
                .blendMode(.plusLighter)
            // flash ring that blasts out once the sweep closes
            Circle()
                .stroke(AngularGradient(gradient: Gradient(colors: pal + [pal[0]]), center: .center), lineWidth: 2)
                .frame(width: ring, height: ring)
                .scaleEffect(flash)
                .opacity(flashAlpha)
                .shadow(color: pal[0], radius: 8)
                .blendMode(.plusLighter)
            OrbView(state: .idle, level: 0, size: 30, mini: true)
                .scaleEffect(1 + glow * 0.12)
        }
        .frame(width: DoneRing.side, height: DoneRing.side)
        .scaleEffect(shown ? 1 : 0.2)
        .blur(radius: shown ? 0 : 8)
        .opacity(shown ? 1 : 0)
        .allowsHitTesting(false)
        .onChange(of: m.fire) { _, n in play(n) }
    }

    private func play(_ n: Int) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { shown = false; sweep = 0; flash = 1; flashAlpha = 0; glow = 0 }
        let still = { m.fire == n }  // a newer pop takes over
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.62)) { shown = true }
            withAnimation(.easeInOut(duration: 0.65).delay(0.12)) { sweep = 1 }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.78) {
            guard still() else { return }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { flash = 1; flashAlpha = 0.95; glow = 1 }
            DispatchQueue.main.async {
                withAnimation(.easeOut(duration: 0.7)) { flash = 1.9; flashAlpha = 0 }
                withAnimation(.easeOut(duration: 0.8)) { glow = 0 }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.9) {
            guard still() else { return }
            withAnimation(.easeIn(duration: 0.3)) { shown = false }
        }
    }
}
