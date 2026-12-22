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
    var isOn: Bool { panel?.isVisible == true && !leaving }
    private var leaving = false   // on its way out (Wow Factor)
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
        if isOn { p.makeKeyAndOrderFront(nil) } else { leaving = false; Wow.arrive(p) { p.makeKeyAndOrderFront(nil) } }
        p.focusField()
        olog("side chat: shown")
    }

    func hide() {
        guard let p = panel, isOn else { return }
        leaving = true
        if !Wow.leave(p, then: { [weak self] in if self?.leaving == true { p.orderOut(nil); self?.leaving = false } }) { p.orderOut(nil); leaving = false }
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
        host.layer?.cornerRadius = Ink.rCard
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
            HStack(spacing: 8) {
                OrbView(state: o.display, level: o.level, size: 16)
                Text("Ollie").font(Ink.font(13, .semibold)).foregroundStyle(Ink.text)
                if let s = status {
                    Text(s).font(Ink.font(12)).foregroundStyle(Ink.text3).lineLimit(1).truncationMode(o.holding || o.hearing ? .head : .tail)
                        .transition(.opacity)
                }
                Spacer(minLength: 4)
                InkClose(action: close)
            }
            .animation(Ink.quick, value: status)
            .padding(.leading, 16).padding(.trailing, 10).frame(height: 44)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if o.items.isEmpty {
                            Text("Type here, or hold \(TalkKey.current.name) to talk.")
                                .font(Ink.font(13)).foregroundStyle(Ink.text3)
                                .frame(maxWidth: .infinity).padding(.top, 120)
                        }
                        ForEach(o.items) { SideChatRow(item: $0).id($0.id) }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 10)
                }
                .onChange(of: o.items.count) { _ in proxy.scrollTo("end", anchor: .bottom) }
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            }

            HStack(spacing: 6) {
                TextField("", text: $text, prompt: Text("Message Ollie").foregroundStyle(Ink.text3))
                    .textFieldStyle(.plain)
                    .font(Ink.font(13))
                    .foregroundStyle(Ink.text)
                    .focused($focused)
                    .onSubmit(submit)
                if o.state.busy {
                    Button { o.stop() } label: {
                        Image(systemName: "stop.fill").font(.system(size: 9.5, weight: .bold)).frame(width: 26, height: 26)
                    }
                    .buttonStyle(InkButton(radius: 13)).help("Stop")
                }
                SendButton(ready: !text.trimmed.isEmpty, action: submit)
            }
            .padding(.leading, 14).padding(.trailing, 6).frame(height: 38)
            .background(Capsule().fill(.white.opacity(Ink.fill)))
            .padding(10)
        }
        .inkCard(shadow: false)
        .environment(\.colorScheme, .dark)
        .onAppear { focused = true }
    }

    /// One plain line beside the name: what you're saying, or what Ollie is doing.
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

/// Plain chat rows: your messages in a soft bubble on the right, Ollie's as plain text, steps as small gray lines.
struct SideChatRow: View {
    let item: ChatItem
    var body: some View {
        if item.kind == .action {
            HStack(spacing: 6) {
                if !item.icon.isEmpty { Image(systemName: item.icon).font(.system(size: 9.5, weight: .medium)).frame(width: 12) }
                Text(item.text).font(Ink.font(11.5)).lineLimit(1)
            }
            .foregroundStyle(Ink.text3)
        } else {
            ChatBubble(item: item, size: 13)
        }
    }
}
