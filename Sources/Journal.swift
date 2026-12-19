import AppKit
import AVFoundation
import Vision
import CoreImage

/// The daily X journal: Raul talks to Ollie while the screen is recorded with him cut out of his camera picture in the corner;
/// then the brain posts the video on X (`/post`). Ollie keeps it going with a daily reminder.
///
/// `GET /journal?start=1[&seconds=N][&long=1][&sysaudio=0 (mic only)]`  him cut out of the camera, bottom right + screen recording with the Mac's sound and the mic,
///                                              up to 2:15 (X's limit for a free account is 2:20; long=1 allows 10 min)
/// `GET /journal?stop=1[&trim=0]`               stop, close the box, cut the long pauses out (`trimSilences`; the uncut
///                                              file is kept in journal/raw), transcribe it (Whisper) → path, seconds, day, transcript
///                                              (when already stopped: the last one again)
/// `GET /journal?highlights=1[&file=]`          before posting: the journal's lines with their times, numbered
///                                              (Whisper with timestamps), for the brain to pick the interesting parts
/// `GET /journal?keep=2-5,8,11-14[&file=]`      cut it down to those lines → journal-…-highlights.mp4 (the one to post;
///                                              /post refuses an unedited journal unless full=1)
/// `GET /journal?preview=10`                    the cut-out alone for N seconds (0 = hide), nothing recorded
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
        if q["highlights"] != nil { return try highlights(file: q["file"]) }
        if let k = q["keep"] { return try keep(k, file: q["file"]) }
        if let pv = q["preview"] { return preview(Double(pv) ?? 10) }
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
            self.previewHide?.cancel(); self.previewHide = nil
            self.box.hide()                                          // a preview's tag shows its own limit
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
        return "recording the journal (screen + him cut out of his camera, bottom right, no background + mic and the Mac's sound), up to \(Self.clock(seconds)) → \(out). Stop: curl -s \"localhost:\(Variant.port)/journal?stop=1\""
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
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".cut-" + url.lastPathComponent)
        if let err = export(asset, keep: keep, to: tmp) {
            olog("journal: couldn't cut the pauses (\(err))")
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

    /// The kept pieces of `asset`, back to back, re-encoded into `to` (replaced if there). Nil when it worked, else why.
    static func export(_ asset: AVAsset, keep: [CMTimeRange], to tmp: URL) -> String? {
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
        } catch { return error.localizedDescription }
        try? FileManager.default.removeItem(at: tmp)
        guard let ex = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality) else { return "no exporter" }
        ex.outputURL = tmp
        ex.outputFileType = .mp4
        ex.shouldOptimizeForNetworkUse = true
        let sem = DispatchSemaphore(value: 0)
        ex.exportAsynchronously { sem.signal() }
        guard sem.wait(timeout: .now() + 180) == .success, ex.status == .completed else {
            ex.cancelExport()
            try? FileManager.default.removeItem(at: tmp)
            return ex.error?.localizedDescription ?? "timed out"
        }
        return nil
    }

    // MARK: highlights (before posting)

    struct Line { let start: Double; let end: Double; let text: String }
    private var lines: [String: [Line]] = [:]     // per file path

    /// The newest journal that isn't an edit (or `file`).
    private func journalFile(_ file: String?) throws -> URL {
        if let f = file?.trimmed, !f.isEmpty {
            let p = FilePicker.expand(f)
            guard FileManager.default.fileExists(atPath: p) else { throw PlayError.msg("file not found: \(p)") }
            return URL(fileURLWithPath: p)
        }
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: Self.dir)) ?? []
        let cands = names.filter { $0.hasPrefix("journal-") && $0.hasSuffix(".mp4") && !$0.contains("-highlights") }
            .map { URL(fileURLWithPath: Self.dir + "/" + $0) }
        let newest = cands.max { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }
        guard let u = newest else { throw PlayError.msg("no journal recorded yet") }
        return u
    }

    /// Is this a journal video that hasn't been cut down to its highlights? (/post refuses those.)
    static func needsHighlights(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return (path as NSString).deletingLastPathComponent == dir && name.hasPrefix("journal-") && !name.contains("-highlights")
    }

    /// Whisper with timestamps: the journal's lines with their start/end in seconds.
    static func timedLines(_ url: URL) throws -> [Line] {
        guard Whisper.shared.ready else { throw PlayError.msg("Whisper isn't running, so the journal can't be timed") }
        guard let samples = samples16k(url), samples.count > 16000, let wav = Whisper.wav16k(samples, rate: 16000) else {
            throw PlayError.msg("couldn't read the journal's sound")
        }
        let boundary = "ollie-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"journal.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wav)
        body.append("\r\n".data(using: .utf8)!)
        field("response_format", "verbose_json")
        field("temperature", "0.0")
        field("no_timestamps", "false")
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        var req = URLRequest(url: Whisper.shared.base.appendingPathComponent("inference"))
        req.httpMethod = "POST"
        req.timeoutInterval = 240
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let sem = DispatchSemaphore(value: 0)
        var got: Data?
        URLSession.shared.dataTask(with: req) { d, r, _ in
            if (r as? HTTPURLResponse)?.statusCode == 200 { got = d }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 250)
        guard let d = got, let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let segs = obj["segments"] as? [[String: Any]] else { throw PlayError.msg("Whisper didn't time the journal") }
        var out: [Line] = []
        for g in segs {
            guard let a = (g["start"] as? NSNumber)?.doubleValue, let b = (g["end"] as? NSNumber)?.doubleValue else { continue }
            let t = Whisper.clean(g["text"] as? String ?? "")
            guard !t.isEmpty, b > a else { continue }
            // Whisper splits mid-sentence ("Take the" / "Nvidia stock off…"): join a piece onto a line that didn't end one.
            if let last = out.last, a - last.end < 0.6, !(last.text.last.map { ".!?…".contains($0) } ?? true) {
                out[out.count - 1] = Line(start: last.start, end: b, text: last.text + " " + t)
            } else {
                out.append(Line(start: a, end: b, text: t))
            }
        }
        return out
    }

    /// Step 1 before posting: number the journal's lines so the brain can pick the interesting, cool ones.
    func highlights(file: String?) throws -> String {
        let url = try journalFile(file)
        let ls = try Self.timedLines(url)
        guard !ls.isEmpty else { throw PlayError.msg("nothing was said in \(url.lastPathComponent), so there's nothing to pick from") }
        lock.lock(); lines[url.path] = ls; lock.unlock()
        let total = AVURLAsset(url: url).duration.seconds
        var r = "\(url.path) (\(Self.clock(total))). Pick only the interesting, cool parts, then cut with " +
                "/journal?keep=<numbers, ranges like 3-7>\(file == nil ? "" : "&file=<same file>"):\n"
        for (i, l) in ls.enumerated() { r += "\(i + 1). \(Self.clock(l.start))–\(Self.clock(l.end)) \(l.text)\n" }
        return r
    }

    /// Step 2: keep those lines (in order, a little air around each; lines close together stay joined so speech
    /// isn't clipped) → journal-…-highlights.mp4 next to it. The original stays.
    func keep(_ spec: String, file: String?) throws -> String {
        let url = try journalFile(file)
        lock.lock(); var ls = lines[url.path]; lock.unlock()
        if ls == nil { ls = try Self.timedLines(url); lock.lock(); lines[url.path] = ls; lock.unlock() }
        let all = ls ?? []
        var picked = Set<Int>()
        for part in spec.split(whereSeparator: { ", ;".contains($0) }) {
            let ends = part.split(whereSeparator: { "-–".contains($0) }).compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard let a = ends.first else { throw PlayError.msg("keep takes line numbers and ranges, e.g. keep=1-3,6,9-12") }
            let b = ends.count > 1 ? ends[1] : a
            for n in min(a, b)...max(a, b) where n >= 1 && n <= all.count { picked.insert(n - 1) }
        }
        guard !picked.isEmpty else { throw PlayError.msg("none of those lines exist (there are \(all.count)); get them with /journal?highlights=1") }
        let asset = AVURLAsset(url: url)
        let total = asset.duration.seconds
        var ranges: [(Double, Double)] = []
        for i in picked.sorted() {
            let a = max(0, all[i].start - 0.2), b = min(total, all[i].end + 0.3)
            if let last = ranges.last, a - last.1 < 1.0 { ranges[ranges.count - 1].1 = max(last.1, b) }
            else { ranges.append((a, b)) }
        }
        let kept = ranges.reduce(0) { $0 + $1.1 - $1.0 }
        guard kept >= 4 else { throw PlayError.msg("that keeps only \(Int(kept)) s: pick a few more lines") }
        let out = url.deletingPathExtension().path + "-highlights.mp4"
        let t0 = Date()
        if let err = Self.export(asset, keep: ranges.map { CMTimeRange(start: CMTime(seconds: $0.0, preferredTimescale: 600),
                                                                      end: CMTime(seconds: $0.1, preferredTimescale: 600)) },
                                 to: URL(fileURLWithPath: out)) {
            throw PlayError.msg("couldn't cut the highlights: \(err)")
        }
        olog(String(format: "journal: highlights %@ → %.1f of %.1f s, %d piece(s), %.1f s", url.lastPathComponent, kept, total, ranges.count, Date().timeIntervalSince(t0)))
        let words = picked.sorted().map { all[$0].text }.joined(separator: " ")
        return "saved \(out) (\(Self.clock(kept)) of \(Self.clock(total)), \(ranges.count) piece\(ranges.count == 1 ? "" : "s")). " +
               "Post this file. What's in it: \(words.prefix(3000))"
    }

    /// The cut-out alone for a few seconds, to check how it looks. Nothing is recorded.
    private var previewHide: DispatchWorkItem?
    func preview(_ seconds: Double) -> String {
        lock.lock(); let busy = recording; lock.unlock()
        if busy { return "the journal is recording; the cut-out is already on screen" }
        previewHide?.cancel(); previewHide = nil
        guard seconds > 0 else { onMain { self.box.hide() }; return "preview hidden" }
        let secs = min(seconds, 120)
        onMain {
            self.box.hide()
            self.box.show(limit: secs)
        }
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock(); let rec = self.recording; self.lock.unlock()
            if !rec { self.box.hide() }
        }
        previewHide = w
        DispatchQueue.main.asyncAfter(deadline: .now() + secs, execute: w)
        return "showing the cut-out for \(Int(secs)) s (nothing recorded)"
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

