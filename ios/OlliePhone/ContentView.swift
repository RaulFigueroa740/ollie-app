import SwiftUI
import UIKit

/// One plain screen: the chat with Ollie, what it's doing now, and the talk button.
/// Hold the button and talk, let go to send. A quick tap starts listening hands-free; tap again to send.
struct ContentView: View {
    @EnvironmentObject var mac: MacLink
    @StateObject private var rec = Recorder()
    @State private var showSettings = false
    @State private var showControls = false
    @State private var typing = false
    @State private var draft = ""
    @State private var downAt: Date?
    @State private var latched = false
    @State private var wantStart = false
    @State private var micProblem: String?
    @FocusState private var draftFocused: Bool
    @StateObject private var screens = ScreenFeeds()
    @AppStorage("showScreen") private var showScreen = true
    /// In-bed mode (Bed.swift): the phone as Ollie's Fn key. Kept, so the app opens back into it.
    @AppStorage("inBed") private var inBed = false
    /// Which of the Mac's displays to watch (its id; 0 = the main one; -1 = All, side by side). Kept when that
    /// monitor is unplugged, so plugging it back in goes back to it.
    @AppStorage("screenDisplay") private var chosenDisplay = 0
    @Environment(\.verticalSizeClass) private var vSize
    @State private var captionShown = false
    @State private var captionToken = 0
    @ObservedObject private var themes = ThemeStore.shared
    private var th: Theme { themes.theme }

    /// The phone is sideways: the Mac's screen fills it, with the talk controls on top.
    private var landscape: Bool { vSize == .compact }

    var body: some View {
        Group {
            if !mac.paired { PairingView() }
            else if landscape && showScreen { stage }
            else { main }
        }
        .background(ThemedBackground(theme: th, particles: !(landscape && showScreen)))
        .tint(th.accentColor)
        .sheet(isPresented: $showSettings) { SettingsView().environmentObject(mac).tint(th.accentColor) }
        .fullScreenCover(isPresented: Binding(get: { inBed && mac.paired }, set: { inBed = $0 })) {
            BedView(speaker: mac.speaker) { inBed = false }
                .environmentObject(mac)
                .preferredColorScheme(.dark)
        }
        .onChange(of: inBed) { _, on in if on { screens.stopAll() } else { updateFeed() } }
        .sheet(isPresented: $showControls) {
            MacControlsView().environmentObject(mac)
                .presentationDetents([.height(220)])
                .presentationDragIndicator(.visible)
        }
        .onAppear(perform: updateFeed)
        .onChange(of: landscape) { _, _ in
            // Turned mid-hold: the orb that was held is gone, so keep listening hands-free (tap the orb to send).
            if downAt != nil {
                downAt = nil
                if rec.recording || wantStart { latched = true }
            }
            draftFocused = false
        }
        .onChange(of: mac.lines.count) { _, _ in showCaption() }
        .onChange(of: showScreen) { _, _ in updateFeed() }
        .onChange(of: mac.paired) { _, _ in updateFeed() }
        .onChange(of: mac.online) { _, on in if on, showScreen { updateFeed() } }
        .onChange(of: mac.displays) { _, _ in updateFeed() }
        .onChange(of: chosenDisplay) { _, _ in updateFeed() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in screens.stopAll() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in updateFeed() }
    }

    private func updateFeed() {
        if mac.paired, showScreen, !inBed {   // no live screen behind the in-bed screen
            let px = Int(max(UIScreen.main.bounds.width, UIScreen.main.bounds.height) * UIScreen.main.scale)
            var want: [Int: URLRequest] = [:]
            if showingAll {
                // Smaller pictures each, so all of them together cost about what one big one does.
                let w = min(1200, max(640, px / mac.displays.count))
                for d in mac.displays { want[d.id] = mac.screenRequest(width: w, fps: 6, display: d.id) }
            } else {
                want[shownDisplay?.id ?? 0] = mac.screenRequest(width: min(1600, max(900, px)), display: shownDisplay?.id)
            }
            screens.run(want)
        } else {
            screens.stopAll()
        }
    }

