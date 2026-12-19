import SwiftUI
import UIKit

/// In bed: the phone is Ollie's Fn key. A dark screen with one big orb: hold it and talk, let go to send, and Ollie
/// answers out loud on the Mac's speakers (the phone stays quiet). It works like holding Fn on the Mac (`Ollie.remoteTalkBegin` / `remoteTalk` there):
///  - pressing hushes Ollie at once, on the Mac and here;
///  - talking while Ollie works goes into the running task (a fix, "also …"), it doesn't start over;
///  - "stop" stops it the moment you let go, and so does a quick tap while it works;
///  - a quick tap while it's idle does nothing (it says to hold).
/// The brain is told the ask came from bed (persona IN BED: you can't see the Mac's screen).
struct BedView: View {
    @EnvironmentObject var mac: MacLink
    @StateObject private var rec = Recorder()
    @ObservedObject private var themes = ThemeStore.shared
    /// `mac.speaker`, watched here so the orb and the screen-lock follow Ollie's voice.
    @ObservedObject var speaker: Speaker
    var onClose: () -> Void

    @State private var downAt: Date?
    @State private var wantStart = false
    @State private var note: String?
    @State private var noteToken = 0

    private var th: Theme { themes.theme }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 15, weight: .semibold))
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(Color(white: 0.1)))
                }
                .foregroundStyle(Color(white: 0.55))
                .accessibilityLabel("Leave in-bed mode")
                Circle().fill(mac.online ? Color.green.opacity(0.7) : Color.gray).frame(width: 7, height: 7)
                Text(mac.online ? mac.macName : "connecting to \(mac.macName)…")
                    .font(.footnote).foregroundStyle(Color(white: 0.45)).lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 16).padding(.top, 8)

            Spacer()
            orb
            Spacer().frame(height: 36)
            Text(caption.text)
                .font(.title3)
                .foregroundStyle(caption.color)
                .multilineTextAlignment(.center)
                .lineLimit(6)
                .frame(maxWidth: 340, minHeight: 120, alignment: .top)
                .padding(.horizontal, 24)
                .animation(.easeOut(duration: 0.2), value: caption.text)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden()
        .onAppear { mac.inBed = true; mac.resume(); keepAwake() }
        .onDisappear { mac.inBed = false; UIApplication.shared.isIdleTimerDisabled = false; rec.cancel() }
        .onChange(of: busy) { _, _ in keepAwake() }
    }

    // MARK: the orb

    /// Ollie is doing something you're waiting on (the phone shouldn't lock in the middle of it).
    private var busy: Bool {
        rec.recording || wantStart || mac.busy || speaker.speaking || mac.pending != nil
            || mac.state == "thinking" || mac.state == "working" || mac.state == "speaking"
    }

    /// The screen stays on while you wait for an answer, then locks as usual.
    private func keepAwake() { UIApplication.shared.isIdleTimerDisabled = busy }

    private var orbState: String {
        if rec.recording { return "listening" }
        if speaker.speaking || mac.state == "speaking" { return "speaking" }
        if mac.busy || mac.state == "working" { return "working" }
        if mac.state == "thinking" || mac.pending != nil { return "thinking" }
        if mac.problem != nil && !mac.online { return "error" }
        return "idle"
    }

    private var orb: some View {
        let size: CGFloat = 170
        let palette: [Color] = {
            if themes.following, Theme.named(themes.macTheme) == nil, let p = mac.theme[orbState] { return p }
            return th.palette(orbState)
        }()
        return OrbView(state: orbState, level: CGFloat(rec.level), palette: palette, size: size)
            .opacity(orbState == "idle" ? 0.7 : 1)
            .frame(width: size * 1.5, height: size * 1.5)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in if downAt == nil { pressDown() } }
                    .onEnded { _ in pressUp() }
            )
            .accessibilityLabel(rec.recording ? "Send" : "Hold to talk to Ollie on your Mac")
            .accessibilityAddTraits(.isButton)
    }

    // MARK: what it says under the orb

    private var caption: (text: String, color: Color) {
        if rec.recording { return (rec.live.isEmpty ? "Listening…" : rec.live, .white) }
        if let n = note { return (n, Color(white: 0.6)) }
        if let p = mac.problem { return (p, .orange) }
        if let p = mac.pending { return ("“\(p)”", Color(white: 0.5)) }
        if mac.busy { return (mac.step.isEmpty ? "Working…" : mac.step, Color(white: 0.5)) }
        if mac.state == "thinking" { return ("Thinking…", Color(white: 0.5)) }
        if let l = mac.lines.last, l.kind == "ollie" { return (l.text, Color(white: 0.8)) }
        return ("Hold the orb and talk.", Color(white: 0.4))
    }

    private func say(_ text: String) {
        note = text
        noteToken += 1
        let t = noteToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { if t == noteToken { note = nil } }
    }

    // MARK: Fn down / Fn up

    private func pressDown() {
        downAt = Date()
        note = nil
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        mac.talkDown()   // Ollie hushes now, on the Mac and here
        wantStart = true
        Task {
            let (granted, asked) = await rec.permissions()
            guard granted else {
                wantStart = false
                say("Ollie needs the microphone: Settings → Ollie → Microphone.")
                return
            }
            // The press that brought up the permission prompt doesn't record; the next one does.
            guard !asked, wantStart else { wantStart = false; return }
            wantStart = false
            do { try rec.start() } catch { say(error.localizedDescription) }
        }
    }

    private func pressUp() {
        let held = Date().timeIntervalSince(downAt ?? Date())
        downAt = nil
        wantStart = false
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Task {
            // Always tell the Mac the button came up, even for a tap: a tap over a running task stops it (as Fn does).
            let (wav, text) = rec.recording ? await rec.stop() : (Data(), "")
            let did = await mac.talkUp(wav: wav.count > 44 ? wav : nil, heard: text)
            switch did {
            case "stopped": say("Stopped.")
            case "nothing": say(held < 0.3 ? "Hold the orb while you talk." : "Didn't catch that. Try again?")
            default: break
            }
            keepAwake()
        }
    }
}
