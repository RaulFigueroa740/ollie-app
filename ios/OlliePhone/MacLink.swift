import Foundation
import Security
import SwiftUI

/// The link to Ollie on the Mac (`PhoneLink` there): pairing, asking, following the chat, stopping, Ollie's voice.
/// Every request carries the pairing key; the Mac only answers Tailscale addresses (and itself, for the Simulator).
@MainActor
final class MacLink: ObservableObject {
    /// One of the Mac's displays (`displays` in each `/phone/events` reply), left to right.
    struct Display: Identifiable, Equatable {
        let id: Int
        let name: String
        let builtin: Bool
        let main: Bool
        var width = 16, height = 10   // points, for laying them out side by side
        var aspect: CGFloat { CGFloat(max(width, 1)) / CGFloat(max(height, 1)) }
    }

    struct Line: Identifiable, Equatable {
        let id: String
        var seq: Int
        var kind: String   // you, ollie, step, note
        var text: String
        var icon: String
    }

    @Published private(set) var host = UserDefaults.standard.string(forKey: "mac.host") ?? ""
    @Published private(set) var port = UserDefaults.standard.integer(forKey: "mac.port") == 0 ? 8181 : UserDefaults.standard.integer(forKey: "mac.port")
    @Published private(set) var macName = UserDefaults.standard.string(forKey: "mac.name") ?? "your Mac"
    private var key = Keychain.get("mac.key") ?? ""

    @Published private(set) var lines: [Line] = []
    @Published private(set) var state = "idle"
    @Published private(set) var step = ""
    @Published private(set) var busy = false
    @Published private(set) var online = false
    /// Why it isn't working, in plain words (nil when fine).
    @Published private(set) var problem: String?
    /// What you just said, shown until the Mac has it.
    @Published private(set) var pending: String?
    /// The Mac's displays, left to right (empty until the Mac says, or an older Ollie that doesn't list them).
    @Published private(set) var displays: [Display] = []
    /// Questions Ollie is waiting on you for (Questions.swift): cards above the chat, and notifications.
    @Published private(set) var questions: [Question] = []
    /// The orb's colors per state, from the Mac's current theme.
    @Published private(set) var theme: [String: [Color]] = [:]

    @AppStorage("speakReplies") var speakReplies = true
    /// The in-bed talk screen is up: Ollie's replies are always spoken here (that's the whole point of it).
    var inBed = false
    @AppStorage("ollieVoice") var ollieVoice = true

    let speaker = Speaker()

    var paired: Bool { !host.isEmpty && !key.isEmpty }
    var currentKey: String { key }

    private var seq = 0
    private var polling: Task<Void, Never>?
    private var loaded = false
    /// Ollie's lines are spoken here only for a while after you asked from the phone (not when you're at the Mac).
    private var askedAt = Date.distantPast

    init() {
        speaker.fetch = { [weak self] text in await self?.voice(text) }
        if paired { resume() }
    }

    // MARK: pairing

