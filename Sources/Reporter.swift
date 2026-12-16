// Reporter mode: say "reporter mode" (menu → Reporter Mode, or `GET /reporter?on=1`) and Ollie opens the camera in a
// big window and acts like a TV crew while you talk:
//   • live captions: everything you say, at the bottom, as you say it (its own mic feed → on-device speech recognizer,
//     restarted at every pause so it runs as long as you like; not push-to-talk)
//   • labels: things in view get a small tag that follows them (Vision: salient objects → classified crops, animals);
//     "this is my new camera" puts "New camera" on the thing you're holding up
//   • graphics: what you talk about pops up beside you: a photo (Wikipedia), a map (MapKit), a big number, a short list,
//     a stock chart (Yahoo, like Stocks), or your name as a lower third when you introduce yourself. A small fast model
//     (`ReporterBrain`: a warm haiku process, or the local model in Ollie Local) picks them from the newest words.
// Plain look on purpose: solid dark boxes, white text, no gradients or glow. "That's a wrap" / "exit reporter mode"
// (said on camera or to Ollie), Esc or closing the window ends it. Fn still talks to Ollie as usual; captions pause
// while it's held. Test without a mic: `curl '127.0.0.1:8180/reporter?say=The Eiffel Tower is 330 meters tall'`.

import AppKit
import AVFoundation
import CoreLocation
import MapKit
import Speech
import SwiftUI
import Vision

