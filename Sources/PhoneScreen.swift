import AppKit
import CoreImage
import Network
import ScreenCaptureKit

/// Your Mac's screens, live in the iPhone app (`GET /phone/screen` on PhoneLink's port, same key and Tailscale lock).
///
/// Every connected display can be watched (`?display=<id>`, ids from `PhoneScreen.displays()`, which the phone gets in
/// each `/phone/events` reply as `displays`); no id, or one that's gone, = the main display. The reply's
/// `X-Ollie-Display` header says which one it is. One ScreenCaptureKit stream per watched display (cursor, Ollie's
/// notch and Cua's agent cursor included, so you watch Ollie work) at up to `fps`, scaled to `width` px.
/// ScreenCaptureKit only hands over a frame when something changed, so a still screen sends nothing. Each frame is
/// JPEG-encoded and written to that display's viewers as a 4-byte big-endian length + the JPEG bytes, on one long HTTP
/// response (a 0 length = an error message). A viewer whose last frame hasn't gone out yet skips frames (a slow phone
/// connection gets fewer frames, never a growing backlog). While a Wow Factor effect plays there are twice as many
/// (`lively`): at 8 a second, half a second of motion is four pictures. A new viewer gets the last frame at once. A display's stream
/// stops when its last viewer leaves, and each viewing ends after 30 minutes (the phone reconnects).
/// Monitors plugged in or out: the display list changes (PhoneLink tells the phones), viewers of a display that's gone
/// are hung up (their reconnect lands on the main display), and a display whose size changed restarts at the new size.
/// Needs **Screen Recording** for Ollie (it already has it for /point and /track).
final class PhoneScreen: NSObject, SCStreamOutput, SCStreamDelegate {
    static let shared = PhoneScreen()

    private final class Viewer {
        let c: NWConnection
        var busy = false
        let since = Date()
        init(_ c: NWConnection) { self.c = c }
    }

    /// One display being watched.
    private final class Feed {
        let display: CGDirectDisplayID
        var viewers: [Viewer] = []
        var stream: SCStream?
        var starting = false
        var width = 1200, fps = 8
        var config: SCStreamConfiguration?, pace = 0    // the frame rate it's at right now
        var size = CGSize.zero          // the display's size in points when the stream started
        var last: Data?
        init(_ d: CGDirectDisplayID) { display = d }
    }

    private let q = DispatchQueue(label: "ollie.phone.screen", qos: .userInitiated)
    private var feeds: [CGDirectDisplayID: Feed] = [:]   // on q
    private let ci = CIContext(options: [.useSoftwareRenderer: false])
    private var watchingDisplays = false

    // MARK: the displays