    // MARK: which display

    /// The display being shown: the chosen one if it's connected, else the main one (nil = the Mac didn't list any).
    private var shownDisplay: MacLink.Display? {
        mac.displays.first { $0.id == chosenDisplay } ?? mac.displays.first { $0.main } ?? mac.displays.first
    }

    private var manyDisplays: Bool { mac.displays.count > 1 }
    /// Every display side by side (only when there's more than one).
    private var showingAll: Bool { manyDisplays && chosenDisplay == -1 }
    private var feed: ScreenFeed { screens.feed(shownDisplay?.id ?? 0) }

    /// A swipe: +1 = the display to the right, -1 = to the left (they're listed left to right); `wrap` for the chip.
    private func stepDisplay(_ dir: Int, wrap: Bool = false) {
        // The chip cycles All → each display → All; swipes go display to display.
        let ids = (wrap ? [-1] : []) + mac.displays.map(\.id)
        guard mac.displays.count > 1 else { return }
        let cur = showingAll ? -1 : (shownDisplay?.id ?? 0)
        var j: Int
        if let i = ids.firstIndex(of: cur) { j = i + dir } else { j = dir > 0 ? 0 : ids.count - 1 }
        if wrap { j = (j + ids.count) % ids.count }
        guard ids.indices.contains(j) else {
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred(intensity: 0.5)
            return
        }
        UISelectionFeedbackGenerator().selectionChanged()
        chosenDisplay = ids[j]
    }

    private var displayPicker: some View {
        Picker("Display", selection: Binding(get: { showingAll ? -1 : (shownDisplay?.id ?? 0) }, set: { chosenDisplay = $0 })) {
            Text("All").tag(-1)
            ForEach(mac.displays) { d in Text(d.name).tag(d.id) }
        }
        .pickerStyle(.segmented)
        .controlSize(.small)
        .accessibilityLabel("Which Mac display to watch")
    }