final class Reporter: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    static let shared = Reporter()

    let model = ReporterModel()
    private(set) var isOn = false                                   // main
    private var window: ReporterWindow?
    private var previewView: ReporterPreviewView?
    private var session: AVCaptureSession?                          // q
    private let q = DispatchQueue(label: "ollie.reporter", qos: .userInteractive)
    private let audioQ = DispatchQueue(label: "ollie.reporter.audio", qos: .userInitiated)
    private let visionQ = DispatchQueue(label: "ollie.reporter.vision", qos: .userInitiated)
    private var visionBusy = false                                  // q
    private var lastVision = 0.0                                    // q
    private let brain = ReporterBrain()

    /// Fn is held: what's said goes to Ollie, not the captions.
    var pttActive = false {
        didSet {
            guard pttActive != oldValue, isOn else { return }
            model.caption = ""
            dropSegment = pttActive || quietUntil != .distantPast
            if !pttActive && quietUntil == .distantPast { newSegment() }   // let go: what was said to Ollie is thrown away
        }
    }
    /// Ollie is talking: that's not you, so the segment is thrown away like a Fn one (2 s tail for the room echo).
    var ollieSpeaking = false {
        didSet {
            guard ollieSpeaking != oldValue, isOn else { return }
            if ollieSpeaking { model.caption = ""; dropSegment = true; quietUntil = .distantFuture }
            else { quietUntil = Date().addingTimeInterval(1.2) }
        }
    }
    private var quietUntil = Date.distantPast
    /// The words in the recognizer now were (partly) said to Ollie with Fn: not captioned, not produced.
    private var dropSegment = false

    static let onPhrases: Set<String> = ["reporter mode", "reporter mod", "reporter mood", "reporters mode", "reported mode",
                                         "report mode", "reporter mode on", "reporting mode", "news mode", "news reporter mode",
                                         "turn on reporter mode", "start reporter mode", "go live", "let's go live", "lets go live"]
    static let offPhrases: Set<String> = ["exit reporter mode", "stop reporter mode", "end reporter mode", "reporter mode off",
                                          "close reporter mode", "leave reporter mode", "turn off reporter mode", "that's a wrap",
                                          "thats a wrap", "and that's a wrap", "cut", "we're off the air", "were off the air",
                                          "end the broadcast", "stop reporting"]

    /// "Ollie, reporter mode." → true; "exit reporter mode" → false. A leading "hey"/"ollie" is dropped.
    static func match(_ words: [String]) -> Bool? {
        var w = words
        while let f = w.first, ["hey", "ollie", "olly", "please", "okay", "ok"].contains(f) { w.removeFirst() }
        let s = w.joined(separator: " ")
        if onPhrases.contains(s) { return true }
        if offPhrases.contains(s) { return false }
        return nil
    }

    /// Things said to Ollie (Fn) while reporting: "labels off", "clear graphics". Returns true if handled.
    func handle(_ norm: String) -> Bool {
        guard isOn else { return false }
        switch norm {
        case "labels off", "no labels", "hide labels", "turn off labels", "stop labeling", "stop labelling":
            model.showLabels = false; model.labels = []; return true
        case "labels on", "show labels", "turn on labels", "label stuff", "label things":
            model.showLabels = true; return true
        case "clear graphics", "clear the graphics", "hide graphics", "clear", "clear the screen", "clear screen":
            model.graphic = nil; model.lowerThird = nil; return true
        case "captions off", "hide captions", "no captions":
            model.showCaptions = false; return true
        case "captions on", "show captions":
            model.showCaptions = true; return true
        default:
            return false
        }
    }

    // MARK: on / off

    func toggle() { set(!isOn) }

    func set(_ on: Bool) { on ? start() : stop() }

    func start() {
        guard !isOn else { window?.makeKeyAndOrderFront(nil); return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: begin()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in DispatchQueue.main.async { ok ? self.begin() : self.denied() } }
        default: denied()
        }
    }

    func stop() {
        guard isOn else { return }
        isOn = false
        stopSpeech()
        q.async {
            self.session?.stopRunning()
            self.session = nil
        }
        brain.stop()
        let w = window
        window = nil
        w?.orderOut(nil)
        DispatchQueue.main.async { _ = w }   // released after the close click that got us here has finished
        previewView = nil
        model.reset()
        olog("reporter: off")
    }

    private func denied() {
        olog("reporter: no camera permission")
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
    }

    private func begin() {
        isOn = true
        model.reset()
        model.startedAt = Date()
        if Eyes.shared.isOn { Eyes.shared.stop() }   // same camera, and talking with your hands would fire gestures
        let w = makeWindow()
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        brain.warmUp()
        q.async { self.startCamera() }
        startSpeech()
        olog("reporter: on")
    }

    private func makeWindow() -> ReporterWindow {
        let vf = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let wd = min(1280, vf.width * 0.8), ht = wd * 9 / 16
        let w = ReporterWindow(contentRect: NSRect(x: vf.midX - wd / 2, y: vf.midY - ht / 2, width: wd, height: ht),
                               styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                               backing: .buffered, defer: false)
        w.title = "Ollie Reporter"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.backgroundColor = .black
        w.isReleasedWhenClosed = false
        w.contentAspectRatio = NSSize(width: 16, height: 9)
        w.minSize = NSSize(width: 480, height: 270)
        w.collectionBehavior = [.fullScreenPrimary]
        w.appearance = NSAppearance(named: .darkAqua)
        let box = NSView()
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor.black.cgColor
        let preview = ReporterPreviewView()
        previewView = preview
        let host = NSHostingView(rootView: ReporterOverlay().environmentObject(model))
        for v in [preview, host] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: box.leadingAnchor), v.trailingAnchor.constraint(equalTo: box.trailingAnchor),
                v.topAnchor.constraint(equalTo: box.topAnchor), v.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            ])
        }
        w.contentView = box
        w.onClose = { [weak self] in self?.stop() }
        return w
    }

    // MARK: camera + mic (q)

    private func startCamera() {
        let s = AVCaptureSession()
        s.beginConfiguration()
        guard let dev = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: dev), s.canAddInput(input) else {
            olog("reporter: no camera")
            DispatchQueue.main.async { self.model.status = "No camera found" }
            return
        }
        if s.canSetSessionPreset(.hd1280x720) { s.sessionPreset = .hd1280x720 } else { s.sessionPreset = .high }
        s.addInput(input)
        let out = AVCaptureVideoDataOutput()
        out.alwaysDiscardsLateVideoFrames = true
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        out.setSampleBufferDelegate(self, queue: q)
        if s.canAddOutput(out) { s.addOutput(out) }
        if let c = out.connection(with: .video), c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = false   // Vision sees the raw picture; the screen shows it mirrored (like a mirror / Photo Booth)
        }
        // The mic, for captions. Separate from Ollie's own push-to-talk engine; macOS shares the input.
        if let mic = AVCaptureDevice.default(for: .audio), let ain = try? AVCaptureDeviceInput(device: mic), s.canAddInput(ain) {
            s.addInput(ain)
            let aout = AVCaptureAudioDataOutput()
            aout.setSampleBufferDelegate(self, queue: audioQ)
            if s.canAddOutput(aout) { s.addOutput(aout) }
            olog("reporter: mic \(mic.localizedName)")
        } else {
            olog("reporter: no mic")
        }
        s.commitConfiguration()
        session = s
        // Attach the preview before starting: adding its connection while startRunning walks them crashes.
        let on: Bool = DispatchQueue.main.sync { self.previewView?.attach(s); return self.isOn }
        guard on else { session = nil; return }   // turned off meanwhile
        s.startRunning()
        olog("reporter: camera \(dev.localizedName) running")
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureAudioDataOutput {
            speechLock.lock(); let r = speechReq; speechLock.unlock()
            r?.appendAudioSampleBuffer(sb)
            return
        }
        // Video (q): Vision a few times a second, off the camera queue.
        let now = CACurrentMediaTime()
        guard !visionBusy, now - lastVision > 0.25, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        visionBusy = true
        lastVision = now
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        visionQ.async {
            let (found, faces) = Self.see(pb)
            DispatchQueue.main.async {
                self.model.imageSize = CGSize(width: w, height: h)
                self.model.faces = faces
                self.model.update(found)
            }
            self.q.async { self.visionBusy = false }
        }
    }

    // MARK: labels (Vision)

    struct Seen { var text: String; var box: CGRect; var held: Bool }   // box: normalized, top-left origin, as on screen (mirrored)

    /// Identifiers too vague to be worth a tag ("indoor", "people", the room itself).
    private static let vague: Set<String> = [
        "people", "adult", "child", "person", "face", "head", "hair", "portrait", "selfie", "human", "man", "woman", "baby",
        "structure", "indoor", "outdoor", "room", "interior_room", "interior", "wall", "ceiling", "floor", "window", "home",
        "house", "office", "clothing", "shirt", "tshirt", "jacket", "sweater", "hoodie", "material", "textile", "fabric",
        "blur", "dark", "light", "lamp", "sky", "night_sky", "screenshot", "document", "text", "consumer_electronics",
        "machine", "equipment", "furniture", "wood_processed", "wood_natural", "conveyance", "art", "illustrations",
        "decoration", "pattern", "games", "hand", "finger", "arm",
    ]

    /// One frame → tags, and the heads in view (face box grown to cover hair and chin; screen coords). Runs on visionQ.
    private static func see(_ pb: CVPixelBuffer) -> ([Seen], [CGRect]) {
        let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up)
        let faces = VNDetectFaceRectanglesRequest()
        let salient = VNGenerateObjectnessBasedSaliencyImageRequest()
        let animals = VNRecognizeAnimalsRequest()
        try? handler.perform([faces, salient, animals])
        let faceBoxes = (faces.results ?? []).map { $0.boundingBox }
        let heads = faceBoxes.map { $0.insetBy(dx: -$0.width * 0.5, dy: -$0.height * 0.5) }
        var out: [Seen] = []
        for a in animals.results ?? [] {
            guard let l = a.labels.first, l.confidence > 0.6 else { continue }
            out.append(Seen(text: l.identifier.capitalized, box: screen(a.boundingBox), held: false))
        }
        let objects = (salient.results?.first?.salientObjects ?? []).sorted { $0.confidence > $1.confidence }.prefix(3)
        for o in objects {
            let b = o.boundingBox
            // Skip the person: a box that's mostly the frame, or one built around a face.
            if b.width * b.height > 0.55 { continue }
            if faceBoxes.contains(where: { f in let i = f.intersection(b); return !i.isNull && i.width * i.height > 0.5 * f.width * f.height && b.width * b.height < 4 * f.width * f.height + 0.05 }) { continue }
            if heads.contains(where: { h in let i = h.intersection(b); return !i.isNull && i.width * i.height > 0.5 * b.width * b.height }) { continue }
            if out.contains(where: { iou(screen(b), $0.box) > 0.4 }) { continue }
            let cls = VNClassifyImageRequest()
            cls.regionOfInterest = b.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            try? handler.perform([cls])
            guard let top = (cls.results ?? []).first(where: { !vague.contains($0.identifier) && $0.confidence > 0.3 }) else { continue }
            let text = top.identifier.replacingOccurrences(of: "_", with: " ").capitalized
            // Held up: below the face line and not touching the frame's top (rough, but picks the thing in your hand).
            let held = !faceBoxes.isEmpty && b.maxY < 0.95
            out.append(Seen(text: text, box: screen(b), held: held))
        }
        return (out, heads.map(screen))
    }

    /// Vision rect (bottom-left origin, raw camera) → top-left origin, mirrored like the preview.
    static func screen(_ r: CGRect) -> CGRect {
        CGRect(x: 1 - r.maxX, y: 1 - r.maxY, width: r.width, height: r.height)
    }

    static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull else { return 0 }
        let ia = i.width * i.height
        return ia / (a.width * a.height + b.width * b.height - ia)
    }

    // MARK: captions (speech)

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let speechLock = NSLock()
    private var speechReq: SFSpeechAudioBufferRecognitionRequest?   // speechLock
    private var speechTask: SFSpeechRecognitionTask?
    private var speechGen = 0
    private var current = ""            // this segment's words so far
    private var lastChange = Date()
    private var pauseTimer: Timer?
    private var sentWords = 0           // words of `current` already given to the graphics brain
    private var recent = ""             // the last ~40 words, for the brain's context

    private func startSpeech() {
        SFSpeechRecognizer.requestAuthorization { st in
            DispatchQueue.main.async {
                guard st == .authorized else { self.model.status = "Turn on Speech Recognition for Ollie for captions"; return }
                self.newSegment()
                self.pauseTimer?.invalidate()
                self.pauseTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.tick() }
            }
        }
    }

    private func stopSpeech() {
        pauseTimer?.invalidate(); pauseTimer = nil
        speechGen += 1
        speechLock.lock(); let r = speechReq; speechReq = nil; speechLock.unlock()
        r?.endAudio()
        speechTask?.cancel(); speechTask = nil
        current = ""; recent = ""; sentWords = 0
    }

    private func newSegment() {
        guard isOn, let recognizer, recognizer.isAvailable else { return }
        speechTask?.cancel()
        speechGen += 1
        let gen = speechGen
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        req.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        speechLock.lock(); let old = speechReq; speechReq = req; speechLock.unlock()
        old?.endAudio()
        current = ""; sentWords = 0
        speechTask = recognizer.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, self.isOn, gen == self.speechGen else { return }
                if let result {
                    let t = result.bestTranscription.formattedString.trimmed
                    if t != self.current { self.current = t; self.lastChange = Date(); self.showCaption() }
                    if result.isFinal { self.endSegment() }
                } else if error != nil {
                    // "No speech detected" after a quiet spell, or the task timing out: just keep going.
                    if !self.current.isEmpty { self.endSegment(); return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        if self.isOn, gen == self.speechGen { self.newSegment() }
                    }
                }
            }
        }
    }

    /// Every 0.2 s: a pause (or a long run of words) ends the segment; idle captions fade.
    private func tick() {
        guard isOn else { return }
        if quietUntil != .distantPast, quietUntil != .distantFuture, Date() > quietUntil {
            quietUntil = .distantPast
            if !pttActive { dropSegment = false; model.caption = ""; newSegment() }
        }
        let quiet = Date().timeIntervalSince(lastChange)
        if !current.isEmpty && quiet > 1.1 { endSegment(); return }
        // Long run without a pause: still give the producer the new words now and then.
        let words = current.split(separator: " ")
        if !dropSegment, !pttActive, words.count - sentWords >= 14 { produce(words.suffix(words.count - sentWords).joined(separator: " ")); sentWords = words.count }
        // A recognizer task left running too long can time out: recycle it while you're quiet.
        if current.isEmpty && quiet > 50 { lastChange = Date(); newSegment() }
        if quiet > 3.5 && !model.caption.isEmpty && current.isEmpty { model.caption = "" }
    }

    private func endSegment() {
        let said = current.trimmed
        newSegment()
        if dropSegment {
            if !pttActive && quietUntil == .distantPast { dropSegment = false }
            model.caption = ""
            return
        }
        guard !said.isEmpty, !pttActive else { return }
        olog("reporter: heard \"\(said.prefix(80))\"")
        let norm = said.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
        let words = norm.components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted).filter { !$0.isEmpty }
        // "…and that's a wrap." / "exit reporter mode" ends it, said on camera too.
        let tail = words.suffix(4).joined(separator: " ")
        if Self.match(Array(words.suffix(3))) == false || Self.match(Array(words.suffix(4))) == false
            || tail.hasSuffix("that's a wrap") || tail.hasSuffix("reporter mode off") {
            stop(); return
        }
        let all = said.split(separator: " ")
        if all.count > sentWords { produce(all.suffix(all.count - sentWords).joined(separator: " ")) }
    }

    private func showCaption() {
        guard model.showCaptions, !pttActive, !dropSegment else { return }
        model.caption = Self.tail(current, max: 120)
    }

    /// The end of the text, cut at a word, at most `max` characters (two caption lines).
    static func tail(_ s: String, max: Int) -> String {
        guard s.count > max else { return s }
        let cut = String(s.suffix(max))
        if let sp = cut.firstIndex(of: " ") { return String(cut[cut.index(after: sp)...]) }
        return cut
    }

    /// Test hook: as if these words were said on camera.
    func pretend(_ text: String) {
        guard isOn else { return }
        model.caption = Self.tail(text, max: 120)
        lastChange = Date()
        produce(text)
    }

    // MARK: graphics

    private func produce(_ fresh: String) {
        let context = recent
        recent = Self.tail((recent + " " + fresh).trimmed, max: 260)
        brain.ask(new: fresh, earlier: context, shown: model.shown.suffix(8).joined(separator: ", ")) { [weak self] g in
            guard let self, self.isOn, let g else { return }
            self.render(g)
        }
    }

    private func render(_ g: [String: Any]) {
        let type = (g["type"] as? String ?? "").lowercased()
        let title = (g["title"] as? String)?.trimmed ?? ""
        let subtitle = (g["subtitle"] as? String)?.trimmed ?? ""
        olog("reporter: graphic \(type) \(title.isEmpty ? (g["query"] as? String ?? g["text"] as? String ?? "") : title)")
        switch type {
        case "photo":
            let query = (g["query"] as? String)?.trimmed ?? title
            guard !query.isEmpty else { return }
            model.shown.append(title.isEmpty ? query : title)
            ReporterMedia.photo(query) { [weak self] img, pageTitle, desc in
                guard let self, self.isOn else { return }
                let t = title.isEmpty ? (pageTitle ?? query) : title
                guard img != nil || !subtitle.isEmpty else { return }
                self.model.show(.init(kind: .photo, title: t, subtitle: subtitle.isEmpty ? (desc ?? "") : subtitle, image: img))
            }
        case "map":
            let place = (g["place"] as? String)?.trimmed ?? title
            guard !place.isEmpty else { return }
            model.shown.append("map of \(place)")
            ReporterMedia.map(place) { [weak self] img in
                guard let self, self.isOn, let img else { return }
                self.model.show(.init(kind: .map, title: title.isEmpty ? place : title, subtitle: subtitle, image: img))
            }
        case "stat":
            let value = (g["value"] as? String)?.trimmed ?? ""
            guard !value.isEmpty else { return }
            let label = (g["label"] as? String)?.trimmed ?? title
            model.shown.append("\(value) \(label)")
            model.show(.init(kind: .stat, title: value, subtitle: label))
        case "list":
            let items = (g["items"] as? [Any] ?? []).compactMap { ($0 as? String)?.trimmed }.filter { !$0.isEmpty }.prefix(4)
            guard !items.isEmpty else { return }
            model.shown.append(title.isEmpty ? "list" : title)
            model.show(.init(kind: .list, title: title, subtitle: "", items: Array(items)))
        case "stock":
            let q = (g["q"] as? String)?.trimmed ?? title
            guard !q.isEmpty else { return }
            model.shown.append("\(q) stock")
            DispatchQueue.global(qos: .userInitiated).async {
                guard let sym = try? Stocks.resolve(q), let quote = try? Stocks.fetch(sym, range: "1d") else { return }
                DispatchQueue.main.async {
                    guard self.isOn else { return }
                    let pct = String(format: "%@%.2f%%", quote.percent >= 0 ? "+" : "", quote.percent)
                    self.model.show(.init(kind: .stock, title: quote.name, subtitle: "\(quote.symbol)  \(Stocks.fmt(quote.price))  \(pct)",
                                          points: quote.points.map { $0.v }, up: quote.percent >= 0))
                }
            }
        case "name":
            let name = (g["name"] as? String)?.trimmed ?? ""
            guard !name.isEmpty else { return }
            model.shown.append("name \(name)")
            model.showLowerThird(name: name, role: (g["role"] as? String)?.trimmed ?? "")
        case "label":
            let text = (g["text"] as? String)?.trimmed ?? title
            guard !text.isEmpty else { return }
            model.pin(text)
        default:
            break
        }
    }
}

