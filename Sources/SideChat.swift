import AppKit
import SwiftUI

/// Side chat: say "sidechat" (or menu → Side Chat, or `GET /sidechat?on=1|0`) and a small chat window pops up on the
/// right of the screen. It shows the same conversation as the notch (what you said, Ollie's replies, its steps) and has
/// a box to type to Ollie. Typed text goes through `Ollie.typed`, so it works like speaking (commands included).
/// Plain by design: a solid dark box, no theme colors, gradients or glow. Esc, the × button or "close sidechat" hides it.
/// Drag it anywhere by its background; it remembers where it was.
final class SideChat {
    static let shared = SideChat()

    private var panel: SideChatPanel?
    var isOn: Bool { panel?.isVisible == true }
    private static let size = NSSize(width: 340, height: 460)

    static let onPhrases: Set<String> = ["sidechat", "side chat", "side chats", "sidechats", "side check", "sight chat", "site chat",
                                         "side shot", "open sidechat", "open side chat", "open the side chat", "show side chat",
                                         "show sidechat", "sidechat on", "side chat on", "chat window", "open chat window",
                                         "open a chat window", "open the chat window"]
    static let offPhrases: Set<String> = ["close sidechat", "close side chat", "close the side chat", "hide sidechat", "hide side chat",
                                          "sidechat off", "side chat off", "close chat window", "close the chat window", "hide chat window"]

    /// "Ollie, sidechat." → "sidechat": the words to match, with a leading "hey"/"ollie" dropped.
    static func match(_ words: [String]) -> Bool? {
        var w = words
        while let f = w.first, ["hey", "ollie", "olly", "please"].contains(f) { w.removeFirst() }
        let s = w.joined(separator: " ")
        if onPhrases.contains(s) { return true }
        if offPhrases.contains(s) { return false }
        return nil
    }

    func toggle() { set(!isOn) }

    func set(_ on: Bool) {
        if on { show() } else { hide() }
    }

    func show() {
        let p = panel ?? make()
        panel = p
        p.makeKeyAndOrderFront(nil)
        p.focusField()
        olog("side chat: shown")
    }

    func hide() {
        guard let p = panel, p.isVisible else { return }
        p.orderOut(nil)
        olog("side chat: hidden")
    }

    private func make() -> SideChatPanel {
        let p = SideChatPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                              styleMask: [.borderless, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.minSize = NSSize(width: 260, height: 260)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: SideChatView(close: { [weak self] in self?.hide() })
            .environmentObject(Ollie.shared))
        host.wantsLayer = true
        host.layer?.cornerRadius = 12
        host.layer?.masksToBounds = true
        p.contentView = host
        if !p.setFrameUsingName("OllieSideChat") {
            let vf = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
            p.setFrameOrigin(NSPoint(x: vf.maxX - Self.size.width - 24, y: vf.maxY - Self.size.height - 40))
        }
        p.setFrameAutosaveName("OllieSideChat")
        return p
    }
}

final class SideChatPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    /// Esc closes it.
    override func cancelOperation(_ sender: Any?) { SideChat.shared.hide() }

    /// Puts the cursor in the type box.
    func focusField() {
        DispatchQueue.main.async {
            guard let v = self.contentView else { return }
            if let f = Self.firstTextField(in: v) { self.makeFirstResponder(f) }
        }
    }
    private static func firstTextField(in v: NSView) -> NSView? {
        if v is NSTextField || v is NSTextView, v.acceptsFirstResponder { return v }
        for s in v.subviews { if let f = firstTextField(in: s) { return f } }
        return nil
    }
}

struct SideChatView: View {
    @EnvironmentObject var o: Ollie
    var close: () -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Ollie").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.6))
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.5))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close (Esc)")
            }
            .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 8)
            Rectangle().fill(.white.opacity(0.08)).frame(height: 1)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if o.items.isEmpty {
                            Text("Type here, or hold \(TalkKey.current.name) to talk.")
                                .font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.4))
                                .frame(maxWidth: .infinity).padding(.top, 30)
                        }
                        ForEach(o.items) { SideChatRow(item: $0).id($0.id) }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                }
                .onChange(of: o.items.count) { _ in proxy.scrollTo("end", anchor: .bottom) }
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            }

            if let s = status {
                Text(s).font(.system(size: 11)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.bottom, 6)
            }
            Rectangle().fill(.white.opacity(0.08)).frame(height: 1)
            HStack(spacing: 8) {
                TextField("Message Ollie", text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundStyle(.white)
                    .focused($focused)
                    .onSubmit(submit)
                if o.state.busy {
                    Button { o.stop() } label: {
                        Image(systemName: "stop.fill").font(.system(size: 10)).foregroundStyle(.white.opacity(0.6))
                            .frame(width: 22, height: 22).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help("Stop")
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(white: 0.12))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.1), lineWidth: 1))
        )
        .environment(\.colorScheme, .dark)
        .onAppear { focused = true }
    }

    /// One plain line under the chat: what you're saying, or what Ollie is doing.
    private var status: String? {
        if o.holding || o.hearing { return o.partial.isEmpty ? "Listening…" : o.partial }
        switch o.state {
        case .thinking: return "Thinking…"
        case .working: return o.lastAction.map { $0 + "…" } ?? "Working…"
        default: return nil
        }
    }

    private func submit() {
        let t = text.trimmed
        guard !t.isEmpty else { return }
        text = ""
        o.typed(t)
    }
}

/// Plain chat rows: your messages in a gray box on the right, Ollie's as plain text, steps as small gray lines.
struct SideChatRow: View {
    let item: ChatItem
    var body: some View {
        switch item.kind {
        case .user:
            HStack {
                Spacer(minLength: 40)
                Text(item.text)
                    .font(.system(size: 13)).foregroundStyle(.white)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.white.opacity(0.12)))
            }
        case .ollie:
            Text(item.text)
                .font(.system(size: 13)).foregroundStyle(.white.opacity(0.92))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .action:
            Text(item.text)
                .font(.system(size: 11)).foregroundStyle(.white.opacity(0.4)).lineLimit(1)
        case .system:
            Text(item.text)
                .font(.system(size: 12)).foregroundStyle(Color(red: 1, green: 0.55, blue: 0.55))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
