import AppKit
import SwiftUI

/// How Ollie looks, moves and feels: the cursor's speed, motion and effects, the voice's pace, personality,
/// sounds and animations. Each is saved in UserDefaults (`ollie.pref.<key>`), set from the menu (Cursor,
/// Look & Feel, Voice → Speaking Speed) or `GET /prefs?key=value` on 127.0.0.1:8180 (so "make your cursor slower"
/// works by voice through the brain). `Prefs.set(key:value:)` is the one way in for both.
///
/// The cursor is Cua Driver's agent cursor. Cua only takes settings for session "Ollie" from the brain's own MCP
/// connection, so Ollie writes them to `cursor.json` in the working folder and `cua_cursor_proxy.py` (which owns
/// that connection) applies them within half a second, even mid-task.
final class Prefs: ObservableObject {
    static let shared = Prefs()

    // MARK: choices

    enum CursorSpeed: String, CaseIterable {
        case instant, zippy, quick, normal, relaxed, slow
        var name: String {
            switch self {
            case .instant: return "Instant"; case .zippy: return "Zippy"; case .quick: return "Quick"; case .normal: return "Normal"
            case .relaxed: return "Relaxed"; case .slow: return "Slow"
            }
        }
        var note: String {
            switch self {
            case .instant: return "50 ms a move"; case .zippy: return "0.15 s a move"; case .quick: return "0.55 s"; case .normal: return "at least 0.6 s"
            case .relaxed: return "at least 0.75 s"; case .slow: return "1.4 s"
            }
        }
        /// Cua's `timing` and `glide_duration_ms` (0 = the timing's own; a nonzero glide fixes the duration).
        var cua: (timing: String, glide: Double) {
            switch self {
            case .instant: return ("fixed", 50)
            case .zippy: return ("fixed", 150)
            case .quick: return ("fixed", 550)
            case .normal: return ("steady", 0)
            case .relaxed: return ("calm", 0)
            case .slow: return ("fixed", 1400)
            }
        }
    }

    enum CursorStyle: String, CaseIterable {
        case swoop, arc, bouncy, magnetic, smart, classic
        var name: String {
            switch self {
            case .swoop: return "Swoop"; case .arc: return "Arc"; case .bouncy: return "Bouncy"
            case .magnetic: return "Magnetic"; case .smart: return "Smart"; case .classic: return "Glide"
            }
        }
        var note: String {
            switch self {
            case .swoop: return "wide arc with a trail"
            case .arc: return "one arc, small follow-through"
            case .bouncy: return "lands with a soft bounce"
            case .magnetic: return "pulled into the target"
            case .smart: return "careful on small targets, swoops on long moves"
            case .classic: return "smooth turning glide"
            }
        }
        var cua: String {
            switch self {
            case .swoop: return "comet_swoop"; case .arc: return "signature_arc"; case .bouncy: return "spring_settle"
            case .magnetic: return "magnetic"; case .smart: return "adaptive"; case .classic: return "classic"
            }
        }
        /// Cua's arc size only shapes these three.
        var drifts: Bool { self == .swoop || self == .arc || self == .bouncy }
    }

    enum Drift: String, CaseIterable {
        case none, subtle, normal, big, wild
        var name: String {
            switch self {
            case .none: return "None (straight line)"; case .subtle: return "Subtle"; case .normal: return "Normal"
            case .big: return "Big"; case .wild: return "Wild"
            }
        }
        var arc: Double {
            switch self { case .none: return 0; case .subtle: return 0.12; case .normal: return 0.25; case .big: return 0.5; case .wild: return 0.85 }
        }
    }

