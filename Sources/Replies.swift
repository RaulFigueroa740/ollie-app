import Foundation

/// What of a reply is worth saying out loud. The user wants results only: no "how I checked", no "the earlier one
/// was still up because…", no "I can't confirm…", no "Want me to…?" (memory.md, persona REPLIES). Small models
/// (Haiku, which the user runs most) still write them: in the last 400 tasks 45% of replies ran past the 24-word
/// budget. `Ollie.budget` skips such sentences after the first one, so they stay in the chat but aren't spoken.
/// The first sentence is always said (it carries the point). Questions about money are always said.
/// `Ollie --reply-test [--history]` checks it.
enum ReplyGuard {
    /// Sentence openings that are offers, hedges, narration of how it went, or explanations of the past.
    private static let skipStarts: [String] = [
        // offers and asks for feedback
        "want me to", "do you want", "should i ", "shall i", "would you like", "anything else", "need anything",
        "tell me if", "tell me when", "let me know", "say which", "just say", "just tell me", "if you meant", "if you mean ",
        "if that's not", "if that isn't", "if it's not the", "if not,", "if you want", "if you'd like", "if you need",
        "or did you mean", "did you mean", "is that the one", "is that right", "sound good", "ping me",
        // hedges
        "i can't confirm", "i couldn't confirm", "i can't tell", "i can't see", "i couldn't see", "i can't verify",
        "i couldn't verify", "i haven't tested", "i haven't checked", "i'm not sure", "i am not sure", "not sure if",
        "i'm guessing", "i guessed", "i think you meant", "i assumed",
        "heads up", "one warning", "one caveat", "note that", "just so you know", "fyi",
        // narration of what tools did, and the past
        "the quick path", "my check", "the screenshot", "the earlier", "earlier,", "the first try", "the first attempt",
        "the window attribute", "the old one", "before that", "it took", "that's because", "this is because",
        "the reason", "a fresh ", "i checked", "i looked", "i verified", "i found that",
    ]
    /// Words that make a question about money: those are always spoken (the ask-first rule for payments).
    private static let money = ["$", "buy", "pay", "order", "purchase", "money", "card", "checkout", "subscribe", "price"]

