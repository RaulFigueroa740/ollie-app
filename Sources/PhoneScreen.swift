import AppKit
import CoreImage
import Network
import ScreenCaptureKit

/// Your Mac's screen, live in the iPhone app (`GET /phone/screen` on PhoneLink's port, same key and Tailscale lock).
///
/// One ScreenCaptureKit stream of the main display (cursor, Ollie's notch and Cua's agent cursor included, so you watch
/// Ollie work) at up to `fps`, scaled to `width` px. ScreenCaptureKit only hands over a frame when something changed,
/// so a still screen sends nothing. Each frame is JPEG-encoded and written to every viewer as a 4-byte big-endian
/// length + the JPEG bytes, on one long HTTP response. A viewer whose last frame hasn't gone out yet skips frames
/// (a slow phone connection gets fewer frames, never a growing backlog). A new viewer gets the last frame at once.
/// The stream stops when the last viewer leaves, and each viewing ends after 30 minutes (the phone reconnects).
/// Needs **Screen Recording** for Ollie (it already has it for /point and /track).
final class PhoneScreen: NSObject, SCStreamOutput, SCStreamDelegate {
    static let shared = PhoneScreen()

    private final class Viewer {
        let c: NWConnection
        var busy = false
        let since = Date()
        init(_ c: NWConnection) { self.c = c }
    }

    private let q = DispatchQueue(label: "ollie.phone.screen", qos: .userInitiated)
    private var viewers: [Viewer] = []          // on q
    private var stream: SCStream?
    private var starting = false
    private var width = 1200, fps = 8
    private var last: Data?
    private var lastSent = Date.distantPast
    private let ci = CIContext(options: [.useSoftwareRenderer: false])

    /// A phone asked to watch. Called on PhoneLink's queue once the key checked out.
    func add(_ c: NWConnection, width w: Int, fps f: Int) {
        q.async {
            let head = "HTTP/1.1 200 OK\r\nContent-Type: application/x-ollie-frames\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            c.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
            let v = Viewer(c)
            self.viewers.append(v)
            olog("phone screen: viewer joined (\(self.viewers.count) watching, \(w) px, \(f) fps)")
            self.watchForClose(v)
            if let last = self.last { self.send(last, to: v) }
            let newW = max(320, min(w, 2400)), newF = max(1, min(f, 20))
            if self.stream == nil || newW != self.width || newF != self.fps {
                self.width = newW; self.fps = newF
                self.restart()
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
        guard viewers.contains(where: { $0 === v }) else { return }
        viewers.removeAll { $0 === v }
        v.c.cancel()
        olog("phone screen: viewer left (\(viewers.count) watching)")
        if viewers.isEmpty { stopStream() }
    }

    /// Everyone stops watching (the link was turned off).
    func dropAll() { q.async { self.viewers.forEach { $0.c.cancel() }; self.viewers = []; self.stopStream() } }

    private func send(_ jpeg: Data, to v: Viewer) {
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

    // MARK: capture (on q)

    private func stopStream() {
        guard let s = stream else { return }
        stream = nil
        last = nil
        s.stopCapture { _ in }
        olog("phone screen: capture stopped")
    }

    private func restart() {
        guard !starting else { return }
        starting = true
        if let s = stream { stream = nil; s.stopCapture { _ in } }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, err in
            guard let self else { return }
            self.q.async {
                self.starting = false
                guard !self.viewers.isEmpty else { return }
                let main = CGMainDisplayID()
                guard let content, let d = content.displays.first(where: { $0.displayID == main }) ?? content.displays.first else {
                    olog("phone screen: can't capture: \(err?.localizedDescription ?? "no display") (Screen Recording off?)")
                    let msg = Data("no screen: Ollie needs Screen Recording (System Settings → Privacy & Security)".utf8)
                    self.viewers.forEach { v in
                        var n = UInt32(0).bigEndian
                        var out = Data(bytes: &n, count: 4)
                        out.append(msg)
                        v.c.send(content: out, completion: .contentProcessed { _ in v.c.cancel() })
                    }
                    self.viewers = []
                    return
                }
                let cfg = SCStreamConfiguration()
                // The display's size is in points; Retina has 2 pixels a point. Up to the width the phone asked for.
                let w = min(Double(self.width), Double(d.width) * 2)
                cfg.width = Int(w)
                cfg.height = Int(w * Double(d.height) / Double(max(d.width, 1)))
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(self.fps))
                cfg.pixelFormat = kCVPixelFormatType_32BGRA
                cfg.showsCursor = true
                cfg.queueDepth = 3
                let f = SCContentFilter(display: d, excludingApplications: [], exceptingWindows: [])
                let s = SCStream(filter: f, configuration: cfg, delegate: self)
                do {
                    try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.q)
                } catch {
                    olog("phone screen: stream output failed: \(error.localizedDescription)")
                    return
                }
                self.stream = s
                s.startCapture { e in
                    if let e { olog("phone screen: capture failed: \(e.localizedDescription)") }
                    else { olog("phone screen: capturing display \(d.displayID) at \(cfg.width)x\(cfg.height), \(self.fps) fps") }
                }
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, stream === self.stream, !viewers.isEmpty,
              let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = atts.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let px = CMSampleBufferGetImageBuffer(sb) else { return }
        // Skip the encode when every viewer is still sending the last frame.
        guard viewers.contains(where: { !$0.busy }) else { return }
        let img = CIImage(cvPixelBuffer: px)
        guard let jpeg = ci.jpegRepresentation(of: img, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.55])
        else { return }
        last = jpeg
        for v in viewers { send(jpeg, to: v) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        q.async {
            guard stream === self.stream else { return }
            olog("phone screen: capture stopped: \(error.localizedDescription)")
            self.stream = nil
            if !self.viewers.isEmpty { DispatchQueue.global().asyncAfter(deadline: .now() + 1) { self.q.async { self.restart() } } }
        }
    }
}