    /// The agent cursor's color (Dec 20: Raul wanted the Jarvis blue, not pink). Cua has no color setting: it colors
    /// a cursor from its session's name, from a palette of nine. cua_cursor_proxy.py tells Cua "Ollie" plus invisible
    /// characters that land on the chosen color (its `COLORS` table); the label still reads "Ollie". Main Ollie only.
    enum CursorColor: String, CaseIterable {
        case jarvis, blue, pink, purple, teal, lime, orange, red, magenta
        var name: String {
            switch self {
            case .jarvis: return "Jarvis Blue"; case .blue: return "Blue"; case .pink: return "Pink"
            case .purple: return "Purple"; case .teal: return "Teal"; case .lime: return "Lime"
            case .orange: return "Orange"; case .red: return "Red"; case .magenta: return "Magenta"
            }
        }
        /// Cua's palette color, as seen on screen.
        var hex: UInt32 {
            switch self {
            case .jarvis: return 0x4BCCE0; case .blue: return 0x4F7EEC; case .pink: return 0xF784AA
            case .purple: return 0xB284FF; case .teal: return 0x60DAAE; case .lime: return 0xB8DC35
            case .orange: return 0xF4B242; case .red: return 0xE85261; case .magenta: return 0xDD71EC
            }
        }
    }

    enum ClickPause: String, CaseIterable {
        case none, short, long
        var name: String {
            switch self { case .none: return "None"; case .short: return "Short"; case .long: return "Long" }
        }
        var ms: Double { switch self { case .none: return 0; case .short: return 80; case .long: return 350 } }
    }

    enum Personality: String, CaseIterable {
        case playful, extra, calm, business
        var name: String {
            switch self {
            case .playful: return "Playful"; case .extra: return "Extra Playful"
            case .calm: return "Calm"; case .business: return "All Business"
            }
        }
        var note: String {
            switch self {
            case .playful: return "warm, witty"; case .extra: return "more jokes and big reactions"
            case .calm: return "gentle, no hype"; case .business: return "just the point"
            }
        }
        /// Added to the persona (after WHO YOU ARE's rules); nil = the persona as written.
        var prompt: String? {
            let head = "PERSONALITY DIAL (the user set this in Ollie's menu; it shapes your tone only, never your rules, safety or reply lengths)\n- "
            switch self {
            case .playful: return nil
            case .extra: return head + "Extra playful: turn the fun up. More jokes, wordplay, playful teasing and big reactions. Still short, and the job comes first."
            case .calm: return head + "Calm: soft, steady and reassuring. Few jokes, no hype, no teasing, no exclamation-mark energy. Still warm."
            case .business: return head + "All business: straight to the point. No reactions, jokes or flourishes; say what you did or the answer. Small talk gets one short friendly line."
            }
        }
    }

    enum VoiceSpeed: String, CaseIterable {
        case slower, normal, faster, fastest
        var name: String {
            switch self { case .slower: return "Slower"; case .normal: return "Normal"; case .faster: return "Faster"; case .fastest: return "Fastest" }
        }
        /// Kokoro's `speed` and AVSpeechUtterance's `rate`.
        var kokoro: Double { switch self { case .slower: return 0.92; case .normal: return 1.08; case .faster: return 1.22; case .fastest: return 1.38 } }
        var system: Float { switch self { case .slower: return 0.48; case .normal: return 0.54; case .faster: return 0.58; case .fastest: return 0.62 } }
    }

    enum OrbEnergy: String, CaseIterable {
        case calm, normal, lively
        var name: String { switch self { case .calm: return "Calm"; case .normal: return "Normal"; case .lively: return "Lively" } }
        var pace: Double { switch self { case .calm: return 0.6; case .normal: return 1; case .lively: return 1.6 } }
    }

    // MARK: settings

    @Published var cursorSpeed: CursorSpeed { didSet { save("cursorSpeed", cursorSpeed.rawValue); writeCursor() } }
    @Published var cursorStyle: CursorStyle { didSet { save("cursorStyle", cursorStyle.rawValue); writeCursor() } }
    @Published var drift: Drift { didSet { save("drift", drift.rawValue); writeCursor() } }
    @Published var clickPause: ClickPause { didSet { save("clickPause", clickPause.rawValue); writeCursor() } }
    @Published var trail: Bool { didSet { save("trail", trail); writeCursor() } }
    @Published var glow: Bool { didSet { save("glow", glow); writeCursor() } }
    @Published var ripple: Bool { didSet { save("ripple", ripple); writeCursor() } }
    @Published var squish: Bool { didSet { save("squish", squish); writeCursor() } }
    @Published var cursorLabel: Bool { didSet { save("cursorLabel", cursorLabel); writeCursor() } }
    /// Show the agent cursor while Ollie works (Dec 20, Raul: "do the work without showing the cursor"). Off = Cua's
    /// `set_agent_cursor_enabled false` (cua_cursor_proxy.py); clicks, typing and reading work the same. On by default.
    @Published var showCursor: Bool { didSet { save("showCursor", showCursor); writeCursor() } }
    @Published var cursorColor: CursorColor { didSet { save("cursorColor", cursorColor.rawValue); writeCursor() } }