    /// `ollie://pair?host=…&port=…&key=…&name=…` (the Mac's pairing QR code, or a pasted link).
    @discardableResult
    func pair(with url: URL) -> Bool {
        guard url.scheme == "ollie", url.host == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            problem = "That isn't an Ollie pairing link."
            return false
        }
        // A "+" in a query is a space (form encoding); the key itself never has one.
        func v(_ n: String) -> String? { items.first { $0.name == n }?.value?.replacingOccurrences(of: "+", with: " ") }
        guard let h = v("host"), !h.isEmpty, let k = v("key"), k.count >= 40 else {
            problem = "That pairing link is missing its key."
            return false
        }
        set(host: h, port: Int(v("port") ?? "") ?? 8181, key: k)
        if let n = v("name"), !n.isEmpty { macName = n; UserDefaults.standard.set(n, forKey: "mac.name") }
        return true
    }

    func set(host: String, port: Int, key: String) {
        self.host = host.trimmingCharacters(in: .whitespaces)
        self.port = port
        self.key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(self.host, forKey: "mac.host")
        UserDefaults.standard.set(port, forKey: "mac.port")
        Keychain.set("mac.key", self.key)
        lines = []; seq = 0; loaded = false; problem = nil
        pause()
        resume()
    }

    func unpair() {
        pause()
        host = ""; key = ""
        UserDefaults.standard.removeObject(forKey: "mac.host")
        Keychain.set("mac.key", nil)
        lines = []; seq = 0; loaded = false; online = false
    }

    // MARK: following the chat

    func resume() {
        guard paired, polling == nil else { return }
        polling = Task { [weak self] in await self?.pollLoop() }
    }

    func pause() {
        polling?.cancel()
        polling = nil
        QuestionAlerts.schedule()   // look for Ollie's questions now and then while the app is closed
    }

    private func pollLoop() async {
        var failures = 0
        while !Task.isCancelled {
            do {
                let (d, code) = try await request("/phone/events?after=\(seq)&wait=\(loaded ? 25 : 0)", timeout: 40)
                guard code == 200 else { throw LinkError.http(code, Self.message(d)) }
                take(d)
                failures = 0
                online = true
                problem = nil
            } catch {
                if Task.isCancelled { break }
                failures += 1
                online = false
                problem = Self.explain(error)
                try? await Task.sleep(nanoseconds: UInt64(min(10, Double(failures) * 1.5) * 1e9))
            }
        }
    }

    private func take(_ d: Data) {
        guard let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        if o["reset"] as? Bool == true { lines = [] }
        state = o["state"] as? String ?? "idle"
        busy = o["busy"] as? Bool ?? false
        step = o["step"] as? String ?? ""
        if let th = o["theme"] as? [String: [String]] {
            let t = th.mapValues { $0.compactMap { UInt32($0, radix: 16) }.map { Color(hex: $0) } }
            if t != theme { theme = t }
        }
        if let id = o["themeId"] as? String { ThemeStore.shared.macSays(id) }
        if let ds = o["displays"] as? [[String: Any]] {
            let list = ds.compactMap { d -> Display? in
                guard let id = d["id"] as? Int else { return nil }
                return Display(id: id, name: d["name"] as? String ?? "Screen", builtin: d["builtin"] as? Bool ?? false,
                               main: d["main"] as? Bool ?? false,
                               width: d["width"] as? Int ?? 16, height: d["height"] as? Int ?? 10)
            }
            if list != displays { displays = list }
        }
        if let qs = QuestionAlerts.parse(o) {
            if qs != questions { questions = qs }
            QuestionAlerts.notify(qs)
        }
        let new = (o["lines"] as? [[String: Any]]) ?? []
        for l in new {
            let line = Line(id: l["id"] as? String ?? UUID().uuidString, seq: l["seq"] as? Int ?? 0,
                            kind: l["kind"] as? String ?? "note", text: l["text"] as? String ?? "", icon: l["icon"] as? String ?? "")
            if let i = lines.firstIndex(where: { $0.id == line.id }) { lines[i] = line } else { lines.append(line) }
            if line.kind == "you" { pending = nil }
            if loaded, line.kind == "ollie", speakReplies || inBed, Date().timeIntervalSince(askedAt) < 15 * 60 {
                speaker.say(line.text)
            }
        }
        if lines.count > 200 { lines.removeFirst(lines.count - 200) }
        seq = o["seq"] as? Int ?? seq
        loaded = true
    }

    // MARK: asking

    /// Send what you said: the recording (16 kHz WAV, the Mac's Whisper transcribes it) and what the phone heard.
    func ask(wav: Data?, heard: String) async {
        await send(body: wav, heard: heard, typed: false)
    }

    func ask(typed text: String) async {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        await send(body: nil, heard: t, typed: true)
    }

    // MARK: the in-bed talk button (a remote Fn key)

    private var talkDownTask: Task<Void, Never>?

    /// The talk button went down: like Fn down on the Mac, Ollie stops talking (here and there) and listens.
    func talkDown() {
        speaker.stop()
        askedAt = Date()
        problem = nil
        talkDownTask = Task { _ = try? await request("/phone/talk", method: "POST", timeout: 8) }
    }

    /// The talk button came up: send the recording (may be empty: a tap) like Fn up. Answers what the Mac did:
    /// "sent" (it's working on it), "stopped" (a tap or "stop" over a running task), "nothing" (nothing heard);
    /// nil when it couldn't be reached (`problem` says why).
    func talkUp(wav: Data?, heard: String) async -> String? {
        await talkDownTask?.value   // the Mac must hear "down" before "up", or a tap can't stop a task
        talkDownTask = nil
        return await send(body: wav, heard: heard, typed: false, talk: true)
    }

    @discardableResult
    private func send(body: Data?, heard: String, typed: Bool, talk: Bool = false) async -> String? {
        speaker.stop()
        askedAt = Date()
        pending = heard.isEmpty ? (talk ? nil : "…") : heard
        var h = ["X-Ollie-Heard": heard.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""]
        if typed { h["X-Ollie-Typed"] = "1" }
        if talk { h["X-Ollie-Talk"] = "1" }
        if body != nil { h["Content-Type"] = "audio/wav" }
        do {
            let (d, code) = try await request("/phone/ask", method: "POST", body: body, headers: h, timeout: 30)
            guard code == 200 else { throw LinkError.http(code, Self.message(d)) }
            let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
            let said = (o?["heard"] as? String) ?? ""
            if talk {
                // An older Ollie on the Mac doesn't know the talk button: it answers like a plain ask (no "did").
                let did = (o?["did"] as? String) ?? (said.isEmpty ? "nothing" : "sent")
                pending = did == "sent" ? said : nil
                if did == "sent" { resume() }
                return did
            }
            if said.isEmpty {
                pending = nil
                problem = "Didn't catch that. Try again?"
                Task { try? await Task.sleep(nanoseconds: 3_000_000_000); if self.problem == "Didn't catch that. Try again?" { self.problem = nil } }
            } else {
                pending = said
                resume()
            }
            return "sent"
        } catch {
            pending = nil
            problem = Self.explain(error)
            return nil
        }
    }

    /// Answer a question Ollie asked (a card's button or reply box).
    func answer(_ q: Question, _ text: String) {
        questions.removeAll { $0.id == q.id }
        QuestionAlerts.clear(q.id)
        askedAt = Date()
        Task {
            do {
                let body = try JSONSerialization.data(withJSONObject: ["id": q.id, "text": text])
                let (d, code) = try await request("/phone/answer", method: "POST", body: body,
                                                  headers: ["Content-Type": "application/json"], timeout: 20)
                if code != 200 { problem = Self.message(d).isEmpty ? "Your Mac didn't take that answer." : Self.message(d) }
            } catch {
                problem = Self.explain(error)
            }
        }
    }

    /// A request with the saved pairing, for when the app isn't running in front (a notification's answer, a
    /// background refresh): no MacLink object may exist then.
    nonisolated static func standalone(_ path: String, method: String = "GET", body: Data? = nil,
                                       timeout: TimeInterval) async throws -> (Data, Int) {
        let host = UserDefaults.standard.string(forKey: "mac.host") ?? ""
        let p = UserDefaults.standard.integer(forKey: "mac.port")
        guard let key = Keychain.get("mac.key"), !host.isEmpty else { throw LinkError.notPaired }
        let h = host.contains(":") ? "[\(host)]" : host
        guard let url = URL(string: "http://\(h):\(p == 0 ? 8181 : p)\(path)") else { throw LinkError.notPaired }
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        r.httpMethod = method
        r.httpBody = body
        r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if body != nil { r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (d, resp) = try await URLSession.shared.data(for: r)
        return (d, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }

    func stop() {
        speaker.stop()
        Task { _ = try? await request("/phone/stop", method: "POST", timeout: 10) }
    }

    /// Ollie's own voice (Kokoro on the Mac); nil = the phone's voice says it.
    private func voice(_ text: String) async -> Data? {
        guard ollieVoice else { return nil }
        guard let (d, code) = try? await request("/phone/tts", method: "POST", body: Data(text.utf8), timeout: 12), code == 200 else { return nil }
        return d
    }

    /// Ollie's settings on the Mac (`/phone/settings`): read them (nil) or change some (`["model": "opus"]`), and get
    /// them all back. Throws with a plain-words message.
    func macSettings(_ change: [String: Any]? = nil) async throws -> [String: Any] {
        let body = try change.map { try JSONSerialization.data(withJSONObject: $0) }
        let (d, code) = try await request("/phone/settings", method: change == nil ? "GET" : "POST", body: body,
                                          headers: change == nil ? [:] : ["Content-Type": "application/json"], timeout: 15)
        guard code == 200, let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            throw LinkError.http(code, code == 404 ? "Update Ollie on your Mac to change its settings from here." : Self.message(d))
        }
        if let id = o["theme"] as? String { ThemeStore.shared.macSays(id) }
        return o
    }

    /// The Mac's volume, mute and screen brightness (`/phone/controls`): read them (nil) or set some
    /// (`["volume": 40]`, 0…100), and get them back. Throws with a plain-words message.
    func macControls(_ change: [String: Any]? = nil) async throws -> [String: Any] {
        let body = try change.map { try JSONSerialization.data(withJSONObject: $0) }
        let (d, code) = try await request("/phone/controls", method: change == nil ? "GET" : "POST", body: body,
                                          headers: change == nil ? [:] : ["Content-Type": "application/json"], timeout: 8)
        guard code == 200, let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            throw LinkError.http(code, code == 404 ? "Update Ollie on your Mac to change its volume and brightness from here."
                                                    : Self.message(d))
        }
        return o
    }

    /// Plain words for a failed call.
    static func describe(_ e: Error) -> String { explain(e) }

    /// The live screen's request (ScreenFeed keeps it open).
    /// `display`: one of `displays`' ids; nil = the Mac's main display.
    func screenRequest(width: Int, fps: Int = 8, display: Int? = nil) -> URLRequest? {
        guard paired else { return nil }
        let h = host.contains(":") ? "[\(host)]" : host
        let d = display.map { "&display=\($0)" } ?? ""
        guard let url = URL(string: "http://\(h):\(port)/phone/screen?width=\(width)&fps=\(fps)\(d)") else { return nil }
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return r
    }

    // MARK: HTTP

    enum LinkError: Error { case http(Int, String), notPaired }

    private func request(_ path: String, method: String = "GET", body: Data? = nil, headers: [String: String] = [:],
                         timeout: TimeInterval) async throws -> (Data, Int) {
        guard paired else { throw LinkError.notPaired }
        let h = host.contains(":") ? "[\(host)]" : host
        guard let url = URL(string: "http://\(h):\(port)\(path)") else { throw LinkError.notPaired }
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        r.httpMethod = method
        r.httpBody = body
        r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        let (d, resp) = try await Self.session.data(for: r)
        return (d, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 45
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    private static func message(_ d: Data) -> String {
        ((try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["error"] as? String) ?? ""
    }

    private static func explain(_ e: Error) -> String {
        if case LinkError.http(let code, let m) = e {
            if code == 401 { return "Not paired: scan the code on your Mac again (Ollie menu → iPhone App → Pair iPhone…)." }
            return m.isEmpty ? "Your Mac said error \(code)." : m
        }
        if case LinkError.notPaired = e { return "Not paired yet." }
        let ns = e as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorNetworkConnectionLost:
                return "Can't reach your Mac. Is Tailscale on here and on the Mac, and is Ollie running?"
            case NSURLErrorNotConnectedToInternet: return "No internet connection."
            default: break
            }
        }
        return e.localizedDescription
    }
}

/// The pairing key lives in the Keychain (this device only).
enum Keychain {
    static func get(_ name: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: name,
                                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func set(_ name: String, _ value: String?) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: name]
        SecItemDelete(q as CFDictionary)
        guard let value else { return }
        var add = q
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}
