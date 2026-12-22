import Foundation
import SwiftUI

/// Ollie's settings for the iPhone app (`GET/POST /phone/settings`, behind the pairing key in `PhoneLink`): the brain's
/// model and effort (presets too; Ollie Local: its Ollama model), the Mac's theme, sound on/off, New chat, and every
/// Cursor and Look & Feel setting from `Prefs`. The phone shows them as pickers and toggles; a change goes through the
/// same paths as the Mac's menu (`Ollie.setBrain`, `Prefs.set`), so a model change mid-task waits for the task.
enum PhoneSettings {
    /// Main thread.
    static func snapshot() -> [String: Any] {
        let o = Ollie.shared
        var brain: [String: Any] = ["busy": o.agent.isRunning]
        #if OLLIE_LOCAL
        brain["local"] = true
        brain["model"] = o.localModel
        brain["models"] = Ollama.toolModels.map { ["id": $0.name, "name": $0.name, "note": ""] }
        brain["efforts"] = [String]()
        brain["presets"] = [[String: String]]()
        #else
        brain["local"] = false
        brain["model"] = o.model
        brain["effort"] = o.effort
        var models = AgentBridge.models.map { ["id": $0.id, "name": $0.name, "note": $0.note] }
        if !o.model.isEmpty, !models.contains(where: { $0["id"] == o.model }) {
            models.append(["id": o.model, "name": o.model, "note": "custom"])
        }
        brain["models"] = models
        brain["efforts"] = AgentBridge.efforts.map { ["id": $0, "name": AgentBridge.effortName($0)] }
        brain["presets"] = AgentBridge.Speed.allCases.map { ["id": $0.rawValue, "name": $0.label] }
        #endif

        let p = Prefs.shared
        func item(_ k: String) -> [String: Any] {
            var d: [String: Any] = ["key": k, "title": Prefs.titles[k] ?? k, "value": p.value(k)]
            if let choices = Prefs.enumKeys[k] {
                d["choices"] = choices.map { ["id": $0, "name": Prefs.choiceName(k, $0)] }
            }
            return d
        }
        let groups: [(String, [String])] = [
            ("Look & Feel", ["wowFactor", "personality", "voiceSpeed", "orbEnergy", "idleBuddy", "doneRing", "actionFX", "notchFold",
                             "heardTick", "openPop", "gesturePop"]),
            ("Cursor", ["showCursor", "cursorSpeed", "cursorStyle", "drift", "clickPause", "cursorColor", "trail", "glow", "ripple", "squish", "cursorLabel"]),
        ]
        return [
            "app": Variant.name,
            "brain": brain,
            "theme": Theme.current.id,
            "themes": Theme.all.map { ["id": $0.id, "name": $0.name] },
            "muted": o.muted,
            "groups": groups.map { ["title": $0.0, "items": $0.1.map(item)] },
        ]
    }

    /// Apply what the phone changed: `{model, effort, preset, theme, muted, newChat, prefs: {key: value}}`.
    /// Main thread. Returns an error in plain words, or nil.
    static func apply(_ q: [String: Any]) -> String? {
        let o = Ollie.shared
        var errors: [String] = []
        var did: [String] = []
        #if OLLIE_LOCAL
        if let m = q["model"] as? String, !m.isEmpty {
            if Ollama.toolModels.contains(where: { $0.name == m }) { o.pickLocalModel(m); did.append("model \(m)") }
            else { errors.append("\(m) isn't installed in Ollama") }
        }
        #else
        let preset = (q["preset"] as? String).flatMap(AgentBridge.Speed.init(rawValue:))
        let model = q["model"] as? String, effort = q["effort"] as? String
        if let effort, !AgentBridge.efforts.contains(effort) { errors.append("unknown effort \(effort)") }
        let goodEffort = effort.flatMap { AgentBridge.efforts.contains($0) ? $0 : nil }
        if preset != nil || (model?.isEmpty == false) || goodEffort != nil {
            o.setBrain(model: preset?.model ?? model, effort: preset?.effort ?? goodEffort, preset: preset)
            did.append("brain \(o.model) \(o.effort)")
        }
        #endif
        if let t = q["theme"] as? String {
            if let err = Prefs.shared.set("theme", t) { errors.append(err) } else { did.append("theme \(t)") }
        }
        if let m = q["muted"] as? Bool { o.muted = m; did.append(m ? "muted" : "sound on") }
        if q["newChat"] as? Bool == true { o.newChat(); did.append("new chat") }
        if let prefs = q["prefs"] as? [String: Any] {
            Prefs.shared.batch {
                for (k, v) in prefs.sorted(by: { $0.key < $1.key }) {
                    let s = (v as? Bool).map { $0 ? "on" : "off" } ?? "\(v)"
                    if let err = Prefs.shared.set(k, s) { errors.append(err) } else { did.append("\(k)=\(s)") }
                }
            }
        }
        if !did.isEmpty { olog("phone: settings " + did.joined(separator: ", ")) }
        return errors.isEmpty ? nil : errors.joined(separator: "; ")
    }
}