// MARK: - window + camera view

final class ReporterWindow: NSWindow {
    var onClose: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { onClose?() }
    override func performClose(_ sender: Any?) { onClose?() }
    override func close() { let c = onClose; onClose = nil; super.close(); c?() }
}

/// The camera picture, mirrored, filling the window (cropped to fit). A layer-hosting view: its layer is the preview.
final class ReporterPreviewView: NSView {
    private let preview = AVCaptureVideoPreviewLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        preview.videoGravity = .resizeAspectFill
        preview.backgroundColor = NSColor.black.cgColor
        layer = preview
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func attach(_ s: AVCaptureSession) {
        preview.session = s
        if let c = preview.connection, c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = true
        }
    }
}

// MARK: - what's on screen

final class ReporterModel: ObservableObject {
    struct Tag: Identifiable, Equatable {
        let id: Int
        var text: String
        var box: CGRect          // normalized, top-left origin, mirrored (as seen)
        var pinned: Bool         // said out loud ("this is my new camera")
        var seen: Int = 1
        var missed: Int = 0
        var auto = ""            // what Vision calls it
    }
    struct Graphic: Identifiable {
        enum Kind { case photo, map, stat, list, stock }
        let id = UUID()
        var kind: Kind
        var title: String
        var subtitle: String
        var image: NSImage? = nil
        var items: [String] = []
        var points: [Double] = []
        var up = true
    }

