import AppKit
import SwiftUI

/// Everything Wow Factor does, one thing after the other, on the real screen. Dec 22: minutes after it was built Raul asked
/// Ollie four times to show him all of it, and got lists, stock charts and confetti ("I wanna see. I don't wanna list.").
/// "Show me what the wow factor does", or `GET /wow?demo=1`.
///
/// These are the effects of real work, called the way real work calls them (Wow.swift). What gets opened, typed into,
/// pressed, read, moved and closed is a window of its own (`Wow.stand(in:)` makes it count as any other app's), so nothing
/// of yours is touched. Its buttons name the effects and are pressed as their turn comes; the name of what's playing also
/// stands under the notch and in the iPhone app (`Ollie.showing`). "Stop", the stop button, the talk key or the next thing
/// you ask ends it.
///
/// Main thread only.
final class WowShow {
    static let shared = WowShow()
    static let length = 24.0
    static let chapters = "listening, thinking, working, talking, volume, opening, typing, pressing, reading, scrolling, moving, a card, sending, closing, done"

    private(set) var running = false
    private var run = 0, begin = DispatchTime.now()
    private var stage: NSPanel?, card: NSPanel?
    private let m = Model()

    fileprivate final class Model: ObservableObject {
        @Published var typed = ""        // the headline so far
        @Published var now = -1          // whose turn it is
        @Published var down = false      // scrolled down
    }

    // MARK: the script

    func start(after wait: Double = 0) {
        end()                                                    // asked again: from the top
        guard Wow.on else { return }
        run += 1
        running = true
        // The light comes out of the orb, and the names stand under it: the strip has to be there.
        let o = Ollie.shared, hid = !o.revealed, wait = hid ? max(wait, 1) : wait
        if hid { o.show() }
        begin = .now() + wait
        m.typed = ""; m.now = -1; m.down = false
        PhoneScreen.shared.lively(wait + Self.length)
        olog("wow: the show")

        say(0, .listening, "Listening") { Wow.pretendVoice(1.7) }
        say(2.3, .thinking, "Thinking")
        say(4.0, .working, "Working")
        for i in 0..<3 { at(4.4 + Double(i) * 0.4) { Wow.step() } }
        say(5.7, .speaking, "Talking")
        say(7.5, .idle, "Volume") { Wow.gauge(0.2) }             // only shown: the volume stays where it is
        at(7.95) { Wow.gauge(0.85) }

        say(9.1, .working, "Opening") { self.open() }
        turn(10.7, 0) { self.type() }
        turn(12.6, 1) { self.pressAround() }
        turn(14.2, 2) { Wow.look(pid: getpid()) }
        turn(16.0, 3, after: 0.5) { self.scroll(true) }          // (a ripple runs out before what it ran through moves)
        at(17.1) { self.scroll(false) }
        turn(17.8, 4, after: 0.5) { self.move() }
        turn(19.0, 5) { self.deal() }
        turn(20.7, 6) { Wow.sent() }
        at(21.4) { self.clearCard() }
        turn(21.8, 7, after: 0.5) { self.close() }
        say(23.4, .idle, "That's all of it") { Wow.done(seconds: 20) }
        at(Self.length + 0.6) {
            self.end()
            if hid, o.revealed, !o.agent.isRunning, !o.holding, !o.state.busy { o.hide() }      // away again, as it was
        }
    }

