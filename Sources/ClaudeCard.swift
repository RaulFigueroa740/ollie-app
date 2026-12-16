import AppKit
import SwiftUI

// MARK: - "Sent to Claude" card
//
// When Ollie hands something to the Claude app (/claude/send, or a message in project mode), Claude stays where it
// is, usually full screen on its own desktop, and this small window shows up at the top right instead: the prompt
// exactly as it went out, which project and chat, then how it's going (sending → working → replied / needs you).
// It slides away after reading time (held while the mouse is on it) and comes back by itself when Claude replies,
// with the start of the reply. "Open in Claude" goes to that chat. Plain dark window, like a real macOS panel.

final class ClaudeCardModel: ObservableObject {
    enum Phase: Equatable {
        case sending
        case sent
        case working(String)     // tool name, or ""
        case needs(String)       // Claude's question / the permission card
        case done(String)        // Claude's reply
        case failed(String)
    }

    struct Entry: Equatable {
        var key: String
        var project: String
        var whereTo = ""            // "New chat", "“Fix the notch”"
        var chat = ""               // the chat's title once known (for Open in Claude)
        var prompt: String
        var files: [String] = []
        var phase: Phase = .sending
        var sentAt = Date()
        var phaseAt = Date()
    }

    @Published var entry: Entry?
    @Published var expanded = false
    @Published var shown = false
}

final class ClaudeCard {
    static let shared = ClaudeCard()
    static let width: CGFloat = 380

    let model = ClaudeCardModel()
    private var entries: [String: ClaudeCardModel.Entry] = [:]
    private var panel: ClaudeCardPanel?
    private var hideAt: Date?
    private var hovering = false
    private var timer: Timer?

    // MARK: what Ollie tells it (main thread)

    func sending(key: String, project: String, prompt: String, files: [String] = []) {
        let e = ClaudeCardModel.Entry(key: key, project: project, prompt: prompt,
                                      files: files.map { ($0 as NSString).lastPathComponent })
        entries[key] = e
        present(e, for: nil)   // stays until it's sent (or fails)
    }

    func sent(key: String, project: String? = nil, whereTo: String, chat: String = "") {
        guard var e = entries[key] else { return }
        if let project, !project.isEmpty { e.project = project }
        e.whereTo = whereTo
        e.chat = chat
        e.phase = .sent
        e.phaseAt = Date()
        store(e, show: false, for: readTime(e.prompt, min: 7, max: 16))
    }

    func titled(key: String, _ title: String) {
        guard var e = entries[key], e.chat != title else { return }
        e.chat = title
        if e.whereTo == "New chat" { e.whereTo = "“\(title)”" }
        store(e, show: false, for: nil)
    }

    func update(key: String, _ phase: ClaudeCardModel.Phase) {
        guard var e = entries[key], e.phase != phase else { return }
        e.phase = phase
        e.phaseAt = Date()
        switch phase {
        case .done(let reply): store(e, show: true, for: readTime(ClaudeDigest.plain(reply).prefix(400), min: 9, max: 24))
        case .needs(let q):    store(e, show: true, for: readTime(q, min: 10, max: 24))
        case .failed(let m):   store(e, show: true, for: readTime(m, min: 8, max: 14))
        default:               store(e, show: false, for: nil)
        }
    }

    func failed(key: String, _ message: String) { update(key: key, .failed(message)) }

    func hide() {
        hideAt = nil
        guard model.shown else { return }
        withAnimation(.easeIn(duration: 0.18)) { model.shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
            guard let self, !self.model.shown else { return }
            self.panel?.orderOut(nil)
        }
    }

    // MARK: showing

    /// Keep `e`; update the window if it's the one showing, or bring it up when `show`.
    /// `secs`: hide after that long (nil = leave the timer as it is).
    private func store(_ e: ClaudeCardModel.Entry, show: Bool, for secs: TimeInterval?) {
        entries[e.key] = e
        if entries.count > 12, let old = entries.values.sorted(by: { $0.sentAt < $1.sentAt }).first, old.key != e.key {
            entries[old.key] = nil
        }
        let isCurrent = model.entry?.key == e.key
        if show || (isCurrent && model.shown) { present(e, for: secs) }
        else if isCurrent { model.entry = e }
    }