    private var main: some View {
        VStack(spacing: 0) {
            header
            if showScreen {
                Group {
                    if showingAll {
                        // As tall as the side-by-side pictures need, no empty band above and below.
                        AllScreensView(displays: mac.displays, feeds: screens) { chosenDisplay = $0 }
                            .aspectRatio(mac.displays.reduce(0) { $0 + $1.aspect } * 0.98, contentMode: .fit)
                    } else {
                        ScreenPanel(feed: feed, onTap: { Orientation.go(landscape: true) },
                                    onSwipe: manyDisplays ? { stepDisplay($0) } : nil)
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 6)
                if manyDisplays {
                    displayPicker.padding(.horizontal, 12).padding(.bottom, 6)
                }
            }
            chat
            footer
        }
    }

    // MARK: top

    private var header: some View {
        HStack(spacing: 8) {
            Circle().fill(mac.online ? Color.green : Color.gray).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text("Ollie").font(.headline)
                Text(mac.online ? "on \(mac.macName)" : "connecting to \(mac.macName)…")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Menu {
                ThemeChoices()
            } label: {
                Image(systemName: th.symbol)
                    .font(.system(size: 17)).foregroundStyle(th.accentColor)
                    .frame(width: 38, height: 38)
                    .themedSurface(th, in: Circle(), fill: .clear)
            }
            .accessibilityLabel("Look: \(th.name)")
            Button { inBed = true } label: {
                Image(systemName: "bed.double")
                    .font(.system(size: 16)).foregroundStyle(.secondary)
                    .frame(width: 38, height: 38)
                    .themedSurface(th, in: Circle(), fill: .clear)
            }
            .accessibilityLabel("In bed: hold to talk, like Fn")
            Button { showControls = true } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 17)).foregroundStyle(.secondary)
                    .frame(width: 38, height: 38)
                    .themedSurface(th, in: Circle(), fill: .clear)
            }
            .accessibilityLabel("Mac volume and brightness")
            Button { showScreen.toggle() } label: {
                Image(systemName: "display")
                    .font(.system(size: 17)).foregroundStyle(showScreen ? Color.primary : Color.secondary)
                    .frame(width: 38, height: 38)
                    .themedSurface(th, in: Circle(), fill: .clear)
            }
            .accessibilityLabel(showScreen ? "Hide your Mac's screen" : "Show your Mac's screen")
            Button { showSettings = true } label: {
                Image(systemName: "gearshape").font(.system(size: 17)).foregroundStyle(.secondary)
                    .frame(width: 38, height: 38)
                    .themedSurface(th, in: Circle(), fill: .clear)
            }
            .accessibilityLabel("Settings")
        }
        .padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 6)
    }

    // MARK: landscape

    /// Sideways: the Mac's screen as big as it goes (pinch to zoom), the orb and stop on the right,
    /// what you're saying / what Ollie's doing / Ollie's latest reply as a caption at the bottom.
    private var stage: some View {
        ZStack {
            if showingAll {
                ScreenFullView(feed: feed, closeIcon: "rectangle.portrait.rotate", displayName: "All screens",
                               onNext: { stepDisplay(1, wrap: true) },
                               all: AnyView(AllScreensView(displays: mac.displays, feeds: screens) { chosenDisplay = $0 }
                                   .padding(.leading, 60).padding(.trailing, 96).padding(.vertical, 50))) { Orientation.go(landscape: false) }
            } else {
                ScreenFullView(feed: feed, closeIcon: "rectangle.portrait.rotate",
                               displayName: manyDisplays ? shownDisplay?.name : nil,
                               onSwipe: manyDisplays ? { stepDisplay($0) } : nil,
                               onNext: manyDisplays ? { stepDisplay(1, wrap: true) } : nil) { Orientation.go(landscape: false) }
            }
            HStack(alignment: .bottom, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    Spacer()
                    if let c = caption {
                        Text(c.text)
                            .font(.subheadline)
                            .foregroundStyle(c.color)
                            .lineLimit(3)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .themedSurface(th, in: RoundedRectangle(cornerRadius: 10), fill: Color.black.opacity(0.78))
                            .frame(maxWidth: 520, alignment: .leading)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                    if typing {
                        HStack(spacing: 8) {
                            TextField("Type to Ollie", text: $draft)
                                .focused($draftFocused)
                                .submitLabel(.send)
                                .onSubmit(sendDraft)
                                .padding(10)
                                .themedSurface(th, in: RoundedRectangle(cornerRadius: 10), fill: Color(white: 0.12))
                            Button(action: sendDraft) { Image(systemName: "arrow.up.circle.fill").font(.system(size: 30)) }
                                .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                        .frame(maxWidth: 520)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(spacing: 6) {
                    Spacer()
                    Button {
                        typing.toggle()
                        draftFocused = typing
                    } label: {
                        Image(systemName: typing ? "keyboard.chevron.compact.down" : "keyboard")
                            .font(.system(size: 16)).frame(width: 40, height: 40)
                            .themedSurface(th, in: Circle(), fill: Color.black.opacity(0.6))
                            .overlay(Circle().stroke(Color(white: 0.4)).opacity(th.glass ? 0 : 1))
                    }
                    .foregroundStyle(.white)
                    .accessibilityLabel(typing ? "Hide keyboard" : "Type instead")
                    Button { showControls = true } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 16)).frame(width: 40, height: 40)
                            .themedSurface(th, in: Circle(), fill: Color.black.opacity(0.6))
                            .overlay(Circle().stroke(Color(white: 0.4)).opacity(th.glass ? 0 : 1))
                    }
                    .foregroundStyle(.white)
                    .accessibilityLabel("Mac volume and brightness")
                    if mac.busy || mac.speaker.speaking {
                        Button { mac.stop() } label: {
                            Image(systemName: "stop.fill").font(.system(size: 15)).frame(width: 40, height: 40)
                                .themedSurface(th, in: Circle(), fill: Color.black.opacity(0.6))
                                .overlay(Circle().stroke(Color(white: 0.4)).opacity(th.glass ? 0 : 1))
                        }
                        .foregroundStyle(.white)
                        .accessibilityLabel("Stop")
                    }
                    talkButton(size: 54)
                }
            }
            .padding(.horizontal, 10).padding(.bottom, 6)
            .animation(.easeOut(duration: 0.2), value: caption?.text)
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
    }

    /// The caption under the screen: live words while you talk, the current step while Ollie works,
    /// else what was last said for a little while.
    private var caption: (text: String, color: Color)? {
        if let s = status { return (s, rec.recording ? .white : (mac.problem != nil || micProblem != nil ? .orange : Color(white: 0.75))) }
        guard captionShown, let l = mac.lines.last(where: { $0.kind == "ollie" || $0.kind == "you" }) else { return nil }
        return (l.kind == "you" ? "You: \(l.text)" : l.text, l.kind == "you" ? Color(white: 0.75) : .white)
    }

    private func showCaption() {
        captionShown = true
        captionToken += 1
        let t = captionToken
        let words = mac.lines.last?.text.split(separator: " ").count ?? 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 6 + Double(words) / 3) {
            if t == captionToken { withAnimation { captionShown = false } }
        }
    }

    // MARK: chat

    private var chat: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if mac.lines.isEmpty {
                        Text("Hold the button and tell Ollie what to do on your Mac.")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity).padding(.top, 40)
                    }
                    ForEach(mac.lines) { LineView(line: $0, theme: th) }
                    ForEach(mac.questions) { q in
                        QuestionCard(question: q, accent: th.accentColor) { mac.answer(q, $0) }
                    }
                    if let p = mac.pending {
                        LineView(line: .init(id: "pending", seq: 0, kind: "you", text: p, icon: ""), theme: th).opacity(0.5)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: mac.lines.count) { _, _ in withAnimation { proxy.scrollTo("end") } }
            .onChange(of: mac.questions.count) { _, _ in withAnimation { proxy.scrollTo("end") } }
            .onChange(of: mac.pending) { _, _ in withAnimation { proxy.scrollTo("end") } }
            .onAppear { proxy.scrollTo("end") }
        }
    }

    // MARK: bottom

    private var status: String? {
        if let m = micProblem { return m }
        if rec.recording { return rec.live.isEmpty ? (latched ? "Listening… tap to send" : "Listening…") : rec.live }
        if let p = mac.problem { return p }
        if mac.busy { return mac.step.isEmpty ? "Working…" : mac.step }
        switch mac.state {
        case "thinking": return "Thinking…"
        case "working": return "Working…"
        default: return nil
        }
    }

    private var footer: some View {
        VStack(spacing: 12) {
            if let s = status {
                Text(s)
                    .font(.subheadline)
                    .foregroundStyle(rec.recording ? Color.primary : (mac.problem != nil || micProblem != nil ? Color.orange : Color.secondary))
                    .multilineTextAlignment(.center).lineLimit(3)
                    .padding(.horizontal, 24)
            }
            if typing {
                HStack(spacing: 8) {
                    TextField("Type to Ollie", text: $draft, axis: .vertical)
                        .lineLimit(1...4)
                        .focused($draftFocused)
                        .submitLabel(.send)
                        .onSubmit(sendDraft)
                        .padding(10)
                        .themedSurface(th, in: RoundedRectangle(cornerRadius: 10), fill: Color(white: 0.12))
                    Button(action: sendDraft) { Image(systemName: "arrow.up.circle.fill").font(.system(size: 30)) }
                        .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(.horizontal, 16)
            }
            HStack {
                Button {
                    typing.toggle()
                    draftFocused = typing
                } label: {
                    Image(systemName: typing ? "keyboard.chevron.compact.down" : "keyboard")
                        .font(.system(size: 20)).frame(width: 52, height: 52)
                        .themedSurface(th, in: Circle(), fill: .clear)
                }
                .foregroundStyle(.secondary)
                .accessibilityLabel(typing ? "Hide keyboard" : "Type instead")
                Spacer()
                talkButton
                Spacer()
                Button { mac.stop() } label: {
                    Image(systemName: "stop.fill").font(.system(size: 18)).frame(width: 52, height: 52)
                        .themedSurface(th, in: Circle(), fill: .clear)
                        .overlay(Circle().stroke(Color(white: 0.35)).opacity(th.glass ? 0 : 1))
                }
                .foregroundStyle(.primary)
                .opacity(mac.busy || mac.speaker.speaking ? 1 : 0)
                .disabled(!(mac.busy || mac.speaker.speaking))
                .accessibilityLabel("Stop")
            }
            .padding(.horizontal, 28)
        }
        .padding(.bottom, 14).padding(.top, 6)
    }

    /// What the orb shows: listening while you talk, else what Ollie is doing.
    private var orbState: String {
        if rec.recording { return "listening" }
        if mac.speaker.speaking { return "speaking" }
        if mac.busy || mac.state == "working" { return "working" }
        if mac.state == "thinking" || mac.pending != nil { return "thinking" }
        if mac.problem != nil && !mac.online { return "error" }
        return "idle"
    }

    private var talkButton: some View { talkButton(size: 80) }

    /// The theme's orb colors; a Mac theme this phone doesn't know yet uses the colors the Mac sent.
    private var orbPalette: [Color] {
        if themes.following, Theme.named(themes.macTheme) == nil, let p = mac.theme[orbState] { return p }
        return th.palette(orbState)
    }

    private func talkButton(size: CGFloat) -> some View {
        OrbView(state: orbState, level: CGFloat(rec.level), palette: orbPalette, size: size)
            .overlay { if th.hat { SantaHat(size: size) } }
            .frame(width: size * 1.3, height: size * 1.3)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in if downAt == nil { pressDown() } }
                    .onEnded { _ in pressUp() }
            )
            .accessibilityLabel(rec.recording ? "Send" : "Hold to talk to Ollie")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { rec.recording ? finish() : startListening(latch: true) }
    }

    private func pressDown() {
        downAt = Date()
        if latched { return }   // the tap that sends: done on release
        startListening(latch: false)
    }

    private func pressUp() {
        let held = Date().timeIntervalSince(downAt ?? Date())
        downAt = nil
        if latched { latched = false; finish(); return }
        guard wantStart || rec.recording else { return }
        if held < 0.3 { latched = true; return }   // a quick tap = hands-free until the next tap
        if rec.recording { finish() } else { wantStart = false }   // let go before the mic was even on
    }

    private func startListening(latch: Bool) {
        micProblem = nil
        mac.speaker.stop()
        wantStart = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Task {
            let (granted, asked) = await rec.permissions()
            guard granted else {
                micProblem = "Ollie needs the microphone: Settings → Ollie → Microphone."
                wantStart = false; latched = false
                return
            }
            // The press that brought up the permission prompt doesn't record; the next one does.
            guard !asked, wantStart else { wantStart = false; latched = false; return }
            wantStart = false
            do {
                try rec.start()
                if latch { latched = true }
            } catch {
                micProblem = error.localizedDescription
                latched = false
            }
        }
    }

    private func finish() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Task {
            let (wav, text) = await rec.stop()
            // Under a quarter second of audio and nothing heard: a slip, not a request.
            if text.isEmpty && wav.count < 44 + Int(Recorder.rate * 0.25) * 2 { return }
            await mac.ask(wav: wav, heard: text)
        }
    }

    private func sendDraft() {
        let t = draft
        draft = ""
        if landscape { typing = false; draftFocused = false }   // the keyboard would cover the screen and the answer
        Task { await mac.ask(typed: t) }
    }
}