    @Published var personality: Personality {
        didSet { save("personality", personality.rawValue); if personality != oldValue { Ollie.shared.agent.reloadPersona() } }
    }
    /// Everything Ollie does on screen gets light and motion (Wow.swift). It changes the prompt too: what the brain draws
    /// should match.
    @Published var wowFactor: Bool {
        didSet { save("wowFactor", wowFactor); if wowFactor != oldValue { Wow.set(wowFactor); Ollie.shared.agent.reloadPersona() } }
    }
    @Published var voiceSpeed: VoiceSpeed { didSet { save("voiceSpeed", voiceSpeed.rawValue) } }
    @Published var orbEnergy: OrbEnergy { didSet { save("orbEnergy", orbEnergy.rawValue) } }
    @Published var heardTick: Bool { didSet { save("heardTick", heardTick) } }
    @Published var gesturePop: Bool { didSet { save("gesturePop", gesturePop) } }
    @Published var openPop: Bool { didSet { save("openPop", openPop) } }
    @Published var idleBuddy: Bool { didSet { save("idleBuddy", idleBuddy) } }
    @Published var doneRing: Bool { didSet { save("doneRing", doneRing) } }
    @Published var notchFold: Bool { didSet { save("notchFold", notchFold) } }
    /// Jarvis theme only: a short HUD (target lock, input stream, launch ring) where Ollie acts on screen (JarvisFX).
    @Published var actionFX: Bool { didSet { save("actionFX", actionFX) } }
    /// Any Claude chat that asks something (a question, a permission card) gets said out loud (ClaudeJobs.scout).
    @Published var claudeQuestions: Bool { didSet { save("claudeQuestions", claudeQuestions) } }
    /// Keep the Mac from idle sleep so the iPhone app can reach it (PhoneLink). Off = the Mac sleeps on its own schedule
    /// (Dec 18: "my computer isn't going to sleep", and Ollie had no way to let it).
    @Published var keepAwake: Bool { didSet { save("keepAwake", keepAwake); PhoneLink.shared.powerChanged() } }

    private var loading = true

    private init() {
        func e<T: RawRepresentable>(_ k: String, _ def: T) -> T where T.RawValue == String {
            UserDefaults.standard.string(forKey: "ollie.pref." + k).flatMap(T.init(rawValue:)) ?? def
        }
        func b(_ k: String, _ def: Bool) -> Bool {
            UserDefaults.standard.object(forKey: "ollie.pref." + k) as? Bool ?? def
        }
        cursorSpeed = e("cursorSpeed", CursorSpeed.instant)
        cursorStyle = e("cursorStyle", CursorStyle.swoop)
        drift = e("drift", Drift.subtle)
        clickPause = e("clickPause", ClickPause.none)
        trail = b("trail", true)
        glow = b("glow", true)
        ripple = b("ripple", true)
        squish = b("squish", true)
        cursorLabel = b("cursorLabel", true)
        showCursor = b("showCursor", true)
        cursorColor = e("cursorColor", CursorColor.jarvis)
        personality = e("personality", Personality.playful)
        wowFactor = b("wowFactor", false)
        voiceSpeed = e("voiceSpeed", VoiceSpeed.normal)
        orbEnergy = e("orbEnergy", OrbEnergy.normal)
        heardTick = b("heardTick", true)
        gesturePop = b("gesturePop", true)
        openPop = b("openPop", true)
        idleBuddy = b("idleBuddy", true)
        doneRing = b("doneRing", true)
        notchFold = b("notchFold", true)
        actionFX = b("actionFX", true)
        claudeQuestions = b("claudeQuestions", true)
        keepAwake = b("keepAwake", true)
        // Dec 16: the user wanted the cursor "wayyy faster". A click took ~1 s, 0.6 s+ of it the cursor's glide
        // (`steady` timing has a 600 ms floor) and the pause after it. Once, move everyone to Instant.
        if !UserDefaults.standard.bool(forKey: "ollie.pref.fastCursor1") {
            UserDefaults.standard.set(true, forKey: "ollie.pref.fastCursor1")
            cursorSpeed = .instant; clickPause = .none; drift = .subtle
            loading = false
            save("cursorSpeed", cursorSpeed.rawValue); save("clickPause", clickPause.rawValue); save("drift", drift.rawValue)
        }
        loading = false
    }