    /// Claude Code's WebSearch tells the model to end every reply with a "Sources:" list of markdown links. Ollie's
    /// replies are spoken and shown in the notch, so that block is dropped and links keep only their words.
    static func dropSources(_ text: String) -> String {
        var s = text.replacingOccurrences(of: #"(?is)(^|\n)[ \t#*_]*sources?[*_]*\s*:.*$"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[([^\]]+)\]\(https?://[^)\s]+\)"#, with: "$1", options: .regularExpression)
        return s == text ? text : s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Offers after a conversation reply are still left unsaid; explanations ("that's because…", "it took…") are said.
    private static let offerStarts = ["want me to", "do you want me", "should i ", "shall i", "would you like me",
        "anything else", "need anything", "let me know if", "just say", "ping me"]

    /// Should this sentence (not the reply's first) be spoken? `talk`: a conversation turn (`Talk`), where only
    /// links and offers are dropped.
    static func speak(_ sentence: String, talk: Bool = false) -> Bool {
        let s = sentence.lowercased().replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“” "))
        if s.contains("http://") || s.contains("https://") || s.hasPrefix("source") { return false }   // links aren't said
        if money.contains(where: { s.contains($0) }) { return true }
        if talk { return !offerStarts.contains(where: { s.hasPrefix($0) }) }
        if skipStarts.contains(where: { s.hasPrefix($0) }) { return false }
        // A trailing offer as a question ("…, or should I leave it?").
        if s.hasSuffix("?"), ["want me", "should i", "do you want", "or not?"].contains(where: { s.contains($0) }) { return false }
        return true
    }

    // MARK: - Self-test (`Ollie --reply-test [--history]`)

    static func selfTest(history: Bool) -> Bool {
        // (reply, what should be spoken) from real replies in history.jsonl.
        let cases: [(String, [String])] = [
            ("I'm guessing \"row workout\" meant the other Work profile, so Snapchat's now open in Profile 11. If that's not the one, say which account it is.",
             ["I'm guessing \"row workout\" meant the other Work profile, so Snapchat's now open in Profile 11."]),
            ("Pulled it back up in Safari. It's the 10-hour \"Very High Pitch Sound\" video, and it's loading now. Press play if it doesn't start on its own.",
             ["Pulled it back up in Safari.", "It's the 10-hour \"Very High Pitch Sound\" video, and it's loading now."]),   // 26-word budget
            ("Apple's phishing report page is open in Safari now. The first try failed to load, but this one came up. Should I fill in the details and send it, or do you want to read the page first?",
             ["Apple's phishing report page is open in Safari now."]),
            ("Done. The mic is off and the questions are gone. Every time a human walks by, it says \"Hello, human.\"",
             ["Done.", "The mic is off and the questions are gone.", "Every time a human walks by, it says \"Hello, human.\""]),
            ("Found it on Amazon. Want me to buy it for $12.99?", ["Found it on Amazon.", "Want me to buy it for $12.99?"]),
            ("Sent the update. A fresh email was the quickest route, since the first one had already gone out.", ["Sent the update."]),
            ("Yes, it's playing now. My check paused it for a second, and I pressed play again.", ["Yes, it's playing now."]),
            ("Should, yeah. It runs on Apple silicon.\n\nSources:\n- [MacBook Neo Technical Specifications (apple.com)](https://apple.com/macbook-neo/specs/)",
             ["Should, yeah.", "It runs on Apple silicon."]),   // WebSearch's sources block is never said
            ("Doom wins, per [Wikipedia](https://en.wikipedia.org/wiki/Avengers:_Doomsday). He rules a new Earth.",
             ["Doom wins, per Wikipedia.", "He rules a new Earth."]),
        ]
        var ok = true
        for (reply, want) in cases {
            let got = Ollie.spokenParts(reply)
            if got != want { ok = false; print("REPLY \(reply)\n  got  \(got)\n  want \(want)") }
        }
        print("replies: \(cases.count) cases: \(ok ? "all pass" : "FAILED")")
        if !Talk.selfTest() { ok = false }

        if history {
            // Spoken words per reply before and after, over the last 400 tasks.
            let path = NSHomeDirectory() + "/Library/Application Support/Ollie/history.jsonl"
            let lines = (try? String(contentsOfFile: path, encoding: .utf8))?.split(separator: "\n").suffix(400) ?? []
            var n = 0, before = 0, after = 0, full = 0, shorter = 0
            let count = { (a: [String]) in a.reduce(0) { $0 + $1.split(separator: " ").count } }
            for l in lines {
                guard let d = l.data(using: .utf8), let e = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let reply = e["reply"] as? String, !reply.isEmpty, e["quick"] == nil else { continue }
                n += 1
                full += reply.split(separator: " ").count
                let old = Ollie.budget(Ollie.sentences(reply, final: true), guarded: false)
                let new = Ollie.spokenParts(reply)
                before += count(old); after += count(new)
                if new != old {
                    shorter += 1
                    let cut = old.filter { !new.contains($0) }
                    print("  - \(cut.joined(separator: " ").prefix(140))")
                }
            }
            if n > 0 {
                print("replies: \(n) replies, \(full / n) words written on average; spoken \(Double(before) / Double(n)) → \(Double(after) / Double(n)) words; \(shorter) replies lost a sentence")
            }
        }
        return ok
    }
}


/// Songs, poems, raps and stories are said whole. Dec 18: "sing for me", "longer", "keep it going for the next 30
/// seconds", "keep singing for 30 seconds straight": each song came out as ~18 words (the verse had no sentence breaks,
/// so the first "sentence" was cut at 18 words), and the user asked four times.
enum Performance {
    static let maxWords = 170   // about a minute of Kokoro

    private static let kinds: Set<String> = ["sing", "singing", "sang", "song", "songs", "rap", "rapping", "poem", "poems",
        "poetry", "haiku", "limerick", "verse", "verses", "lyrics", "lullaby", "jingle", "ballad",
        "freestyle", "serenade", "recite", "chant"]
    private static let phrases = ["a story", "bedtime story", "read me a", "tell me a tale"]
    private static let more: Set<String> = ["longer", "more", "keep going", "keep it going", "again", "another", "another one",
        "continue", "go on", "don't stop", "dont stop", "next verse", "encore", "one more", "keep singing", "louder"]

    /// The ask wants a performance: "sing for me", "rap about my day", "tell me a bedtime story", "write me a poem and
    /// read it". Right after one, "longer" / "keep going" / "again" too. Not "play a song" (that's YouTube or Spotify).
    static func isAsk(_ text: String, afterPerformance: Bool) -> Bool {
        let t = text.lowercased().replacingOccurrences(of: "’", with: "'")
        let words = t.split { !$0.isLetter && $0 != "'" }.map(String.init)
        guard !words.isEmpty else { return false }
        if words.contains("play") || words.contains("spotify") || words.contains("youtube") { return false }
        if words.contains(where: { kinds.contains($0) }) || phrases.contains(where: { t.contains($0) }) { return true }
        guard afterPerformance, words.count <= 12 else { return false }
        let joined = words.joined(separator: " ")
        return more.contains { joined.contains($0) }
    }

    static func selfTest() -> Bool {
        let cases: [(String, Bool, Bool)] = [
            ("Sing for me.", false, true), ("Charcoal. Sing. Whoa, you're not charcoal. Ollie, sing for me.", false, true),
            ("Longer.", true, true), ("Keep it going for the next 30 seconds.", true, true),
            ("Keep singing for 30 seconds straight. Do not stop.", false, true), ("Tell me a bedtime story", false, true),
            ("Longer.", false, false), ("Play a song on YouTube", false, false), ("Open Safari", true, false),
            ("Make the window longer", false, false), ("Rap about my day", false, true),
            ("What's the story with Vega?", false, false),
        ]
        var ok = true
        for (text, after, want) in cases where isAsk(text, afterPerformance: after) != want {
            ok = false; print("PERFORM \(text) (after: \(after)) → \(!want)")
        }
        let song = "*Hey Raul, I'm up in the notch, / tidy screen and a clean little switch. / Say the word and I'm on it fast, / one more song and then it's past.*\n\nOkay, that's my whole concert."
        let parts = Ollie.spokenParts(song, verse: true)
        if parts != ["Hey Raul, I'm up in the notch,", "tidy screen and a clean little switch.", "Say the word and I'm on it fast,",
                     "one more song and then it's past.", "Okay, that's my whole concert."] { ok = false; print("PERFORM parts \(parts)") }
        let lyrics = "Sunrise on the screen, the coffee's hot,\nEvery little task I've got, I've got.\nClicking and typing, quick as a wink,\nDone before you finish your drink."
        if Ollie.spokenParts(lyrics, verse: true).count != 4 { ok = false; print("PERFORM lyrics \(Ollie.spokenParts(lyrics, verse: true))") }
        if Ollie.spokenParts(lyrics).count != 1 { ok = false; print("PERFORM prose mode \(Ollie.spokenParts(lyrics))") }
        print("performance: \(cases.count + 3) cases: \(ok ? "all pass" : "FAILED")")
        return ok
    }
}


/// Conversation turns are said whole (up to about a minute), not cut to a task's one-liner. Dec 18: "explain to me
/// what research Vega has gotten so far" was said as "Vega's been researching for 16 days, and it hasn't found an edge
/// yet. Here's where it stands." and nothing else (the 26-word task budget); the user: "it can't say more than one
/// sentence, it can't talk to me for a prolonged amount of time". A turn is talk when the ask is (`isAsk`) or when no
/// tool ran (`Ollie.talkTurn`).
enum Talk {
    static let maxWords = 170   // about a minute of Kokoro

    /// Asking to be told, explained or talked to.
    private static let phrases = ["explain", "tell me", "talk to me", "talk about", "talk with me", "let's talk", "lets talk",
        "chat with me", "let's chat", "walk me through", "catch me up", "fill me in", "update me", "go over", "break it down",
        "break down", "rundown", "run down", "in detail", "more detail", "elaborate", "describe", "summarize", "summary",
        "what do you think", "your opinion", "your take", "teach me", "help me understand", "keep talking", "keep going",
        "go on", "say more", "more about", "what's going on with", "whats going on with", "what is going on with",
        "where it's at", "where its at", "where is it at", "where it stands", "where does", "how's it going with",
        "what happened", "what research", "what have", "what has", "how does", "how do", "why"]
    /// Words that make an ask a job on the Mac ("can you open Safari?" is a task, not a chat).
    private static let doing: Set<String> = ["open", "close", "quit", "play", "pause", "skip", "text", "send", "email", "call",
        "set", "turn", "make", "create", "build", "install", "download", "delete", "remove", "move", "put", "pull", "click",
        "type", "search", "google", "start", "stop", "launch", "post", "record", "screenshot", "fix", "change", "add",
        "write", "run", "mute", "unmute", "go"]
    private static let questionStarts: Set<String> = ["what", "what's", "whats", "why", "how", "how's", "hows", "who",
        "who's", "where", "where's", "wheres", "when", "which", "is", "are", "was", "were", "do", "does", "did", "have",
        "has", "should", "would", "will"]
    private static let leadIns: Set<String> = ["ollie", "hey", "okay", "ok", "so", "um", "uh", "yo", "and", "also", "alright",
        "well", "please", "just"]

    static func isAsk(_ text: String) -> Bool {
        let t = text.lowercased().replacingOccurrences(of: "’", with: "'")
        var words = t.split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
        while let w = words.first, leadIns.contains(w) { words.removeFirst() }
        guard !words.isEmpty else { return false }
        let joined = " " + words.joined(separator: " ") + " "
        if phrases.contains(where: { joined.contains(" " + $0 + " ") || joined.contains(" " + $0 + "s ") }) { return true }
        // A plain question that doesn't ask for a job ("where's the Vega research at?", "is it raining?").
        guard questionStarts.contains(words[0]) || t.trimmingCharacters(in: .whitespaces).hasSuffix("?") else { return false }
        return !words.contains(where: { doing.contains($0) })
    }

    static func selfTest() -> Bool {
        let cases: [(String, Bool)] = [
            ("Ollie, explain to me what research has Vega gotten so far. Explain it to me.", true),
            ("Where's the Vega research at?", true), ("What's going on with Vega and how's my battery?", true),
            ("Tell me about black holes", true), ("Catch me up on my projects", true), ("How are you?", true),
            ("Why is my Mac slow?", true), ("What do you think about pineapple on pizza", true), ("Keep going.", true),
            ("Open Safari", false), ("Can you open Safari?", false), ("Play some lo-fi on YouTube", false),
            ("Text Mom I'm on my way", false), ("Pull up Notes", false), ("Close it", false),
            ("Make me a snake game", false), ("What's on my screen? Close it.", false),
        ]
        var ok = true
        for (text, want) in cases where isAsk(text) != want { ok = false; print("TALK \(text) → \(!want)") }
        // The Dec 18 reply, now said whole.
        let vega = "Vega's been researching for 16 days, and it hasn't found an edge yet. Here's where it stands.\n\nIt studied 10 years of options chain history, about 59,000 symbol-days. One of its four gates is met so far. Next it's testing earnings plays. Want me to dig into the backtests?"
        let said = Ollie.spokenParts(vega, talk: true)
        let want = ["Vega's been researching for 16 days, and it hasn't found an edge yet.", "Here's where it stands.",
                    "It studied 10 years of options chain history, about 59,000 symbol-days.", "One of its four gates is met so far.",
                    "Next it's testing earnings plays."]
        if said != want { ok = false; print("TALK vega said \(said)") }
        if Ollie.spokenParts(vega).count > 2 { ok = false; print("TALK task budget changed: \(Ollie.spokenParts(vega))") }
        let long = Array(repeating: "This is one more sentence of a long talk.", count: 40).joined(separator: " ")
        let n = Ollie.spokenParts(long, talk: true).reduce(0) { $0 + $1.split(separator: " ").count }
        if n > maxWords || n < maxWords - 10 { ok = false; print("TALK cap: \(n) words") }
        print("talk: \(cases.count + 3) cases: \(ok ? "all pass" : "FAILED")")
        return ok
    }
}
