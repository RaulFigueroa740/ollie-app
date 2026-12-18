import Foundation

/// Fixes the speech-to-text slips Ollie keeps hearing, before anything else reads the words (`Ollie.command`,
/// after whisper mode, which types exactly what was said). Deterministic and instant: a small table built from
/// history.jsonl and memory.md, so the quick path and the brain get "close Chrome", not "Clothes, curl", and
/// don't spend a model step decoding it. Each rule needs context that normal speech doesn't have ("clothes"
/// only as the first word of a clause and followed by something you close; "cloud" only before mode/chat/window…),
/// so ordinary sentences pass through unchanged. `Ollie --hearing-test [--history]` checks it.
enum Hearing {
    private struct Rule {
        let name: String
        let re: NSRegularExpression
        let to: String
    }

    /// Where a clause starts: the beginning, after punctuation, or after filler ("also, clothes curled").
    private static let lead = #"(^|[.!?,;]\s*|\b(?:also|now|alright|all right|okay|ok|um|uh|so|yo|ollie|please|just)\b,?\s+)"#
    /// What "clothes" is followed by when it means close.
    private static let closable = #"(?:it|that|this|them|those|everything|all|safari|chrome|curl|curled|claude|clawed|claw|claws|x|youtube|tabs?|windows?|messages|notes|spotify|finder|terminal|photo booth|camera|gmail|instagram|snapchat|out|up|the (?:tabs?|windows?|apps?|game|camera|video|chrome|safari|notes))\b"#
    /// What Whisper writes for "Ollie" at the start of an utterance (memory.md's list; not Jordan, who is a real person).
    private static let nameSlip = #"(?:all the|oprah|apollo|taxi|aldi|mew|joe|martha|faith|tell|paul|cece|fable|olly|oli|allie|holly)"#
    /// The same, said alone ("Joe." = "Ollie."), minus words that are also short answers.
    private static let bareSlip = #"(?:all the|oprah|apollo|taxi|aldi|mew|joe|martha|faith|cece|olly|oli|allie|holly)"#
    /// Things "cloud" is in front of when it means Claude.
    private static let claudeThings = #"(?:mode|chat|chats|window|app|code|usage|desktop|project|projects|session|sessions|tab|sidebar)"#