    private func save(_ k: String, _ v: Any) {
        guard !loading else { return }
        UserDefaults.standard.set(v, forKey: "ollie.pref." + k)
    }

    // MARK: the cursor file

    static var cursorFile: String { Variant.dataDir + "/cursor.json" }
    private var previewCount = 0
    private var batching = false

    /// What `set_agent_cursor_motion` gets (the proxy adds the session and idle_hide_ms 0).
    var cursorMotion: [String: Any] {
        let s = cursorSpeed.cua
        func fx(_ on: Bool) -> String { on ? "on" : "off" }
        return ["style": cursorStyle.cua, "timing": s.timing, "glide_duration_ms": s.glide,
                "arc_size": drift.arc, "dwell_after_click_ms": clickPause.ms,
                "effects": ["trail": fx(trail), "glow": fx(glow), "ripple": fx(ripple), "squish": fx(squish)]]
    }

    /// Write cursor.json for the proxy. Called at launch too, so the file always matches the settings.
    func writeCursor(path: [[Double]]? = nil) {
        guard !loading, !batching else { return }
        var o: [String: Any] = ["motion": cursorMotion, "badge": cursorLabel, "visible": showCursor, "color": cursorColor.rawValue, "preview": previewCount]
        if let path { o["path"] = path }
        guard let data = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? FileManager.default.createDirectory(atPath: Variant.dataDir, withIntermediateDirectories: true)
        try? data.write(to: URL(fileURLWithPath: Self.cursorFile), options: .atomic)
    }

    /// Several changes, one write.
    func batch(_ f: () -> Void) {
        batching = true
        f()
        batching = false
        writeCursor()
    }

    /// Show the current motion: the agent cursor (Cua's overlay, never the real pointer) takes a short loop around
    /// the middle of the main screen. Needs the brain running (its MCP connection is the one Cua listens to).
    func previewCursor() {
        // Cua's overlay takes global screen points with the origin at the top left of the main display.
        let f = NSScreen.screens.first?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let pts: [(Double, Double)] = [(0.30, 0.42), (0.70, 0.34), (0.62, 0.70), (0.36, 0.62), (0.50, 0.48)]
        previewCount = max(previewCount, Int(Date().timeIntervalSince1970)) + 1
        writeCursor(path: pts.map { [($0.0 * f.width).rounded(), ($0.1 * f.height).rounded()] })
    }

    func resetCursor() {
        batch {
            cursorSpeed = .instant; cursorStyle = .swoop; drift = .subtle; clickPause = .none
            trail = true; glow = true; ripple = true; squish = true; cursorLabel = true; showCursor = true; cursorColor = .jarvis
        }
    }

    func resetLook() {
        personality = .playful; voiceSpeed = .normal; orbEnergy = .normal
        heardTick = true; gesturePop = true; openPop = true; idleBuddy = true; doneRing = true; notchFold = true; actionFX = true
        claudeQuestions = true; wowFactor = false
    }

    // MARK: one way in (menu and /prefs)

