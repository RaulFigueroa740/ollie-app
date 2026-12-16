import SwiftUI

/// The Mac's volume and screen brightness (`/phone/controls`, `MacControls` on the Mac). Dragging a slider sends
/// as it goes, one request at a time: while one is out, only the newest value waits, so the Mac follows the
/// finger without a pile-up over a slow link.
@MainActor
final class MacControlsModel: ObservableObject {
    @Published var volume: Double = 0          // 0…100
    @Published var brightness: Double = 0      // 0…100
    @Published var muted = false
    @Published var hasVolume = true
    @Published var hasBrightness = true
    @Published var loaded = false
    @Published var error: String?

    private var pending: [String: Any] = [:]
    private var sending = false
    /// While a slider is held, what comes back from the Mac doesn't move it (it'd jump back under the finger).
    var dragging = false

    func load(_ mac: MacLink) async {
        do { take(try await mac.macControls()); error = nil } catch { self.error = MacLink.describe(error) }
    }

    func set(_ mac: MacLink, _ key: String, _ value: Any) {
        pending[key] = value
        guard !sending else { return }
        sending = true
        Task {
            while !pending.isEmpty {
                let what = pending
                pending = [:]
                do {
                    let o = try await mac.macControls(what)
                    if pending.isEmpty { take(o) }
                    error = o["error"] as? String
                } catch {
                    self.error = MacLink.describe(error)
                    pending = [:]
                }
            }
            sending = false
        }
    }

    private func take(_ o: [String: Any]) {
        let v = (o["volume"] as? NSNumber)?.doubleValue
        let b = (o["brightness"] as? NSNumber)?.doubleValue
        hasVolume = v != nil
        hasBrightness = b != nil
        if !dragging {
            if let v { volume = v }
            if let b { brightness = b }
        }
        muted = o["muted"] as? Bool ?? false
        loaded = true
    }
}

/// Two sliders and a mute button. Used in its own small sheet (the header's slider button, and sideways on the stage).
struct MacControlsView: View {
    @EnvironmentObject var mac: MacLink
    @StateObject private var m = MacControlsModel()
    @ObservedObject private var themes = ThemeStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("\(mac.macName)").font(.headline)
            if let e = m.error {
                Label(e, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
            }
            if !m.loaded && m.error == nil {
                HStack { ProgressView(); Text("Asking your Mac…").foregroundStyle(.secondary) }
            }
            if m.loaded {
                row(icon: "sun.min", iconMax: "sun.max.fill", value: $m.brightness, key: "brightness",
                    enabled: m.hasBrightness, label: "Brightness")
                if !m.hasBrightness {
                    Text("This Mac's screen can't be dimmed from here (an external monitor?).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    Button {
                        m.muted.toggle()
                        m.set(mac, "muted", m.muted)
                    } label: {
                        Image(systemName: m.muted || m.volume == 0 ? "speaker.slash.fill" : "speaker.fill")
                            .frame(width: 26)
                            .foregroundStyle(m.muted ? Color.red : Color.secondary)
                    }
                    .accessibilityLabel(m.muted ? "Unmute" : "Mute")
                    .disabled(!m.hasVolume)
                    slider($m.volume, key: "volume", enabled: m.hasVolume, label: "Volume")
                    Image(systemName: "speaker.wave.3.fill").frame(width: 26).foregroundStyle(.secondary)
                }
                .opacity(m.muted ? 0.6 : 1)
            }
        }
        .padding(20)
        .frame(maxWidth: 480)
        .tint(themes.theme.accentColor)
        .task { await m.load(mac) }
    }

    private func row(icon: String, iconMax: String, value: Binding<Double>, key: String, enabled: Bool,
                     label: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).frame(width: 26).foregroundStyle(.secondary)
            slider(value, key: key, enabled: enabled, label: label)
            Image(systemName: iconMax).frame(width: 26).foregroundStyle(.secondary)
        }
    }

    private func slider(_ value: Binding<Double>, key: String, enabled: Bool, label: String) -> some View {
        Slider(value: Binding(get: { value.wrappedValue }, set: { v in
            value.wrappedValue = v
            if key == "volume", m.muted, v > 0 { m.muted = false }
            m.set(mac, key, Int(v.rounded()))
        }), in: 0...100) { editing in
            m.dragging = editing
            if !editing { m.set(mac, key, Int(value.wrappedValue.rounded())) }
        }
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityValue("\(Int(value.wrappedValue.rounded())) percent")
    }
}