    private static let rules: [Rule] = {
        let table: [(String, String, String)] = [
            // Run-together words: "PullupX", "Closex".
            ("run-on", #"\bpullupx\b"#, "pull up X"),
            ("run-on", #"\bpullup\b"#, "pull up"),
            ("run-on", #"\bclosex\b"#, "close X"),
            // X heard as "exit" ("pull up, exit" is the quick path's): "close exit" = close X.
            ("x", #"\b(close|quit)\s+exit\b(?=\s*[.!?]*\s*$)"#, "$1 X"),
            // "Clothes safari", "also, clothes curled", "clothes everything".
            ("close", lead + #"clothes\b(?=,?\s+"# + closable + #"|\s*[.!?]*\s*$)"#, "$1close"),
            // "close curl(ed)" = close Chrome.
            ("chrome", #"\b(close|closed|quit)(,?\s+)curl(?:ed)?\b"#, "$1$2Chrome"),
            // Claude: "claw mode", "clawed window", "tell Claw", "claws already open", "cloud chat", "open cloud".
            ("claude", #"\bclaws\b(?=\s+(?:already|is|open|up|done|still)\b)"#, "Claude's"),
            ("claude", #"(?<!\ba )(?<!cat )(?<!crab )(?<!its )\bclaw(?:s|ed|d)?\b(?!\s+machine)"#, "Claude"),
            ("claude", #"(?<!google )(?<!aws )\bcloud(?=\s+"# + claudeThings + #"\b)"#, "Claude"),
            ("claude", #"\b(open|open up|pull up|exit|quit|close|tell|ask)\s+(?:the\s+)?cloud\b(?!\s+(?:storage|drive|backup))"#, "$1 Claude"),
            // A name slip in front of the ask: "All the pull up the cursor", "Tell, what's your GitHub?".
            ("name", #"^\s*all the,?\s+oprah\b"#, "Ollie, open"),
            ("name", #"^\s*all the,?\s+(?=(?:pull up|close|quit|go to|pause|take|put|show me|tell|send|move|make|turn|exit|open up)\b)"#, "Ollie, "),
            ("name", #"^\s*"# + nameSlip + #"\s*[,.!?]+\s*(?=\S)"#, "Ollie, "),
            ("bare", #"^\s*"# + bareSlip + #"\s*[.!?]*\s*$"#, "Ollie."),
        ]
        return table.compactMap { name, pattern, to in
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                olog("hearing: bad pattern \(name): \(pattern)")
                return nil
            }
            return Rule(name: name, re: re, to: to)
        }
    }()

    /// `text` with known slips fixed. `answering`: Ollie just asked something, so a lone "Joe." may be the answer.
    static func fix(_ text: String, answering: Bool = false) -> String {
        var out = text
        for r in rules where !(answering && r.name == "bare") {
            out = r.re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: r.to)
        }
        if out != text, let f = text.first, f.isUppercase, let g = out.first, g.isLowercase {
            out = g.uppercased() + out.dropFirst()
        }
        return out
    }

    /// True if Hearing would rewrite this word: a slip, so it must not go into Whisper's prompt (it'd teach the slip).
    static func isSlip(_ word: String) -> Bool {
        fix(word, answering: true).lowercased() != word.lowercased()
    }

    // MARK: - Self-test (`Ollie --hearing-test [--history]`)

    static func selfTest(history: Bool) -> Bool {
        // Real asks from history.jsonl and memory.md.
        let fixes: [(String, String)] = [
            ("Clothes safari.", "Close safari."),
            ("Also, clothes curled.", "Also, close Chrome."),
            ("Alright, now clothes clawed.", "Alright, now close Claude."),
            ("Clothes, curl. Open up YouTube shorts and safari.", "Close, Chrome. Open up YouTube shorts and safari."),
            ("Clothes everything? I was there for an hour.", "Close everything? I was there for an hour."),
            ("Closex.", "Close X."),
            ("Close exit.", "Close X."),
            ("PullupX.", "Pull up X."),
            ("Claws already open.", "Claude's already open."),
            ("Exit claw mode.", "Exit Claude mode."),
            ("Tell Claw that I want the widget to be blue.", "Tell Claude that I want the widget to be blue."),
            ("No, the chat in the cloud window. Tell it.", "No, the chat in the Claude window. Tell it."),
            ("What do you mean you sent it to the clawed window?", "What do you mean you sent it to the Claude window?"),
            ("Cloud mode.", "Claude mode."),
            ("It's saying cloud code isn't installed.", "It's saying Claude code isn't installed."),
            ("Pull up my all-time claw usage.", "Pull up my all-time Claude usage."),
            ("Actually no, before you exit cloud go to Project Ollie.", "Actually no, before you exit Claude go to Project Ollie."),
            ("All the Oprah Claude and go to the Ollie session", "Ollie, open Claude and go to the Ollie session"),
            ("All the pull up the cursor", "Ollie, pull up the cursor"),
            ("Tell, what's your GitHub?", "Ollie, what's your GitHub?"),
            ("Taxi, I'm your 100 tags that say hello.", "Ollie, I'm your 100 tags that say hello."),
            ("Joe.", "Ollie."),
            ("Apollo?", "Ollie."),
        ]
        // Normal speech that must come through untouched.
        let keeps = [
            "Oh yeah, also label the clothes in the room.",
            "I bought new clothes today.",
            "Put my clothes on the list.",
            "Upload it to the cloud.",
            "Back it up to iCloud.",
            "Open iCloud Drive.",
            "Draw a cat claw on the screen.",
            "Slap out a claw and put it on the screen.",
            "All the tabs are open.",
            "All the text on the screen.",
            "Tell him that you followed him.",
            "Tell it to do whatever it thinks it should.",
            "No, Jordan, no touching.",
            "Paul is coming over.",
            "Exit the game.",
            "Close the exit sign picture.",
            "Pull up X.",
            "Curl the request again.",
            "Open the Google cloud console.",
            "Open Claude.",
        ]
        var ok = true
        for (said, want) in fixes {
            let got = fix(said)
            if got != want { ok = false; print("FIX  \(said)\n  got  \(got)\n  want \(want)") }
        }
        for said in keeps {
            let got = fix(said)
            if got != said { ok = false; print("KEEP \(said)\n  got  \(got)") }
        }
        if fix("Joe.", answering: true) != "Joe." { ok = false; print("KEEP Joe. (answering a question)") }
        print("hearing: \(fixes.count) fixes, \(keeps.count) keeps: \(ok ? "all pass" : "FAILED")")

        if history {
            // Replay every past ask: print what would change.
            let path = NSHomeDirectory() + "/Library/Application Support/Ollie/history.jsonl"
            let lines = (try? String(contentsOfFile: path, encoding: .utf8))?.split(separator: "\n") ?? []
            var changed = 0, total = 0, quick = 0
            for l in lines {
                guard let d = l.data(using: .utf8),
                      let e = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let ask = e["ask"] as? String, !ask.hasPrefix("[") else { continue }
                total += 1
                let f = fix(ask)
                guard f != ask else { continue }
                changed += 1
                print("  \(ask.prefix(110))\n  → \(f.prefix(110))")
                if Quick.match(ask) == nil, let q = Quick.match(f) { quick += 1; print("    now instant: \(q.log)") }
            }
            print("hearing: \(changed) of \(total) past asks changed, \(quick) of them now take the quick path")
        }
        return ok
    }
}
