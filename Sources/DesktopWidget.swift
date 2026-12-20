import AppKit
import Combine
import Foundation
import WidgetKit

/// Ollie's desktop widget: the WidgetKit extension in `Widget/` (built by build.sh into
/// Ollie.app/Contents/PlugIns/OllieWidget.appex) reads `GET 127.0.0.1:8180/widget` (this `snapshot`) and draws it.
/// Its buttons are links: `ollie://widget/talk|stop|show` (`handle(url:)`, Info.plist's CFBundleURLTypes).
/// Ollie asks WidgetKit to redraw it when something the widget shows changed (`changed`), at most every 2 s.
final class DesktopWidget {
    static let shared = DesktopWidget()
    static let kind = "OllieWidget"

    private var subs = Set<AnyCancellable>()
    private var lastSig = ""
    private var lastReload = Date.distantPast
    private var reloadQueued = false
    private var askAt: Date?
    private var replyAt: Date?
    private var lastUser: UUID?
    private var lastOllie: UUID?
    private let launched = Date()

    func start() {
        #if !OLLIE_LOCAL
        let o = Ollie.shared
        // receive(on:) so the sink runs after the change landed (@Published sends on willSet).
        o.$items.receive(on: RunLoop.main).sink { [weak self] items in self?.took(items) }.store(in: &subs)
        o.$state.receive(on: RunLoop.main).sink { [weak self] _ in self?.changed() }.store(in: &subs)
        o.$holding.receive(on: RunLoop.main).sink { [weak self] _ in self?.changed() }.store(in: &subs)
        // Watchers, questions, Claude jobs, theme and model have no publisher here: looked at every 20 s.
        Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.changed() }
        changed(force: true)
        #endif
    }

    private func took(_ items: [ChatItem]) {
        if let u = items.last(where: { $0.kind == .user }), u.id != lastUser { lastUser = u.id; askAt = Date() }
        if let r = items.last(where: { $0.kind == .ollie }), r.id != lastOllie { lastOllie = r.id; replyAt = Date() }
        changed()
    }

    /// Redraw the widget if anything it shows changed. Not the step (that changes every second while working).
    private func changed(force: Bool = false) {
        let o = Ollie.shared
        let mode: String
        switch o.state {
        case .thinking, .working: mode = "busy"
        case .listening: mode = "listening"
        default: mode = o.agent.isRunning ? "busy" : "idle"
        }
        let sig = [mode, o.holding ? "h" : "", lastUser?.uuidString ?? "", lastOllie?.uuidString ?? "",
                   Theme.current.id, modelLabel, Multitask.backgroundJobs().map(\.card).joined(separator: "|")]
            .joined(separator: "·")
        guard force || sig != lastSig else { return }
        lastSig = sig
        guard !reloadQueued else { return }
        reloadQueued = true
        let wait = max(0, 2 - Date().timeIntervalSince(lastReload))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.reloadQueued = false
            self.lastReload = Date()
            WidgetCenter.shared.reloadTimelines(ofKind: Self.kind)
        }
    }

    private var modelLabel: String {
        #if OLLIE_LOCAL
        return "Local"
        #else
        let a = Ollie.shared.agent
        return "\(AgentBridge.modelName(a.model)) · \(AgentBridge.effortName(a.effort).lowercased())"
        #endif
    }

    /// What the widget shows (main thread). Times are seconds since 1970.
    func snapshot() -> [String: Any] {
        let o = Ollie.shared
        let busy = o.agent.isRunning
        func clean(_ s: String) -> String {
            var t = s.trimmed
            if t.hasPrefix("📱 ") { t = String(t.dropFirst(2)) }
            return String(t.prefix(400))
        }
        // Plain lines, no emoji (the widget is a plain card like the others).
        func plain(_ s: String) -> String {
            String(s.drop { !$0.isLetter && !$0.isNumber && $0 != "\"" && $0 != "“" }).trimmed
        }
        let lastAsk = o.items.last { $0.kind == .user }.map { clean($0.text) } ?? ""
        let lastReply = o.items.last { $0.kind == .ollie }.map { clean($0.text) } ?? ""
        let pal = PhoneLink.themeColors()
        let name = PhoneLink.stateName(o.state)
        var out: [String: Any] = [
            "state": name,
            "title": o.holding ? "Listening" : (busy && o.state == .idle ? "Working" : o.state.title.replacingOccurrences(of: "…", with: "")),
            "busy": busy,
            "holding": o.holding,
            "step": busy ? plain(o.lastAction ?? "") : "",
            "task": busy ? clean(o.agent.currentAsk ?? lastAsk) : "",
            "ask": lastAsk,
            "reply": lastReply,
            "model": modelLabel,
            "theme": Theme.current.name,
            "orb": pal[busy && o.state == .idle ? "working" : name] ?? pal["idle"] ?? [],
            "running": Multitask.backgroundJobs().map { plain($0.card) },
            "questions": Questions.shared.open.map(\.q),
        ]
        // The last few lines of the conversation, for the large size.
        out["recent"] = o.items.filter { $0.kind == .user || $0.kind == .ollie }.suffix(6)
            .map { ["who": $0.kind == .user ? "you" : "ollie", "text": clean($0.text)] }
        if busy { out["startedAt"] = Date().addingTimeInterval(-o.agent.taskSeconds).timeIntervalSince1970 }
        if let askAt { out["askAt"] = askAt.timeIntervalSince1970 }
        if let replyAt { out["replyAt"] = replyAt.timeIntervalSince1970 }
        return out
    }

    /// `ollie://widget/talk` (tap to talk, tap again to send, like the notch orb), `/stop`, `/show`.
    func handle(url: URL) {
        guard url.scheme == "ollie" else { return }
        let action = url.host == "widget" ? url.lastPathComponent : (url.host ?? "")
        olog("widget: \(action)")
        let o = Ollie.shared
        // Opened by the link with Ollie closed: it's still starting up, just show it.
        if Date().timeIntervalSince(launched) < 5 { o.show(); return }
        switch action {
        case "talk":
            o.show()
            o.toggleListening()
        case "stop":
            if o.agent.isRunning || o.state == .speaking { o.stop() }
        default:
            o.show()
        }
        changed(force: true)
    }

    /// For the screen server: GET /widget → the snapshot as JSON.
    static func http() -> String {
        let s: [String: Any] = onMain { DesktopWidget.shared.snapshot() }
        let d = (try? JSONSerialization.data(withJSONObject: s)) ?? Data("{}".utf8)
        return String(decoding: d, as: UTF8.self)
    }
}
