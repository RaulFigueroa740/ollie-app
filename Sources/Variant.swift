import Foundation

// Which app this build is. The same sources build two apps that install side by side:
//   Ollie        (./build.sh)        brain = Claude Code (`claude -p`), data in ~/Library/Application Support/Ollie
//   Ollie Local  (./build_local.sh)  brain = a local model through Ollama, data in .../Application Support/Ollie Local
// build_local.sh compiles with `-D OLLIE_LOCAL`. Everything here keeps the main app exactly as it was.
enum Variant {
    #if OLLIE_LOCAL
    static let isLocal = true
    /// App and folder name.
    static let name = "Ollie Local"
    /// The screen server (cards, drawings, /ask, /say…). Different from Ollie's 8180 so both can run.
    static let port: UInt16 = 8190
    /// Cua Driver session label (its agent cursor). Cua allows one connection per label.
    static let cuaSession = "Ollie Local"
    #else
    static let isLocal = false
    static let name = "Ollie"
    static let port: UInt16 = 8180
    static let cuaSession = "Ollie"
    #endif

    static let support = NSHomeDirectory() + "/Library/Application Support"
    /// This app's own data: memory.md, history.jsonl, gestures.json, boxes/.
    static let dataDir = support + "/" + name
    /// ~/Library/Logs/<name>.log
    static let logFile = NSHomeDirectory() + "/Library/Logs/\(name).log"

    /// Big shared engines (whisper/, kokoro/, avatar/). Ollie Local reuses the ones Ollie already installed
    /// (gigabytes of models), and only falls back to its own folder when Ollie has none.
    static func engineDir(_ sub: String) -> String {
        let own = dataDir + "/" + sub
        guard isLocal else { return own }
        let fm = FileManager.default
        if fm.fileExists(atPath: own) { return own }
        let ollie = support + "/Ollie/" + sub
        return fm.fileExists(atPath: ollie) ? ollie : own
    }
}

#if !OLLIE_LOCAL
/// The brain Ollie talks to. Ollie Local swaps in `LocalBridge` (Sources/LocalBrain.swift).
typealias Brain = AgentBridge
#endif
