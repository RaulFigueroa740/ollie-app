import AppKit
import AVFoundation

/// The daily X journal: Raul talks to Ollie while the screen is recorded with his camera in a small box in the corner;
/// then the brain posts the video on X (`/post`). Ollie keeps it going with a daily reminder.
///
/// `GET /journal?start=1[&seconds=N][&long=1][&sysaudio=0 (mic only)]`  camera box bottom right + screen recording with the Mac's sound and the mic,
///                                              up to 2:15 (X's limit for a free account is 2:20; long=1 allows 10 min)
/// `GET /journal?stop=1[&trim=0]`               stop, close the box, cut the long pauses out (`trimSilences`; the uncut
///                                              file is kept in journal/raw), transcribe it (Whisper) → path, seconds, day, transcript
///                                              (when already stopped: the last one again)
/// `GET /journal?remind=20:00|off`              the daily "journal time" reminder
/// `GET /journal`                               status
final class Journal {
    static let shared = Journal()
    static let dir = NSHomeDirectory() + "/Documents/Ollie/journal"
    /// X's video limit on a free account is 2:20; stop a little before.
    static let freeLimit = 135.0

    private let lock = NSLock()
    private var recording = false
    private var started: Date?
    private var limit = freeLimit
    private var last = ""
    private var autoStop: DispatchWorkItem?
    private let box = CameraBox()
    private var daily: Timer?

