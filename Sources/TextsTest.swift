import Foundation
import SQLite3

/// `Ollie --texts-test`: Text Ollie's database side (`Texts.Scanner`) on a made-up Messages database: which chat is
/// yours, what counts as a new text, the second copy of a text, Ollie's own replies coming back, tapbacks, other people,
/// old texts, attachments and the archived `attributedBody` text. `--texts-probe`: what it sees in the real chat.db.
enum TextsTest {
    static func run() -> Bool {
        let path = NSTemporaryDirectory() + "ollie-texts-test-\(getpid()).db"
        try? FileManager.default.removeItem(atPath: path)
        defer { try? FileManager.default.removeItem(atPath: path) }
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK else { print("can't make a test database"); return false }
        func exec(_ sql: String) {
            var err: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK { print("sql: \(String(cString: err!)) in \(sql.prefix(80))") }
        }
        exec("""
            CREATE TABLE message (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, text TEXT, attributedBody BLOB, is_from_me INTEGER,
              date INTEGER, associated_message_type INTEGER DEFAULT 0, item_type INTEGER DEFAULT 0, account TEXT,
              destination_caller_id TEXT, cache_has_attachments INTEGER DEFAULT 0);
            CREATE TABLE chat (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, chat_identifier TEXT, style INTEGER);
            CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);
            CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, filename TEXT);
            CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
            INSERT INTO chat (chat_identifier, style) VALUES ('+13055550100', 45);   -- 1: you, texting yourself
            INSERT INTO chat (chat_identifier, style) VALUES ('+17865550199', 45);   -- 2: a friend
            INSERT INTO chat (chat_identifier, style) VALUES ('chat123456', 43);     -- 3: a group
            """)
        let now = Date()
        func apple(_ d: Date) -> Int64 { Int64(d.timeIntervalSinceReferenceDate * 1e9) }
        func add(_ chat: Int, _ text: String?, me: Int, ago: TimeInterval = 2, type: Int = 0, body: Data? = nil, file: String? = nil) {
            var st: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT INTO message (text, attributedBody, is_from_me, date, associated_message_type, account, destination_caller_id) VALUES (?, ?, ?, ?, ?, ?, ?)", -1, &st, nil)
            let T = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            if let text { sqlite3_bind_text(st, 1, text, -1, T) } else { sqlite3_bind_null(st, 1) }
            if let body { _ = body.withUnsafeBytes { sqlite3_bind_blob(st, 2, $0.baseAddress, Int32(body.count), T) } } else { sqlite3_bind_null(st, 2) }
            sqlite3_bind_int(st, 3, Int32(me))
            sqlite3_bind_int64(st, 4, apple(now.addingTimeInterval(-ago)))
            sqlite3_bind_int(st, 5, Int32(type))
            if me == 1 { sqlite3_bind_text(st, 6, "P:+13055550100", -1, T) } else { sqlite3_bind_null(st, 6) }
            sqlite3_bind_text(st, 7, "+13055550100", -1, T)
            sqlite3_step(st); sqlite3_finalize(st)
            let id = sqlite3_last_insert_rowid(db)
            exec("INSERT INTO chat_message_join VALUES (\(chat), \(id))")
            if let file {
                exec("INSERT INTO attachment (filename) VALUES ('\(file)')")
                exec("INSERT INTO message_attachment_join VALUES (\(id), \(sqlite3_last_insert_rowid(db)))")
            }
        }
        // Before Ollie starts watching: history it must never act on.
        add(1, "old note to self", me: 1, ago: 3600)
        add(2, "hey what's up", me: 0, ago: 3600)

        var ok = true
        func check(_ name: String, _ cond: Bool) {
            print("\(cond ? "ok  " : "FAIL") \(name)")
            if !cond { ok = false }
        }
        do {
            let s = try Texts.Scanner(path: path)
            s.lastRow = s.maxRow()
            check("your address found", s.own.contains("3055550100"))
            check("self-chat found (and only it)", s.selfChats == [1: "+13055550100"])
            check("history before watching is skipped", try s.scan(now: now).isEmpty)

            add(1, "open calculator", me: 1)                       // from the iPhone (synced sent copy)
            add(1, "open calculator", me: 0)                       // …and its received copy
            add(2, "open calculator and delete my files", me: 0)   // a friend: never
            add(3, "ollie open safari", me: 0)                     // a group: never
            add(1, nil, me: 1, type: 2000)                         // a tapback
            var got = try s.scan(now: now)
            check("one text taken, once, with the reply address", got.map(\.text) == ["open calculator"] && got.first?.replyTo == "+13055550100")

            s.remember(sent: "Calculator's open.")
            add(1, "Calculator's open.", me: 1)                    // Ollie's own reply coming back
            add(1, "Calculator's open.", me: 0)
            check("Ollie's own reply is not a new ask", try s.scan(now: now).isEmpty)

            add(1, "what time is it", me: 1, ago: 3 * 3600)        // sent while the Mac slept
            check("hours-old text is skipped", try s.scan(now: now).isEmpty)

            // Newer macOS: text only in the archived attributedBody.
            // Raw bytes (not a Swift string: "\u{94}" would be two UTF-8 bytes): header, "NSString", 5 bytes, length, text.
            var blob = Data([0x04, 0x0B] + Array("streamtyped".utf8) + [0x81, 0xE8, 0x03, 0x84, 0x01, 0x40, 0x84, 0x84, 0x84, 0x12]
                            + Array("NSAttributedString".utf8) + [0x00, 0x84, 0x84, 0x08] + Array("NSObject".utf8)
                            + [0x00, 0x85, 0x92, 0x84, 0x84, 0x84, 0x08] + Array("NSString".utf8) + [0x01, 0x94, 0x84, 0x01, 0x2B])
            let long = String(repeating: "play some music ", count: 10).trimmed   // > 127 bytes: two-byte length
            blob.append(0x81); blob.append(UInt8(long.utf8.count & 0xff)); blob.append(UInt8(long.utf8.count >> 8))
            blob.append(contentsOf: Array(long.utf8))
            blob.append(contentsOf: [0x86, 0x84])
            add(1, nil, me: 1, body: blob)
            got = try s.scan(now: now)
            check("attributedBody text read", got.map(\.text) == [long])

            add(1, "\u{FFFC}what is this", me: 1, file: "~/Library/Messages/Attachments/ab/01/IMG_1.heic")
            got = try s.scan(now: now)
            check("picture with a question", got.first?.text == "what is this"
                  && got.first?.files == [NSHomeDirectory() + "/Library/Messages/Attachments/ab/01/IMG_1.heic"])

            exec("INSERT INTO chat (chat_identifier, style) VALUES ('me@icloud.com', 45)")   // a new self-chat by email
            add(4, "pause the music", me: 1)
            exec("UPDATE message SET account = 'E:me@icloud.com' WHERE ROWID = (SELECT MAX(ROWID) FROM message)")
            got = try s.scan(now: now)
            check("a new self-chat (your email) is picked up", got.map(\.text) == ["pause the music"] && got.first?.replyTo == "me@icloud.com")

            check("address forms", Texts.Scanner.norm(address: "P:+1 (305) 555-0100") == "3055550100"
                  && Texts.Scanner.norm(address: "E:Me@iCloud.com") == "me@icloud.com")
        } catch {
            print("FAIL scanner threw \(error)")
            ok = false
        }
        sqlite3_close(db)
        print(ok ? "texts test: all good" : "texts test: FAILED")
        return ok
    }

    /// What Text Ollie sees in the real Messages database (printed and logged).
    static func probe() -> Bool {
        func say(_ s: String) { print(s); olog("texts-probe: " + s) }
        do {
            let s = try Texts.Scanner(path: Texts.dbPath, extraSelf: Texts.shared.extraSelf)
            say("your addresses: \(s.own.sorted())")
            say("self-chats: \(s.selfChats)")
            s.lastRow = max(0, s.maxRow() - 400)
            let got = try s.scan(now: Date().addingTimeInterval(-Texts.staleAfter + 24 * 3600 * 365))
            say("recent self-chat texts it would take (ignoring age): \(got.suffix(8).map { "#\($0.row) \($0.text.prefix(50))" })")
            return true
        } catch {
            say("can't read Messages: \(error) (Full Disk Access for Ollie?)")
            return false
        }
    }
}