/// His camera in the bottom-right corner, above every app, so the screen recording shows him. Only he shows: each frame
/// goes through Vision's person segmentation (`PersonCutout`) and just his figure is drawn, mirrored, on a transparent
/// window: no background, no box (Dec 19, his ask). Same spot and size as the old 256×192 box. A small "● 0:42 / 2:15"
/// tag sits in its lower left. Drag him anywhere; clicks on the empty parts go through; it never takes the keyboard.
final class CameraBox {
    private var panel: NSPanel?
    private var session: AVCaptureSession?
    private var cutout: PersonCutout?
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
        p.hasShadow = false                       // a window shadow would outline the empty box
        p.isOpaque = false
        p.backgroundColor = .clear
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor
        let figure = NSView(frame: root.bounds)
        figure.wantsLayer = true
        figure.layer?.contentsGravity = .resizeAspectFill
        figure.layer?.masksToBounds = true
        figure.autoresizingMask = [.width, .height]
        root.addSubview(figure)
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
        let cut = PersonCutout { [weak figure] img in
            DispatchQueue.main.async {
                CATransaction.begin(); CATransaction.setDisableActions(true)
                figure?.layer?.contents = img
                CATransaction.commit()
            }
        }
        cutout = cut
        let q = camQ
        camQ.async {
            guard let dev = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: dev) else {
                olog("journal: no camera (or no Camera permission)")
                return
            }
            s.beginConfiguration()
            // 4:3 like the box, and small: the cut-out is drawn at most 512×384 px.
            s.sessionPreset = s.canSetSessionPreset(.vga640x480) ? .vga640x480 : .high
            if s.canAddInput(input) { s.addInput(input) }
            let out = AVCaptureVideoDataOutput()
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            out.alwaysDiscardsLateVideoFrames = true
            out.setSampleBufferDelegate(cut, queue: q)
            if s.canAddOutput(out) { s.addOutput(out) }
            s.commitConfiguration()
            s.startRunning()
        }
    }

    func hide() {
        tick?.invalidate(); tick = nil
        panel?.orderOut(nil); panel = nil; tag = nil
        if let s = session { camQ.async { s.stopRunning() } }
        session = nil
        cutout = nil
    }
}

