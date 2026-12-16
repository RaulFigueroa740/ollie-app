import AVFoundation
import SwiftUI

/// Ollie on the iPhone: talk to Ollie running on your Mac at home, from anywhere (through Tailscale).
/// The Mac side is `Sources/PhoneLink.swift` in this repo.
@main
struct OlliePhoneApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var mac = MacLink()
    @Environment(\.scenePhase) private var phase

    init() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
        try? s.setActive(true)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(mac)
                .preferredColorScheme(.dark)
                .onOpenURL { mac.pair(with: $0) }
        }
        .onChange(of: phase) { _, p in
            if p == .active { mac.resume() } else if p == .background { mac.pause() }
        }
    }
}