    private func present(_ e: ClaudeCardModel.Entry, for secs: TimeInterval?) {
        if model.entry?.key != e.key { model.expanded = false }
        model.entry = e
        hideAt = secs.map { Date().addingTimeInterval($0) }
        let p = panel ?? make()
        panel = p
        if !model.shown || !p.isVisible {
            p.alphaValue = 1
            p.orderFrontRegardless()
            DispatchQueue.main.async { withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { self.model.shown = true } }
        }
        fit()
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        }
    }

    private func tick() {
        guard model.shown else { timer?.invalidate(); timer = nil; return }
        if hovering { if let h = hideAt { hideAt = max(h, Date().addingTimeInterval(3)) }; return }
        if let h = hideAt, Date() >= h { hide() }
    }

    func setHovering(_ on: Bool) { hovering = on }

    /// Size the window to its content, pinned to the top right of the screen.
    func fit() {
        guard let p = panel, let host = p.contentView else { return }
        DispatchQueue.main.async {
            host.layoutSubtreeIfNeeded()
            let h = max(80, host.fittingSize.height)
            let vf = Notch.screen.visibleFrame
            let size = NSSize(width: Self.width + 24, height: h)   // + room for the shadow
            p.setFrame(NSRect(x: vf.maxX - size.width - 4, y: vf.maxY - size.height - 6, width: size.width, height: size.height),
                       display: true)
        }
    }

    func openInClaude() {
        let chat = model.entry?.chat ?? ""
        hide()
        ClaudeApp.activate()
        guard !chat.isEmpty else { return }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.5) { ClaudeApp.show(chat: chat) }
    }

    func toggleExpanded() {
        withAnimation(.easeOut(duration: 0.2)) { model.expanded.toggle() }
        if let h = hideAt { hideAt = max(h, Date().addingTimeInterval(10)) }
        fit()
    }

    private func make() -> ClaudeCardPanel {
        let p = ClaudeCardPanel(contentRect: NSRect(x: 0, y: 0, width: Self.width + 24, height: 200),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false             // the view draws its own, so it follows the rounded corners
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = NSHostingView(rootView: ClaudeCardView(m: model, card: self))
        p.contentView = host
        return p
    }

    private func readTime<S: StringProtocol>(_ s: S, min lo: TimeInterval, max hi: TimeInterval) -> TimeInterval {
        let words = s.split(whereSeparator: { $0 == " " || $0 == "\n" }).count
        return Swift.min(hi, Swift.max(lo, 3 + Double(words) / 3.2))
    }
}

final class ClaudeCardPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - the view

struct ClaudeCardView: View {
    @ObservedObject var m: ClaudeCardModel
    var card: ClaudeCard?
    /// For the sheet: draw as shown, no animation state.
    var still = false

    static let accent = Color(red: 0.85, green: 0.47, blue: 0.34)
    static let green = Color(red: 0.30, green: 0.78, blue: 0.47)
    static let amber = Color(red: 0.98, green: 0.72, blue: 0.25)
    static let red = Color(red: 0.95, green: 0.38, blue: 0.36)

