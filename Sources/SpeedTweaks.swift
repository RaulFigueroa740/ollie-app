import Foundation

/// Small latency fixes from the Dec 18 speed audit, kept out of main.swift so merges stay easy.
enum SpeedTweaks {
    /// A line to say, cut into clips Kokoro renders quickly. Kokoro takes ~10 ms a character and renders one
    /// clip at a time: a 300-character "Claude's done. …" line took 3.3–3.7 s as one clip, past VoiceIO's 3 s
    /// cutoff, and came out in the system voice. Short lines come back whole. Pieces are sentences, merged
    /// while short (< 60 chars) so the voice doesn't stop and start on every few words; a sentence over 180
    /// characters is cut at a comma or space. The first piece is kept under 100 characters.
    static func voiceChunks(_ text: String) -> [String] {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count > 160 else { return [text] }
        var sentences: [String] = []
        var rest = Substring(t.replacingOccurrences(of: "\n", with: " "))
        while let r = rest.range(of: #"[.!?…]+["'”’)\]]*\s+"#, options: .regularExpression) {
            let s = rest[..<r.upperBound].trimmingCharacters(in: .whitespaces)
            if !s.isEmpty { sentences.append(s) }
            rest = rest[r.upperBound...]
        }
        let tail = rest.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { sentences.append(tail) }
        var pieces: [String] = []
        for s in sentences { pieces += cut(s, max: 180) }
        var out: [String] = []
        for p in pieces {
            // The first piece stays short so the voice starts fast (~0.3 s); later ones render while it plays.
            let cap = out.count == 1 ? 100 : 200
            if let last = out.last, last.count < 60, last.count + p.count < cap { out[out.count - 1] = last + " " + p }
            else { out.append(p) }
        }
        return out.isEmpty ? [text] : out
    }

    /// Cut a long sentence at the last comma (else space) before `max` characters, repeatedly.
    private static func cut(_ s: String, max: Int) -> [String] {
        var out: [String] = []
        var rest = s
        while rest.count > max {
            let head = String(rest.prefix(max))
            let at = head.range(of: ", ", options: .backwards).map { $0.upperBound }
                ?? head.range(of: " ", options: .backwards).map { $0.upperBound }
            guard let at, head.distance(from: head.startIndex, to: at) > 40 else { break }
            let n = head.distance(from: head.startIndex, to: at)
            out.append(String(rest.prefix(n)).trimmingCharacters(in: .whitespaces))
            rest = String(rest.dropFirst(n))
        }
        if !rest.trimmingCharacters(in: .whitespaces).isEmpty { out.append(rest.trimmingCharacters(in: .whitespaces)) }
        return out
    }
}

/// One push-to-talk transcription at a time on whisper-server, newest wins. The server works through requests
/// one by one and keeps working on a request Ollie already gave up on. On Dec 16 a burst of Fn taps (double/
/// triple-tap gestures, each "continuing the previous hold") sent six requests in four seconds; each waited
/// behind the last, all timed out at 5 s, and the next real ask waited behind them too. Now at most one runs
/// and one waits; a newer request replaces the waiting one (which gets nil, so Apple's text is used).
/// The waiting one keeps its own deadline: if the running one used it up, it gets nil instead of starting late.
final class WhisperLane {
    static let shared = WhisperLane()
    private let lock = NSLock()
    private var busy = false
    private var held: (start: () -> Void, drop: () -> Void)?

    /// `run` must call its argument exactly once when its request is over (answered, failed or timed out).
    func submit(deadline: Date, run: @escaping (_ finished: @escaping () -> Void) -> Void, drop: @escaping () -> Void) {
        let start = { [weak self] in
            guard let self else { return }
            if deadline.timeIntervalSinceNow < 0.4 {
                olog("whisper: skipped a held clip (the one before it used up its time)")
                drop(); self.next(); return
            }
            run { self.next() }
        }
        lock.lock()
        if !busy {
            busy = true
            lock.unlock()
            start()
            return
        }
        let old = held
        held = (start, drop)
        lock.unlock()
        if let old { olog("whisper: a newer clip replaced a waiting one"); old.drop() }
    }

    private func next() {
        lock.lock()
        guard let h = held else { busy = false; lock.unlock(); return }
        held = nil
        lock.unlock()
        h.start()
    }
}

extension SpeedTweaks {
    /// `Ollie --speed-test`: the voice chunking and the Whisper lane, with no servers.
    static func selfTest() -> Bool {
        var ok = true
        func check(_ name: String, _ pass: Bool) { print(pass ? "ok  " : "FAIL", name); if !pass { ok = false } }
        let short = "Notes is up."
        check("a short line stays whole", voiceChunks(short) == [short])
        let long = "Claude's done. I've made the new plain wallpaper with one thin line across a black field, set it on both " +
            "screens, and saved the file in your wallpaper folder so you can switch back any time. It's called Horizon Two. " +
            "Want me to make a lighter one too?"
        let parts = voiceChunks(long)
        print("     \(long.count) chars →", parts.map { "\($0.count)" }.joined(separator: " + "))
        check("a long line is split", parts.count >= 2)
        check("no piece over 200 chars", parts.allSatisfy { $0.count <= 200 })
        check("the first piece is short (starts fast)", parts[0].count <= 100)
        check("nothing lost", parts.joined(separator: " ").split(separator: " ") == long.split(separator: " "))
        let run = String(repeating: "word ", count: 80).trimmingCharacters(in: .whitespaces)
        check("one huge sentence is cut at spaces", voiceChunks(run).allSatisfy { $0.count <= 200 } && voiceChunks(run).count >= 2)

        // Lane: one runs, a second waits, a third replaces the second; the waiting one starts when the first ends.
        let lane = WhisperLane()
        var log: [String] = []
        var finishFirst: (() -> Void)?
        lane.submit(deadline: Date().addingTimeInterval(5), run: { f in log.append("run 1"); finishFirst = f }, drop: { log.append("drop 1") })
        lane.submit(deadline: Date().addingTimeInterval(5), run: { f in log.append("run 2"); f() }, drop: { log.append("drop 2") })
        lane.submit(deadline: Date().addingTimeInterval(5), run: { f in log.append("run 3"); f() }, drop: { log.append("drop 3") })
        finishFirst?()
        check("lane: newest waiting clip wins (\(log.joined(separator: ", ")))", log == ["run 1", "drop 2", "run 3"])
        log = []
        lane.submit(deadline: Date().addingTimeInterval(5), run: { f in log.append("run 4"); finishFirst = f }, drop: { log.append("drop 4") })
        lane.submit(deadline: Date().addingTimeInterval(0.1), run: { f in log.append("run 5"); f() }, drop: { log.append("drop 5") })
        finishFirst?()
        lane.submit(deadline: Date().addingTimeInterval(5), run: { f in log.append("run 6"); f() }, drop: { log.append("drop 6") })
        check("lane: a clip whose time ran out while waiting is skipped, the lane frees (\(log.joined(separator: ", ")))",
              log == ["run 4", "drop 5", "run 6"])
        print(ok ? "all passed" : "FAILED")
        return ok
    }
}