    @Published var caption = ""
    @Published var labels: [Tag] = []
    @Published var graphic: Graphic?
    @Published var lowerThird: (name: String, role: String)?
    @Published var imageSize = CGSize(width: 1280, height: 720)
    @Published var status = ""
    @Published var showLabels = true
    @Published var showCaptions = true
    @Published var startedAt = Date()
    var shown: [String] = []
    var faces: [CGRect] = []   // heads in view (normalized, top-left origin, mirrored)

    private var nextId = 0
    private var pinnedText: (text: String, until: Date)?
    private var graphicTimer: Timer?
    private var lowerTimer: Timer?

    func reset() {
        caption = ""; labels = []; graphic = nil; lowerThird = nil; status = ""; shown = []
        showLabels = true; showCaptions = true; pinnedText = nil
        graphicTimer?.invalidate(); lowerTimer?.invalidate()
    }

    /// New Vision results: keep each tag on its object (by overlap), so labels don't flicker.
    func update(_ found: [Reporter.Seen]) {
        if let p = pinnedText, p.until < Date() { pinnedText = nil; labels.removeAll { $0.pinned } }
        if found.isEmpty && pinnedText == nil && labels.isEmpty { return }
        guard showLabels else { if !labels.isEmpty { labels = [] }; return }
        var next: [Tag] = []
        var used = Set<Int>()
        for f in found {
            if let i = labels.firstIndex(where: { !used.contains($0.id) && Reporter.iou($0.box, f.box) > 0.25 }) {
                var t = labels[i]
                used.insert(t.id)
                t.box = f.box
                t.seen += 1
                t.missed = 0
                t.auto = f.text
                if !t.pinned { t.text = f.text }   // the classifier may change its mind
                next.append(t)
            } else {
                nextId += 1
                next.append(Tag(id: nextId, text: f.text, box: f.box, pinned: false, auto: f.text))
            }
        }
        // Lost for a moment: keep it a few frames.
        for t in labels where !used.contains(t.id) && t.missed < 3 {
            var k = t; k.missed += 1; next.append(k)
        }
        // A spoken label sits on the thing held up: the biggest thing in view that isn't a head, else just below the face.
        if let p = pinnedText {
            next.removeAll { $0.pinned && $0.id < 0 }
            for i in next.indices where next[i].pinned { next[i].pinned = false; next[i].seen = 2; next[i].text = next[i].auto }
            let things = next.indices.filter { next[$0].missed == 0 && !onHead(next[$0].box) }
            if let i = things.max(by: { area(next[$0].box) < area(next[$1].box) }) {
                next[i].text = p.text
                next[i].pinned = true
                next[i].seen = 99
            } else {
                next.append(Tag(id: -1, text: p.text, box: heldSpot(), pinned: true, seen: 99))
            }
        }
        labels = next
    }