/// A chat line: yours on the right, Ollie's on the left, steps and notes small and gray.
struct LineView: View {
    let line: MacLink.Line
    var theme: Theme = ThemeStore.shared.theme

    var body: some View {
        switch line.kind {
        case "you":
            HStack {
                Spacer(minLength: 50)
                Text(line.text)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .themedSurface(theme, in: RoundedRectangle(cornerRadius: 14),
                                   fill: theme.id == "aurora" ? Color(white: 0.2) : theme.accentColor.opacity(0.24))
            }
        case "ollie":
            Text(line.text).frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 40)
        default:
            HStack(spacing: 6) {
                if !line.icon.isEmpty, UIImage(systemName: line.icon) != nil {
                    Image(systemName: line.icon).font(.caption)
                }
                Text(line.text).font(.caption)
            }
            .foregroundStyle(.secondary)
        }
    }
}

/// Before pairing: how to.
struct PairingView: View {
    @EnvironmentObject var mac: MacLink
    @State private var showManual = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Spacer()
            Text("Talk to Ollie from anywhere").font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 10) {
                Text("1. Install Tailscale on your Mac and on this iPhone, signed in to the same account.")
                Text("2. On the Mac: Ollie menu → iPhone App → Pair iPhone…")
                Text("3. Point this iPhone's Camera at the code and tap the link.")
            }
            .foregroundStyle(.secondary)
            if let p = mac.problem { Text(p).foregroundStyle(.orange).font(.subheadline) }
            Button("Paste Pairing Link") {
                if let s = UIPasteboard.general.string, let u = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    mac.pair(with: u)
                }
            }
            .buttonStyle(.bordered)
            Button("Enter it by hand") { showManual = true }.font(.subheadline)
            Spacer()
        }
        .padding(28)
        .sheet(isPresented: $showManual) { SettingsView().environmentObject(mac) }
    }
}