    private let defaults = UserDefaults.standard
    /// "HH:mm" of the daily reminder, nil = none.
    var remindAt: String? {
        get { defaults.string(forKey: "ollie.journalTime") }
        set { defaults.set(newValue, forKey: "ollie.journalTime") }
    }
    private var days: [String] {
        get { defaults.stringArray(forKey: "ollie.journalDays") ?? [] }
        set { defaults.set(newValue, forKey: "ollie.journalDays") }
    }
    private static func today() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date())
    }

    // MARK: HTTP

    func http(_ path: String) throws -> String {
        let q = ScreenServer.query(path)
        if let r = q["remind"] { return setReminder(r) }
        if q["stop"] != nil { return stop(trim: !["0", "false", "no"].contains(q["trim"] ?? "1")) }
        if q["start"] != nil {
            let long = ["1", "true", "yes"].contains(q["long"] ?? "")
            let secs = min(long ? 600 : Self.freeLimit, max(10, q["seconds"].flatMap(Double.init) ?? Self.freeLimit))
            return try start(seconds: secs, systemAudio: !["0", "false", "no"].contains(q["sysaudio"] ?? "1"))
        }
        return status
    }

    var status: String {
        lock.lock(); defer { lock.unlock() }
        var s = recording ? "recording the journal for \(Int(Date().timeIntervalSince(started ?? Date()))) of \(Int(limit)) s. Stop: /journal?stop=1"
                          : "not recording. Start: /journal?start=1"
        s += ". Daily reminder: \(remindAt ?? "off"). Journals so far: \(days.count)"
        s += days.last == Self.today() ? " (today's is done)" : ""
        if !last.isEmpty { s += ". Last: \(last.prefix(300))" }
        return s
    }

    private func setReminder(_ r: String) -> String {
        let v = r.lowercased().trimmed
        if ["off", "0", "none", "no", "false"].contains(v) { remindAt = nil; return "daily journal reminder off" }
        // "20:00", "8:30", "20"
        let parts = v.split(separator: ":").compactMap { Int($0) }
        guard let h = parts.first, (0...23).contains(h) else { return "error: remind takes HH:MM (24 h), e.g. remind=20:00, or off" }
        let m = parts.count > 1 ? parts[1] : 0
        guard (0...59).contains(m) else { return "error: remind takes HH:MM (24 h)" }
        remindAt = String(format: "%02d:%02d", h, m)
        startDaily()
        return "daily journal reminder at \(remindAt!)"
    }

    // MARK: recording

    private func start(seconds: Double, systemAudio: Bool = true) throws -> String {
        guard #available(macOS 15.0, *) else { throw PlayError.msg("recording needs macOS 15 or later") }
        lock.lock()
        if recording { lock.unlock(); return "already recording the journal. Stop: /journal?stop=1" }
        lock.unlock()
        guard Tracker.hasPermission() else { Tracker.askPermission(); throw PlayError.msg(String(Tracker.permissionError.dropFirst(7))) }

        // Seconds in the name, and never an existing file: Dec 18 two journals started the same minute, the second
        // overwrote the first.
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd-HHmmss"
        var out = Self.dir + "/journal-\(df.string(from: Date())).mp4"
        var n = 2
        while FileManager.default.fileExists(atPath: out) { out = Self.dir + "/journal-\(df.string(from: Date()))-\(n).mp4"; n += 1 }
        // The box first, so it's in the picture from the first frame.
        onMain {
            if Reporter.shared.isOn { Reporter.shared.set(false) }   // one camera window at a time
            self.box.show(limit: seconds)
        }
        Thread.sleep(forTimeInterval: 0.8)                           // the camera's first frames
        let msg: String
        do {
            msg = try ScreenRecorder.shared.start(app: "screen", seconds: seconds + 20, audio: systemAudio, out: out, mic: true)
        } catch {
            onMain { self.box.hide() }
            throw error
        }
        lock.lock()
        recording = true; started = Date(); limit = seconds
        let work = DispatchWorkItem { [weak self] in self?.limitReached() }
        autoStop = work
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: work)
        olog("journal: started → \(out)")
        _ = msg
        return "recording the journal (screen + his camera box bottom right + mic and the Mac's sound), up to \(Self.clock(seconds)) → \(out). Stop: curl -s \"localhost:\(Variant.port)/journal?stop=1\""
    }

    private func limitReached() {
        let r = stop()
        guard !r.hasPrefix("error") else { return }
        DispatchQueue.main.async {
            Ollie.shared.sayWhenFree("That's \(Self.clock(self.limit)), the journal's saved. Say post it and I'll put it on X.")
        }
    }

    /// Stop, close the box, transcribe. Blocking (call off the main thread).
    func stop(trim: Bool = true) -> String {
        lock.lock()
        guard recording else { let l = last; lock.unlock(); return l.isEmpty ? "not recording the journal (none recorded yet)" : "already stopped. " + l }
        recording = false
        autoStop?.cancel(); autoStop = nil
        lock.unlock()
        onMain { self.box.hide() }
        guard #available(macOS 15.0, *) else { return "error: recording needs macOS 15 or later" }
        let saved = ScreenRecorder.shared.stop()
        guard saved.hasPrefix("saved ") else { lock.lock(); last = saved; lock.unlock(); return saved }
        // "saved /path.mp4 (42 s, 8.1 MB)"
        var path = String(saved.dropFirst(6).prefix { $0 != "(" }).trimmed
        var d = days
        if d.last != Self.today() { d.append(Self.today()); days = d }
        var head = saved
        if trim, let t = Self.trimSilences(URL(fileURLWithPath: path)) {
            path = t.url.path
            head = "saved \(path) (\(Int(t.kept.rounded())) s after cutting \(t.cuts) pause\(t.cuts == 1 ? "" : "s") totalling " +
                   "\(Int(t.removed.rounded())) s; uncut copy in journal/raw)"
        }
        let transcript = Self.transcribe(URL(fileURLWithPath: path))
        var r = "\(head). Journal day \(d.count)."
        r += transcript.map { $0.isEmpty ? " Transcript: (nothing heard)" : " Transcript: \($0.prefix(4000))" } ?? " Transcript: (Whisper unavailable)"
        lock.lock(); last = r; lock.unlock()
        olog("journal: \(head), transcript \(transcript?.count ?? -1) chars")
        return r
    }

    static func clock(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }

    /// The recording's sound (mic + the Mac's, mixed) → Whisper. Nil when Whisper isn't running.
    static func transcribe(_ url: URL) -> String? {
        guard Whisper.shared.ready, let samples = samples16k(url), samples.count > 16000 / 2 else { return Whisper.shared.ready ? "" : nil }
        let sem = DispatchSemaphore(value: 0)
        var text: String?
        DispatchQueue.main.async {
            Whisper.shared.transcribe(samples, rate: 16000, timeout: 240) { t in text = t; sem.signal() }
        }
        _ = sem.wait(timeout: .now() + 250)
        if let t = text, Whisper.shared.isPromptEcho(t) { return "" }   // only Whisper's own prompt words: nothing was said
        return text
    }

    /// Cuts the long quiet stretches out of a journal (the user's ask, Dec 18: "cut the awkward silences"). Loudness in
    /// 50 ms windows over the mixed sound; quiet = under 3× the recording's own noise floor (20th percentile) and under
    /// 0.02. Any quiet run over 1.2 s shrinks to 0.5 s (0.25 s kept on each side), the start and end to 0.3 s. Writes
    /// the cut video in place of the original (re-encoded, ~5–15 s for 2 minutes); the original goes to journal/raw.
    /// Nil when nothing worth cutting (< 1 s) or it failed (the original stays).
    static func trimSilences(_ url: URL) -> (url: URL, kept: Double, removed: Double, cuts: Int)? {
        let t0 = Date()
        guard let samples = samples16k(url), samples.count > 16000 * 3 else { return nil }
        let win = 800   // 50 ms
        var rms: [Float] = []
        rms.reserveCapacity(samples.count / win + 1)
        var i = 0
        while i + win <= samples.count {
            var sum: Float = 0
            for j in i..<(i + win) { sum += samples[j] * samples[j] }
            rms.append((sum / Float(win)).squareRoot())
            i += win
        }
        guard rms.count > 20 else { return nil }
        let floor = rms.sorted()[rms.count / 5]
        let quietBelow = min(0.02, max(floor * 3, 0.004))
        let step = 0.05
        // Runs of quiet windows, in seconds.
        var runs: [(Double, Double)] = []
        var start: Int?
        for (k, v) in rms.enumerated() {
            if v < quietBelow { if start == nil { start = k } }
            else if let s = start { runs.append((Double(s) * step, Double(k) * step)); start = nil }
        }
        if let s = start { runs.append((Double(s) * step, Double(rms.count) * step)) }
        let asset = AVURLAsset(url: url)
        let total = asset.duration.seconds
        guard total.isFinite, total > 3 else { return nil }
        var cutRanges: [(Double, Double)] = []
        for (a, b) in runs {
            let atStart = a < 0.06, atEnd = b > Double(rms.count) * step - 0.06
            if atStart, b > 0.6 { cutRanges.append((0, b - 0.3)) }
            else if atEnd, b - a > 0.6 { cutRanges.append((a + 0.3, total)) }
            else if b - a > 1.2 { cutRanges.append((a + 0.25, b - 0.25)) }
        }
        let removed = cutRanges.reduce(0) { $0 + ($1.1 - $1.0) }
        guard removed >= 1, total - removed > 2 else { return nil }
        // Kept pieces, in order.
        var keep: [CMTimeRange] = []
        var at = 0.0
        for (a, b) in cutRanges {
            if a > at + 0.02 { keep.append(CMTimeRange(start: CMTime(seconds: at, preferredTimescale: 600), end: CMTime(seconds: a, preferredTimescale: 600))) }
            at = max(at, b)
        }
        if total > at + 0.02 { keep.append(CMTimeRange(start: CMTime(seconds: at, preferredTimescale: 600), end: CMTime(seconds: total, preferredTimescale: 600))) }
        let comp = AVMutableComposition()
        do {
            for track in asset.tracks {
                guard track.mediaType == .video || track.mediaType == .audio,
                      let ct = comp.addMutableTrack(withMediaType: track.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                var cursor = CMTime.zero
                for r in keep {
                    let piece = CMTimeRangeGetIntersection(r, otherRange: track.timeRange)
                    guard piece.duration > .zero else { continue }
                    try ct.insertTimeRange(piece, of: track, at: cursor)
                    cursor = cursor + piece.duration
                }
                if track.mediaType == .video { ct.preferredTransform = track.preferredTransform }
            }
        } catch {
            olog("journal: couldn't cut the pauses (\(error.localizedDescription))")
            return nil
        }
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".cut-" + url.lastPathComponent)
        try? FileManager.default.removeItem(at: tmp)
        guard let ex = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality) else { return nil }
        ex.outputURL = tmp
        ex.outputFileType = .mp4
        ex.shouldOptimizeForNetworkUse = true
        let sem = DispatchSemaphore(value: 0)
        ex.exportAsynchronously { sem.signal() }
        guard sem.wait(timeout: .now() + 120) == .success, ex.status == .completed else {
            ex.cancelExport()
            olog("journal: couldn't cut the pauses (\(ex.error?.localizedDescription ?? "timed out"))")
            try? FileManager.default.removeItem(at: tmp)
            return nil
        }
        let rawDir = url.deletingLastPathComponent().appendingPathComponent("raw", isDirectory: true)
        try? FileManager.default.createDirectory(at: rawDir, withIntermediateDirectories: true)
        let raw = rawDir.appendingPathComponent(url.lastPathComponent)
        do {
            try? FileManager.default.removeItem(at: raw)
            try FileManager.default.moveItem(at: url, to: raw)
            try FileManager.default.moveItem(at: tmp, to: url)
        } catch {
            olog("journal: couldn't swap in the cut video (\(error.localizedDescription))")
            if !FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.moveItem(at: raw, to: url) }
            return nil
        }
        olog(String(format: "journal: cut %d pause(s), %.1f s of %.1f s, in %.1f s (quiet < %.4f)",
                    cutRanges.count, removed, total, Date().timeIntervalSince(t0), quietBelow))
        return (url, total - removed, removed, cutRanges.count)
    }

    static func samples16k(_ url: URL) -> [Float]? {
        let asset = AVURLAsset(url: url)
        let tracks = asset.tracks(withMediaType: .audio)
        guard !tracks.isEmpty, let reader = try? AVAssetReader(asset: asset) else { return nil }
        let out = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        guard reader.canAdd(out) else { return nil }
        reader.add(out)
        guard reader.startReading() else { return nil }
        var all: [Float] = []
        while let sb = out.copyNextSampleBuffer() {
            guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
            let n = CMBlockBufferGetDataLength(bb) / MemoryLayout<Float>.size
            guard n > 0 else { continue }
            var chunk = [Float](repeating: 0, count: n)
            chunk.withUnsafeMutableBytes { p in _ = CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: n * 4, destination: p.baseAddress!) }
            all.append(contentsOf: chunk)
        }
        return all
    }

    // MARK: daily reminder

    private var remindedDay: String {
        get { defaults.string(forKey: "ollie.journalReminded") ?? "" }
        set { defaults.set(newValue, forKey: "ollie.journalReminded") }
    }

    /// Checks every 30 s: past the reminder time, no journal yet today, not reminded yet today → "Journal time!".
    func startDaily() {
        guard daily == nil else { return }
        daily = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.checkDaily() }
        checkDaily()
    }

    private func checkDaily() {
        guard let at = remindAt else { return }
        let today = Self.today()
        guard days.last != today, remindedDay != today else { return }
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        guard f.string(from: Date()) >= at else { return }
        lock.lock(); let busy = recording; lock.unlock()
        guard !busy else { return }
        remindedDay = today
        olog("journal: daily reminder")
        Ollie.shared.sayWhenFree("Journal time! Say start my journal when you're ready.")
    }
}