    private func area(_ r: CGRect) -> CGFloat { r.width * r.height }

    private func onHead(_ r: CGRect) -> Bool {
        faces.contains { f in let i = f.intersection(r); return !i.isNull && area(i) > 0.3 * area(r) }
    }

    /// Where something held up to the camera usually is: under the face (or the middle, with no face in view).
    private func heldSpot() -> CGRect {
        guard let f = faces.max(by: { area($0) < area($1) }) else { return CGRect(x: 0.36, y: 0.5, width: 0.28, height: 0.2) }
        let w = max(f.width, 0.2), y = min(f.maxY + 0.02, 0.75)
        return CGRect(x: min(max(f.midX - w / 2, 0.02), 0.98 - w), y: y, width: w, height: 0.2)
    }

    /// "This is my new camera" → "New camera" on the thing in view for 20 s.
    func pin(_ text: String) {
        pinnedText = (text, Date().addingTimeInterval(20))
        update([])   // shows it now; the next Vision frame moves it onto the thing
    }

    func show(_ g: Graphic) {
        withAnimation(.easeOut(duration: 0.25)) { graphic = g }
        graphicTimer?.invalidate()
        graphicTimer = Timer.scheduledTimer(withTimeInterval: g.kind == .stat ? 7 : 10, repeats: false) { [weak self] _ in
            withAnimation(.easeIn(duration: 0.3)) { self?.graphic = nil }
        }
    }

    func showLowerThird(name: String, role: String) {
        withAnimation(.easeOut(duration: 0.25)) { lowerThird = (name, role) }
        lowerTimer?.invalidate()
        lowerTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            withAnimation(.easeIn(duration: 0.3)) { self?.lowerThird = nil }
        }
    }
}