    /// Every display you can see (mirror copies left out), left to right, as the phone shows them:
    /// `{id, name, builtin, main, width, height}`. Names: the built-in screen is "MacBook" (or "Built-in"), others
    /// their own name ("InnoView"), or "Monitor" when it has none; repeated names get a number.
    static func displays() -> [[String: Any]] {
        var n: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &n) == .success, n > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        guard CGGetActiveDisplayList(n, &ids, &n) == .success else { return [] }
        ids = Array(ids.prefix(Int(n))).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
        ids.sort { a, b in
            let fa = CGDisplayBounds(a), fb = CGDisplayBounds(b)
            return fa.minX != fb.minX ? fa.minX < fb.minX : fa.minY < fb.minY
        }
        var names: [CGDirectDisplayID: String] = [:]
        let readNames = {
            for s in NSScreen.screens {
                if let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value {
                    names[id] = s.localizedName
                }
            }
        }
        if Thread.isMainThread { readNames() }   // NSScreen is main-thread only; elsewhere the names fall back
        let builtinName = Self.builtinName()
        let main = CGMainDisplayID()
        var out: [[String: Any]] = []
        var used: [String: Int] = [:]
        for id in ids {
            let builtin = CGDisplayIsBuiltin(id) != 0
            var name: String
            if builtin { name = builtinName }
            else {
                name = (names[id] ?? "").trimmingCharacters(in: .whitespaces)
                if name.isEmpty { name = "Monitor" }
            }
            used[name, default: 0] += 1
            if used[name]! > 1 { name += " \(used[name]!)" }
            let b = CGDisplayBounds(id)
            out.append(["id": Int(id), "name": name, "builtin": builtin, "main": id == main,
                        "width": Int(b.width), "height": Int(b.height)])
        }
        return out
    }

    /// "iMac" on an iMac, else "MacBook" (a built-in screen on any other Mac is a laptop's).
    private static func builtinName() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "MacBook" }
        var b = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &b, &size, nil, 0)
        return String(cString: b).hasPrefix("iMac") ? "iMac" : "MacBook"
    }

    private static func isActive(_ d: CGDirectDisplayID) -> Bool {
        CGDisplayIsActive(d) != 0 && CGDisplayIsOnline(d) != 0 && CGDisplayMirrorsDisplay(d) == kCGNullDirectDisplay
    }

    /// Displays plugged in or out (or resized): hang up on the gone ones, restart the resized ones, tell the phones.
    /// Called once, from PhoneLink, on the main thread.
    func watchDisplays(onChange: @escaping () -> Void) {
        guard !watchingDisplays else { return }
        watchingDisplays = true
        var pending: DispatchWorkItem?
        _ = NotificationCenter.default.onDisplaysChanged { [weak self] in
            // A plug-in sends several of these within a second; act once it settles.
            pending?.cancel()
            let w = DispatchWorkItem {
                olog("phone screen: displays changed: \(Self.displays().map { "\($0["name"] ?? "?") (\($0["id"] ?? 0))" }.joined(separator: ", "))")
                self?.q.async { self?.displaysChanged() }
                onChange()
            }
            pending = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
        }
    }

    private func displaysChanged() {
        for f in Array(feeds.values) {
            if !Self.isActive(f.display) {
                olog("phone screen: display \(f.display) is gone; hanging up its \(f.viewers.count) viewer(s)")
                for v in f.viewers { v.c.cancel() }
                f.viewers = []
                stopStream(f)
                feeds[f.display] = nil
            } else if f.stream != nil, CGDisplayBounds(f.display).size != f.size {
                restart(f)
            }
        }
    }

    // MARK: viewers

    /// A phone asked to watch. Called on PhoneLink's queue once the key checked out.
    func add(_ c: NWConnection, width w: Int, fps f: Int, display asked: Int?) {
        q.async {
            var d = CGMainDisplayID()
            if let asked, asked > 0, Self.isActive(CGDirectDisplayID(asked)) { d = CGDirectDisplayID(asked) }
            let head = "HTTP/1.1 200 OK\r\nContent-Type: application/x-ollie-frames\r\nCache-Control: no-store\r\n"
                + "X-Ollie-Display: \(d)\r\nConnection: close\r\n\r\n"
            c.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
            let feed = self.feeds[d] ?? Feed(d)
            self.feeds[d] = feed
            let v = Viewer(c)
            feed.viewers.append(v)
            olog("phone screen: viewer joined display \(d)\(asked.map { $0 > 0 && $0 != Int(d) ? " (asked for \($0), gone)" : "" } ?? "")"
                 + " (\(feed.viewers.count) watching it, \(w) px, \(f) fps)")
            self.watchForClose(v)
            if let last = feed.last { self.send(last, to: v, in: feed) }
            let newW = max(320, min(w, 2400)), newF = max(1, min(f, 20))
            if feed.stream == nil || newW != feed.width || newF != feed.fps {
                feed.width = newW; feed.fps = newF
                self.restart(feed)
            }
        }
    }

    /// The phone hung up (the connection's read side ends) or the 30 minutes are up.
    private func watchForClose(_ v: Viewer) {
        v.c.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, done, err in
            guard let self else { return }
            if done || err != nil { self.q.async { self.drop(v) } } else { self.watchForClose(v) }
        }
        v.c.stateUpdateHandler = { [weak self] s in
            switch s {
            case .failed, .cancelled: self?.q.async { self?.drop(v) }
            default: break
            }
        }
    }

    private func drop(_ v: Viewer) {
        guard let f = feeds.values.first(where: { $0.viewers.contains { $0 === v } }) else { return }
        f.viewers.removeAll { $0 === v }
        v.c.cancel()
        olog("phone screen: viewer left display \(f.display) (\(f.viewers.count) watching it)")
        if f.viewers.isEmpty { stopStream(f); feeds[f.display] = nil }
    }

    /// Everyone stops watching (the link was turned off).
    func dropAll() {
        q.async {
            for f in self.feeds.values { f.viewers.forEach { $0.c.cancel() }; f.viewers = []; self.stopStream(f) }
            self.feeds = [:]
        }
    }

    private func send(_ jpeg: Data, to v: Viewer, in f: Feed) {
        guard !v.busy else { return }
        if Date().timeIntervalSince(v.since) > 30 * 60 { drop(v); return }
        v.busy = true
        var n = UInt32(jpeg.count).bigEndian
        var out = Data(bytes: &n, count: 4)
        out.append(jpeg)
        v.c.send(content: out, completion: .contentProcessed { [weak self] err in
            self?.q.async {
                v.busy = false
                if err != nil { self?.drop(v) }
            }
        })
    }

    /// An error message (0 length + text) to everyone watching `f`, then hang up.
    private func fail(_ f: Feed, _ text: String) {
        let msg = Data(text.utf8)
        for v in f.viewers {
            var n = UInt32(0).bigEndian
            var out = Data(bytes: &n, count: 4)
            out.append(msg)
            v.c.send(content: out, completion: .contentProcessed { _ in v.c.cancel() })
        }
        f.viewers = []
        feeds[f.display] = nil
    }

    // MARK: livelier while there's something to see

    static let livelyFPS = 16
    private var livelyUntil = Date.distantPast

    /// More frames for the next `seconds`, each squeezed a bit more. Any thread; nothing happens when nobody watches.
    func lively(_ seconds: Double = 1.8) {
        q.async {
            let until = Date() + seconds
            guard until > self.livelyUntil else { return }
            self.livelyUntil = until
            for f in self.feeds.values { self.pace(f) }
            self.q.asyncAfter(deadline: .now() + seconds + 0.05) { if Date() >= self.livelyUntil { for f in self.feeds.values { self.pace(f) } } }
        }
    }

    private func pace(_ f: Feed) {
        let want = Date() < livelyUntil ? max(f.fps, Self.livelyFPS) : f.fps
        guard let s = f.stream, let cfg = f.config, f.pace != want else { return }
        f.pace = want
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(want))
        s.updateConfiguration(cfg) { [weak self] e in if e != nil { self?.q.async { if f.pace == want { f.pace = 0 } } } }      // tried again the next time
    }

    // MARK: capture (on q)

    private func stopStream(_ f: Feed) {
        guard let s = f.stream else { return }
        f.stream = nil
        f.config = nil
        f.last = nil
        s.stopCapture { _ in }
        olog("phone screen: capture of display \(f.display) stopped")
    }

    private func restart(_ f: Feed) {
        guard !f.starting else { return }
        f.starting = true
        if let s = f.stream { f.stream = nil; s.stopCapture { _ in } }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, err in
            guard let self else { return }
            self.q.async {
                f.starting = false
                guard !f.viewers.isEmpty, self.feeds[f.display] === f else { return }
                guard let content, !content.displays.isEmpty else {
                    olog("phone screen: can't capture: \(err?.localizedDescription ?? "no display") (Screen Recording off?)")
                    self.fail(f, "no screen: Ollie needs Screen Recording (System Settings → Privacy & Security)")
                    return
                }
                guard let d = content.displays.first(where: { $0.displayID == f.display }) else {
                    // Unplugged between the ask and now: hang up, the phone's reconnect gets the main display.
                    olog("phone screen: display \(f.display) isn't there any more")
                    f.viewers.forEach { $0.c.cancel() }
                    f.viewers = []
                    self.feeds[f.display] = nil
                    return
                }
                let cfg = SCStreamConfiguration()
                // The display's size is in points; Retina has 2 pixels a point. Up to the width the phone asked for.
                let w = min(Double(f.width), Double(d.width) * 2)
                cfg.width = Int(w)
                cfg.height = Int(w * Double(d.height) / Double(max(d.width, 1)))
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(f.fps))
                cfg.pixelFormat = kCVPixelFormatType_32BGRA
                cfg.showsCursor = true
                cfg.queueDepth = 3
                let filter = SCContentFilter(display: d, excludingApplications: [], exceptingWindows: [])
                let s = SCStream(filter: filter, configuration: cfg, delegate: self)
                do {
                    try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.q)
                } catch {
                    olog("phone screen: stream output failed: \(error.localizedDescription)")
                    return
                }
                f.stream = s
                f.size = CGDisplayBounds(f.display).size
                s.startCapture { e in
                    if let e { olog("phone screen: capture failed: \(e.localizedDescription)") }
                    else {
                        olog("phone screen: capturing display \(d.displayID) at \(cfg.width)x\(cfg.height), \(f.fps) fps")
                        self.q.async { if f.stream === s { f.config = cfg; f.pace = f.fps; self.pace(f) } }
                    }
                }
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let f = feeds.values.first(where: { $0.stream === stream }), !f.viewers.isEmpty,
              let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = atts.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let px = CMSampleBufferGetImageBuffer(sb) else { return }
        // Skip the encode when every viewer is still sending the last frame.
        guard f.viewers.contains(where: { !$0.busy }) else { return }
        let img = CIImage(cvPixelBuffer: px)
        guard let jpeg = ci.jpegRepresentation(of: img, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: f.pace > f.fps ? 0.45 : 0.55])
        else { return }
        f.last = jpeg
        for v in f.viewers { send(jpeg, to: v, in: f) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        q.async {
            guard let f = self.feeds.values.first(where: { $0.stream === stream }) else { return }
            olog("phone screen: capture of display \(f.display) stopped: \(error.localizedDescription)")
            f.stream = nil
            guard !f.viewers.isEmpty else { return }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                self.q.async {
                    guard self.feeds[f.display] === f else { return }
                    if Self.isActive(f.display) { self.restart(f) } else { self.displaysChanged() }
                }
            }
        }
    }
}

extension NotificationCenter {
    /// Runs `act` on the main thread when a display came, went, moved or changed size. macOS posts the same notice when only a
    /// display's brightness headroom changed, which HDR content causes all the time (a video, Wow Factor's light): not then.
    func onDisplaysChanged(_ act: @escaping () -> Void) -> NSObjectProtocol {
        func layout() -> [String] {
            NSScreen.screens.map { "\($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] ?? "") \($0.frame) \($0.backingScaleFactor)" }
        }
        var was = layout()
        return addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            let new = layout()
            guard new != was else { return }
            was = new
            act()
        }
    }
}