/// His camera in a small rounded box at the bottom right, above every app, so the screen recording shows him.
/// Plain: the picture, mirrored, and a small "● 0:42 / 2:15" tag. Drag it anywhere; it never takes the keyboard.
final class CameraBox {
    private var panel: NSPanel?
    private var session: AVCaptureSession?
    private var tag: NSTextField?
    private var tick: Timer?
    private let camQ = DispatchQueue(label: "ollie.journal.camera")

    func show(limit: Double) {
        guard panel == nil else { return }
        let scr = ScreenShow.targetScreen() ?? NSScreen.main ?? NSScreen.screens[0]
        let size = NSSize(width: 256, height: 192)
        let vf = scr.visibleFrame
        let p = NSPanel(contentRect: NSRect(x: vf.maxX - size.width - 24, y: vf.minY + 24, width: size.width, height: size.height),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .floating
        p.hasShadow = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        root.layer?.cornerRadius = 14
        root.layer?.masksToBounds = true
        root.layer?.backgroundColor = NSColor.black.cgColor
        let pv = ReporterPreviewView(frame: root.bounds)
        pv.autoresizingMask = [.width, .height]
        root.addSubview(pv)
        let t = NSTextField(labelWithString: "")
        t.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        t.textColor = .white
        t.drawsBackground = true
        t.backgroundColor = NSColor.black.withAlphaComponent(0.6)
        t.frame = NSRect(x: 8, y: 8, width: 104, height: 16)
        root.addSubview(t)
        tag = t
        p.contentView = root
        p.orderFrontRegardless()
        panel = p

        let began = Date()
        func update() {
            let s = NSMutableAttributedString(string: "● ", attributes: [.foregroundColor: NSColor.systemRed])
            s.append(NSAttributedString(string: "\(Journal.clock(Date().timeIntervalSince(began))) / \(Journal.clock(limit))",
                                        attributes: [.foregroundColor: NSColor.white]))
            t.attributedStringValue = s
        }
        update()
        tick = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in update() }

        let s = AVCaptureSession()
        session = s
        camQ.async {
            guard let dev = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: dev) else {
                olog("journal: no camera (or no Camera permission)")
                return
            }
            s.beginConfiguration()
            s.sessionPreset = .high
            if s.canAddInput(input) { s.addInput(input) }
            s.commitConfiguration()
            DispatchQueue.main.sync { pv.attach(s) }
            s.startRunning()
        }
    }

    func hide() {
        tick?.invalidate(); tick = nil
        panel?.orderOut(nil); panel = nil; tag = nil
        if let s = session { camQ.async { s.stopRunning() } }
        session = nil
    }
}
