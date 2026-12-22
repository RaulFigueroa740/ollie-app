import AppKit
import ApplicationServices

/// Whisper mode: Ollie only voice types. Hold the talk key, talk, let go, and Whisper's text is pasted where the
/// keyboard is (the focused field of whatever app is in front). No brain, no reply, no heard-you tick.
/// On/off: say "whisper mode" / "whisper mode off", menu → Whisper Mode, or `GET /whisper?on=1|0` on 127.0.0.1:8180.
/// While on, everything said is typed except the off phrases. Saved as `ollie.whisperMode`.
final class WhisperMode: ObservableObject {
    static let shared = WhisperMode()

    @Published private(set) var isOn = UserDefaults.standard.bool(forKey: "ollie.whisperMode")

    func set(_ on: Bool) {
        guard on != isOn else { return }
        isOn = on
        UserDefaults.standard.set(on, forKey: "ollie.whisperMode")
        olog("whisper mode \(on ? "on" : "off")")
        if on {
            let note = Whisper.shared.enabled ? "" : " (Whisper Transcription is off in the menu, so Apple's recognizer types)"
            Ollie.shared.announce("Whisper mode. I'll just type what you say.",
                                  chat: "Whisper mode: hold \(TalkKey.current.name), talk, let go and it's typed where your cursor is\(note). Say “whisper mode off” to stop")
        } else {
            Ollie.shared.announce("Whisper mode off.")
        }
    }

    /// Called first in `Ollie.command`. True when the words were taken (a mode switch, or typed while on).
    func handle(_ text: String, norm: String) -> Bool {
        if let on = Self.said(norm), on || isOn { set(on); return true }   // "ollie mode" stays Claude mode's when off
        guard isOn else { return false }
        type(text)
        return true
    }

    /// "whisper mode", "turn on whisper mode" → true; "whisper mode off", "exit whisper mode" → false; else nil.
    static func said(_ norm: String) -> Bool? {
        var w = norm.replacingOccurrences(of: "-", with: " ")
        w = w.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
        if ["ollie mode", "back to ollie", "normal mode"].contains(w) { return false }
        for f in ["ollie ", "hey ollie ", "hey "] where w.hasPrefix(f) { w = String(w.dropFirst(f.count)); break }
        w = w.replacingOccurrences(of: "wisper", with: "whisper").replacingOccurrences(of: "whispers mode", with: "whisper mode")
            .replacingOccurrences(of: "voice typing mode", with: "whisper mode").replacingOccurrences(of: "dictation mode", with: "whisper mode")
        for f in ["turn on ", "start ", "go to ", "go into ", "enter ", "switch to ", "put on ", "use "] where w.hasPrefix(f) { w = String(w.dropFirst(f.count)); break }
        for f in [" please", " now"] where w.hasSuffix(f) { w = String(w.dropLast(f.count)) }
        if ["whisper mode", "whisper mode on"].contains(w) { return true }
        if ["whisper mode off", "exit whisper mode", "leave whisper mode", "stop whisper mode", "end whisper mode",
            "turn off whisper mode", "quit whisper mode", "no more whisper mode", "done with whisper mode",
            "get out of whisper mode"].contains(w) { return false }
        return nil
    }

    /// Pastes the words at the insertion point, with a space before them (and a small first letter) when they
    /// continue text that's already there. The clipboard is put back after.
    func type(_ raw: String) {
        var text = raw.trimmed
        guard !text.isEmpty else { return }
        if let before = Self.charBeforeCursor() {
            if !before.isWhitespace { text = " " + text }
            // Mid-sentence: "Hello there," + "How are you" → "Hello there, how are you" (not "I", not "NASA").
            if ![".", "!", "?", "\n"].contains(before), let first = text.trimmed.split(separator: " ").first,
               first.count > 1, first.dropFirst().allSatisfy({ !$0.isUppercase }) {
                let i = text.firstIndex(where: { !$0.isWhitespace })!
                text.replaceSubrange(i...i, with: String(text[i]).lowercased())
            }
        }
        olog("whisper mode: typing \(text.count) chars into \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
        Ollie.shared.lastTyped = text.trimmed
        DispatchQueue.global(qos: .userInitiated).async { Self.paste(text) }
    }

    /// The character right before the cursor in the focused text field, nil if unknown or the field is empty there.
    private static func charBeforeCursor() -> Character? {
        let sys = AXUIElementCreateSystemWide()
        var f: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &f) == .success,
              let el = f, CFGetTypeID(el) == AXUIElementGetTypeID() else { return nil }
        let e = el as! AXUIElement
        var v: CFTypeRef?, r: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &v) == .success, let s = v as? String,
              AXUIElementCopyAttributeValue(e, kAXSelectedTextRangeAttribute as CFString, &r) == .success, let rv = r,
              CFGetTypeID(rv) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rv as! AXValue, .cfRange, &range), range.location > 0 else { return nil }
        let u = Array(s.utf16)
        guard range.location <= u.count else { return nil }
        return String(utf16CodeUnits: [u[range.location - 1]], count: 1).first
    }

    private static func paste(_ text: String) {
        let saved: [[NSPasteboard.PasteboardType: Data]] = onMain {
            let pb = NSPasteboard.general
            let items = (pb.pasteboardItems ?? []).map { item -> [NSPasteboard.PasteboardType: Data] in
                var d: [NSPasteboard.PasteboardType: Data] = [:]
                for t in item.types { if let v = item.data(forType: t) { d[t] = v } }
                return d
            }
            pb.clearContents()
            pb.setString(text, forType: .string)
            return items
        }
        Wow.typing(seconds: 0.5)   // your words come out of the light at the cursor
        usleep(60_000)
        _ = RealInput.combo("cmd+v")
        usleep(400_000)
        onMain {
            let pb = NSPasteboard.general
            pb.clearContents()
            let items = saved.filter { !$0.isEmpty }.map { d -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (t, v) in d { item.setData(v, forType: t) }
                return item
            }
            if !items.isEmpty { pb.writeObjects(items) }
        }
    }
}