    /// The rest doesn't come. What's already playing fades by itself (Wow.stop cuts that, too).
    func end() {
        guard running else { return }
        running = false
        run += 1
        Ollie.shared.showing = nil
        Wow.pretend(nil)
        for p in [stage, card].compactMap({ $0 }) where p.isVisible {
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.14; p.animator().alphaValue = 0 }, completionHandler: { p.orderOut(nil) })
        }
        stage = nil; card = nil
        Wow.stand(in: nil)
    }

    private func at(_ t: Double, _ work: @escaping () -> Void) {
        let r = run
        DispatchQueue.main.asyncAfter(deadline: begin + t) { [weak self] in if let self, self.run == r, Wow.on { work() } }
    }

    private func say(_ t: Double, _ s: OllieState, _ name: String, _ work: (() -> Void)? = nil) {
        at(t) { Ollie.shared.showing = (s, name); Wow.pretend(s); work?() }
    }

    /// A button's turn: the light presses it, and then it happens.
    private func turn(_ t: Double, _ i: Int, after: Double = 0.3, _ work: @escaping () -> Void) {
        say(t, .working, Self.keys[i]) { self.press(i); Wow.step() }
        at(t + after, work)
    }

    // MARK: its window

    fileprivate static let keys = ["Typing", "Pressing", "Reading", "Scrolling", "Moving", "A card", "Sending", "Closing"]
    fileprivate static let line = "Everything I do looks like this."
    // In points at its full size, from its top left.
    fileprivate static let size = CGSize(width: 860, height: 396), field = CGRect(x: 40, y: 76, width: 780, height: 100), pad: CGFloat = 26, text: CGFloat = 54
    fileprivate static func key(_ i: Int) -> CGRect { CGRect(x: 40 + CGFloat(i % 4) * 198, y: 212 + CGFloat(i / 4) * 74, width: 186, height: 62) }

    private var k: CGFloat = 1, frame = CGRect.zero               // its scale, and where it is (global, from the top left)
    private func on(_ r: CGRect) -> CGRect { CGRect(x: frame.minX + r.minX * k, y: frame.minY + r.minY * k, width: r.width * k, height: r.height * k) }
    private func flip(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - r.maxY, width: r.width, height: r.height) }
    /// The screen the notch is on.
    private var area: CGRect { flip(Notch.screen.frame) }

    private func window(_ r: CGRect, _ v: some View) -> NSPanel {
        let p = NSPanel(contentRect: flip(r), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.title = "Wow Factor"
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.animationBehavior = .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let h = NSHostingView(rootView: v.frame(width: r.width, height: r.height))
        h.sizingOptions = []                                      // the window's size is mine, not the view's
        p.contentView = h
        p.setFrame(flip(r), display: false)
        return p
    }

    private func open() {
        let a = area, z = Self.size
        k = min(1, a.width * 0.6 / z.width)
        frame = CGRect(x: (a.midX - z.width * k / 2).rounded(), y: (a.minY + (a.height - z.height * k) * 0.46).rounded(), width: z.width * k, height: z.height * k)
        let p = window(frame, WowStage(m: m, k: k))
        // Nothing until the light lands on it, so it's the light that brings it.
        p.alphaValue = 0
        p.orderFrontRegardless()
        stage = p
        Wow.stand(in: p)
        Wow.open(pid: getpid())
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            NSAnimationContext.runAnimationGroup { $0.duration = 0.18; p.animator().alphaValue = 1 }
        }
    }

    private func press(_ i: Int) {
        m.now = i
        Wow.press(on(Self.key(i)))
    }

    /// Once round the other buttons.
    private func pressAround() {
        for (n, i) in [2, 3, 7, 6, 5, 4].enumerated() {
            let r = run
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06 + Double(n) * 0.16) { if self.run == r { self.press(i) } }
        }
    }

    private func type() {
        let letters = Array(Self.line), pace = 0.034, font = NSFont.systemFont(ofSize: Self.text * k, weight: .semibold), f = on(Self.field), r = run
        func caret(_ n: Int) -> CGRect {
            let w = NSAttributedString(string: String(letters.prefix(n)), attributes: [.font: font]).size().width, h = Self.text * k * 1.06
            return CGRect(x: f.minX + Self.pad * k + w, y: f.midY - h / 2, width: 0, height: h)
        }
        let b = on(Self.key(0))
        let landed = Wow.typing(in: f, radius: 12, from: CGPoint(x: b.midX, y: b.minY), first: caret(0), seconds: Double(letters.count) * pace + 0.25)
        for n in 1...letters.count {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14 + Double(n) * pace) {
                guard self.run == r else { return }
                self.m.typed = String(letters.prefix(n))
                landed(caret(n))
            }
        }
    }

    private func scroll(_ down: Bool) {
        Wow.scroll(frame, down ? "down" : "up")
        withAnimation(.easeInOut(duration: 0.38)) { m.down = down }
    }

    private func move() {
        let a = area, old = frame
        frame = frame.offsetBy(dx: -((frame.minX - a.minX) * 0.72).rounded(), dy: (a.height * 0.05).rounded())
        stage?.setFrame(flip(frame), display: true)
        Wow.move(old, frame)
    }

    private func deal() {
        let x = frame.maxX + 32, r = CGRect(x: x, y: frame.minY + 34 * k, width: min(330, area.maxX - x - 24), height: 132)
        guard r.width > 160 else { return }
        let p = window(r, WowStageCard())
        card = p
        Wow.arrive(p) { p.orderFrontRegardless() }
    }

    private func clearCard() {
        guard let p = card else { return }
        card = nil
        if !Wow.leave(p, then: { p.orderOut(nil) }) { p.orderOut(nil) }
    }

    private func close() {
        guard let p = stage else { return }
        Wow.closing([getpid()], patience: 0.4) { p.orderOut(nil) }
        stage = nil
    }
}

private struct WowStage: View {
    @ObservedObject var m: WowShow.Model
    let k: CGFloat

    var body: some View {
        let f = WowShow.field
        ZStack(alignment: .topLeading) {
            Text("Wow Factor").font(Ink.font(17 * k, .medium)).foregroundStyle(Ink.text3).offset(x: 42 * k, y: 34 * k)
            Text(m.typed).font(Ink.font(WowShow.text * k, .semibold)).foregroundStyle(Ink.text).fixedSize()
                .frame(width: (f.width - WowShow.pad) * k, height: f.height * k, alignment: .leading).padding(.leading, WowShow.pad * k)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.045)))
                .offset(x: f.minX * k, y: f.minY * k)
            ForEach(WowShow.keys.indices, id: \.self) { i in
                let r = WowShow.key(i), on = m.now == i
                Text(WowShow.keys[i]).font(Ink.font(21 * k, .medium)).foregroundStyle(on ? Ink.text : Ink.text2)
                    .frame(width: r.width * k, height: r.height * k)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.white.opacity(on ? 0.2 : Ink.fill)))
                    .animation(.easeOut(duration: on ? 0.05 : 0.3), value: on)
                    .offset(x: r.minX * k, y: r.minY * k)
            }
        }
        .frame(width: WowShow.size.width * k, height: WowShow.size.height * k, alignment: .topLeading)
        .offset(y: m.down ? -74 * k : 0)
        .background(Ink.card)
        .clipShape(RoundedRectangle(cornerRadius: JarvisFX.windowRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: JarvisFX.windowRadius, style: .continuous).strokeBorder(Ink.line))
    }
}

private struct WowStageCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("One of my cards").font(Ink.font(19, .semibold)).foregroundStyle(Ink.text)
            Text("Put together out of the light, and gone the same way.").font(Ink.font(15)).foregroundStyle(Ink.text2).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(Ink.card)
        .clipShape(RoundedRectangle(cornerRadius: Ink.rCard, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Ink.rCard, style: .continuous).strokeBorder(Ink.line))
    }
}
