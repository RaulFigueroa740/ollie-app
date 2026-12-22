import AppKit
import Combine
import CoreImage
import IOKit.ps
import IOKit.pwr_mgt
import Network
import ServiceManagement
import SwiftUI

/// Ollie on your iPhone: the phone app (`ios/`) talks to Ollie here from anywhere, through Tailscale.
///
/// The phone records what you say and posts it (16 kHz WAV + the phone's own transcript) to `/phone/ask`. Whisper here
/// transcribes it (the phone's text is the fallback) and it goes into `Ollie.command` through `Ollie.texted`, so it gets
/// Text Ollie's "away" mode: Ollie stays quiet on the Mac until you're back (Fn, the notch's type box), and the brain is
/// told it came from your iPhone. The phone follows the chat with `/phone/events` (a long poll: every chat line, the step
/// Ollie is on, its state) and speaks Ollie's lines in Ollie's own voice through `/phone/tts` (Kokoro here).
///
/// Who can talk to it: Ollie runs any shell command, so whoever can ask owns the Mac. Two locks:
///  - Connections are only taken from Tailscale addresses (100.64.0.0/10, fd7a:115c:a1e0::/48) and this Mac itself
///    (the Simulator). Nothing on your Wi-Fi or the internet gets past the first packet.
///  - Every request carries `Authorization: Bearer <key>`: a random 256-bit key in `phone.json` (data folder, mode 600),
///    given to the phone once by the pairing QR code (menu → iPhone App → Pair iPhone…). "Unpair Phones" makes a new key.
///    Wrong keys are logged; 5 in a minute from one address shut that address out for the rest of the minute.
///
/// Port: the screen server's + 1 (8181 for Ollie, 8191 for Ollie Local). Staying reachable (Dec 16 audit, "make sure
/// Ollie doesn't lose its connection to my phone"):
///  - The Mac is kept from idle sleep, plugged in or on battery down to 20% (the display still sleeps). Closing the lid
///    still sleeps it: macOS doesn't let an app stop that.
///  - The listener heals itself: a failed or dead listener (after sleep, a network change, or the port still held by an
///    Ollie that was quitting) is rebuilt, and every 30 s Ollie connects to its own port to check it answers.
///  - TCP keepalive on every connection, so a phone that vanished (lost signal) is noticed and its screen stream dropped.
///  - Ollie opens at login (`ServiceManagement`, menu → iPhone App → Open Ollie at Login), so a restart doesn't cut it.
///  - After a crash a small watchdog reopens Ollie (`Watchdog`).
/// A locked screen still blocks clicking around.
/// On/off: menu → iPhone App (`ollie.phone`, on by default). Test: `curl -H "Authorization: Bearer $(…key…)"
/// 127.0.0.1:8181/phone/hello`, or `Ollie --phone-test` (the address filter and WAV reader).
final class PhoneLink {
    static let shared = PhoneLink()
    static let port: UInt16 = Variant.port + 1
    static let file = Variant.dataDir + "/phone.json"

    private(set) var isOn = (UserDefaults.standard.object(forKey: "ollie.phone") as? Bool) ?? true
    private var listener: NWListener?
    private let q = DispatchQueue(label: "ollie.phone", qos: .userInitiated)
    private var subs: Set<AnyCancellable> = []

    // MARK: on / off