    static let enumKeys: [String: [String]] = [
        "cursorSpeed": CursorSpeed.allCases.map(\.rawValue), "cursorStyle": CursorStyle.allCases.map(\.rawValue),
        "drift": Drift.allCases.map(\.rawValue), "clickPause": ClickPause.allCases.map(\.rawValue),
        "cursorColor": CursorColor.allCases.map(\.rawValue),
        "personality": Personality.allCases.map(\.rawValue), "voiceSpeed": VoiceSpeed.allCases.map(\.rawValue),
        "orbEnergy": OrbEnergy.allCases.map(\.rawValue), "theme": Theme.all.map(\.id),
    ]
    /// Display names, for the iPhone app's settings (PhoneSettings).
    static let titles: [String: String] = [
        "cursorSpeed": "Cursor speed", "cursorStyle": "Cursor motion", "drift": "Drift", "clickPause": "Pause after a click",
        "trail": "Trail", "glow": "Glow", "ripple": "Click ripple", "squish": "Click squish", "cursorLabel": "\"Ollie\" label", "showCursor": "Show Ollie's cursor", "cursorColor": "Cursor color",
        "wowFactor": "Wow Factor", "personality": "Personality", "voiceSpeed": "Speaking speed", "orbEnergy": "Orb energy", "theme": "Theme",
        "heardTick": "\"Heard you\" tick", "gesturePop": "Gesture pop", "openPop": "Panel pop", "idleBuddy": "Idle buddy",
        "doneRing": "Done ring", "notchFold": "Fold on desktop switch", "actionFX": "Jarvis action effects", "claudeQuestions": "Tell me when Claude asks",
        "keepAwake": "Keep the Mac awake for the iPhone",
    ]
    static func choiceName(_ key: String, _ raw: String) -> String {
        func n<T: RawRepresentable>(_ t: T.Type, _ f: (T) -> String) -> String where T.RawValue == String { T(rawValue: raw).map(f) ?? raw }
        switch key {
        case "cursorSpeed": return n(CursorSpeed.self, \.name)
        case "cursorStyle": return n(CursorStyle.self, \.name)
        case "drift": return n(Drift.self, \.name)
        case "clickPause": return n(ClickPause.self, \.name)
        case "cursorColor": return n(CursorColor.self, \.name)
        case "personality": return n(Personality.self, \.name)
        case "voiceSpeed": return n(VoiceSpeed.self, \.name)
        case "orbEnergy": return n(OrbEnergy.self, \.name)
        case "theme": return Theme.all.first { $0.id == raw }?.name ?? raw
        default: return raw
        }
    }
    static let boolKeys = ["wowFactor", "showCursor", "trail", "glow", "ripple", "squish", "cursorLabel", "heardTick", "gesturePop", "openPop", "idleBuddy", "doneRing", "notchFold", "actionFX", "claudeQuestions", "keepAwake"]

    private var boolPaths: [String: ReferenceWritableKeyPath<Prefs, Bool>] {
        ["wowFactor": \.wowFactor, "showCursor": \.showCursor, "trail": \.trail, "glow": \.glow, "ripple": \.ripple, "squish": \.squish, "cursorLabel": \.cursorLabel,
         "heardTick": \.heardTick, "gesturePop": \.gesturePop, "openPop": \.openPop, "idleBuddy": \.idleBuddy, "doneRing": \.doneRing,
         "notchFold": \.notchFold, "actionFX": \.actionFX, "claudeQuestions": \.claudeQuestions, "keepAwake": \.keepAwake]
    }