struct ReporterOverlay: View {
    @EnvironmentObject var m: ReporterModel

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let u = max(0.6, size.width / 1280)   // scale with the window
            ZStack(alignment: .topLeading) {
                // Tags on things in view.
                ForEach(m.labels.filter { $0.seen >= 2 }) { t in
                    let r = rect(t.box, in: size)
                    tag(t.text, pinned: t.pinned, u: u)
                        .fixedSize()
                        .position(x: r.midX, y: max(18 * u, r.minY - 4 * u))
                        .animation(.linear(duration: 0.25), value: t.box)
                }

                // Live bug, top left.
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    HStack(spacing: 8 * u) {
                        Text("LIVE").font(.system(size: 13 * u, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 8 * u).padding(.vertical, 3 * u)
                            .background(Color(red: 0.85, green: 0.12, blue: 0.12))
                        Text(Self.clock(ctx.date.timeIntervalSince(m.startedAt)))
                            .font(.system(size: 13 * u, weight: .medium).monospacedDigit()).foregroundStyle(.white)
                    }
                    .padding(.horizontal, 6 * u).padding(.vertical, 4 * u)
                    .background(Color.black.opacity(0.6))
                }
                .padding(.leading, 20 * u).padding(.top, 34 * u)

                // Graphic, right side.
                if let g = m.graphic {
                    graphic(g, u: u)
                        .frame(width: size.width * 0.34)
                        .position(x: size.width - size.width * 0.17 - 24 * u, y: size.height * 0.4)
                        .transition(.opacity)
                }

                VStack(alignment: .leading, spacing: 10 * u) {
                    Spacer()
                    if let lt = m.lowerThird {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(lt.name).font(.system(size: 26 * u, weight: .bold)).foregroundStyle(.black)
                                .padding(.horizontal, 14 * u).padding(.vertical, 6 * u).background(Color.white)
                            if !lt.role.isEmpty {
                                Text(lt.role.uppercased()).font(.system(size: 14 * u, weight: .semibold)).foregroundStyle(.white)
                                    .padding(.horizontal, 14 * u).padding(.vertical, 5 * u).background(Color(white: 0.1))
                            }
                        }
                        .padding(.leading, 40 * u)
                        .transition(.opacity)
                    }
                    if m.showCaptions && !m.caption.isEmpty {
                        Text(m.caption)
                            .font(.system(size: 28 * u, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16 * u).padding(.vertical, 8 * u)
                            .background(Color.black.opacity(0.75))
                            .frame(maxWidth: size.width * 0.8)
                            .frame(maxWidth: .infinity)
                    }
                    if !m.status.isEmpty {
                        Text(m.status).font(.system(size: 14 * u)).foregroundStyle(.white.opacity(0.8))
                            .padding(6 * u).background(Color.black.opacity(0.6)).frame(maxWidth: .infinity)
                    }
                }
                .padding(.bottom, 36 * u)
                .frame(width: size.width, height: size.height)
            }
        }
        .allowsHitTesting(false)
    }

    /// Normalized box (top-left origin, mirrored) → view points, for a picture that fills the view (cropped).
    private func rect(_ b: CGRect, in v: CGSize) -> CGRect {
        let img = m.imageSize
        let s = max(v.width / img.width, v.height / img.height)
        let w = img.width * s, h = img.height * s
        let ox = (v.width - w) / 2, oy = (v.height - h) / 2
        return CGRect(x: ox + b.minX * w, y: oy + b.minY * h, width: b.width * w, height: b.height * h)
    }

    private func tag(_ text: String, pinned: Bool, u: CGFloat) -> some View {
        Text(text)
            .font(.system(size: (pinned ? 18 : 14) * u, weight: .semibold))
            .foregroundStyle(pinned ? .black : .white)
            .padding(.horizontal, 8 * u).padding(.vertical, 4 * u)
            .background(pinned ? Color.white : Color.black.opacity(0.7))
    }

    @ViewBuilder
    private func graphic(_ g: ReporterModel.Graphic, u: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8 * u) {
            switch g.kind {
            case .photo, .map:
                if let img = g.image {
                    Color.clear
                        .aspectRatio(4 / 3, contentMode: .fit)
                        .overlay(Image(nsImage: img).resizable().aspectRatio(contentMode: .fill))
                        .clipped()
                }
                Text(g.title).font(.system(size: 24 * u, weight: .bold)).foregroundStyle(.white).lineLimit(2)
                if !g.subtitle.isEmpty {
                    Text(g.subtitle).font(.system(size: 15 * u)).foregroundStyle(.white.opacity(0.7)).lineLimit(3)
                }
            case .stat:
                Text(g.title).font(.system(size: 56 * u, weight: .bold)).foregroundStyle(.white)
                    .minimumScaleFactor(0.4).lineLimit(1)
                if !g.subtitle.isEmpty {
                    Text(g.subtitle).font(.system(size: 17 * u)).foregroundStyle(.white.opacity(0.75)).lineLimit(3)
                }
            case .list:
                if !g.title.isEmpty { Text(g.title).font(.system(size: 22 * u, weight: .bold)).foregroundStyle(.white) }
                ForEach(Array(g.items.enumerated()), id: \.offset) { i, it in
                    HStack(alignment: .firstTextBaseline, spacing: 10 * u) {
                        Text("\(i + 1)").font(.system(size: 16 * u, weight: .bold)).foregroundStyle(.white.opacity(0.5))
                        Text(it).font(.system(size: 18 * u)).foregroundStyle(.white)
                    }
                }
            case .stock:
                Text(g.title).font(.system(size: 22 * u, weight: .bold)).foregroundStyle(.white).lineLimit(1)
                Text(g.subtitle).font(.system(size: 16 * u, weight: .medium).monospacedDigit())
                    .foregroundStyle(g.up ? Color(red: 0.2, green: 0.78, blue: 0.4) : Color(red: 0.95, green: 0.33, blue: 0.3))
                ReporterSpark(points: g.points, up: g.up).frame(height: 110 * u)
            }
        }
        .padding(16 * u)
        .background(Color(white: 0.07))
        .clipShape(RoundedRectangle(cornerRadius: 6 * u))
    }

    static func clock(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

struct ReporterSpark: View {
    let points: [Double]
    let up: Bool
    var body: some View {
        GeometryReader { geo in
            if points.count > 1, let lo = points.min(), let hi = points.max() {
                Path { p in
                    let span = max(hi - lo, 1e-9)
                    for (i, v) in points.enumerated() {
                        let pt = CGPoint(x: geo.size.width * CGFloat(i) / CGFloat(points.count - 1),
                                         y: geo.size.height * (1 - CGFloat((v - lo) / span)))
                        i == 0 ? p.move(to: pt) : p.addLine(to: pt)
                    }
                }
                .stroke(up ? Color(red: 0.2, green: 0.78, blue: 0.4) : Color(red: 0.95, green: 0.33, blue: 0.3), lineWidth: 2)
            }
        }
    }
}

// MARK: - pictures and maps

enum ReporterMedia {
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 6
        c.httpAdditionalHeaders = ["User-Agent": "Ollie/1.0 (personal macOS assistant)"]
        return URLSession(configuration: c)
    }()

    /// The lead picture of the best Wikipedia match. Calls back on main with (image, page title, short description).
    static func photo(_ query: String, _ done: @escaping (NSImage?, String?, String?) -> Void) {
        var c = URLComponents(string: "https://en.wikipedia.org/w/api.php")!
        c.queryItems = [
            .init(name: "action", value: "query"), .init(name: "format", value: "json"), .init(name: "formatversion", value: "2"),
            .init(name: "generator", value: "search"), .init(name: "gsrsearch", value: query), .init(name: "gsrlimit", value: "1"),
            .init(name: "prop", value: "pageimages|description"), .init(name: "piprop", value: "thumbnail"),
            .init(name: "pithumbsize", value: "900"), .init(name: "redirects", value: "1"),
        ]
        session.dataTask(with: c.url!) { data, _, _ in
            guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let page = ((obj["query"] as? [String: Any])?["pages"] as? [[String: Any]])?.first else {
                return DispatchQueue.main.async { done(nil, nil, nil) }
            }
            let title = page["title"] as? String
            let desc = (page["description"] as? String).map { $0.prefix(1).uppercased() + $0.dropFirst() }
            guard let src = (page["thumbnail"] as? [String: Any])?["source"] as? String, let url = URL(string: src) else {
                return DispatchQueue.main.async { done(nil, title, desc) }
            }
            session.dataTask(with: url) { d, _, _ in
                let img = d.flatMap { NSImage(data: $0) }
                DispatchQueue.main.async { done(img, title, desc) }
            }.resume()
        }.resume()
    }

    /// A plain dark map of the place with a dot on it.
    static func map(_ place: String, _ done: @escaping (NSImage?) -> Void) {
        CLGeocoder().geocodeAddressString(place) { marks, err in
            guard let mark = marks?.first, let loc = mark.location else {
                olog("reporter: couldn't find \"\(place)\" on the map: \(err?.localizedDescription ?? "no match")")
                return done(nil)
            }
            let radius = (mark.region as? CLCircularRegion)?.radius ?? 20_000
            let span = min(max(radius * 4, 3_000), 4_000_000)
            let o = MKMapSnapshotter.Options()
            o.region = MKCoordinateRegion(center: loc.coordinate, latitudinalMeters: span, longitudinalMeters: span * 4 / 3)
            o.size = NSSize(width: 640, height: 480)
            o.appearance = NSAppearance(named: .darkAqua)
            MKMapSnapshotter(options: o).start(with: .main) { snap, err in
                guard let snap else { olog("reporter: map snapshot failed: \(err?.localizedDescription ?? "?")"); return done(nil) }
                let img = snap.image
                let out = NSImage(size: img.size)
                out.lockFocus()
                img.draw(at: .zero, from: .zero, operation: .copy, fraction: 1)
                let p = snap.point(for: loc.coordinate)
                let dot = NSRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)
                NSColor.white.setFill(); NSBezierPath(ovalIn: dot.insetBy(dx: -3, dy: -3)).fill()
                NSColor(red: 0.85, green: 0.12, blue: 0.12, alpha: 1).setFill(); NSBezierPath(ovalIn: dot).fill()
                out.unlockFocus()
                done(out)
            }
        }
    }
}