    func start() {
        guard isOn else { return }
        _ = key   // make it now, so the pairing code is ready
        listen()
        follow()
        keepAwake()
        LoginItem.ensure()
        if wakeObserver == nil {
            // After sleep the network comes back with new routes; make sure the listener still answers.
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                olog("phone: Mac woke, checking the listener")
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.checkListener() }
            }
        }
    }

    private var wakeObserver: NSObjectProtocol?

    func set(_ on: Bool) {
        isOn = on
        UserDefaults.standard.set(on, forKey: "ollie.phone")
        olog("phone: \(on ? "on" : "off")")
        if on { start() } else {
            let l = listener; listener = nil; l?.cancel()
            subs = []
            awakeTimer?.invalidate(); awakeTimer = nil
            allowSleep()
            flushWaiters()
            PhoneScreen.shared.dropAll()
        }
    }

    // MARK: the key

    private var cachedKey: String?

    /// The shared secret the phone sends with every request. Made once, kept in phone.json (only you can read it).
    var key: String {
        if let k = cachedKey { return k }
        if let d = FileManager.default.contents(atPath: Self.file),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let k = o["key"] as? String, k.count >= 40 {
            cachedKey = k
            return k
        }
        return newKey()
    }

    @discardableResult
    func newKey() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let k = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        try? FileManager.default.createDirectory(atPath: Variant.dataDir, withIntermediateDirectories: true)
        let o: [String: Any] = ["key": k, "made": ISO8601DateFormatter().string(from: Date())]
        if let d = try? JSONSerialization.data(withJSONObject: o) {
            FileManager.default.createFile(atPath: Self.file, contents: d, attributes: [.posixPermissions: 0o600])
        }
        cachedKey = k
        olog("phone: new pairing key made")
        return k
    }

    // MARK: who may connect

    /// This Mac's Tailscale address, if Tailscale is up (the phone reaches it at this). The App Store Tailscale's
    /// address doesn't show among the network interfaces, so its own command line is asked when the interfaces don't have it.
    static func tailscaleIP() -> String? {
        if let ip = interfaceTailscaleIP() { return ip }
        for cli in ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale"]
        where FileManager.default.isExecutableFile(atPath: cli) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: cli)
            p.arguments = ["ip", "-4"]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = Pipe()
            guard (try? p.run()) != nil else { continue }
            let deadline = Date().addingTimeInterval(3)
            while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            if p.isRunning { p.terminate(); continue }
            let ip = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { isTailscale($0) }
            if let ip { return ip }
        }
        return nil
    }

    private static func interfaceTailscaleIP() -> String? {
        var ifs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifs) == 0, let first = ifs else { return nil }
        defer { freeifaddrs(ifs) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let i = p {
            defer { p = i.pointee.ifa_next }
            guard let sa = i.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let s = String(cString: host)
            if isTailscale(s) { return s }
        }
        return nil
    }

    /// 100.64.0.0/10 (Tailscale's IPv4 range) or fd7a:115c:a1e0::/48 (its IPv6 one).
    static func isTailscale(_ host: String) -> Bool {
        var h = host.lowercased()
        if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) }
        if h.hasPrefix("::ffff:") { h = String(h.dropFirst(7)) }
        if h.hasPrefix("fd7a:115c:a1e0:") { return true }
        let parts = h.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && (64...127).contains(parts[1])
    }

    static func isLoopback(_ host: String) -> Bool {
        var h = host.lowercased()
        if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) }
        if h.hasPrefix("::ffff:") { h = String(h.dropFirst(7)) }
        return h == "::1" || h.hasPrefix("127.")
    }

    static func allowed(_ host: String) -> Bool { isTailscale(host) || isLoopback(host) }

    private static func host(of e: NWEndpoint) -> String {
        guard case .hostPort(let h, _) = e else { return "" }
        switch h {
        case .ipv4(let a): return "\(a)"
        case .ipv6(let a): return "\(a)"
        case .name(let n, _): return n
        @unknown default: return ""
        }
    }

    private var badKeys: [String: [Date]] = [:]   // on q

    // MARK: the server

    private var listenFailures = 0
    private var probing = false

    private func listen() {
        guard listener == nil, isOn else { return }
        // Keepalive: a phone that dropped off the network (no FIN) is noticed in ~25 s instead of never.
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 2
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        do {
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: Self.port)!)
            l.newConnectionHandler = { [weak self] c in
                guard let self else { c.cancel(); return }
                let from = Self.host(of: c.endpoint)
                guard Self.allowed(from) else {
                    olog("phone: refused a connection from \(from) (not Tailscale)")
                    c.cancel()
                    return
                }
                c.start(queue: self.q)
                self.receive(c, Data(), from: from)
            }
            l.stateUpdateHandler = { [weak self, weak l] s in
                switch s {
                case .ready:
                    self?.listenFailures = 0
                    olog("phone: listening on port \(Self.port) (Tailscale \(Self.tailscaleIP() ?? "not running"))")
                case .failed(let e):
                    olog("phone: listener failed: \(e)")
                    DispatchQueue.main.async { self?.relisten(l) }
                case .cancelled:
                    // Cancelled by us when turned off (listener is nil then); anything else, rebuild it.
                    DispatchQueue.main.async { if let self, let l, self.listener === l { self.relisten(l) } }
                default: break
                }
            }
            l.start(queue: q)
            listener = l
        } catch {
            olog("phone: couldn't listen on \(Self.port): \(error)")
            relisten(nil)
        }
    }

    /// Throw away a dead listener and make a new one after a short wait (1, 2, 4 … 30 s). Main thread.
    private func relisten(_ dead: NWListener?) {
        guard isOn else { return }
        if let dead {
            guard listener === dead else { return }   // already replaced
            listener = nil
            dead.stateUpdateHandler = nil
            dead.cancel()
        }
        listenFailures += 1
        let wait = min(30, pow(2, Double(min(listenFailures - 1, 5))))
        olog("phone: listening again in \(Int(wait)) s")
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.isOn, self.listener == nil else { return }
            self.listen()
        }
    }

    /// Connect to our own port: if nothing answers in 3 s, the listener is rebuilt. Main thread.
    private func checkListener() {
        guard isOn, !probing else { return }
        guard let l = listener else { listen(); return }
        if case .failed = l.state { relisten(l); return }
        guard case .ready = l.state else { return }
        probing = true
        let c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.port)!, using: .tcp)
        var settled = false
        let finish: (Bool) -> Void = { [weak self] ok in
            DispatchQueue.main.async {
                guard let self, !settled else { return }
                settled = true
                self.probing = false
                c.cancel()
                if !ok, let l = self.listener {
                    olog("phone: listener isn't answering, rebuilding it")
                    self.listenFailures = 0
                    self.relisten(l)
                }
            }
        }
        c.stateUpdateHandler = { s in
            switch s {
            case .ready: finish(true)
            case .failed, .waiting: finish(false)
            default: break
            }
        }
        c.start(queue: q)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { finish(false) }
    }

    struct Request {
        let method: String, path: String, headers: [String: String], body: Data
        var route: String { path.split(separator: "?").first.map(String.init) ?? path }
        var query: [String: String] { ScreenServer.query(path) }
    }

    private enum Parsed { case incomplete, complete(Request), tooBig }

    static let maxBody = 12_000_000   // ~6 minutes of 16 kHz audio

    private static func parse(_ buf: Data) -> Parsed {
        guard let r = buf.range(of: Data("\r\n\r\n".utf8)) else { return buf.count > 64_000 ? .tooBig : .incomplete }
        let head = String(decoding: buf[buf.startIndex..<r.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let first = (lines.first ?? "").split(separator: " ")
        var headers: [String: String] = [:]
        for l in lines.dropFirst() {
            guard let colon = l.firstIndex(of: ":") else { continue }
            headers[l[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let len = Int(headers["content-length"] ?? "0") ?? 0
        guard len <= maxBody else { return .tooBig }
        let body = buf[r.upperBound...]
        guard body.count >= len else { return .incomplete }
        return .complete(Request(method: first.first.map(String.init) ?? "", path: first.count > 1 ? String(first[1]) : "/",
                                 headers: headers, body: Data(body.prefix(len))))
    }

    private func receive(_ c: NWConnection, _ buf: Data, from: String) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] d, _, done, err in
            guard let self else { c.cancel(); return }
            var buf = buf
            if let d { buf.append(d) }
            switch Self.parse(buf) {
            case .complete(let r): self.handle(c, r, from: from)
            case .tooBig: self.reply(c, 413, text: "too big")
            case .incomplete:
                if done || err != nil { c.cancel(); return }
                self.receive(c, buf, from: from)
            }
        }
    }

    /// Same-length, same-time compare, so the key can't be guessed a byte at a time.
    private static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }

    /// On q.
    private func handle(_ c: NWConnection, _ r: Request, from: String) {
        if r.route == "/phone/pair", Self.isLoopback(from) {
            // From this Mac only (the brain, curl): show the pairing window. "Pair my phone".
            onMain { self.showPairing() }
            reply(c, 200, json: ["ok": true, "tailscale": Self.tailscaleIP() ?? ""])
            return
        }
        let now = Date()
        let recent = (badKeys[from] ?? []).filter { now.timeIntervalSince($0) < 60 }
        badKeys[from] = recent
        if recent.count >= 5 { reply(c, 429, text: "too many wrong keys, wait a minute"); return }
        let auth = r.headers["authorization"] ?? ""
        let given = auth.hasPrefix("Bearer ") ? String(auth.dropFirst(7)).trimmed : ""
        guard !given.isEmpty, Self.same(given, key) else {
            badKeys[from, default: []].append(now)
            olog("phone: wrong key from \(from) for \(r.route)")
            reply(c, 401, text: "not paired: scan the pairing code on the Mac (Ollie menu → iPhone App → Pair iPhone…)")
            return
        }
        switch (r.method, r.route) {
        case ("GET", "/phone/hello"):
            onMain {
                let o: [String: Any] = [
                    "name": Host.current().localizedName ?? "Mac", "app": Variant.name,
                    "whisper": Whisper.shared.ready, "voice": Kokoro.shared.ready, "state": Self.stateName(Ollie.shared.state),
                    "talk": true,   // knows the in-bed talk button (/phone/talk)
                ]
                self.reply(c, 200, json: o)
            }
        case ("GET", "/phone/events"):
            let after = Int(r.query["after"] ?? "0") ?? 0
            let wait = min(max(Double(r.query["wait"] ?? "0") ?? 0, 0), 30)
            onMain { self.events(c, after: after, wait: wait) }
        case ("POST", "/phone/ask"):
            ask(c, r)
        case ("POST", "/phone/talk"):
            // The app's in-bed talk button went down: a remote Fn down (Ollie hushes; the words follow on /phone/ask
            // with X-Ollie-Talk: 1).
            onMain { Ollie.shared.remoteTalkBegin() }
            reply(c, 200, json: ["ok": true])
        case ("GET", "/phone/screen"):
            // The Mac's screen, live (PhoneScreen.swift): ?width=1200&fps=8[&display=<id from /phone/displays>].
            PhoneScreen.shared.add(c, width: Int(r.query["width"] ?? "") ?? 1200, fps: Int(r.query["fps"] ?? "") ?? 8,
                                   display: Int(r.query["display"] ?? ""))
        case ("GET", "/phone/displays"):
            // Every connected display, left to right (also in each /phone/events reply).
            onMain { self.reply(c, 200, json: ["displays": self.displays]) }
        case ("GET", "/phone/settings"):
            // Model, effort, theme, sound and the Cursor / Look & Feel settings (PhoneSettings.swift).
            onMain { self.reply(c, 200, json: PhoneSettings.snapshot()) }
        case ("POST", "/phone/settings"):
            guard let q = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] else {
                reply(c, 400, text: "send JSON like {\"model\":\"opus\"}"); return
            }
            onMain {
                let err = PhoneSettings.apply(q)
                var s = PhoneSettings.snapshot()
                if let err { s["error"] = err }
                self.reply(c, 200, json: s)
            }
        case ("GET", "/phone/controls"):
            // The Mac's volume, mute and screen brightness (MacControls.swift). Off the main thread: CoreAudio only.
            reply(c, 200, json: MacControls.snapshot())
        case ("POST", "/phone/controls"):
            guard let q = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] else {
                reply(c, 400, text: "send JSON like {\"volume\":50}"); return
            }
            let err = MacControls.apply(q)
            var s = MacControls.snapshot()
            if let err { s["error"] = err; olog("phone: controls \(q) → \(err)") }
            reply(c, 200, json: s)
        case ("POST", "/phone/answer"):
            // A question Ollie asked (Questions.swift), answered in the app: JSON {id, text}.
            let o = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] ?? [:]
            let id = o["id"] as? String ?? "", text = (o["text"] as? String ?? "").trimmed
            guard !id.isEmpty, !text.isEmpty else { reply(c, 400, text: "send {id, text}"); return }
            let ok: Bool = onMain { olog("phone: answer \(id): \(text.prefix(60))"); return Questions.shared.answer(id, text, via: "app") }
            reply(c, ok ? 200 : 404, json: ok ? ["ok": true] : ["error": "that question was already answered"])
        case ("POST", "/phone/stop"):
            onMain { olog("phone: stop"); Ollie.shared.stop() }
            reply(c, 200, json: ["ok": true])
        case ("POST", "/phone/tts"):
            let text = String(decoding: r.body, as: UTF8.self).trimmed
            guard !text.isEmpty else { reply(c, 400, text: "nothing to say"); return }
            onMain {
                guard Kokoro.shared.ready else { self.reply(c, 503, text: "Ollie's voice isn't running"); return }
                var voice = "af_heart"
                if case .kokoro(let id) = VoiceIO.selected { voice = id }
                Kokoro.shared.synth(String(text.prefix(600)), voice: voice, timeout: 10) { wav in
                    guard let wav else { self.reply(c, 503, text: "voice failed"); return }
                    self.reply(c, 200, data: wav, type: "audio/wav")
                }
            }
        default:
            reply(c, 404, text: "no such thing: \(r.method) \(r.route)")
        }
    }

    // MARK: asking

    /// Body: the recording as a 16-bit mono WAV (may be empty); header `X-Ollie-Heard`: what the phone heard itself
    /// (percent-encoded). Whisper's text wins when it has one. Answers `{"heard": …}` once it's handed to Ollie.
    /// `X-Ollie-Talk: 1` = the in-bed talk button let go (after `/phone/talk`): handled like Fn up (`Ollie.remoteTalk`):
    /// "stop" stops at once from the phone's words, an empty press over a task stops it; answers add `"did"`.
    private func ask(_ c: NWConnection, _ r: Request) {
        let phoneText = (r.headers["x-ollie-heard"]?.removingPercentEncoding ?? "").trimmed
        let typed = r.headers["x-ollie-typed"] == "1"
        let talk = r.headers["x-ollie-talk"] == "1" && !typed
        let samples = r.body.isEmpty ? nil : Self.samples(fromWAV: r.body)
        onMain {
            let stoppedEarly = talk && Ollie.shared.remoteTalkUp(live: phoneText)
            func go(_ text: String, via: String) {
                if talk {
                    let did = Ollie.shared.remoteTalk(text, stoppedEarly: stoppedEarly)
                    olog("phone: talk button (\(via)): \(did): \(text.trimmed.prefix(80))")
                    self.reply(c, 200, json: ["heard": did == "sent" ? text.trimmed : "", "did": did])
                    return
                }
                let t = text.trimmed
                guard !t.isEmpty else {
                    olog("phone: heard nothing")
                    self.reply(c, 200, json: ["heard": ""])
                    return
                }
                olog("phone: ask (\(via)): \(t.prefix(80))")
                Ollie.shared.texted(String(t.prefix(1000)), files: [], replyTo: "", via: "app")
                self.reply(c, 200, json: ["heard": t])
            }
            guard !typed, let (s, rate) = samples, s.count > Int(rate * 0.25), Whisper.shared.ready else {
                go(phoneText, via: typed ? "typed" : "phone's transcript")
                return
            }
            Whisper.shared.transcribe(s, rate: rate, timeout: 8) { w in
                let w = (w ?? "").trimmed
                if w.isEmpty || (phoneText.isEmpty && Whisper.shared.isPromptEcho(w)) {
                    go(phoneText, via: "phone's transcript")
                } else {
                    go(w, via: "whisper")
                }
            }
        }
    }

    /// 16-bit PCM WAV (any rate, mono or the first channel) → float samples.
    static func samples(fromWAV d: Data) -> ([Float], Double)? {
        let b = [UInt8](d)
        guard b.count > 44, b[0..<4] == [0x52, 0x49, 0x46, 0x46], b[8..<12] == [0x57, 0x41, 0x56, 0x45] else { return nil }
        func u16(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
        var i = 12, channels = 1, rate = 16000, bits = 16
        while i + 8 <= b.count {
            let id = String(bytes: b[i..<i + 4], encoding: .ascii) ?? "", size = u32(i + 4)
            let start = i + 8
            if id == "fmt " {
                guard u16(start) == 1 else { return nil }   // PCM only
                channels = max(1, u16(start + 2)); rate = u32(start + 4); bits = u16(start + 14)
            } else if id == "data" {
                guard bits == 16 else { return nil }
                let end = min(b.count, start + size), step = 2 * channels
                var out: [Float] = []
                out.reserveCapacity((end - start) / step)
                var j = start
                while j + 1 < end {
                    out.append(Float(Int16(bitPattern: UInt16(b[j]) | UInt16(b[j + 1]) << 8)) / 32768)
                    j += step
                }
                return (out, Double(rate))
            }
            i = start + size + (size & 1)
        }
        return nil
    }

    // MARK: following the chat (main thread)

    struct Line { let seq: Int; let id: UUID; let kind: String; let text: String; let icon: String }

    private var seq = 0
    private var lines: [Line] = []
    private var known: [UUID: String] = [:]
    private var waiters: [(after: Int, c: NWConnection, timer: Timer)] = []

    private func follow() {
        guard subs.isEmpty else { return }
        let o = Ollie.shared
        seq = Int(Date().timeIntervalSince1970 * 10) % 1_000_000_000   // new numbers after a relaunch, so phones catch up
        o.$items.receive(on: DispatchQueue.main).sink { [weak self] items in self?.took(items) }.store(in: &subs)
        o.$state.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.bump() }.store(in: &subs)
        // A question asked or answered (Questions.swift): the phone's question cards change.
        NotificationCenter.default.publisher(for: Questions.changed).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.bump() }.store(in: &subs)
        o.$lastAction.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.bump() }.store(in: &subs)
        o.$showing.map { $0?.text }.removeDuplicates().dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.bump() }.store(in: &subs)
        displays = PhoneScreen.displays()
        // A monitor plugged in or out: the phones get the new list at once (their screen picker follows it).
        PhoneScreen.shared.watchDisplays { [weak self] in
            guard let self else { return }
            self.displays = PhoneScreen.displays()
            self.bump()
        }
    }

    /// The Mac's displays as the phone lists them (`PhoneScreen.displays()`), kept fresh on plug/unplug.
    private var displays: [[String: Any]] = []

    private static func kindName(_ k: ChatItem.Kind) -> String {
        switch k {
        case .user: return "you"
        case .ollie: return "ollie"
        case .action: return "step"
        case .system: return "note"
        }
    }

    static func stateName(_ s: OllieState) -> String {
        switch s {
        case .idle: return "idle"
        case .listening: return "listening"
        case .thinking: return "thinking"
        case .working: return "working"
        case .speaking: return "speaking"
        case .error: return "error"
        }
    }

    private func took(_ items: [ChatItem]) {
        var changed = false
        for it in items where known[it.id] != it.text {
            known[it.id] = it.text
            seq += 1
            var text = it.text
            if text.hasPrefix("📱 ") { text = String(text.dropFirst(2)) }
            lines.removeAll { $0.id == it.id }
            lines.append(Line(seq: seq, id: it.id, kind: Self.kindName(it.kind), text: text, icon: it.icon))
            changed = true
        }
        if lines.count > 300 { lines.removeFirst(lines.count - 300) }
        if known.count > 600 {
            let keep = Set(items.map(\.id))
            known = known.filter { keep.contains($0.key) }
        }
        if changed { flushWaiters() }
    }

    private func bump() { seq += 1; flushWaiters() }

    private func events(_ c: NWConnection, after: Int, wait: Double) {
        if after >= seq, wait > 0, isOn {
            let t = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in self?.flushWaiters(only: c) }
            waiters.append((after, c, t))
            return
        }
        reply(c, 200, json: snapshot(after: after))
    }

    private func flushWaiters(only: NWConnection? = nil) {
        let now = waiters.filter { only == nil || $0.c === only }
        waiters.removeAll { w in now.contains { $0.c === w.c } }
        for w in now {
            w.timer.invalidate()
            reply(w.c, 200, json: snapshot(after: w.after))
        }
    }

    private func snapshot(after: Int) -> [String: Any] {
        let o = Ollie.shared
        // A phone that's further along than us (Ollie relaunched) gets the recent chat again.
        let from = after > seq ? 0 : after
        let new = lines.filter { $0.seq > from }.suffix(80)
        return [
            "seq": seq,
            "reset": after > seq,
            // The Wow Factor show counts as busy: the phone names what's playing and has its stop button.
            "state": Self.stateName(o.showing?.state ?? o.state),
            "busy": o.agent.isRunning || o.showing != nil,
            "step": o.showing?.text ?? (o.agent.isRunning ? (o.lastAction ?? "") : ""),
            "theme": Self.themeColors(),
            "themeId": Theme.current.id,
            "displays": displays,
            "questions": Questions.shared.forPhone,
            "lines": new.map { ["seq": $0.seq, "id": $0.id.uuidString, "kind": $0.kind, "text": $0.text, "icon": $0.icon] },
        ]
    }

    /// The orb's colors for each state in the current theme, so the phone's orb matches the Mac's.
    static func themeColors() -> [String: [String]] {
        let t = Theme.current
        func hex(_ v: [UInt32]) -> [String] { v.map { String(format: "%06X", $0) } }
        return ["idle": hex(t.idle), "listening": hex(t.listening), "thinking": hex(t.thinking),
                "working": hex(t.working), "speaking": hex(t.speaking), "error": hex(t.error)]
    }

    // MARK: replies

    private func reply(_ c: NWConnection, _ code: Int, json: [String: Any]) {
        let d = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        reply(c, code, data: d, type: "application/json")
    }

    private func reply(_ c: NWConnection, _ code: Int, text: String) {
        reply(c, code, json: ["error": text])
    }

    private func reply(_ c: NWConnection, _ code: Int, data: Data, type: String) {
        let reason = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 404: "Not Found", 413: "Too Large",
                      429: "Too Many Requests", 503: "Unavailable"][code] ?? "OK"
        var out = Data("HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(data.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n".utf8)
        out.append(data)
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }

    // MARK: staying awake

    private var assertion: IOPMAssertionID = 0
    private var awakeTimer: Timer?

    static let batteryFloor = 20   // on battery, below this the Mac may sleep again (better asleep than dead)

    /// Keep the Mac from idle sleep so the phone can reach it (the display may still sleep): plugged in, or on battery
    /// above `batteryFloor`%. Checked every 30 s, with the listener.
    private func keepAwake() {
        guard awakeTimer == nil else { return }
        checkPower()
        awakeTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.checkPower()
            self?.checkListener()
        }
    }

    /// (on AC power, battery percent or nil when there's no battery)
    static func power() -> (ac: Bool, percent: Int?) {
        let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
        let src = IOPSGetProvidingPowerSourceType(info)?.takeRetainedValue() as String?
        var percent: Int?
        if let info, let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
            for ps in list {
                guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                      d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                      let cur = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
                percent = cur * 100 / max
            }
        }
        return (src == nil || src == kIOPMACPowerKey, percent)
    }

    /// The "Keep the Mac awake" setting changed: apply it now (the 30 s check would anyway).
    func powerChanged() { DispatchQueue.main.async { self.checkPower() } }

    private func checkPower() {
        let (ac, percent) = Self.power()
        guard Prefs.shared.keepAwake else { allowSleep(why: "keep-awake is off"); return }
        let stay = ac || (percent ?? 100) >= Self.batteryFloor
        if stay, assertion == 0 {
            let r = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                "Ollie: reachable from your iPhone" as CFString, &assertion)
            if r == kIOReturnSuccess {
                olog("phone: keeping the Mac awake (\(ac ? "plugged in" : "battery \(percent ?? 0)%"))")
            } else { assertion = 0 }
        } else if !stay {
            allowSleep(why: "battery \(percent ?? 0)%")
        }
    }

    private func allowSleep(why: String = "") {
        guard assertion != 0 else { return }
        IOPMAssertionRelease(assertion)
        assertion = 0
        olog("phone: Mac may sleep again\(why.isEmpty ? "" : " (\(why))")")
    }

    // MARK: pairing

    /// What the pairing QR code holds: the iPhone's camera opens the app with it.
    var pairingLink: String {
        var c = URLComponents()
        c.scheme = "ollie"
        c.host = "pair"
        c.queryItems = [
            URLQueryItem(name: "host", value: Self.tailscaleIP() ?? "127.0.0.1"),
            URLQueryItem(name: "port", value: "\(Self.port)"),
            URLQueryItem(name: "key", value: key),
            URLQueryItem(name: "name", value: Host.current().localizedName ?? "Mac"),
        ]
        return c.string ?? ""
    }

    private var pairWindow: NSWindow?

    @objc func showPairing() {
        if !isOn { set(true) }
        let w = pairWindow ?? {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 560), styleMask: [.titled, .closable],
                             backing: .buffered, defer: false)
            w.title = "Pair Your iPhone"
            w.appearance = NSAppearance(named: .darkAqua)
            w.titlebarAppearsTransparent = true
            w.backgroundColor = NSColor(white: 0.055, alpha: 1)
            w.isReleasedWhenClosed = false
            w.level = .floating
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            return w
        }()
        w.contentView = NSHostingView(rootView: PairView(link: pairingLink, tailscale: Self.tailscaleIP()))
        w.center()
        pairWindow = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    @objc func unpair() {
        newKey()
        olog("phone: unpaired every phone (new key)")
        if pairWindow?.isVisible == true { showPairing() }
    }

    @objc func toggle() { set(!isOn) }

    @objc func toggleLogin() { LoginItem.set(!LoginItem.isOn) }

    /// Menu → iPhone App ▸ (on/off, pair, unpair).
    func menuItem() -> NSMenuItem {
        let m = NSMenu()
        func add(_ t: String, _ a: Selector?, on: Bool = false) {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: "")
            i.target = self
            i.state = on ? .on : .off
            m.addItem(i)
        }
        add("Talk to Ollie From the iPhone App", #selector(toggle), on: isOn)
        add("Pair iPhone…", #selector(showPairing))
        add("Unpair Phones (new key)", #selector(unpair))
        add("Open \(Variant.name) at Login", #selector(toggleLogin), on: LoginItem.isOn)
        let ts = Self.tailscaleIP()
        add(ts.map { "Tailscale: \($0)" } ?? "Tailscale isn't running on this Mac", nil)
        let top = NSMenuItem(title: "iPhone App", action: nil, keyEquivalent: "")
        top.submenu = m
        return top
    }

    static func qr(_ text: String) -> NSImage? {
        guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        f.setValue(Data(text.utf8), forKey: "inputMessage")
        f.setValue("M", forKey: "inputCorrectionLevel")
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)) else { return nil }
        let rep = NSCIImageRep(ciImage: out)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }

    // MARK: self-test (`Ollie --phone-test`)

    static func selfTest() -> Bool {
        var ok = true
        func check(_ c: Bool, _ what: String) { if !c { ok = false; print("FAIL: \(what)") } else { print("ok: \(what)") } }
        check(allowed("100.101.2.3"), "Tailscale IPv4 allowed")
        check(allowed("::ffff:100.64.0.1"), "mapped Tailscale IPv4 allowed")
        check(allowed("fd7a:115c:a1e0::1234"), "Tailscale IPv6 allowed")
        check(allowed("127.0.0.1") && allowed("::1"), "loopback allowed")
        check(!allowed("192.168.1.20"), "home Wi-Fi refused")
        check(!allowed("100.128.0.1") && !allowed("100.63.255.1"), "outside 100.64/10 refused")
        check(!allowed("8.8.8.8") && !allowed("fe80::1%en0") && !allowed(""), "internet and link-local refused")
        check(same("abc", "abc") && !same("abc", "abd") && !same("abc", "abcd"), "key compare")
        // A 0.5 s 16 kHz WAV of a ramp.
        var wav = Data("RIFF".utf8); let n = 8000
        func le32(_ v: Int) { var x = UInt32(v).littleEndian; wav.append(Data(bytes: &x, count: 4)) }
        func le16(_ v: Int) { var x = UInt16(v).littleEndian; wav.append(Data(bytes: &x, count: 2)) }
        le32(36 + n * 2); wav.append(Data("WAVEfmt ".utf8)); le32(16); le16(1); le16(1); le32(16000); le32(32000); le16(2); le16(16)
        wav.append(Data("data".utf8)); le32(n * 2)
        for i in 0..<n { le16(Int(UInt16(bitPattern: Int16(i * 4 - 16000)))) }
        let s = samples(fromWAV: wav)
        check(s?.1 == 16000 && s?.0.count == n, "WAV read: \(s?.0.count ?? -1) samples at \(Int(s?.1 ?? 0)) Hz")
        check(abs((s?.0.first ?? 0) + 16000 / 32768) < 0.001, "WAV sample values")
        check(samples(fromWAV: Data("nope".utf8)) == nil, "not a WAV refused")
        print(ok ? "phone test passed" : "phone test FAILED")
        return ok
    }
}

