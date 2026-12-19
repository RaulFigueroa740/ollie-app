import AppKit
import SQLite3

/// Text Ollie: every iMessage you send to yourself from your iPhone is handled on the Mac as if you'd said it, and
/// Ollie's answer is texted back into that same thread.
///
/// How: the Mac's Messages gets your note-to-self texts (same Apple ID), so Ollie reads `~/Library/Messages/chat.db`
/// read-only once a second (rows past the last one seen) and takes the new ones in your self-chat: the 1:1 chat whose
/// address is one of your own (`account` / `destination_caller_id` of messages you sent). Nobody else's texts are ever
/// taken: Ollie runs any shell command, so whoever can command it by text owns the Mac. Replies go out through
/// `send_message.py` and are remembered, so Ollie never takes its own reply as a new ask.
///
/// While you're "away" (you texted, and haven't held Fn or typed in the notch since, for up to 2 hours) Ollie doesn't
/// talk out loud and texts its answers instead: the task's reply, quick-action and check-in lines, errors, "Stopped.",
/// and later heads-ups (/say watchers, "Claude's done").
///
/// Needs **Full Disk Access** for Ollie (chat.db is protected). On/off: menu → Text Ollie, `GET /texts?on=1|0`.
/// Test: `Ollie --texts-test` (made-up database), `Ollie --texts-probe` (what it sees in the real one).
/// `OLLIE_MESSAGES_DB=<file>` reads another database; `OLLIE_TEXTS_DRYRUN=1` logs replies instead of sending them.
final class Texts {
    static let shared = Texts()

    static let dbPath = ProcessInfo.processInfo.environment["OLLIE_MESSAGES_DB"]
        ?? NSHomeDirectory() + "/Library/Messages/chat.db"
    static let dryRun = ProcessInfo.processInfo.environment["OLLIE_TEXTS_DRYRUN"] != nil
    /// A text older than this when first seen (Mac asleep, Ollie closed) is skipped, not acted on hours late.
    static let staleAfter: TimeInterval = 15 * 60
    /// How long after your last text Ollie keeps answering by text (unless you're back at the Mac before that).
    static let awayFor: TimeInterval = 2 * 3600

    enum Access: Equatable { case off, ok, noAccess, noDatabase, failed(String) }

    // MARK: settings

    /// Off until turned on (menu → Text Ollie, /texts?on=1).
    /// Turn it on in only one of Ollie / Ollie Local, or both answer the same texts.
    private(set) var isOn: Bool = UserDefaults.standard.bool(forKey: "ollie.texts")
    /// Extra addresses of yours (comma separated), for when chat.db doesn't show which ones are yours.
    var extraSelf: [String] {
        (UserDefaults.standard.string(forKey: "ollie.texts.self") ?? "").split(separator: ",").map { String($0).trimmed }.filter { !$0.isEmpty }
    }

    private(set) var access: Access = .off
    private let q = DispatchQueue(label: "ollie.texts")
    private var timer: DispatchSourceTimer?
    private var scanner: Scanner?
    private var lastProblem = ""
    /// Your addresses and self-chats as last read (for `summary`, read off the queue).
    private var seen = ("", "")

    func start() {
        guard isOn else { access = .off; return }
        q.async { [weak self] in self?.startPolling() }
    }

    func set(_ on: Bool) {
        isOn = on
        UserDefaults.standard.set(on, forKey: "ollie.texts")
        olog("texts: \(on ? "on" : "off")")
        if on {
            q.async { [weak self] in
                guard let self else { return }
                self.startPolling()
                let a = self.access
                DispatchQueue.main.async {
                    if a == .noAccess {
                        Ollie.shared.announce("I need Full Disk Access to read your texts.",
                                              chat: "Text Ollie needs Full Disk Access: System Settings → Privacy & Security → Full Disk Access → turn on Ollie.")
                        Self.openAccessSettings()
                    } else {
                        Ollie.shared.announce("Text me anytime.", chat: "Text Ollie on: text yourself from your iPhone and I'll do it here, then text you back.")
                    }
                }
            }
        } else {
            q.async { [weak self] in
                self?.timer?.cancel(); self?.timer = nil
                self?.scanner = nil
                self?.access = .off
            }
            DispatchQueue.main.async { self.endAway(); Ollie.shared.announce("Texting off.") }
        }
    }