// MARK: - the producer (picks graphics from the words)

/// A small fast model that reads the newest words and says what (if anything) to put on screen. One request at a time;
/// words that arrive meanwhile are merged into the next one. Main build: a warm `claude -p --model haiku` process with no
/// tools (stream-json, so each request skips startup). Ollie Local: the local model.
final class ReporterBrain {
    static let prompt = """
    You are the graphics producer for a live video. A person is talking on camera and you see the newest words of the \
    live transcript (speech recognition, so words can be misheard). Decide if one on-screen graphic would help viewers \
    right now. Reply with ONLY one JSON object, nothing else.

    {"g": null} when nothing concrete is being talked about, for small talk, or when that topic is already in SHOWN.
    Otherwise {"g": {...}} with exactly one of:
    - {"type":"photo","query":"<Wikipedia article title>","title":"<2-5 words>","subtitle":"<one short true fact, max 9 words>"} \
    for a specific thing: a place, landmark, person, animal, food, product, team, event, invention.
    - {"type":"map","place":"<geocodable place, e.g. Lisbon, Portugal>","title":"<place name>"} when they talk about where \
    a city, country or region is, or travelling there. A famous landmark gets a photo instead.
    - {"type":"stat","value":"<number with its unit, e.g. 330 m>","label":"<what it is, max 8 words>"} when they say a \
    striking number.
    - {"type":"list","title":"<2-4 words>","items":["...","..."]} (2-4 items of 1-4 words) when they list things or steps.
    - {"type":"stock","q":"<ticker or company>"} when they talk about a company's stock or a crypto price.
    - {"type":"name","name":"<their name>","role":"<what they said they are, e.g. Reporter>"} when the speaker introduces \
    themself ("I'm Raul, reporting live from...").
    - {"type":"label","text":"<1-4 words, capitalized>"} when they show something to the camera and say what it is \
    ("this is my new camera" -> "New camera", "look at my dog Max" -> "Max").
    Rules: only facts you are sure of (leave subtitle empty if unsure). Never repeat a topic in SHOWN. No emoji.
    """

