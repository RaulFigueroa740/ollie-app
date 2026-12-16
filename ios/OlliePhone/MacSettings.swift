import SwiftUI

/// Ollie's settings on the Mac, changed from the phone (`/phone/settings`, `PhoneSettings` on the Mac): the brain's
/// model, effort and presets, the Mac's theme, Ollie's voice on the Mac, New chat, and every Look & Feel and Cursor
/// setting. Each change goes to the Mac at once; what comes back is shown, so the screen always matches the Mac.
@MainActor
final class MacSettingsModel: ObservableObject {
    struct Choice: Identifiable, Hashable { let id: String; let name: String; let note: String }
    struct Item: Identifiable { let key: String; let title: String; var value: String; let choices: [Choice]?
        var id: String { key } }
    struct Group: Identifiable { let title: String; var items: [Item]; var id: String { title } }

    @Published var loaded = false
    @Published var loading = false
    @Published var error: String?
    @Published var local = false
    @Published var busy = false
    @Published var model = ""
    @Published var effort = ""
    @Published var models: [Choice] = []
    @Published var efforts: [Choice] = []
    @Published var presets: [Choice] = []
    @Published var theme = ""
    @Published var themes: [Choice] = []
    @Published var muted = false
    @Published var groups: [Group] = []
    /// A short "Done" note after a change.
    @Published var saved: String?

    func load(_ mac: MacLink) async {
        loading = true
        defer { loading = false }
        do { take(try await mac.macSettings()); error = nil } catch { self.error = MacLink.describe(error) }
    }

    func change(_ mac: MacLink, _ what: [String: Any], note: String) {
        Task {
            do {
                let o = try await mac.macSettings(what)
                take(o)
                error = o["error"] as? String
                if error == nil { flash(note) }
            } catch {
                self.error = MacLink.describe(error)
                await load(mac)   // put back what the Mac really has
            }
        }
    }

    private func flash(_ note: String) {
        saved = note
        Task { try? await Task.sleep(nanoseconds: 1_800_000_000); if saved == note { saved = nil } }
    }

    private static func choices(_ a: Any?) -> [Choice] {
        ((a as? [[String: Any]]) ?? []).map {
            Choice(id: $0["id"] as? String ?? "", name: $0["name"] as? String ?? "", note: $0["note"] as? String ?? "")
        }
    }

    private func take(_ o: [String: Any]) {
        let b = o["brain"] as? [String: Any] ?? [:]
        local = b["local"] as? Bool ?? false
        busy = b["busy"] as? Bool ?? false
        model = b["model"] as? String ?? ""
        effort = b["effort"] as? String ?? ""
        models = Self.choices(b["models"])
        efforts = Self.choices(b["efforts"])
        presets = Self.choices(b["presets"])
        theme = o["theme"] as? String ?? ""
        themes = Self.choices(o["themes"])
        muted = o["muted"] as? Bool ?? false
        groups = ((o["groups"] as? [[String: Any]]) ?? []).map { g in
            Group(title: g["title"] as? String ?? "", items: ((g["items"] as? [[String: Any]]) ?? []).map { i in
                Item(key: i["key"] as? String ?? "", title: i["title"] as? String ?? "", value: i["value"] as? String ?? "",
                     choices: i["choices"] == nil ? nil : Self.choices(i["choices"]))
            })
        }
        loaded = true
    }
}

/// The screen: Brain, Mac, then Look & Feel and Cursor.
struct MacSettingsView: View {
    @EnvironmentObject var mac: MacLink
    @StateObject private var s = MacSettingsModel()

    var body: some View {
        Form {
            if let e = s.error {
                Section { Label(e, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            }
            if s.loaded {
                brain
                macSection
                ForEach(s.groups) { g in
                    Section(g.title) {
                        ForEach(g.items) { item in row(item) }
                    }
                }
            } else if s.loading {
                Section { HStack { ProgressView(); Text("Asking your Mac…").foregroundStyle(.secondary) } }
            }
        }
        .navigationTitle("Ollie on \(mac.macName)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let note = s.saved {
                ToolbarItem(placement: .topBarTrailing) {
                    Label(note, systemImage: "checkmark").labelStyle(.titleAndIcon).font(.footnote).foregroundStyle(.green)
                }
            }
        }
        .refreshable { await s.load(mac) }
        .task { await s.load(mac) }
    }

    // MARK: sections

    private var brain: some View {
        Section {
            Picker("Model", selection: bind(\.model) { ["model": $0] }) {
                ForEach(s.models) { m in
                    VStack(alignment: .leading) {
                        Text(m.name)
                        if !m.note.isEmpty { Text(m.note).font(.caption).foregroundStyle(.secondary) }
                    }.tag(m.id)
                }
            }
            .pickerStyle(.navigationLink)
            if !s.local {
                Picker("Effort", selection: bind(\.effort) { ["effort": $0] }) {
                    ForEach(s.efforts) { e in Text(e.name).tag(e.id) }
                }
                Menu {
                    ForEach(s.presets) { p in
                        Button(p.name) { s.change(mac, ["preset": p.id], note: "Saved") }
                    }
                } label: {
                    Label("Presets", systemImage: "speedometer")
                }
            }
        } header: {
            Text("Brain")
        } footer: {
            Text(s.busy ? "Ollie is working right now: a new model or effort starts when this task ends."
                 : s.local ? "Models installed in Ollama on your Mac." : "Faster models answer sooner; smarter ones think longer.")
        }
    }

    private var macSection: some View {
        Section {
            Picker("Theme", selection: bind(\.theme) { ["theme": $0] }) {
                ForEach(s.themes) { t in
                    Label(t.name, systemImage: Theme.named(t.id)?.symbol ?? "paintpalette").tag(t.id)
                }
            }
            .pickerStyle(.navigationLink)
            Toggle("Ollie talks out loud on the Mac", isOn: Binding(
                get: { !s.muted },
                set: { on in s.muted = !on; s.change(mac, ["muted": !on], note: "Saved") }))
            Button {
                s.change(mac, ["newChat": true], note: "New chat")
            } label: {
                Label("New chat", systemImage: "square.and.pencil")
            }
        } header: {
            Text("Your Mac")
        } footer: {
            Text("The theme colors Ollie's notch, orb and cards on the Mac. This app follows it when its own theme is Same as Mac.")
        }
    }

    @ViewBuilder private func row(_ item: MacSettingsModel.Item) -> some View {
        if let choices = item.choices {
            Picker(item.title, selection: Binding(
                get: { item.value },
                set: { v in setLocal(item.key, v); s.change(mac, ["prefs": [item.key: v]], note: "Saved") })) {
                ForEach(choices) { c in Text(c.name).tag(c.id) }
            }
        } else {
            Toggle(item.title, isOn: Binding(
                get: { item.value == "on" },
                set: { on in setLocal(item.key, on ? "on" : "off"); s.change(mac, ["prefs": [item.key: on]], note: "Saved") }))
        }
    }

    // MARK: helpers

    /// A binding that shows the change at once and sends it to the Mac.
    private func bind(_ path: ReferenceWritableKeyPath<MacSettingsModel, String>, _ body: @escaping (String) -> [String: Any])
        -> Binding<String> {
        Binding(get: { s[keyPath: path] }, set: { v in
            guard v != s[keyPath: path] else { return }
            s[keyPath: path] = v
            s.change(mac, body(v), note: "Saved")
        })
    }

    private func setLocal(_ key: String, _ value: String) {
        for g in s.groups.indices {
            if let i = s.groups[g].items.firstIndex(where: { $0.key == key }) { s.groups[g].items[i].value = value }
        }
    }
}