/// The pairing window: one QR code for the iPhone's camera, and the two steps around it. Plain.
struct PairView: View {
    let link: String
    let tailscale: String?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Talk to Ollie from your iPhone").font(Ink.font(20, .semibold)).tracking(-0.2).foregroundStyle(Ink.text)
            VStack(alignment: .leading, spacing: 10) {
                step(1, "Install Tailscale on this Mac and on your iPhone, signed in to the same account.")
                step(2, "Open the Camera on your iPhone and point it at this code. Tap the link to open Ollie.")
            }
            if let img = PhoneLink.qr(link) {
                Image(nsImage: img).interpolation(.none).resizable().frame(width: 236, height: 236)
                    .padding(12).background(RoundedRectangle(cornerRadius: Ink.rCard, style: .continuous).fill(.white))
                    .frame(maxWidth: .infinity)
            }
            if let tailscale {
                Text("This Mac on Tailscale: \(tailscale)").font(Ink.font(12)).monospacedDigit().foregroundStyle(Ink.text2)
            } else {
                Text("Tailscale isn't running on this Mac yet. This code only works in the Simulator until it is; open this window again after.")
                    .font(Ink.font(12)).foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link, forType: .string)
                    copied = true
                } label: {
                    Text(copied ? "Copied" : "Copy Pairing Link").font(Ink.font(12.5, .medium)).padding(.horizontal, 14).frame(height: 30)
                }
                .buttonStyle(InkButton(radius: 15, on: !copied))
                Text("The code holds a secret key. Don't share it.").font(Ink.font(11.5)).foregroundStyle(Ink.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(24)
        .frame(width: 380)
        .background(Ink.card)
        .environment(\.colorScheme, .dark)
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(n)").font(Ink.font(13, .semibold)).monospacedDigit().foregroundStyle(Ink.text)
            Text(text).font(Ink.font(13)).lineSpacing(1.5).foregroundStyle(Ink.text2).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Ollie opens at login, so after a restart the phone can still reach it (the Mac restarted twice on Dec 16 and Ollie
/// stayed closed until opened by hand). On by default for Ollie, off for Ollie Local (both listen to Fn).
/// `ollie.openAtLogin`; menu → iPhone App → Open Ollie at Login.
enum LoginItem {
    static let key = "ollie.openAtLogin"
    static var isOn: Bool {
        #if OLLIE_LOCAL
        let def = false
        #else
        let def = true
        #endif
        return (UserDefaults.standard.object(forKey: key) as? Bool) ?? def
    }

    static func set(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: key)
        ensure()
    }

    /// Make the system's login item match the setting. Only from an installed app (not a test run from build/).
    static func ensure() {
        guard Bundle.main.bundlePath.hasSuffix(".app"), !Bundle.main.bundlePath.contains("/build/") else { return }
        let app = SMAppService.mainApp
        do {
            if isOn, app.status != .enabled {
                try app.register()
                olog("login item: \(Variant.name) opens at login (\(app.status == .requiresApproval ? "needs approval in System Settings → General → Login Items" : "on"))")
            } else if !isOn, app.status == .enabled {
                try app.unregister()
                olog("login item: off")
            }
        } catch {
            olog("login item: couldn't change it: \(error.localizedDescription)")
        }
    }
}

/// Reopens Ollie after a crash, so the phone link comes back by itself. A tiny shell process waits for this Ollie to
/// exit; if a new crash report for it appeared (not a quit, a rebuild or a shutdown, which leave none) and Ollie
/// had been up for at least 90 s (no crash loops) and isn't already back, it opens the app again.
enum Watchdog {
    static func start() {
        let app = Bundle.main.bundlePath
        guard app.hasSuffix(".app"), !app.contains("/build/"),
              let name = Bundle.main.executableURL?.lastPathComponent else { return }
        let script = #"""
        pid="$1"; app="$2"; name="$3"; started="$4"; log="$5"
        while kill -0 "$pid" 2>/dev/null; do sleep 2; done
        sleep 8
        now=$(date +%s)
        [ $((now - started)) -ge 90 ] || exit 0
        pgrep -x "$name" >/dev/null 2>&1 && exit 0
        r=$(ls -t "$HOME/Library/Logs/DiagnosticReports/$name"-*.ips 2>/dev/null | head -1)
        [ -n "$r" ] || exit 0
        [ "$(stat -f %m "$r")" -ge "$started" ] || exit 0
        echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) watchdog: $name crashed ($(basename "$r")), reopening it" >> "$log"
        open "$app"
        """#
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, "ollie-watchdog", "\(getpid())", app, name,
                       "\(Int(Date().timeIntervalSince1970))", Variant.logFile]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { olog("watchdog: couldn't start: \(error)") }
    }
}