    private var proc: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var busy = false
    private var asks = 0
    private var waiting: (new: String, earlier: String, shown: String)?
    private var done: (([String: Any]?) -> Void)?
    private var timeout: DispatchWorkItem?

    func warmUp() {
        #if !OLLIE_LOCAL
        if proc?.isRunning != true { launch() }
        #endif
    }

    func stop() {
        waiting = nil
        done = nil
        busy = false
        timeout?.cancel()
        proc?.terminate()
        proc = nil
        input = nil
    }

    /// Main thread. Calls back on main with the graphic, or nil for none.
    func ask(new: String, earlier: String, shown: String, _ cb: @escaping ([String: Any]?) -> Void) {
        if busy {
            // Merge: the producer sees everything said meanwhile in one go.
            let w = waiting
            waiting = (((w?.new ?? "") + " " + new).trimmed, w?.earlier ?? earlier, shown)
            done = cb
            return
        }
        busy = true
        done = cb
        let msg = "SHOWN: \(shown.isEmpty ? "nothing yet" : shown)\nEARLIER: \(earlier.isEmpty ? "-" : earlier)\nNEW: \(new)"
        let t0 = Date()
        let finish: (String?) -> Void = { [weak self] text in
            guard let self else { return }
            self.timeout?.cancel()
            let g = Self.parse(text ?? "")
            olog("reporter: producer \(Int(Date().timeIntervalSince(t0) * 1000)) ms → \((text ?? "nil").prefix(140))")
            let cb = self.done
            self.done = nil
            self.busy = false
            cb?(g)
            if let w = self.waiting { self.waiting = nil; self.ask(new: w.new, earlier: w.earlier, shown: w.shown, cb ?? { _ in }) }
        }
        #if OLLIE_LOCAL
        LocalBridge.complete(system: Self.prompt, user: msg) { text in DispatchQueue.main.async { finish(text) } }
        #else
        asks += 1
        if asks > 40 { proc?.terminate(); proc = nil; asks = 1 }   // keep its context small
        if proc?.isRunning != true { launch() }
        guard let input else { finish(nil); return }
        replyHandler = finish
        let line: [String: Any] = ["type": "user", "message": ["role": "user", "content": msg]]
        guard var d = try? JSONSerialization.data(withJSONObject: line) else { finish(nil); return }
        d.append(0x0A)
        try? input.write(contentsOf: d)
        let to = DispatchWorkItem { [weak self] in
            guard let self, self.busy else { return }
            olog("reporter: producer timed out")
            self.proc?.terminate(); self.proc = nil
            self.replyHandler = nil
            finish(nil)
        }
        timeout = to
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: to)
        #endif
    }

    private var replyHandler: ((String?) -> Void)?

    static func parse(_ text: String) -> [String: Any]? {
        guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b,
              let obj = try? JSONSerialization.jsonObject(with: Data(text[a...b].utf8)) as? [String: Any] else { return nil }
        return obj["g"] as? [String: Any]
    }

    #if !OLLIE_LOCAL
    private func launch() {
        guard let claude = AgentBridge.claudePath() else { olog("reporter: no claude CLI"); return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: claude)
        p.arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                       "--model", "haiku", "--system-prompt", Self.prompt, "--tools", "",
                       "--strict-mcp-config", "--disable-slash-commands", "--setting-sources", "project",
                       "--no-session-persistence"]
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ollie-reporter", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        p.currentDirectoryURL = tmp
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        p.environment = env
        let inp = Pipe(), out = Pipe()
        p.standardInput = inp
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        buffer = Data()
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            DispatchQueue.main.async { self?.read(d) }
        }
        do {
            try p.run()
            proc = p
            input = inp.fileHandleForWriting
            olog("reporter: producer started")
        } catch {
            olog("reporter: producer failed to start: \(error.localizedDescription)")
        }
    }

    /// The reply is the assistant message (no need to wait for the late `result` event).
    private func read(_ d: Data) {
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  obj["type"] as? String == "assistant",
                  let content = (obj["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            let text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
            guard !text.isEmpty, let h = replyHandler else { continue }
            replyHandler = nil
            h(text)
        }
    }
    #endif
}