/// The Mac's address and key, and the voice options.
struct SettingsView: View {
    @EnvironmentObject var mac: MacLink
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var port = ""
    @State private var key = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Tailscale address (100.x.x.x)", text: $host)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Port", text: $port).keyboardType(.numberPad)
                    SecureField(mac.paired ? "Key (leave empty to keep)" : "Key", text: $key)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: {
                    Text(mac.paired ? "Your Mac: \(mac.macName)" : "Your Mac")
                } footer: {
                    Text("Scanning the pairing code on your Mac fills these in.")
                }
                if mac.paired {
                    Section {
                        NavigationLink {
                            MacSettingsView().environmentObject(mac)
                        } label: {
                            Label("Model, theme and settings", systemImage: "slider.horizontal.3")
                        }
                    } header: {
                        Text("Ollie on \(mac.macName)")
                    } footer: {
                        Text("Change Ollie's model and effort, its theme on the Mac, its voice, cursor and personality.")
                    }
                }
                Section {
                    ThemeChoices().pickerStyle(.navigationLink)
                } header: {
                    Text("Look")
                } footer: {
                    Text("This phone's look. Same as Mac follows the theme your Mac has on.")
                }
                Section {
                    Toggle("Speak Ollie's replies", isOn: $mac.speakReplies)
                    Toggle("In Ollie's own voice", isOn: $mac.ollieVoice).disabled(!mac.speakReplies)
                }
                if mac.paired {
                    Section {
                        Button("Unpair", role: .destructive) { mac.unpair(); dismiss() }
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let k = key.isEmpty ? nil : key
                        if !host.isEmpty, let k { mac.set(host: host, port: Int(port) ?? 8181, key: k) }
                        else if !host.isEmpty, mac.paired, k == nil { mac.set(host: host, port: Int(port) ?? 8181, key: mac.currentKey) }
                        dismiss()
                    }
                    .disabled(host.isEmpty || (!mac.paired && key.count < 40))
                }
            }
            .onAppear {
                host = mac.host
                port = "\(mac.port)"
            }
        }
    }
}