    /// Read the database again from scratch (your addresses changed, Full Disk Access arrived).
    func reload() {
        q.async { [weak self] in self?.scanner = nil; self?.pollCount = 0 }
    }

    static func openAccessSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }

    /// For the menu and /texts.
    var summary: String {
        switch access {
        case .off: return "text ollie off"
        case .ok:
            let (mine, chats) = seen
            return "text ollie on: your addresses [\(mine)], self-chat [\(chats.isEmpty ? "none yet: text yourself once" : chats)]"
                + (away ? ", answering by text" : "")
        case .noAccess: return "text ollie on, but Ollie has no Full Disk Access (System Settings → Privacy & Security → Full Disk Access)"
        case .noDatabase: return "text ollie on, but there's no Messages database at \(Self.dbPath)"
        case .failed(let e): return "text ollie on, but reading Messages failed: \(e)"
        }
    }

    // MARK: reading (on q)

    private func startPolling() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 1.0, leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in self?.poll() }
        timer = t
        t.resume()
        poll()   // the first one now, so callers see the access state
    }

    private var pollCount = 0

    private func poll() {
        guard isOn else { return }
        pollCount += 1
        if scanner == nil {
            // Retry opening every 10 s (Full Disk Access may arrive while Ollie runs).
            guard pollCount == 1 || pollCount % 10 == 0 else { return }
            do {
                let s = try Scanner(path: Self.dbPath, extraSelf: extraSelf)
                s.lastRow = UserDefaults.standard.object(forKey: "ollie.texts.lastRow") as? Int64 ?? s.maxRow()
                if s.lastRow > s.maxRow() { s.lastRow = s.maxRow() }   // a different database (tests)
                scanner = s
                access = .ok
                lastProblem = ""
                seen = (s.own.sorted().joined(separator: ", "), s.selfChats.values.sorted().joined(separator: ", "))
                selfHandle = s.selfChats.values.sorted().first
                olog("texts: watching Messages (row \(s.lastRow)); yours: \(s.own.sorted()); self-chat: \(s.selfChats.values.sorted())")
            } catch let e as Scanner.Problem {
                note(e)
                return
            } catch { return }
        }
        guard let s = scanner else { return }
        do {
            let got = try s.scan(now: Date())
            seen = (s.own.sorted().joined(separator: ", "), s.selfChats.values.sorted().joined(separator: ", "))
            UserDefaults.standard.set(s.lastRow, forKey: "ollie.texts.lastRow")
            for m in got { take(m) }
        } catch let e as Scanner.Problem {
            scanner = nil
            note(e)
        } catch {}
    }

    private func note(_ e: Scanner.Problem) {
        switch e {
        case .noAccess: access = .noAccess
        case .noDatabase: access = .noDatabase
        case .sql(let m): access = .failed(m)
        }
        let p = "\(access)"
        if p != lastProblem { olog("texts: can't read Messages: \(summary)"); lastProblem = p }
    }

    /// At most this many texts a minute are acted on (a runaway loop can't flood the brain).
    private var takenAt: [Date] = []

    private func take(_ m: Scanner.Incoming) {
        takenAt = takenAt.filter { Date().timeIntervalSince($0) < 60 }
        guard takenAt.count < 12 else { olog("texts: too many texts this minute, skipped: \(m.text.prefix(60))"); return }
        takenAt.append(Date())
        olog("texts: from your iPhone: \(m.text.prefix(80))\(m.files.isEmpty ? "" : " + \(m.files.count) file(s)")")
        DispatchQueue.main.async { Ollie.shared.texted(m.text, files: m.files, replyTo: m.replyTo) }
    }

    // MARK: answering (main thread)

    /// You texted and haven't been back at the Mac since: answer by text, don't talk out loud.
    private(set) var away = false
    private var awaySince = Date.distantPast
    private var replyTo = ""
    private var working: Timer?
    private var pending: [String] = []
    private var flush: DispatchWorkItem?

    /// A text came in (called from `Ollie.texted`).
    func textArrived(replyTo to: String) {
        away = true
        awaySince = Date()
        replyTo = to
        working?.invalidate()
        working = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { _ in
            guard self.away, Ollie.shared.agent.isRunning else { return }
            let step = Ollie.shared.lastAction.map { " (\($0.lowercased()))" } ?? ""
            self.send("Still on it\(step).")
        }
    }

    /// You're at the Mac again (held Fn, typed in the notch): back to talking.
    func endAway() {
        guard away else { return }
        away = false
        working?.invalidate()
        olog("texts: back at the Mac, answering out loud again")
    }

    /// Answer by text, not out loud, right now.
    var quiet: Bool {
        if away, Date().timeIntervalSince(awaySince) > Self.awayFor { endAway() }
        return away
    }

    /// A line Ollie showed in its chat (a quick action's reply, a check-in, an error, "Stopped.", a heads-up).
    func shown(_ line: String) {
        guard quiet else { return }
        let t = line.trimmed
        guard !t.isEmpty else { return }
        pending.append(t)
        flush?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.pending.isEmpty else { return }
            let all = self.pending.joined(separator: "\n")
            self.pending = []
            self.send(all)
        }
        flush = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: w)
    }

    /// The brain's turn ended with this reply.
    func turnDone(_ reply: String, didWork: Bool) {
        guard quiet else { return }
        working?.invalidate()
        let r = reply.trimmed
        if !r.isEmpty { shown(r) } else if didWork { shown("Done.") }
    }

    private var sending = DispatchQueue(label: "ollie.texts.send")

    /// Your self-chat's address, once the database was read (Full Disk Access).
    private var selfHandle: String?

    /// A text you send Ollie is read (Text Ollie on, with Full Disk Access): your reply to a question gets back.
    var canReadReplies: Bool { isOn && access == .ok }

    /// Text the user themselves (a question Ollie is waiting on, `Questions`), whether or not they texted first.
    /// To: `ollie.ownerHandle` if set (`/question?me=+1…`), the self-chat Text Ollie knows, else "me" (send_message.py
    /// finds the me card's number or the Mac's iCloud address). Remembered, so the copy in the self-chat isn't an ask.
    @discardableResult
    func textOwner(_ text: String) -> Bool {
        let to = UserDefaults.standard.string(forKey: "ollie.ownerHandle")?.trimmed.nilIfEmpty
            ?? (replyTo.isEmpty ? nil : replyTo) ?? selfHandle ?? "me"
        let body = String(text.prefix(1500))
        q.async { [weak self] in
            if let s = self?.scanner { s.remember(sent: body) } else { Scanner.rememberLater(body) }
        }
        if Self.dryRun { olog("texts: (dry run) would text you (\(to)): \(body.prefix(120))"); return true }
        sending.async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = [(Bundle.main.resourcePath ?? "") + "/send_message.py", "--to", to, "--text", body]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            do {
                try p.run()
                p.waitUntilExit()
                let r = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmed
                olog("texts: texted you \"\(body.prefix(60))\" → \(r.prefix(160))")
                if r.hasPrefix("error") {
                    DispatchQueue.main.async {
                        Ollie.shared.notice("I couldn't text you: \(r.prefix(140)). Set your number with /question?me=…")
                    }
                }
            } catch {
                olog("texts: texting you failed: \(error.localizedDescription)")
            }
        }
        return true
    }

    func send(_ text: String) {
        let to = replyTo
        guard !to.isEmpty else { return }
        let body = String(text.prefix(1500))
        q.async { [weak self] in
            if let s = self?.scanner { s.remember(sent: body) } else { Scanner.rememberLater(body) }
        }
        if Self.dryRun { olog("texts: (dry run) would text \(to): \(body.prefix(120))"); return }
        sending.async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = [(Bundle.main.resourcePath ?? "") + "/send_message.py", "--to", to, "--text", body]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            do {
                try p.run()
                p.waitUntilExit()
                let r = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmed
                olog("texts: replied \"\(body.prefix(60))\" → \(r.prefix(120))")
            } catch {
                olog("texts: reply failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: the database part (no app state: tested by --texts-test)

    final class Scanner {
        enum Problem: Error { case noAccess, noDatabase, sql(String) }

        struct Incoming: Equatable {
            var row: Int64
            var text: String
            var files: [String]
            var replyTo: String
        }

        private var db: OpaquePointer?
        let extraSelf: [String]
        /// Your own addresses, normalized (last 10 digits of a phone, lowercased email).
        private(set) var own: Set<String> = []
        /// chat ROWID → chat_identifier of your 1:1 chats with yourself.
        private(set) var selfChats: [Int64: String] = [:]
        private var knownChats: Set<Int64> = []
        var lastRow: Int64 = 0
        private var lastRefresh = Date.distantPast
        /// Texts Ollie sent (and texts already taken): skipped when they show up (again) in the self-chat.
        private var recent: [(norm: String, at: Date)] = []
        private static var early: [String] = []

        init(path: String, extraSelf: [String] = []) throws {
            self.extraSelf = extraSelf
            guard FileManager.default.fileExists(atPath: path) else {
                // Without Full Disk Access the file can't even be seen in some setups.
                if FileManager.default.fileExists(atPath: (path as NSString).deletingLastPathComponent) {
                    throw Problem.noAccess
                }
                throw Problem.noDatabase
            }
            guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
                let m = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
                sqlite3_close(db); db = nil
                throw Self.classify(m)
            }
            sqlite3_busy_timeout(db, 1000)
            try refresh()
            for b in Self.early { remember(sent: b) }
            Self.early = []
        }

        deinit { sqlite3_close(db) }

        static func rememberLater(_ s: String) { early.append(s) }

        static func classify(_ m: String) -> Problem {
            let l = m.lowercased()
            if l.contains("authorization denied") || l.contains("not authorized") || l.contains("unable to open") || l.contains("permission") {
                return .noAccess
            }
            return .sql(m)
        }

        static func norm(address a: String) -> String {
            var s = a.trimmed
            if s.count > 2, s.dropFirst().first == ":" { s = String(s.dropFirst(2)) }   // "E:me@icloud.com", "P:+1…"
            if s.contains("@") { return s.lowercased() }
            let d = s.filter(\.isNumber)
            return d.count >= 10 ? String(d.suffix(10)) : d
        }

        static func norm(text t: String) -> String { t.lowercased().filter { $0.isLetter || $0.isNumber } }

        /// The message text: `text`, or, on newer macOS, the string inside the archived `attributedBody`.
        static func bodyText(_ text: String?, _ attributed: Data?) -> String {
            if let text, !text.isEmpty { return text }
            guard let b = attributed.map([UInt8].init), let i = find(Array("NSString".utf8), in: b) else { return "" }
            var j = i + 8 + 5
            guard j < b.count else { return "" }
            var n = Int(b[j]); j += 1
            let extra = [0x81: 2, 0x82: 3, 0x83: 4][n] ?? 0
            if extra > 0 {
                guard j + extra <= b.count else { return "" }
                n = 0
                for k in 0..<extra { n |= Int(b[j + k]) << (8 * k) }
                j += extra
            }
            guard n > 0, j + n <= b.count else { return "" }
            return String(decoding: b[j..<(j + n)], as: UTF8.self)
        }

        private static func find(_ needle: [UInt8], in hay: [UInt8]) -> Int? {
            guard hay.count >= needle.count else { return nil }
            for i in 0...(hay.count - needle.count) where hay[i] == needle[0] && Array(hay[i..<(i + needle.count)]) == needle {
                return i
            }
            return nil
        }

        func maxRow() -> Int64 { (try? rows("SELECT MAX(ROWID) FROM message").first?[0] as? Int64) ?? 0 }

        /// Which addresses are yours and which chats are you texting yourself.
        func refresh() throws {
            var mine = Set(extraSelf.map(Self.norm(address:)))
            for r in try rows("SELECT DISTINCT account FROM message WHERE is_from_me = 1 AND account IS NOT NULL AND account != ''") {
                if let a = r[0] as? String { mine.insert(Self.norm(address: a)) }
            }
            for r in try rows("SELECT DISTINCT destination_caller_id FROM message WHERE destination_caller_id IS NOT NULL AND destination_caller_id != ''") {
                if let a = r[0] as? String { mine.insert(Self.norm(address: a)) }
            }
            mine.remove("")
            own = mine
            var chats: [Int64: String] = [:]
            var known: Set<Int64> = []
            for r in try rows("SELECT ROWID, chat_identifier, style FROM chat") {
                guard let id = r[0] as? Int64 else { continue }
                known.insert(id)
                // style 45 = a 1:1 chat (43 = group). Its identifier is the other side's address: yours, in a self-chat.
                if let ident = r[1] as? String, (r[2] as? Int64) == 45, mine.contains(Self.norm(address: ident)) {
                    chats[id] = ident
                }
            }
            selfChats = chats
            knownChats = known
            lastRefresh = Date()
        }

        func remember(sent text: String) {
            recent.append((Self.norm(text: text), Date()))
            // One text can come back as several lines (a joined reply): remember each too.
            for line in text.split(separator: "\n") where line.count > 1 { recent.append((Self.norm(text: String(line)), Date())) }
        }

        /// New texts in your self-chat since the last call (oldest first). Moves `lastRow` past everything read.
        func scan(now: Date) throws -> [Incoming] {
            let r = try rows("""
                SELECT m.ROWID, m.text, m.attributedBody, m.date, m.associated_message_type, m.item_type, cmj.chat_id
                FROM message m JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                WHERE m.ROWID > \(lastRow) ORDER BY m.ROWID LIMIT 200
                """)
            guard !r.isEmpty else { return [] }
            if r.contains(where: { !knownChats.contains($0[6] as? Int64 ?? -1) }) || now.timeIntervalSince(lastRefresh) > 300 {
                try refresh()
            }
            recent = recent.filter { now.timeIntervalSince($0.at) < 15 * 60 }
            var out: [Incoming] = []
            for row in r {
                let id = row[0] as? Int64 ?? 0
                lastRow = max(lastRow, id)
                guard let chat = row[6] as? Int64, let to = selfChats[chat] else { continue }
                guard (row[4] as? Int64 ?? 0) == 0, (row[5] as? Int64 ?? 0) == 0 else { continue }   // tapbacks, renames…
                var text = Self.bodyText(row[1] as? String, row[2] as? Data)
                text = text.replacingOccurrences(of: "\u{FFFC}", with: "").trimmed   // attachment placeholders
                let files = try attachments(id)
                guard !text.isEmpty || !files.isEmpty else { continue }
                let raw = row[3] as? Int64 ?? 0
                let secs = raw > 1_000_000_000_000 ? Double(raw) / 1e9 : Double(raw)
                let age = now.timeIntervalSince(Date(timeIntervalSinceReferenceDate: secs))
                if age > Texts.staleAfter {
                    olog("texts: skipped a text from \(Int(age / 60)) min ago: \(text.prefix(60))")
                    continue
                }
                let n = Self.norm(text: text.isEmpty ? files.joined() : text)
                // Ollie's own reply coming back, or the second copy of a text already taken (sent + received).
                if recent.contains(where: { $0.norm == n }) { continue }
                recent.append((n, now))
                out.append(Incoming(row: id, text: text, files: files, replyTo: to))
            }
            return out
        }

        private func attachments(_ message: Int64) throws -> [String] {
            try rows("""
                SELECT a.filename FROM attachment a JOIN message_attachment_join j ON j.attachment_id = a.ROWID
                WHERE j.message_id = \(message)
                """).compactMap { ($0[0] as? String).map { ($0 as NSString).expandingTildeInPath } }
        }

        private func rows(_ sql: String) throws -> [[Any?]] {
            guard let db else { throw Problem.sql("closed") }
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else {
                throw Self.classify(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(st) }
            var out: [[Any?]] = []
            while true {
                let rc = sqlite3_step(st)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw Self.classify(String(cString: sqlite3_errmsg(db))) }
                var row: [Any?] = []
                for c in 0..<sqlite3_column_count(st) {
                    switch sqlite3_column_type(st, c) {
                    case SQLITE_INTEGER: row.append(sqlite3_column_int64(st, c))
                    case SQLITE_TEXT: row.append(String(cString: sqlite3_column_text(st, c)))
                    case SQLITE_BLOB:
                        let n = Int(sqlite3_column_bytes(st, c))
                        row.append(n > 0 ? Data(bytes: sqlite3_column_blob(st, c), count: n) : Data())
                    default: row.append(nil)
                    }
                }
                out.append(row)
            }
            return out
        }
    }
}