    /// Set one setting by name. Bools take on/off/true/false/1/0/toggle. Returns an error, or nil when it worked.
    @discardableResult
    func set(_ key: String, _ value: String) -> String? {
        let v = value.lowercased().trimmingCharacters(in: .whitespaces)
        if let p = boolPaths[key] {
            switch v {
            case "on", "true", "1", "yes": self[keyPath: p] = true
            case "off", "false", "0", "no": self[keyPath: p] = false
            case "toggle": self[keyPath: p].toggle()
            default: return "\(key) takes on, off or toggle"
            }
            return nil
        }
        func pick<T: RawRepresentable & CaseIterable>(_ t: T.Type) -> T? where T.RawValue == String { T(rawValue: v) }
        switch key {
        case "cursorSpeed": if let x = pick(CursorSpeed.self) { cursorSpeed = x; return nil }
        case "cursorStyle": if let x = pick(CursorStyle.self) { cursorStyle = x; return nil }
        case "drift": if let x = pick(Drift.self) { drift = x; return nil }
        case "clickPause": if let x = pick(ClickPause.self) { clickPause = x; return nil }
        case "cursorColor":
            let w = v.replacingOccurrences(of: " ", with: "")
            if let x = pick(CursorColor.self) ?? CursorColor.allCases.first(where: { $0.name.lowercased().replacingOccurrences(of: " ", with: "") == w })
                ?? (["cyan", "jarvisblue", "ironman", "hud"].contains(w) ? .jarvis : nil) { cursorColor = x; return nil }
        case "personality": if let x = pick(Personality.self) { personality = x; return nil }
        case "voiceSpeed": if let x = pick(VoiceSpeed.self) { voiceSpeed = x; return nil }
        case "orbEnergy": if let x = pick(OrbEnergy.self) { orbEnergy = x; return nil }
        case "theme":
            if let t = Theme.all.first(where: { $0.id == v || $0.name.lowercased() == v }) ?? Theme.spoken(v + " theme") {
                withAnimation(.easeInOut(duration: 0.35)) { ThemeStore.shared.theme = t }
                return nil
            }
        default: return "unknown setting \(key)"
        }
        return "\(key) takes " + (Self.enumKeys[key] ?? []).joined(separator: ", ")
    }

    func value(_ key: String) -> String {
        if let p = boolPaths[key] { return self[keyPath: p] ? "on" : "off" }
        switch key {
        case "cursorSpeed": return cursorSpeed.rawValue
        case "cursorStyle": return cursorStyle.rawValue
        case "drift": return drift.rawValue
        case "clickPause": return clickPause.rawValue
        case "cursorColor": return cursorColor.rawValue
        case "personality": return personality.rawValue
        case "voiceSpeed": return voiceSpeed.rawValue
        case "orbEnergy": return orbEnergy.rawValue
        case "theme": return Theme.current.id
        default: return ""
        }
    }

    /// `GET /prefs` lists every setting and its choices; `?key=value&…` changes them; `?reset=cursor|look|all`;
    /// `?preview=1` shows the cursor's motion.
    static func http(_ q: [String: String]) -> String {
        onMain {
            let p = Prefs.shared
            var errors: [String] = []
            var changed: [String] = []
            p.batch {
                for (k, v) in q.sorted(by: { $0.key < $1.key }) where k != "reset" && k != "preview" {
                    if let err = p.set(k, v) { errors.append(err) } else { changed.append("\(k)=\(p.value(k))") }
                }
            }
            if let r = q["reset"] {
                if r == "cursor" || r == "all" { p.resetCursor() }
                if r == "look" || r == "all" { p.resetLook() }
                changed.append("reset \(r)")
            }
            if q["preview"] != nil { p.previewCursor(); changed.append("cursor preview") }
            if !changed.isEmpty { olog("prefs: " + changed.joined(separator: ", ")) }
            if !errors.isEmpty { return "error: " + errors.joined(separator: "; ") }
            if !changed.isEmpty { return "ok: " + changed.joined(separator: ", ") }
            let keys = Self.enumKeys.keys.sorted() + Self.boolKeys
            return keys.map { k in
                "\(k)=\(p.value(k))  (" + (Self.enumKeys[k] ?? ["on", "off"]).joined(separator: "|") + ")"
            }.joined(separator: "\n")
        }
    }
}

// MARK: - The Customize page in the notch dropdown

extension Prefs {
    /// The next choice after `v`, wrapping around (tapping a chip steps through them).
    static func next<T: CaseIterable & Equatable>(_ v: T) -> T {
        let all = Array(T.allCases)
        return all[((all.firstIndex(of: v) ?? 0) + 1) % all.count]
    }

