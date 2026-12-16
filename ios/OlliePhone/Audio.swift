import AVFoundation
import Speech

/// The mic, while you hold the talk button: keeps a 16 kHz mono recording for the Mac's Whisper, and shows what the
/// phone's own recognizer hears as you talk (the fallback transcript if the Mac can't transcribe).
@MainActor
final class Recorder: ObservableObject {
    @Published private(set) var recording = false
    @Published private(set) var live = ""
    @Published private(set) var level: Float = 0

    private let engine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let pcm = PCMBuffer()
    private var finalText: String?

    static let rate: Double = 16000

    /// Asks for the mic (and speech recognition, which is optional) the first time.
    /// `asked`: a permission prompt was shown just now.
    func permissions() async -> (granted: Bool, asked: Bool) {
        var asked = false
        if AVAudioApplication.shared.recordPermission == .undetermined { asked = true }
        let mic = await AVAudioApplication.requestRecordPermission()
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            asked = true
            await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { _ in c.resume() } }
        }
        return (mic, asked)
    }

    func start() throws {
        guard !recording else { return }
        try AVAudioSession.sharedInstance().setActive(true)
        pcm.reset()
        live = ""
        finalText = nil

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Self.rate, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: format, to: target) else {
            throw NSError(domain: "Ollie", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone."])
        }

        if SFSpeechRecognizer.authorizationStatus() == .authorized, let recognizer, recognizer.isAvailable {
            let r = SFSpeechAudioBufferRecognitionRequest()
            r.shouldReportPartialResults = true
            if recognizer.supportsOnDeviceRecognition { r.requiresOnDeviceRecognition = true }
            request = r
            task = recognizer.recognitionTask(with: r) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let done = result?.isFinal == true || error != nil
                Task { @MainActor in
                    guard let self else { return }
                    if let text { self.live = text }
                    if done { self.finalText = text ?? self.live }
                }
            }
        }

        let req = request, store = pcm
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buf, _ in
            req?.append(buf)
            store.append(buf, converter: converter, target: target)
            let lvl = Self.rms(buf)
            Task { @MainActor in self?.level = lvl }
        }
        engine.prepare()
        try engine.start()
        recording = true
    }

    /// Stop and hand back the recording (WAV) and the phone's transcript.
    func stop() async -> (wav: Data, text: String) {
        guard recording else { return (Data(), "") }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        recording = false
        level = 0
        request?.endAudio()
        // The recognizer's final words come a moment after the audio ends.
        for _ in 0..<12 where finalText == nil && task != nil { try? await Task.sleep(nanoseconds: 60_000_000) }
        let text = (finalText ?? live).trimmingCharacters(in: .whitespacesAndNewlines)
        task?.cancel(); task = nil; request = nil
        return (Self.wav(pcm.take(), rate: Int(Self.rate)), text)
    }

    func cancel() {
        guard recording else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        recording = false
        level = 0
        task?.cancel(); task = nil; request = nil
        live = ""
    }

    nonisolated private static func rms(_ b: AVAudioPCMBuffer) -> Float {
        guard let ch = b.floatChannelData?[0], b.frameLength > 0 else { return 0 }
        var s: Float = 0
        for i in 0..<Int(b.frameLength) { s += ch[i] * ch[i] }
        return min(1, sqrt(s / Float(b.frameLength)) * 8)
    }

    static func wav(_ samples: Data, rate: Int) -> Data {
        var d = Data("RIFF".utf8)
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        u32(36 + samples.count)
        d.append(Data("WAVEfmt ".utf8))
        u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append(Data("data".utf8))
        u32(samples.count)
        d.append(samples)
        return d
    }
}

/// 16 kHz Int16 samples, filled from the audio thread.
final class PCMBuffer: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()

    func reset() { lock.lock(); data = Data(); lock.unlock() }

    func take() -> Data { lock.lock(); defer { lock.unlock() }; return data }

    func append(_ buf: AVAudioPCMBuffer, converter: AVAudioConverter, target: AVAudioFormat) {
        let ratio = target.sampleRate / buf.format.sampleRate
        let cap = AVAudioFrameCount(Double(buf.frameLength) * ratio + 32)
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return }
        var given = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buf
        }
        guard err == nil, out.frameLength > 0, let p = out.int16ChannelData?[0] else { return }
        lock.lock()
        data.append(Data(bytes: p, count: Int(out.frameLength) * 2))
        lock.unlock()
    }
}

/// Says Ollie's lines one after another: in Ollie's own voice from the Mac when it can, else the phone's.
@MainActor
final class Speaker: NSObject, ObservableObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    @Published private(set) var speaking = false
    var fetch: ((String) async -> Data?)?

    private var queue: [(text: String, audio: Task<Data?, Never>)] = []
    private var player: AVAudioPlayer?
    private let synth = AVSpeechSynthesizer()
    private var generation = 0

    override init() {
        super.init()
        synth.delegate = self
    }

    func say(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let f = fetch
        queue.append((t, Task { await f?(t) }))   // fetched now, so the next line is ready when this one ends
        if !speaking { next() }
    }

    func stop() {
        generation += 1
        queue.forEach { $0.audio.cancel() }
        queue.removeAll()
        player?.stop(); player = nil
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        speaking = false
    }

    private func next() {
        guard !queue.isEmpty else { speaking = false; return }
        speaking = true
        let item = queue.removeFirst()
        let g = generation
        Task {
            let d = await item.audio.value
            guard g == self.generation else { return }
            if let d, let p = try? AVAudioPlayer(data: d) {
                self.player = p
                p.delegate = self
                p.play()
            } else {
                let u = AVSpeechUtterance(string: item.text)
                u.voice = AVSpeechSynthesisVoice(language: "en-US")
                self.synth.speak(u)
            }
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.next() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.next() }
    }
}
