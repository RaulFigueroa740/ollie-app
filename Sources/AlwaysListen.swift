import AppKit
import Foundation

// MARK: - Always listening (Fn + Control)

/// Open-mic mode: Fn + Control (the talk key + Control) turns it on, the same again turns it off. While it's on you
/// don't hold Fn: everything said near the Mac is cut into utterances at each pause (~1 s), transcribed (Whisper, like a
/// hold), and a judge decides whether it was said *to Ollie* or to someone else in the room (family, a friend, a call,
/// the TV). Only what's for Ollie goes on, through the same `Ollie.command` path as a hold; the rest is dropped quietly
/// (logged, and shown for a few seconds in the notch line as "Not for me: …").
///
/// The judge: Ollie's name at the start or end ("Ollie, …", "… thanks Ollie") is for Ollie at once; "stop" while Ollie
/// talks or works is too. Everything else goes to a warm Haiku (`RouterBrain.listener`, `judgePrompt`) with what Ollie
/// and the user said lately, how long ago Ollie spoke, and what was overheard before (a running side conversation), so a
/// follow-up ("and tomorrow?", "the second one") right after Ollie talked counts, and "did you eat?" doesn't. It's given
/// Apple's live words the moment you pause, so it runs while Whisper transcribes. No answer in 3.5 s → a rule guess.
///
/// Holding Fn still works and always counts as for Ollie (no judge): Fn down takes over the open capture.
/// The mic is closed while Ollie speaks (no echo cancellation on this Mac) and reopens 0.8 s after it stops.
final class AlwaysListen {
    static let shared = AlwaysListen()
    private var o: Ollie { Ollie.shared }

    private(set) var isOn = false
    private var timer: Timer?
    /// An open-mic capture is running in VoiceIO (Ollie's `holding` stays false, so Ollie can still talk).
    private var capturing = false
    private var startedAt = Date()
    private var speechAt: Date?          // first words of this utterance
    private var lastText = ""
    private var lastChange = Date()
    private var quietUntil = Date.distantPast   // Ollie just spoke: wait for the room to go quiet
    private var lastOllieVoice = Date.distantPast
    private var lastOllieLine = ""
    /// Utterances waiting for the judge, in order (one at a time: the judge drops an older ask for a newer one).
    private var queue: [(text: String, apple: String, at: Date)] = []
    private var judging = false
    /// What was heard lately and who it was for (for the judge's context).
    private var heard: [(at: Date, text: String, forOllie: Bool)] = []
    private var clearOverheard: DispatchWorkItem?

    // MARK: on / off

    func toggle() { set(!isOn) }