    /// A line in the new voice pace, so the change is heard right away (menu and notch page; not /prefs).
    func sayVoiceSample() {
        Ollie.shared.io.speak("This is how fast I'll talk now.", voice: VoiceIO.selected)
    }
}

extension Prefs.Drift {
    var short: String { self == .none ? "None" : name }
}

/// Shown in the open notch panel in place of the type box and tiles after tapping Settings.
/// Tap a tile to step to the next choice (right-click lists them all); tap a row to switch it on or off.
struct CustomizePage: View {
    @ObservedObject private var p = Prefs.shared
    private static let tile: CGFloat = 46, row: CGFloat = 28, head: CGFloat = 24, gap: CGFloat = 6
    private static let list = row * 3 + 8, big: CGFloat = 54
    static let height = big + gap + 12 + (head + gap + tile + gap + tile + gap + list) + gap + 12 + (head + gap + tile + gap + list)

    private func header(_ title: String, _ button: String, _ symbol: String, enabled: Bool = true, _ action: @escaping () -> Void) -> some View {
        HStack {
            Text(title).font(Ink.font(13, .semibold)).foregroundStyle(Ink.text)
            Spacer()
            Button(action: action) {
                HStack(spacing: 4) {
                    Image(systemName: symbol).font(.system(size: 9, weight: .semibold))
                    Text(button).font(Ink.font(11, .medium))
                }
                .padding(.horizontal, 9).frame(height: 22)
            }.buttonStyle(InkButton(radius: 11)).disabled(!enabled)
        }
        .padding(.leading, 4).frame(height: Self.head)
    }

    /// A setting with several choices.
    private func pick<T: CaseIterable & Equatable>(_ caption: String, _ value: T, _ name: @escaping (T) -> String,
                                                  _ set: @escaping (T) -> Void) -> some View {
        InkTile(caption: caption, value: name(value)) { withAnimation(Ink.quick) { set(Prefs.next(value)) } }
            .contextMenu {
                ForEach(Array(Array(T.allCases).enumerated()), id: \.offset) { _, c in
                    Button((c == value ? "✓ " : "    ") + name(c)) { set(c) }
                }
            }
    }

    /// An on/off setting.
    private func toggle(_ title: String, _ on: Bool, _ help: String, _ flip: @escaping () -> Void) -> some View {
        Button { withAnimation(Ink.quick) { flip() } } label: {
            HStack(spacing: 6) {
                Text(title).font(Ink.font(12)).lineLimit(1)
                Spacer(minLength: 0)
                InkSwitch(on: on)
            }
            .padding(.horizontal, 8).frame(maxWidth: .infinity).frame(height: Self.row)
        }
        .buttonStyle(InkButton(radius: 8, bare: true))
        .help(help)
        .accessibilityValue(on ? "On" : "Off")
    }

