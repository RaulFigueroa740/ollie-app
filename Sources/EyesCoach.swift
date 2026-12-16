// EyesCoach: the window shown while Ollie learns your hands. Plain dark box in the middle of the screen: which step,
// what to do, your hand as Ollie sees it (the tracked skeleton, so you can tell when it's lost), and how much is
// recorded (a bar for held shapes, a dot per rep for real moves).

import AppKit
import SwiftUI

final class CoachState: ObservableObject {
    @Published var view = GestureTrainer.View()
    @Published var joints: [CGPoint?] = []     // frame heights, mirrored
    @Published var aspect: CGFloat = 4.0 / 3.0
}

final class EyesCoach {
    static let shared = EyesCoach()
    private let state = CoachState()
    private var panel: NSPanel?

    /// Main queue.
    func show() {
        let p = panel ?? {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.title = "Ollie Gestures"
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.level = .screenSaver
            p.hidesOnDeactivate = false
            p.isReleasedWhenClosed = false
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            let host = NSHostingView(rootView: CoachView(st: state))
            host.sizingOptions = []
            p.contentView = host
            return p
        }()
        panel = p
        state.view = GestureTrainer.View()
        state.joints = []
        let size = CGSize(width: CoachView.width + 40, height: 470)
        let m = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(m, $0.frame, false) }) ?? NSScreen.main else { return }
        let vis = screen.visibleFrame
        p.setFrame(NSRect(x: vis.midX - size.width / 2, y: vis.midY - size.height / 2, width: size.width, height: size.height), display: true)
        p.orderFrontRegardless()
    }

    /// Main queue.
    func hide() { panel?.orderOut(nil) }

    /// Main queue.
    func update(_ v: GestureTrainer.View) { state.view = v }

    /// Any queue: the hand in this camera frame.
    func hand(_ f: HandFrame, aspect: CGFloat) {
        var pts: [CGPoint?] = []
        if f.seen {
            pts = (0..<HJ.count).map { f.j[2 * $0] > -8 ? CGPoint(x: CGFloat(f.j[2 * $0]), y: CGFloat(f.j[2 * $0 + 1])) : nil }
        }
        DispatchQueue.main.async {
            self.state.joints = pts
            if self.state.aspect != aspect { self.state.aspect = aspect }
        }
    }
}

struct CoachView: View {
    @ObservedObject var st: CoachState
    static let width: CGFloat = 400

    var body: some View {
        let v = st.view
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Teach Ollie your hands").font(.system(size: 19, weight: .semibold)).foregroundStyle(.white)
                Spacer()
                Text(v.phase == .studying ? "Done" : "\(v.index + 1) of \(v.total)").font(.system(size: 13)).foregroundStyle(.white.opacity(0.55))
            }
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(white: 0.06))
                Canvas { ctx, size in
                    let k = size.height
                    let off = (size.width - k * st.aspect) / 2
                    func at(_ p: CGPoint) -> CGPoint { CGPoint(x: off + p.x * k, y: p.y * k) }
                    for (a, b) in HJ.bones {
                        guard a < st.joints.count, b < st.joints.count, let p = st.joints[a], let q = st.joints[b] else { continue }
                        var path = Path()
                        path.move(to: at(p)); path.addLine(to: at(q))
                        ctx.stroke(path, with: .color(.white.opacity(0.85)), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    }
                    for p in st.joints.compactMap({ $0 }) {
                        let c = at(p)
                        ctx.fill(Path(ellipseIn: CGRect(x: c.x - 3, y: c.y - 3, width: 6, height: 6)), with: .color(.white))
                    }
                }
                if st.joints.isEmpty, v.phase != .studying {
                    Text("Hold your hand up to the camera").font(.system(size: 13)).foregroundStyle(.white.opacity(0.45))
                }
            }
            .frame(width: Self.width, height: Self.width * 0.62)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            Text(v.show.isEmpty ? " " : v.show)
                .font(.system(size: 17, weight: .medium)).foregroundStyle(.white.opacity(0.95))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)

            HStack(spacing: 10) {
                switch v.phase {
                case .ready:
                    Text("Get ready…").font(.system(size: 13)).foregroundStyle(.white.opacity(0.55))
                case .recording:
                    Circle().fill(Color.red).frame(width: 8, height: 8)
                    if v.want > 0 {
                        HStack(spacing: 7) {
                            ForEach(0..<v.want, id: \.self) { i in
                                Circle().fill(i < v.reps ? Color.white : Color.white.opacity(0.18)).frame(width: 12, height: 12)
                            }
                        }
                        Text("\(min(v.reps, v.want)) of \(v.want)").font(.system(size: 13)).foregroundStyle(.white.opacity(0.55))
                    } else {
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule().fill(.white.opacity(0.14))
                                Capsule().fill(.white).frame(width: max(6, g.size.width * v.progress))
                            }
                        }
                        .frame(height: 6)
                    }
                case .studying:
                    Text("Working out what makes each one yours").font(.system(size: 13)).foregroundStyle(.white.opacity(0.55))
                }
                Spacer(minLength: 0)
            }
            .frame(height: 16)
        }
        .padding(20)
        .frame(width: Self.width + 40, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(white: 0.12))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.1), lineWidth: 1))
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
