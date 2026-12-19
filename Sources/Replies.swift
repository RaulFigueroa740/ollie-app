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

    /// Should this sentence (not the reply's first) be spoken?
    static func speak(_ sentence: String) -> Bool {
        let s = sentence.lowercased().replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“” "))
        if s.contains("http://") || s.contains("https://") || s.hasPrefix("source") { return false }   // links aren't said
        if money.contains(where: { s.contains($0) }) { return true }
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