    func set(_ on: Bool, quietly: Bool = false) {
        guard on != isOn else { return }
        isOn = on
        o.alwaysOn = on
        if on {
            olog("listen: always listening on")
            heard = []
            queue = []
            lastOllieLine = o.items.last(where: { $0.kind == .ollie })?.text ?? ""
            o.show()
            RouterBrain.listener.warmUp()
            if !quietly { o.announce("I'm listening. Just talk to me.") }
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in self?.tick() }
        } else {
            olog("listen: always listening off")
            timer?.invalidate(); timer = nil
            if capturing { capturing = false; o.io.cancelCapture() }
            queue = []
            o.overheard = ""
            o.alwaysPaused = false
            RouterBrain.listener.stop()
            if !quietly { o.announce("Mic off. Hold \(TalkKey.current.name) to talk.") }
        }
    }

    /// Fn went down: that hold is yours (it takes over the open capture, keeping the last half second), no judge.
    func fnTookOver() {
        guard capturing else { return }
        capturing = false
        olog("listen: \(TalkKey.current.name) took over the open mic")
    }

    /// "Always listen" / "stop listening" said to Ollie (any way it got there). nil = not a toggle.
    static func spokenToggle(_ norm: String) -> Bool? {
        var w = Ollie.spokenWords(norm)
        while let f = w.first, ["ollie", "olly", "hey", "okay", "ok", "please", "can", "you", "could", "just"].contains(f) { w.removeFirst() }
        while let l = w.last, ["please", "now", "ollie", "olly", "mode", "for", "me"].contains(l) { w.removeLast() }
        let s = w.joined(separator: " ")
        if ["always listen", "always listening", "always listening on", "turn on always listening", "start always listening",
            "listen all the time", "keep listening", "open mic", "open mic on", "hands free", "hands free on"].contains(s) { return true }
        if ["stop listening", "always listening off", "turn off always listening", "stop always listening", "mic off",
            "turn off the mic", "turn the mic off", "close the mic", "open mic off", "hands free off", "stop listening to me",
            "stop listening to us", "stop listening to everything"].contains(s) { return false }
        return nil
    }

    // MARK: the loop

    private func tick() {
        guard isOn else { timer?.invalidate(); timer = nil; return }
        let now = Date()
        let io = o.io
        if io.speaking || o.state == .speaking {
            lastOllieVoice = now
            quietUntil = now.addingTimeInterval(0.8)
            if capturing { capturing = false; io.cancelCapture() }   // don't transcribe Ollie's own voice
            return
        }
        if let line = o.items.last(where: { $0.kind == .ollie })?.text, line != lastOllieLine {
            lastOllieLine = line                    // a reply shown (muted, or not spoken): Ollie still just talked
            lastOllieVoice = now
        }
        // Somebody else has the mic: Fn held, Claude mode / the welcome listening, whisper mode, reporter mode.
        // Or you're away, using Ollie from your iPhone (Text Ollie's away mode): then the room isn't you, so don't listen
        // to it (holding Fn at the Mac ends away mode, and the open mic comes back).
        let away = Texts.shared.quiet
        if o.alwaysPaused != away { o.alwaysPaused = away; olog("listen: \(away ? "paused (away, on the iPhone)" : "back on")") }
        if o.holding || WhisperMode.shared.isOn || Reporter.shared.isOn || away {
            if capturing, !o.holding { capturing = false; io.cancelCapture() }
            return
        }
        if !capturing {
            guard now >= quietUntil, !io.finishing, o.panelOpen else {
                if !o.panelOpen { o.show() }
                return
            }
            begin()
            return
        }
        let p = o.partial.trimmed
        if p != lastText {
            lastText = p
            lastChange = now
            if !p.isEmpty, speechAt == nil {
                speechAt = now
                io.trimCapture(keep: 2)   // Apple's first words come ~0.5–1 s late: keep a margin before them
            }
        }
        if !p.isEmpty {
            // A pause ends the utterance (30 s at most, so a TV left on doesn't make one endless clip).
            if now.timeIntervalSince(lastChange) > 1.0 || now.timeIntervalSince(speechAt ?? now) > 30 { end(apple: p) }
        } else if now.timeIntervalSince(startedAt) > 15, o.level < 0.3 {
            // Nothing said: start over now and then, so the clip Whisper gets later stays short.
            io.cancelCapture()
            begin()
        }
    }

    private func begin() {
        capturing = true
        startedAt = Date()
        speechAt = nil
        lastText = ""
        lastChange = Date()
        o.io.beginCapture()
    }

    private func end(apple: String) {
        capturing = false
        let at = speechAt ?? Date()
        o.io.endCapture { [weak self] text in
            guard let self, self.isOn else { return }
            let t = text.trimmed.isEmpty ? apple : text.trimmed
            self.queue.append((t, apple, at))
            self.next()
        }
    }

    // MARK: judging

    private func next() {
        guard !judging, !queue.isEmpty else { return }
        judging = true
        let (text, apple, at) = queue.removeFirst()
        let t0 = Date()
        judge(text, apple: apple) { [weak self] forOllie, why in
            guard let self else { return }
            self.judging = false
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            self.heard.append((at, text, forOllie))
            if self.heard.count > 12 { self.heard.removeFirst(self.heard.count - 12) }
            if forOllie {
                olog("listen: for Ollie (\(why), \(ms) ms): \(text)")
                self.o.overheard = ""
                if let on = Self.spokenToggle(text.lowercased()), !on { self.set(false) }
                else { self.o.typed(text) }
            } else {
                olog("listen: not for me (\(why), \(ms) ms): \(text)")
                self.o.overheard = text
                self.clearOverheard?.cancel()
                let w = DispatchWorkItem { [weak self] in self?.o.overheard = "" }
                self.clearOverheard = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: w)
            }
            self.next()
        }
    }

    /// Was it said to Ollie? Calls back on main with the verdict and why (for the log).
    func judge(_ text: String, apple: String, _ cb: @escaping (Bool, String) -> Void) {
        let words = Ollie.spokenWords(text)
        guard !words.isEmpty else { cb(false, "empty"); return }
        if Self.namedAtEdge(words) || Self.namedAtEdge(Ollie.spokenWords(apple)) { cb(true, "name"); return }
        if Self.spokenToggle(text.lowercased()) == false { cb(true, "mic off"); return }
        let ago = Date().timeIntervalSince(lastOllieVoice)
        if Ollie.isStop(words), o.agent.isRunning || ago < 6 { cb(true, "stop"); return }
        let msg = context(heard: apple.isEmpty ? text : apple, ago: ago)
        RouterBrain.listener.ask(msg, timeout: 3.5) { reply in
            if let v = Self.verdict(reply) { cb(v, "judge"); return }
            // No answer in time: a guess. Right after Ollie talked, a question or an instant action is for it.
            let guess = ago < 20 && (text.hasSuffix("?") || Quick.match(text) != nil || words.count <= 4)
            cb(guess, "no judge answer, guessed")
        }
    }

    static func verdict(_ reply: String?) -> Bool? {
        guard let r = reply?.uppercased() else { return nil }
        let yes = r.contains("OLLIE"), no = r.contains("OTHER")
        if yes != no { return yes }
        return nil
    }

    /// Ollie's name as speech-to-text writes it ("Ollie's so smart" is about it, so possessives are left to the judge).
    static let names: Set<String> = ["ollie", "olly", "oli", "olli"]
    private static let lead: Set<String> = ["hey", "hi", "yo", "okay", "ok", "so", "um", "uh", "and", "oh", "alright", "please", "hello"]

    /// "Ollie, …", "hey Ollie …", "… thanks Ollie": spoken to it. (Mid-sentence, "I told Ollie", is left to the judge.)
    static func namedAtEdge(_ words: [String]) -> Bool {
        let w = words.map { $0.replacingOccurrences(of: "’", with: "'") }
        let body = Array(w.drop(while: lead.contains))
        if let f = body.first, names.contains(f) { return true }
        if w.count >= 1, names.contains(w[w.count - 1]) { return w.count <= 1 || !["to", "about", "with", "ask", "and", "is", "like"].contains(w[w.count - 2]) }
        return false
    }

    /// What the judge is told: Ollie's state, the recent back-and-forth, what was overheard before, and the new words.
    private func context(heard now: String, ago: TimeInterval) -> String {
        func age(_ s: TimeInterval) -> String { s < 60 ? "\(Int(s)) s ago" : s < 3600 ? "\(Int(s / 60)) min ago" : "over an hour ago" }
        var lines: [String] = []
        let lastAsk = o.items.last(where: { $0.kind == .user })?.text ?? ""
        lines.append("Ollie is " + (o.agent.isRunning ? "working on a task the user asked for: \"\(lastAsk.prefix(120))\"" : "idle") + ".")
        lines.append("Ollie last spoke: " + (lastOllieVoice == .distantPast ? "not since listening started" : age(ago)) + ".")
        let convo = o.items.filter { $0.kind == .user || $0.kind == .ollie }.suffix(6)
        if !convo.isEmpty {
            lines.append("Recent conversation with Ollie (oldest first):")
            convo.forEach { lines.append("  \($0.kind == .user ? "User to Ollie" : "Ollie"): \"\($0.text.prefix(160))\"") }
        }
        let side = heard.filter { !$0.forOllie && Date().timeIntervalSince($0.at) < 300 }.suffix(6)
        if !side.isEmpty {
            lines.append("Heard lately that was NOT for Ollie (oldest first):")
            side.forEach { lines.append("  [\(age(Date().timeIntervalSince($0.at)))] \"\($0.text.prefix(160))\"") }
        }
        lines.append("Just heard: \"\(now.prefix(400))\"")
        lines.append("Answer OLLIE or OTHER.")
        return lines.joined(separator: "\n")
    }

    static let judgePrompt = """
    You are the attention filter for Ollie, a voice assistant on a Mac. Its microphone is always on in a room where the \
    user may also be talking with family or friends, on a phone call, or near a TV or video. For each thing the mic heard, \
    decide whether it was said TO Ollie (so Ollie should act or answer) or not.

    Answer with exactly one word: OLLIE or OTHER.

    OLLIE when:
    - it asks the computer to do something: open, pull up, close or quit an app or website; play, pause or skip music or \
    video; volume; search or google something; text, call or email someone; timers and reminders; weather, time, \
    calendar, to-do list, stocks; make, write, fix, find, show or check something on the computer or screen
    - it's a question or request worded for an assistant, not for a person in the room
    - it continues a back-and-forth with Ollie: an answer to Ollie's question, a follow-up or correction to what Ollie \
    just did or said ("no, the other one", "make it bigger", "why?", "and tomorrow?", "thanks"), mostly within about 30 \
    seconds of Ollie speaking
    - it says Ollie's name to it (speech-to-text may write Olly, Oli, Holly, Ali)

    OTHER when:
    - it's said to a person: uses someone's name or "mom", "dad", "bro", "guys", "babe"; asks about people's day, plans, \
    food, school, feelings, or things in the room ("did you eat?", "are you coming?", "pass me that", "look at this")
    - it's part of a conversation between people: it follows the earlier things heard that were not for Ollie
    - it's sound from a TV, video, song, game or phone call, narration, singing, or reading aloud
    - it talks ABOUT Ollie instead of to it ("Ollie is so smart", "watch, I'll ask Ollie")
    - it's a fragment, filler, laughter, mumbling, or thinking out loud with nothing to do
    - you're unsure and Ollie hasn't spoken in the last 30 seconds

    "Can you / could you …" is OLLIE only if a computer could do it. Short replies like "yes", "no", "sure", "the second \
    one", "do it" are OLLIE only right after Ollie asked or offered something; otherwise OTHER. Never explain: one word.
    """

    // MARK: self-test (`Ollie --listen-test [--model]`)

    static func selfTest(model: Bool) -> Bool {
        var ok = true
        let nameCases: [(String, Bool)] = [
            ("Ollie, open Spotify.", true), ("Hey Ollie what's the weather", true), ("Thanks, Ollie.", true),
            ("Okay Olly, pull up YouTube", true), ("I told Ollie to do it", false), ("Watch, I'll ask Ollie", false),
            ("Did you eat yet?", false), ("Talk to Ollie", false), ("Ollie's so smart", false),
        ]
        for (t, want) in nameCases {
            let got = namedAtEdge(Ollie.spokenWords(t))
            if got != want { ok = false }
            print("\(got == want ? "ok  " : "FAIL") name \"\(t)\" → \(got)")
        }
        let toggles: [(String, Bool?)] = [("always listen", true), ("Ollie, stop listening.", false), ("mic off please", false),
                                          ("stop listening to the music", nil), ("open Safari", nil), ("keep listening", true)]
        for (t, want) in toggles {
            let got = spokenToggle(t.lowercased().trimmingCharacters(in: .punctuationCharacters))
            if got != want { ok = false }
            print("\(got == want ? "ok  " : "FAIL") toggle \"\(t)\" → \(String(describing: got))")
        }
        guard model else { return ok }
        // (context lines, words, should be for Ollie)
        let fresh = "Ollie is idle.\nOllie last spoke: 4 min ago."
        let justTalked = "Ollie is idle.\nOllie last spoke: 3 s ago.\nRecent conversation with Ollie (oldest first):\n  User to Ollie: \"what's the weather tomorrow\"\n  Ollie: \"Sunny and 72 tomorrow. Want the weekend too?\""
        let family = "Ollie is idle.\nOllie last spoke: 6 min ago.\nHeard lately that was NOT for Ollie (oldest first):\n  [20 s ago] \"mom what's for dinner\"\n  [12 s ago] \"I think we have chicken\""
        let cases: [(String, String, Bool)] = [
            (fresh, "pull up YouTube", true),
            (fresh, "play some lo-fi music", true),
            (fresh, "what's the weather like tomorrow", true),
            (fresh, "text mom I'm running late", true),
            (fresh, "did you finish your homework", false),
            (fresh, "can you pass me the remote", false),
            (fresh, "and that's why the Lakers lost last night folks", false),
            (fresh, "yeah", false),
            (justTalked, "yes", true),
            (justTalked, "and what about Saturday", true),
            (justTalked, "no thanks", true),
            (family, "can you set the table", false),
            (family, "it's in the fridge", false),
            (family, "set a timer for 20 minutes", true),
        ]
        var i = 0, right = 0
        func next() {
            guard i < cases.count else {
                print("model: \(right)/\(cases.count) right")
                RouterBrain.listener.stop()
                exit(ok && right >= cases.count - 1 ? 0 : 1)
            }
            let (ctx, words, want) = cases[i]; i += 1
            let t0 = Date()
            RouterBrain.listener.ask(ctx + "\nJust heard: \"\(words)\"\nAnswer OLLIE or OTHER.", timeout: 10) { reply in
                let v = verdict(reply)
                if v == want { right += 1 }
                print("\(v == want ? "ok  " : "MISS") model \(Int(Date().timeIntervalSince(t0) * 1000)) ms: \"\(words)\" → \(reply?.trimmed ?? "no answer") (wanted \(want ? "OLLIE" : "OTHER"))")
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { next() }   // spaced like real speech
            }
        }
        RouterBrain.listener.warmUp()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { next() }
        RunLoop.main.run()
        return ok
    }
}