    /// The one switch for how everything looks (Wow.swift), above the details.
    private var wow: some View {
        Button { withAnimation(Ink.quick) { p.wowFactor.toggle() } } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Wow Factor").font(Ink.font(13, .semibold)).foregroundStyle(Ink.text)
                    Text("Light and motion on everything Ollie does").font(Ink.font(11)).foregroundStyle(Ink.text3).lineLimit(1)
                }
                Spacer(minLength: 0)
                InkSwitch(on: p.wowFactor)
            }
            .padding(.leading, 13).padding(.trailing, 14).frame(maxWidth: .infinity).frame(height: Self.big)
        }
        .buttonStyle(InkButton(radius: Ink.rGroup))
        .help("Opening, clicking, typing, closing, listening and finishing all look the part")
        .accessibilityValue(p.wowFactor ? "On" : "Off")
    }

    /// Six switches in two columns.
    private func switches<A: View, B: View>(@ViewBuilder _ left: () -> A, @ViewBuilder _ right: () -> B) -> some View {
        HStack(spacing: 4) { VStack(spacing: 0, content: left); VStack(spacing: 0, content: right) }
            .padding(4)
            .background(ThemedFill(shape: RoundedRectangle(cornerRadius: Ink.rGroup, style: .continuous), strength: 0.045))
    }

    var body: some View {
        VStack(spacing: Self.gap) {
            wow
            header("Cursor", "Preview", "play.fill", enabled: !Ollie.shared.state.busy) { p.previewCursor() }
                .padding(.top, 12)
            HStack(spacing: Self.gap) {
                pick("Speed", p.cursorSpeed, \.name) { p.cursorSpeed = $0 }
                pick("Motion", p.cursorStyle, \.name) { p.cursorStyle = $0 }
                pick(p.cursorStyle.drifts ? "Drift" : "Drift (off)", p.drift, \.short) { p.drift = $0 }
            }
            HStack(spacing: Self.gap) {
                pick("Click pause", p.clickPause, \.name) { p.clickPause = $0 }
                pick("Color", p.cursorColor, \.name) { p.cursorColor = $0 }
            }
            switches {
                toggle("Show cursor", p.showCursor, "Show the cursor while Ollie works") { p.showCursor.toggle() }
                toggle("Trail", p.trail, "A trail behind the cursor") { p.trail.toggle() }
                toggle("Glow", p.glow, "Glow, stronger as it moves faster") { p.glow.toggle() }
            } _: {
                toggle("Name label", p.cursorLabel, "The name under the cursor") { p.cursorLabel.toggle() }
                toggle("Click ripple", p.ripple, "A ripple on each click") { p.ripple.toggle() }
                toggle("Click squish", p.squish, "The cursor squishes on each click") { p.squish.toggle() }
            }
            header("Feel", "Reset all", "arrow.counterclockwise") { p.resetCursor(); p.resetLook() }
                .padding(.top, 12)
            HStack(spacing: Self.gap) {
                pick("Personality", p.personality, \.name) { p.personality = $0 }
                pick("Voice speed", p.voiceSpeed, \.name) { p.voiceSpeed = $0; p.sayVoiceSample() }
                pick("Orb energy", p.orbEnergy, \.name) { p.orbEnergy = $0 }
            }
            switches {
                toggle("Idle buddy", p.idleBuddy, "The orb plays under the notch while idle") { p.idleBuddy.toggle() }
                toggle("Done ring", p.doneRing, "A ring when a task finishes") { p.doneRing.toggle() }
                toggle("Fold away", p.notchFold, "Fold into the notch when you switch desktops") { p.notchFold.toggle() }
            } _: {
                toggle("Heard-you tick", p.heardTick, "A tick when Ollie has heard you") { p.heardTick.toggle() }
                toggle("Open pop", p.openPop, "A pop when the panel opens") { p.openPop.toggle() }
                toggle("Gesture pop", p.gesturePop, "A pop when a hand gesture lands") { p.gesturePop.toggle() }
            }
        }
    }
}

/// `Ollie --customize-sheet out.png`: the open notch panel on its usual page and on the Customize page, in the
/// current theme and Mono, side by side, for checking the layout. Nothing is changed.
enum CustomizeSheet {
    @MainActor static func render(to path: String) {
        let o = Ollie.shared
        let saved = ThemeStore.shared.theme
        o.items = [ChatItem(kind: .ollie, text: "Done and done.")]
        var shots: [NSImage] = []
        for th in [saved, Theme.all[0]] {
            ThemeStore.shared.theme = th
            for page in [false, true] {
                o.notchOpen = true
                o.customizing = page
                let v = NotchView().environmentObject(o)
                    .frame(width: NotchView.width(open: true), height: NotchView.height(open: true, chat: false))
                    .padding(12).background(Color(white: 0.93))
                let r = ImageRenderer(content: v)
                r.scale = 2
                if let img = r.nsImage { shots.append(img) }
            }
        }
        ThemeStore.shared.theme = saved
        let sheet = HStack(alignment: .top, spacing: 0) {
            ForEach(0..<shots.count, id: \.self) { Image(nsImage: shots[$0]) }
        }
        let r = ImageRenderer(content: sheet)
        guard let cg = r.cgImage else { print("render failed"); return }
        try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        print("wrote \(path)")
    }
}