/// Camera frames → only the person, mirrored, on transparent pixels (Vision person segmentation as a soft mask).
/// Late frames are dropped by the capture output, so it keeps up at whatever rate Vision manages (~30 fps balanced).
/// Until the first mask is ready nothing is drawn, so the room never flashes on screen.
final class PersonCutout: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let onFrame: (CGImage) -> Void
    private let sequence = VNSequenceRequestHandler()      // keeps the mask steady from frame to frame
    private let request: VNGeneratePersonSegmentationRequest = {
        let r = VNGeneratePersonSegmentationRequest()
        r.qualityLevel = .balanced
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return r
    }()
    private static let ctx = CIContext(options: [.cacheIntermediates: false])
    private var failed = false

    init(onFrame: @escaping (CGImage) -> Void) { self.onFrame = onFrame }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        do {
            try sequence.perform([request], on: pb)
        } catch {
            if !failed { failed = true; olog("journal: person cut-out failed: \(error.localizedDescription)") }
            return
        }
        guard let mask = request.results?.first?.pixelBuffer,
              let img = Self.cut(CIImage(cvPixelBuffer: pb), mask: CIImage(cvPixelBuffer: mask), mirror: true) else { return }
        onFrame(img)
    }

    /// The person from `frame` over clear, using a person mask of any size (scaled to the frame).
    static func cut(_ frame: CIImage, mask: CIImage, mirror: Bool) -> CGImage? {
        let e = frame.extent
        let m = mask.transformed(by: CGAffineTransform(scaleX: e.width / mask.extent.width, y: e.height / mask.extent.height))
            .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
        var out = frame.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: e),
            kCIInputMaskImageKey: m,
        ])
        if mirror { out = out.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -(e.minX * 2 + e.width), y: 0)) }
        return ctx.createCGImage(out, from: out.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    /// `Ollie --journal-cutout <image|video> <out.png>`: one picture (a video's frame at 1 s) through the same cut-out.
    static func test(_ input: String, _ outPath: String) -> String {
        let url = URL(fileURLWithPath: input)
        var cg: CGImage?
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0,
           let i = CGImageSourceCreateImageAtIndex(src, 0, nil) { cg = i }
        if cg == nil {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            gen.appliesPreferredTrackTransform = true
            cg = try? gen.copyCGImage(at: CMTime(seconds: 1, preferredTimescale: 600), actualTime: nil)
        }
        guard let frame = cg else { return "error: can't read \(input)" }
        let r = VNGeneratePersonSegmentationRequest()
        r.qualityLevel = .balanced
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let t0 = Date()
        do { try VNImageRequestHandler(cgImage: frame).perform([r]) } catch { return "error: \(error.localizedDescription)" }
        guard let mask = r.results?.first?.pixelBuffer else { return "error: no person mask" }
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        guard let img = cut(CIImage(cgImage: frame), mask: CIImage(cvPixelBuffer: mask), mirror: true),
              let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: outPath) as CFURL, "public.png" as CFString, 1, nil)
        else { return "error: cut failed" }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else { return "error: can't write \(outPath)" }
        // How much of the picture is kept (opaque) vs. cleared.
        var kept = 0, total = 0
        if let data = img.dataProvider?.data, let ptr = CFDataGetBytePtr(data) {
            let bpr = img.bytesPerRow
            for y in stride(from: 0, to: img.height, by: 4) {
                for x in stride(from: 0, to: img.width, by: 4) { total += 1; if ptr[y * bpr + x * 4 + 3] > 127 { kept += 1 } }
            }
        }
        return "cut \(frame.width)x\(frame.height) (mask \(CVPixelBufferGetWidth(mask))x\(CVPixelBufferGetHeight(mask)), \(ms) ms): " +
               "\(total > 0 ? kept * 100 / total : 0)% kept as the person → \(outPath)"
    }
}