    var body: some View {
        Group {
            if let e = m.entry {
                content(e)
                    .frame(width: ClaudeCard.width)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(white: 0.115)))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.09), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
                    .padding(EdgeInsets(top: 6, leading: 12, bottom: 22, trailing: 12))
                    .opacity(still || m.shown ? 1 : 0)
                    .offset(x: still || m.shown ? 0 : 24)
                    .onHover { card?.setHovering($0) }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.colorScheme, .dark)
    }

    private func content(_ e: ClaudeCardModel.Entry) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            header(e)
            prompt(e)
            if !e.files.isEmpty { files(e.files) }
            if case .done(let reply) = e.phase { replyBlock(reply) }
            if case .needs(let q) = e.phase { needsBlock(q, Self.amber) }
            if case .failed(let why) = e.phase { needsBlock(why, Self.red) }
            Rectangle().fill(.white.opacity(0.07)).frame(height: 1).padding(.horizontal, -16)
            statusRow(e)
        }
        .padding(16)
    }

    // header: icon · "Sent to Claude" / project · chat · time · ×
    private func header(_ e: ClaudeCardModel.Entry) -> some View {
        HStack(alignment: .center, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(iconColor(e.phase).opacity(0.18))
                Image(systemName: icon(e.phase))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(iconColor(e.phase))
            }
            .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title(e.phase)).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(.white)
                Text(subtitle(e)).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.5)).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
            Text(e.sentAt.formatted(date: .omitted, time: .shortened))
                .font(.system(size: 11)).foregroundStyle(.white.opacity(0.38))
            Button { card?.hide() } label: {
                Image(systemName: "xmark").font(.system(size: 9.5, weight: .bold)).foregroundStyle(.white.opacity(0.55))
                    .frame(width: 20, height: 20).background(Circle().fill(.white.opacity(0.08)))
            }
            .buttonStyle(.plain)
        }
    }

    // the prompt, as a chat bubble
    private func prompt(_ e: ClaudeCardModel.Entry) -> some View {
        let long = e.prompt.count > 420 || e.prompt.components(separatedBy: "\n").count > 9
        return VStack(alignment: .leading, spacing: 6) {
            Text(e.prompt)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.9))
                .lineSpacing(2.5)
                .lineLimit(m.expanded ? 40 : 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            if long {
                Button { card?.toggleExpanded() } label: {
                    Text(m.expanded ? "Show less" : "Show full prompt")
                        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(.white.opacity(0.55))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 13).padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.065)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.06), lineWidth: 1))
    }

    private func files(_ names: [String]) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(names.prefix(3).enumerated()), id: \.offset) { _, n in
                HStack(spacing: 5) {
                    Image(systemName: "doc").font(.system(size: 10.5))
                    Text(n).font(.system(size: 11.5)).lineLimit(1).truncationMode(.middle)
                }
                .foregroundStyle(.white.opacity(0.7))
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Capsule().fill(.white.opacity(0.07)))
            }
            if names.count > 3 {
                Text("+\(names.count - 3)").font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.5))
            }
        }
    }

    private func replyBlock(_ reply: String) -> some View {
        let plain = ClaudeDigest.plain(reply)
        return VStack(alignment: .leading, spacing: 5) {
            Text("CLAUDE").font(.system(size: 10, weight: .semibold)).kerning(0.6).foregroundStyle(.white.opacity(0.4))
            Text(plain.isEmpty ? "Done." : plain)
                .font(.system(size: 13)).foregroundStyle(.white.opacity(0.85)).lineSpacing(2.5)
                .lineLimit(6).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func needsBlock(_ q: String, _ color: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1).fill(color).frame(width: 2.5)
            Text(q).font(.system(size: 13)).foregroundStyle(.white.opacity(0.88)).lineSpacing(2)
                .lineLimit(5).fixedSize(horizontal: false, vertical: true)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func statusRow(_ e: ClaudeCardModel.Entry) -> some View {
        HStack(spacing: 8) {
            switch e.phase {
            case .sending, .sent, .working: Spinner(still: still).frame(width: 12, height: 12)
            default: Circle().fill(iconColor(e.phase)).frame(width: 7, height: 7).padding(.horizontal, 2.5)
            }
            if still {
                Text(status(e, now: e.phaseAt.addingTimeInterval(14)))
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.65)).lineLimit(1)
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(status(e, now: ctx.date)).font(.system(size: 12)).foregroundStyle(.white.opacity(0.65)).lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            if e.phase != .sending {
                Button { card?.openInClaude() } label: {
                    HStack(spacing: 4) {
                        Text(isFailed(e.phase) ? "Open Claude" : "Open in Claude")
                        Image(systemName: "arrow.up.right").font(.system(size: 9.5, weight: .semibold))
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Capsule().fill(.white.opacity(0.09)))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: words and colors

    private func isFailed(_ p: ClaudeCardModel.Phase) -> Bool { if case .failed = p { return true }; return false }

    private func title(_ p: ClaudeCardModel.Phase) -> String {
        switch p {
        case .sending: return "Sending to Claude"
        case .sent, .working: return "Sent to Claude"
        case .needs: return "Claude needs you"
        case .done: return "Claude replied"
        case .failed: return "Couldn't send to Claude"
        }
    }

    private func subtitle(_ e: ClaudeCardModel.Entry) -> String {
        let s = [e.project, e.whereTo].filter { !$0.isEmpty }.joined(separator: " · ")
        return s.isEmpty ? "Claude" : s
    }

    private func status(_ e: ClaudeCardModel.Entry, now: Date) -> String {
        let secs = max(0, Int(now.timeIntervalSince(e.sentAt)))
        let t = secs < 60 ? "\(secs)s" : "\(secs / 60)m \(secs % 60)s"
        switch e.phase {
        case .sending: return "Sending in the background…"
        case .sent: return "Claude is working · \(t)"
        case .working(let tool): return tool.isEmpty ? "Claude is working · \(t)" : "Running \(tool) · \(t)"
        case .needs: return "Waiting for your answer"
        case .done:
            let took = max(0, Int(e.phaseAt.timeIntervalSince(e.sentAt)))
            return "Finished in " + (took < 60 ? "\(took)s" : "\(took / 60)m \(took % 60)s")
        case .failed: return "Not sent"
        }
    }

    private func icon(_ p: ClaudeCardModel.Phase) -> String {
        switch p {
        case .sending, .sent, .working: return "paperplane.fill"
        case .needs: return "hand.raised.fill"
        case .done: return "checkmark"
        case .failed: return "exclamationmark"
        }
    }

    private func iconColor(_ p: ClaudeCardModel.Phase) -> Color {
        switch p {
        case .sending, .sent, .working: return Self.accent
        case .needs: return Self.amber
        case .done: return Self.green
        case .failed: return Self.red
        }
    }
}

/// A thin spinning arc (draws in a still render too, unlike ProgressView).
struct Spinner: View {
    var still = false
    @State private var spin = false
    var body: some View {
        Circle()
            .trim(from: 0.08, to: 0.78)
            .stroke(ClaudeCardView.accent, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            .rotationEffect(.degrees(spin ? 360 : 0))
            .onAppear {
                guard !still else { return }
                withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) { spin = true }
            }
    }
}

/// `Ollie --claude-card-sheet out.png`: the card in each state, for checking the layout. Nothing is sent.
enum ClaudeCardSheet {
    @MainActor static func render(to path: String) {
        let prompt = """
        In the ollie project, when I ask Ollie to send something to Claude, don't switch to the Claude app. \
        Send it in the background and show a small window with the prompt that went out. Keep it plain and modern.
        """
        let long = String(repeating: "This is a longer prompt with a lot of detail about what to change and why. ", count: 9)
        func entry(_ phase: ClaudeCardModel.Phase, _ p: String = prompt, files: [String] = []) -> ClaudeCardModel {
            let m = ClaudeCardModel()
            m.entry = .init(key: "x", project: "ollie", whereTo: "New chat", prompt: p, files: files, phase: phase,
                            sentAt: Date().addingTimeInterval(-40), phaseAt: Date())
            m.shown = true
            return m
        }
        let states: [ClaudeCardModel] = [
            entry(.sending), entry(.working("Bash"), files: ["screenshot.png"]),
            entry(.done("Done. The send now happens in the background and a card shows the prompt. I also kept the old paste path as a fallback if setting the text doesn't take.")),
            entry(.needs("Should the card stay until Claude replies, or slide away after a few seconds?")),
            entry(.sent, long), entry(.failed("No Claude project like \"vegas\""))
        ]
        let shots = states.compactMap { m -> NSImage? in
            let r = ImageRenderer(content: ClaudeCardView(m: m, card: nil, still: true).background(Color(white: 0.55)))
            r.scale = 2
            return r.nsImage
        }
        let sheet = VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) { ForEach(0..<3, id: \.self) { i in if i < shots.count { Image(nsImage: shots[i]) } } }
            HStack(alignment: .top, spacing: 0) { ForEach(3..<6, id: \.self) { i in if i < shots.count { Image(nsImage: shots[i]) } } }
        }
        .background(Color(white: 0.55))
        let r = ImageRenderer(content: sheet)
        guard let cg = r.cgImage else { print("render failed"); return }
        try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        print("wrote \(path)")
    }
}
