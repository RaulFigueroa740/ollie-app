#if OLLIE_LOCAL
import AppKit

// Ollie Local's brain: a local model served by Ollama (127.0.0.1:11434) instead of Claude Code.
// Built only by build_local.sh (`-D OLLIE_LOCAL`); the main Ollie app never compiles this file.
//
// It has the same surface as AgentBridge (send / stop / reset / events), so the rest of Ollie (voice, notch,
// streamed speech, check-ins, cards) works unchanged. The agent loop is ours: stream /api/chat, run the
// tool calls the model asks for, feed back the results, repeat until it answers in plain words.
// Tools: `bash` (any shell command, like Claude Code's Bash) and six slim wrappers around Cua Driver's
// MCP server (list_windows, read_window, click, type_text, press_keys, scroll). Cua's own schemas are
// huge (~200 KB for 63 tools), far too much for a small model, so each wrapper has a tiny schema.

typealias Brain = LocalBridge

// MARK: - Ollama API

enum Ollama {
    static let base = URL(string: "http://127.0.0.1:11434")!
    /// Recommended model: reliable tool calling, ~5 GB, quick on any Apple-silicon Mac with 16 GB+.
    static let recommended = "qwen3:8b"

    struct Model { let name: String; let bytes: Int64; let caps: Set<String> }

    /// Installed models (refreshed by `refresh`). Only tool-capable ones can drive the Mac.
    private(set) static var models: [Model] = []
    static var toolModels: [Model] { models.filter { $0.caps.contains("tools") } }
    private(set) static var reachable = false

    /// The model in use: the user's pick if it's installed, else the recommended one, else any tool model.
    static var model: String? {
        let names = toolModels.map(\.name)
        if let pick = UserDefaults.standard.string(forKey: "ollie.localModel"), names.contains(pick) { return pick }
        if let r = names.first(where: { $0 == recommended || $0 == recommended + ":latest" }) { return r }
        return names.first
    }
    static func caps(_ name: String) -> Set<String> { models.first { $0.name == name }?.caps ?? [] }

    /// Context window. The persona is ~6k tokens; 16k leaves room for tool output. Override: `ollie.localContext`.
    static var numCtx: Int {
        let v = UserDefaults.standard.integer(forKey: "ollie.localContext")
        return v >= 4096 ? v : 16384
    }

    static var appInstalled: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: "/Applications/Ollama.app") || fm.fileExists(atPath: NSHomeDirectory() + "/Applications/Ollama.app")
            || binary != nil
    }
    static var binary: String? {
        ["/opt/homebrew/bin/ollama", "/usr/local/bin/ollama", NSHomeDirectory() + "/.local/bin/ollama"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Re-read the installed models. `done(false)` = Ollama isn't answering.
    static func refresh(_ done: ((Bool) -> Void)? = nil) {
        var r = URLRequest(url: base.appendingPathComponent("api/tags"))
        r.timeoutInterval = 2
        URLSession.shared.dataTask(with: r) { data, _, _ in
            var list: [Model]?
            if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let ms = obj["models"] as? [[String: Any]] {
                list = ms.compactMap { m in
                    guard let n = m["name"] as? String else { return nil }
                    return Model(name: n, bytes: (m["size"] as? NSNumber)?.int64Value ?? 0,
                                 caps: Set(m["capabilities"] as? [String] ?? []))
                }
            }
            DispatchQueue.main.async {
                reachable = list != nil
                if let list { models = list.sorted { $0.name < $1.name } }
                // Older Ollama doesn't list capabilities in /api/tags: ask /api/show for each.
                if let list, list.contains(where: { $0.caps.isEmpty }) {
                    fillCaps(list) { done?(true) }
                } else {
                    done?(list != nil)
                }
            }
        }.resume()
    }

    private static func fillCaps(_ list: [Model], _ done: @escaping () -> Void) {
        let g = DispatchGroup()
        var filled: [String: Set<String>] = [:]
        for m in list where m.caps.isEmpty {
            g.enter()
            post("api/show", ["model": m.name], timeout: 5) { obj in
                let caps = Set(obj?["capabilities"] as? [String] ?? [])
                DispatchQueue.main.async { filled[m.name] = caps; g.leave() }
            }
        }
        g.notify(queue: .main) {
            models = list.map { m in m.caps.isEmpty ? Model(name: m.name, bytes: m.bytes, caps: filled[m.name] ?? []) : m }
                .sorted { $0.name < $1.name }
            done()
        }
    }

    /// One JSON POST; `done(nil)` on any failure.
    static func post(_ path: String, _ body: [String: Any], timeout: TimeInterval, _ done: @escaping ([String: Any]?) -> Void) {
        var r = URLRequest(url: base.appendingPathComponent(path))
        r.httpMethod = "POST"
        r.timeoutInterval = timeout
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: r) { data, _, _ in
            done(data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        }.resume()
    }

    /// Start Ollama if it's installed but not running (the menu-bar app, else `ollama serve`).
    static func start() {
        let fm = FileManager.default
        if fm.fileExists(atPath: "/Applications/Ollama.app") || fm.fileExists(atPath: NSHomeDirectory() + "/Applications/Ollama.app") {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-g", "-a", "Ollama"]
            try? p.run()
        } else if let bin = binary {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: bin)
            p.arguments = ["serve"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
        }
    }

    /// The `think` setting for a model: off where it can be turned off (much faster), "low" for gpt-oss.
    /// Models that always think (e.g. qwen3:4b = 4b-thinking-2507) ignore "off" and write their reasoning into
    /// the reply; for those, think is on so Ollama puts the reasoning in its own field and we never speak it.
    static func think(for model: String) -> Any? {
        guard caps(model).contains("thinking") else { return nil }
        if alwaysThinks[model] == true { return true }
        return model.hasPrefix("gpt-oss") ? "low" : false
    }
    private(set) static var alwaysThinks: [String: Bool] = [:]

    /// Read the model's chat template once: one that opens <think> for every reply, with no switch, always thinks.
    static func learnTemplate(_ model: String, _ done: @escaping () -> Void) {
        guard alwaysThinks[model] == nil, caps(model).contains("thinking") else { return done() }
        post("api/show", ["model": model], timeout: 5) { obj in
            let tpl = obj?["template"] as? String ?? ""
            let tail = String(tpl.suffix(240))
            let always = tail.contains("<think>") && !tail.contains("Think")
            DispatchQueue.main.async {
                alwaysThinks[model] = always
                if always { olog("local: \(model) always thinks (slower); a non-thinking model answers faster") }
                done()
            }
        }
    }

    static func sizeText(_ b: Int64) -> String { String(format: "%.1f GB", Double(b) / 1_000_000_000) }
}

// MARK: - Setup check (friendly steps when Ollama or a model is missing)

enum LocalSetup {
    enum Problem: Equatable { case notInstalled, notRunning, noModel }

    /// Check Ollama (starting it if it's installed but asleep) and that a tool-calling model is pulled.
    static func check(_ done: @escaping (Problem?) -> Void) {
        Ollama.refresh { up in
            if up, let m = Ollama.model { return Ollama.learnTemplate(m) { done(nil) } }
            if up { return done(.noModel) }
            guard Ollama.appInstalled else { return done(.notInstalled) }
            olog("local: Ollama isn't answering, starting it")
            Ollama.start()
            wait(tries: 30, done)
        }
    }

    private static func wait(tries: Int, _ done: @escaping (Problem?) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            Ollama.refresh { up in
                if up, let m = Ollama.model { return Ollama.learnTemplate(m) { done(nil) } }
                if up { return done(.noModel) }
                if tries <= 0 { return done(.notRunning) }
                wait(tries: tries - 1, done)
            }
        }
    }

    static func spoken(_ p: Problem) -> String {
        switch p {
        case .notInstalled: return "I need Ollama to think locally. The steps are on screen."
        case .notRunning: return "Ollama isn't running. Open the Ollama app, then try me again."
        case .noModel: return "Ollama's here, but there's no model yet. The steps are on screen."
        }
    }

    /// Plain card with the steps. Stays until clicked.
    static func showCard(_ p: Problem) {
        let m = Ollama.recommended
        var items: [String]
        switch p {
        case .notInstalled:
            items = ["Install Ollama from ollama.com/download (or: brew install ollama)",
                     "Open Ollama once so it runs in the menu bar",
                     "In Terminal: ollama pull \(m)",
                     "Then hold Fn and talk to Ollie Local again"]
        case .notRunning:
            items = ["Open the Ollama app (or run: ollama serve)",
                     "Wait for its icon in the menu bar",
                     "Then hold Fn and talk to Ollie Local again"]
        case .noModel:
            items = ["Ollama is running, but no tool-calling model is pulled",
                     "In Terminal: ollama pull \(m)  (about 5 GB)",
                     "Or menu bar → Ollie Local → Model → Download \(m)",
                     "Any model tagged \"tools\" on ollama.com works"]
        }
        if let spec = try? ScreenSpec(json: ["title": "Set up Ollie Local", "subtitle": "Runs on a local model through Ollama",
                                             "items": items, "seconds": 0]) {
            ScreenShow.shared.show(spec)
        }
    }

    /// Open Terminal pulling the model, so the download's progress is visible.
    static func pullInTerminal(_ model: String) {
        let bin = Ollama.binary ?? "ollama"
        let cmd = "\(bin) pull \(model)"
        let script = "tell application \"Terminal\" to do script \"\(cmd)\"\ntell application \"Terminal\" to activate"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        try? p.run()
    }
}

// MARK: - Cua Driver over MCP (our own tiny client)

/// One `cua-driver mcp` process behind cua_cursor_proxy.py (which turns the agent cursor on for our session).
/// JSON-RPC over stdin/stdout, one JSON object per line.
final class CuaClient {
    static let shared = CuaClient()
    private var proc: Process?
    private var input: FileHandle?
    private var nextId = 1
    private var pending: [Int: ([String: Any]) -> Void] = [:]
    private var ready = false
    private var waiting: [() -> Void] = []
    private let q = DispatchQueue(label: "ollie.cua")

    static let driver = NSHomeDirectory() + "/.local/bin/cua-driver"
    static var installed: Bool { FileManager.default.isExecutableFile(atPath: driver) }

    /// Call a Cua tool. `done(text, isError, imagesBase64)` on the main queue.
    func call(_ tool: String, _ args: [String: Any], timeout: TimeInterval = 60,
              _ done: @escaping (String, Bool, [String]) -> Void) {
        guard Self.installed else {
            return done("error: Cua Driver isn't installed (\(Self.driver)). Use bash (open -a, osascript) instead.", true, [])
        }
        q.async {
            self.startIfNeeded()
            let go = {
                var finished = false
                let id = self.send("tools/call", ["name": tool, "arguments": args]) { resp in
                    guard !finished else { return }
                    finished = true
                    let (t, err, imgs) = Self.parse(resp)
                    DispatchQueue.main.async { done(t, err, imgs) }
                }
                self.q.asyncAfter(deadline: .now() + timeout) {
                    guard !finished else { return }
                    finished = true
                    self.pending[id] = nil
                    DispatchQueue.main.async { done("error: \(tool) timed out after \(Int(timeout)) s", true, []) }
                }
            }
            if self.ready { go() } else { self.waiting.append(go) }
        }
    }

    private static func parse(_ resp: [String: Any]) -> (String, Bool, [String]) {
        if let e = resp["error"] as? [String: Any] { return ("error: \(e["message"] ?? e)", true, []) }
        let r = resp["result"] as? [String: Any] ?? [:]
        var text: [String] = [], imgs: [String] = []
        for c in r["content"] as? [[String: Any]] ?? [] {
            if let t = c["text"] as? String { text.append(t) }
            if c["type"] as? String == "image", let d = c["data"] as? String { imgs.append(d) }
        }
        return (text.joined(separator: "\n"), (r["isError"] as? Bool) ?? false, imgs)
    }

    private func startIfNeeded() {
        if proc?.isRunning == true { return }
        ready = false
        pending = [:]
        let proxy = (Bundle.main.resourcePath ?? "") + "/cua_cursor_proxy.py"
        let p = Process()
        if FileManager.default.fileExists(atPath: proxy) {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = [proxy, Self.driver, "mcp"]
        } else {
            p.executableURL = URL(fileURLWithPath: Self.driver)
            p.arguments = ["mcp"]
        }
        var env = ProcessInfo.processInfo.environment
        env["OLLIE_CUA_SESSION"] = Variant.cuaSession
        env["OLLIE_CURSOR_PREFS"] = Prefs.cursorFile
        p.environment = env
        let out = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardInput = inp
        p.standardError = FileHandle.nullDevice
        var buf = Data()
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            self?.q.async {
                buf.append(d)
                while let nl = buf.firstIndex(of: 0x0A) {
                    let line = buf.subdata(in: buf.startIndex..<nl)
                    buf.removeSubrange(buf.startIndex...nl)
                    guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          let id = obj["id"] as? Int, let cb = self?.pending.removeValue(forKey: id) else { continue }
                    cb(obj)
                }
            }
        }
        p.terminationHandler = { [weak self] _ in
            self?.q.async {
                guard let self else { return }
                self.ready = false
                let cbs = self.pending.values
                self.pending = [:]
                for cb in cbs { cb(["error": ["message": "Cua Driver stopped"]]) }
            }
        }
        do { try p.run() } catch {
            olog("local: couldn't start cua-driver: \(error.localizedDescription)")
            return
        }
        proc = p
        input = inp.fileHandleForWriting
        _ = send("initialize", ["protocolVersion": "2025-06-18", "capabilities": [:] as [String: Any],
                                "clientInfo": ["name": Variant.name, "version": "1.0"]]) { [weak self] _ in
            guard let self else { return }
            self.write(["jsonrpc": "2.0", "method": "notifications/initialized"])
            self.ready = true
            let w = self.waiting
            self.waiting = []
            w.forEach { $0() }
        }
    }

    @discardableResult
    private func send(_ method: String, _ params: [String: Any], _ cb: @escaping ([String: Any]) -> Void) -> Int {
        let id = nextId
        nextId += 1
        pending[id] = cb
        write(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        return id
    }

    private func write(_ obj: [String: Any]) {
        guard var d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        d.append(0x0A)
        do { try input?.write(contentsOf: d) } catch { olog("local: cua write failed") }
    }
}

// MARK: - Streaming NDJSON (Ollama streams one JSON object per line)

final class LineStream: NSObject, URLSessionDataDelegate {
    var onLine: (([String: Any]) -> Void)?
    var onEnd: ((String?) -> Void)?
    private var buf = Data()
    private var status = 200
    private var session: URLSession?
    private var errorBody = Data()

    func start(_ req: URLRequest) {
        let s = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        session = s
        s.dataTask(with: req).resume()
    }
    func cancel() { onLine = nil; onEnd = nil; session?.invalidateAndCancel(); session = nil }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 200
        completionHandler(.allow)
    }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if status != 200 { errorBody.append(data); return }
        buf.append(data)
        while let nl = buf.firstIndex(of: 0x0A) {
            let line = buf.subdata(in: buf.startIndex..<nl)
            buf.removeSubrange(buf.startIndex...nl)
            if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                DispatchQueue.main.async { self.onLine?(obj) }
            }
        }
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        var msg: String?
        if status != 200 {
            let body = (try? JSONSerialization.jsonObject(with: errorBody) as? [String: Any])?["error"] as? String
            msg = "Ollama error \(status): " + (body ?? String(data: errorBody, encoding: .utf8) ?? "")
        } else if let error { msg = error.localizedDescription }
        DispatchQueue.main.async { self.onEnd?(msg); self.onEnd = nil }
        s.finishTasksAndInvalidate()
    }
}

// MARK: - The bridge

final class LocalBridge {
    typealias Event = AgentBridge.Event

    var onEvent: ((Event) -> Void)?
    var onTool: ((String, [String: Any]) -> Void)?
    var onCursor: ((CGPoint) -> Void)?
    private(set) var busy = false
    var isRunning: Bool { busy }
    var currentAsk: String? { busy ? episode?["ask"] as? String : nil }
    var taskSeconds: TimeInterval { Date().timeIntervalSince(episodeStart) }
    var stepCount: Int { (episode?["tools"] as? [String])?.count ?? 0 }

    /// Words said mid-task (`steer`), added to the conversation before the next model call.
    private var steers: [(sent: String, words: String, at: Date, wake: Int?)] = []
    var steerPending: Bool { steers.contains { $0.wake == nil } }
    var oldestSteer: Date? { steers.first { $0.wake == nil }?.at }
    var pendingSteerWords: [String] { steers.filter { $0.wake == nil }.map(\.words) }
    /// (AgentBridge tells a model writing a big tool input from a stuck one; here a long model call just waits.)
    var modelStreaming: Bool { false }
    /// Watcher wakes (`Ollie.wake`): taken by the model / lost when the task stopped (they go back to Ollie).
    var onWakesTaken: (([Int]) -> Void)?
    var onLostWakes: (([Int]) -> Void)?
    /// A tool is running (a long one holds a steer back; Ollie then cuts in instead).
    private(set) var toolRunning = false

    /// Hand `words` to the task in flight: the model sees `sent` before its next call.
    func steer(_ sent: String, words: String, wake: Int? = nil) -> Bool {
        guard busy else { return false }
        steers.append((sent, words, Date(), wake))
        lastActivity = Date()
        return true
    }

    func withdrawSteers() -> [String] {
        let w = steers.filter { $0.wake == nil }.map(\.words)
        steers.removeAll { $0.wake == nil }
        return w
    }

    /// Before each model call: what was said since goes in as user messages.
    private func takeSteers() {
        guard !steers.isEmpty else { return }
        let taken = steers
        steers = []
        for s in taken { messages.append(["role": "user", "content": s.sent]) }
        let wakes = taken.compactMap(\.wake)
        if !wakes.isEmpty { onWakesTaken?(wakes) }
        if var e = episode {
            e["said"] = ((e["said"] as? [String]) ?? []) + taken.map(\.words)
            episode = e
        }
        onEvent?(.steered(taken.map(\.words).joined(separator: " / "), newTurn: false))
    }

    /// The conversation (without the system prompt, which is fixed per conversation so Ollama reuses its cache).
    private var messages: [[String: Any]] = []
    private var system = ""
    private var lastActivity = Date()
    private var contextTokens = 0
    private let freshAfter: TimeInterval = 15 * 60
    /// Model calls per request before giving up (a small model can loop).
    private let maxRounds = 24
    private var rounds = 0
    /// Bumped by stop/reset: callbacks from an older turn are ignored.
    private var turn = 0
    private var stream: LineStream?
    private var shell: Process?
    private var episode: [String: Any]?
    private var episodeStart = Date()
    /// How the next ask came in, for history.jsonl ("text" = texted from the iPhone).
    var via: String?
    private var problemShown = false
    /// This request ran a tool / already got the "you only promised" nudge.
    private var usedTool = false
    /// The app read last (read_window), so click/type/keys/scroll go there when the model leaves pid out.
    private var lastPid: Int?
    private var nudged = false

    // MARK: public surface (same as AgentBridge)

    /// Check Ollama at launch, show the setup steps if something's missing, and load the model + persona into
    /// Ollama's cache so the first request answers fast.
    func warmUp() {
        warnIfOllieRunning()
        LocalSetup.check { [weak self] problem in
            guard let self else { return }
            Ollie.shared.localModel = Ollama.model ?? ""
            if let problem {
                olog("local: setup problem \(problem)")
                self.explain(problem)
                return
            }
            olog("local: Ollama ready, model \(Ollama.model ?? "-")")
            self.prime()
        }
    }

    func reset() {
        stopWork()
        messages = []
        system = ""
        contextTokens = 0
    }

    /// Nothing outlives a turn here (the bash tool waits for its command), so there's nothing to end.
    @discardableResult func killBackground() -> Int { 0 }

    func stop() {
        guard busy else { return }
        stopWork()
        finishEpisode(reply: nil, error: false, stopped: true)
    }

    /// New lessons: the next conversation gets them (the current one keeps its prompt, and Ollama its cache).
    func reloadMemory() {
        guard !busy, messages.isEmpty else { return }
        system = ""
    }

    /// A setting that changes the prompt (menu → Look & Feel → Personality): the next request rebuilds it.
    private var personaStale = false
    func reloadPersona() { personaStale = true }

    func send(_ text: String, image: Data? = nil, note: String? = nil) {
        guard !busy else { return }
        if !messages.isEmpty, Date().timeIntervalSince(lastActivity) > freshAfter || contextTokens > Ollama.numCtx * 3 / 4 {
            olog("local: fresh conversation (\(contextTokens) tokens)")
            messages = []
            system = ""
        }
        busy = true
        turn += 1
        let my = turn
        rounds = 0
        usedTool = false
        nudged = false
        lastActivity = Date()
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        episode = ["t": f.string(from: Date()), "ask": text, "tools": [String](), "errors": [String]()]
        if let via { episode?["via"] = via; self.via = nil }
        episodeStart = Date()
        LocalSetup.check { [weak self] problem in
            guard let self, self.turn == my, self.busy else { return }
            if let problem {
                self.explain(problem)
                self.busy = false
                self.finishEpisode(reply: nil, error: true, stopped: false)
                self.onEvent?(.done(LocalSetup.spoken(problem), true))
                return
            }
            let model = Ollama.model!
            if self.personaStale { self.personaStale = false; self.system = "" }
            if self.system.isEmpty { self.system = Self.systemPrompt(fresh: self.messages.isEmpty) }
            var msg: [String: Any] = ["role": "user", "content": note.map { text + "\n" + $0 } ?? text]
            if let image {
                if Ollama.caps(model).contains("vision") {
                    msg["images"] = [image.base64EncodedString()]
                } else {
                    msg["content"] = (msg["content"] as! String) + "\n(The image isn't attached: the model \(model) can't see images. "
                        + "Say so in one short sentence and suggest a vision model, e.g. qwen2.5vl, in the Model menu.)"
                }
            }
            self.messages.append(msg)
            self.round(my)
        }
    }

    // MARK: the agent loop

    private func round(_ my: Int) {
        guard turn == my, busy, let model = Ollama.model else { return }
        takeSteers()
        rounds += 1
        if rounds > maxRounds {
            return endTurn(reply: "I went around in circles on that one. Want to try it a different way?", isErr: false)
        }
        var body: [String: Any] = [
            "model": model,
            "messages": [["role": "system", "content": system]] + messages,
            "tools": Self.toolSpecs,
            "stream": true,
            "keep_alive": "30m",
            "options": ["num_ctx": Ollama.numCtx, "temperature": 0.6],
        ]
        if let t = Ollama.think(for: model) { body["think"] = t }
        var req = URLRequest(url: Ollama.base.appendingPathComponent("api/chat"))
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        onEvent?(.messageStart)
        // A "do something" ask should start with a tool call. If the model writes words instead, hold them (don't
        // speak them yet): it may only be promising ("I'll pull up X!"), and then it gets nudged to really do it.
        let ask = episode?["ask"] as? String ?? ""
        let hold = !usedTool && !nudged && Self.isActionable(ask)
        var raw = ""          // everything the model wrote this round
        var spoken = 0        // chars of the visible text already sent as deltas
        var calls: [[String: Any]] = []
        let s = LineStream()
        stream = s
        s.onLine = { [weak self] obj in
            guard let self, self.turn == my else { return }
            if let m = obj["message"] as? [String: Any] {
                if let c = m["content"] as? String, !c.isEmpty {
                    raw += c
                    let vis = Self.visible(raw)
                    if !hold, !Self.looksLikeToolText(vis), vis.count > spoken {
                        self.onEvent?(.delta(String(vis.dropFirst(spoken))))
                        spoken = vis.count
                    }
                }
                if let tc = m["tool_calls"] as? [[String: Any]] { calls += tc }
            }
            if obj["done"] as? Bool == true {
                let pin = (obj["prompt_eval_count"] as? Int) ?? 0, out = (obj["eval_count"] as? Int) ?? 0
                if pin + out > 0 { self.contextTokens = pin + out }
                let secs = { (k: String) in String(format: "%.1f", Double((obj[k] as? NSNumber)?.int64Value ?? 0) / 1e9) }
                let line = "local: round \(self.rounds) \(model): prompt \(pin) tok \(secs("prompt_eval_duration")) s, "
                    + "reply \(out) tok \(secs("eval_duration")) s, \(calls.count) tool call(s)"
                if Self.headless { print("        " + line) } else { olog(line) }
            }
        }
        s.onEnd = { [weak self] err in
            guard let self, self.turn == my, self.busy else { return }
            self.stream = nil
            if let err {
                olog("local: chat failed: \(err)")
                return self.endTurn(reply: Self.friendly(err, model: model), isErr: true)
            }
            var text = Self.visible(raw).trimmed
            if text.isEmpty, calls.isEmpty, !raw.isEmpty { olog("local: no text and no tool call; raw: \(raw.prefix(200).replacingOccurrences(of: "\n", with: " "))") }
            if calls.isEmpty, let parsed = Self.toolCallsInText(text) {   // the model wrote the call as text
                calls = parsed
                text = ""
            }
            var assistant: [String: Any] = ["role": "assistant", "content": text]
            if !calls.isEmpty { assistant["tool_calls"] = calls }
            self.messages.append(assistant)
            if calls.isEmpty, hold, !text.hasSuffix("?") {
                // Talked about doing it without doing it: one nudge, silently.
                olog("local: replied without acting (\(text.prefix(60))), nudging")
                self.nudged = true
                self.messages.append(["role": "user", "content": Self.nudge])
                return self.round(my)
            }
            // Said something while it wrote the reply: keep going, so it's not dropped.
            if calls.isEmpty, !self.steers.isEmpty { return self.round(my) }
            if calls.isEmpty { return self.endTurn(reply: text, isErr: false) }
            self.runTools(calls, my) { self.round(my) }
        }
        s.start(req)
    }

    /// Run the calls in order; each result goes back to the model as a `tool` message.
    private func runTools(_ calls: [[String: Any]], _ my: Int, then: @escaping () -> Void) {
        guard turn == my, busy else { return }
        guard let first = calls.first else { return then() }
        let fn = first["function"] as? [String: Any] ?? [:]
        let name = fn["name"] as? String ?? ""
        var args = fn["arguments"] as? [String: Any] ?? [:]
        if let s = fn["arguments"] as? String, let d = s.data(using: .utf8),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { args = o }

        usedTool = true
        let (claudeName, claudeInput) = Self.asClaudeTool(name, args)
        noteTool(claudeName, claudeInput)
        Wow.tool(claudeName, claudeInput)
        let (icon, label) = AgentBridge.describe(claudeName, claudeInput)
        if !label.isEmpty {
            onEvent?(.action(icon, label))
            onTool?(claudeName, claudeInput)
        }
        toolRunning = true
        execute(name, args) { [weak self] text, isErr, images in
            guard let self, self.turn == my, self.busy else { return }
            self.toolRunning = false
            if isErr { self.noteError(name, text) }
            if Self.headless { print("        \(name)(\(args)) → \(isErr ? "ERROR " : "")\(text.prefix(400).replacingOccurrences(of: "\n", with: " | "))") }
            self.messages.append(["role": "tool", "tool_name": name, "content": text.isEmpty ? "(no output)" : text])
            // A vision model gets the window's picture right after (as a user turn, which every template supports).
            if let img = images.first, let m = Ollama.model, Ollama.caps(m).contains("vision") {
                self.messages.append(["role": "user", "content": "[Screenshot from \(name)]", "images": [img]])
            }
            self.runTools(Array(calls.dropFirst()), my, then: then)
        }
    }

    private func execute(_ name: String, _ a: [String: Any], _ done: @escaping (String, Bool, [String]) -> Void) {
        func cua(_ tool: String, _ args: [String: Any]) {
            var args = args.filter { !($0.value is NSNull) }
            args["session"] = Variant.cuaSession
            // Acting tools: no (or a made-up 0) pid → the window read last, else the frontmost app.
            if tool != "list_windows", tool != "get_window_state", ((args["pid"] as? NSNumber)?.intValue ?? 0) <= 0 {
                if let p = lastPid ?? Self.frontPid() { args["pid"] = p } else { args["pid"] = nil }
            }
            if ((args["window_id"] as? NSNumber)?.intValue ?? 1) <= 0 { args["window_id"] = nil }
            CuaClient.shared.call(tool, args) { t, e, i in done(Self.clip(t, 7000), e, i) }
        }
        // The power guard (PowerGuard): same check the Claude brain gets as a hook.
        let (gTool, gInput) = Self.asClaudeTool(name, a)
        if gTool == "Bash" || gTool.hasSuffix("__hotkey") || gTool.hasSuffix("__press_key"),
           let why = PowerGuard.check(tool: gTool, input: gInput) {
            olog("local: guard blocked \(name)")
            return done(why, true, [])
        }
        switch name {
        case "bash":
            guard let cmd = a["command"] as? String, !cmd.trimmed.isEmpty else { return done("error: give a command", true, []) }
            let secs = min(600, max(5, (a["timeout_seconds"] as? NSNumber)?.doubleValue ?? 120))
            runShell(cmd, timeout: secs, done)
        case "list_windows":
            var args: [String: Any] = ["on_screen_only": true]
            if let app = a["app"] as? String, !app.isEmpty { args["app"] = app }
            cua("list_windows", args)
        case "read_window":
            // Find the window ourselves (front window, or the named app's), so the model needs no ids.
            let vision = Ollama.model.map { Ollama.caps($0).contains("vision") } ?? false
            let app = (a["app"] as? String)?.trimmed ?? ""
            let givenPid = (a["pid"] as? NSNumber)?.intValue ?? 0, givenWid = (a["window_id"] as? NSNumber)?.intValue ?? 0
            let read = { [weak self] (pid: Int, wid: Int, header: String) in
                self?.lastPid = pid
                var args: [String: Any] = ["pid": pid, "window_id": wid, "include_screenshot": vision, "session": Variant.cuaSession]
                if vision { args["max_image_dimension"] = 800 }
                if let q = a["query"] as? String, !q.trimmed.isEmpty { args["query"] = q }
                CuaClient.shared.call("get_window_state", args) { t, e, i in
                    // A query that matched nothing (small models search for "screen", "page"…): read it all instead.
                    guard args["query"] != nil, t.range(of: #"\b0 of \d+ elements mat"#, options: .regularExpression) != nil else {
                        return done(Self.clip(header + t, 7000), e, i)
                    }
                    args["query"] = nil
                    CuaClient.shared.call("get_window_state", args) { t2, e2, i2 in
                        done(Self.clip(header + "(nothing matched \"\(a["query"] ?? "")\", so here's the whole window)\n" + t2, 7000), e2, i2)
                    }
                }
            }
            if givenPid > 0, givenWid > 0, app.isEmpty { return read(givenPid, givenWid, "") }
            CuaClient.shared.call("list_windows", ["on_screen_only": true, "session": Variant.cuaSession]) { t, e, _ in
                let wins = Self.parseWindows(t)
                let front = Self.frontPid()
                let named = app.isEmpty ? nil : wins.first { $0.app.lowercased().contains(app.lowercased()) }
                let pick = named ?? (wins.first { $0.pid == front } ?? wins.first)
                // A named app with no window (often a guess): read the front window instead, and say so.
                let note = !app.isEmpty && named == nil ? "\(app) has no open window, so this is the front window instead.\n" : ""
                guard let w = pick else {
                    let list = wins.map { $0.app }.joined(separator: ", ")
                    return done(e ? t : "No window found\(app.isEmpty ? "" : " for \(app)"). Open windows: \(list.isEmpty ? "none" : list)."
                                + (app.isEmpty ? "" : " Open it first (open -a \"\(app)\")."), true, [])
                }
                read(w.pid, w.wid, note + "Window: \(w.app) \"\(w.title)\" (pid \(w.pid), window_id \(w.wid))\n")
            }
        case "click":
            cua("click", a)
        case "type_text":
            cua("type_text", a)
        case "press_keys":
            var keys = (a["keys"] as? [Any])?.map { "\($0)".lowercased() } ?? []
            if keys.isEmpty, let k = a["keys"] as? String { keys = k.lowercased().components(separatedBy: CharacterSet(charactersIn: "+ ,")).filter { !$0.isEmpty } }
            guard !keys.isEmpty else { return done("error: give keys, e.g. [\"cmd\",\"t\"] or [\"return\"]", true, []) }
            var args = a
            args["keys"] = nil
            if keys.count == 1 { args["key"] = keys[0]; cua("press_key", args) } else { args["keys"] = keys; cua("hotkey", args) }
        case "scroll":
            cua("scroll", a)
        default:
            done("error: no tool named \(name). Tools: " + Self.toolSpecs.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }.joined(separator: ", "), true, [])
        }
    }

    /// Run a command with bash in Ollie Local's folder. Output goes to a file (not a pipe), so a command that
    /// leaves something running in the background (`nohup … &`) doesn't keep us waiting.
    private func runShell(_ cmd: String, timeout: TimeInterval, _ done: @escaping (String, Bool, [String]) -> Void) {
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent("ollie-local-\(UUID().uuidString).txt")
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        guard let h = try? FileHandle(forWritingTo: outURL) else { return done("error: no temp file", true, []) }
        try? FileManager.default.createDirectory(atPath: Variant.dataDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", cmd]
        p.currentDirectoryURL = URL(fileURLWithPath: Variant.dataDir)
        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        env["PATH"] = Toolbox.path
        p.environment = env
        p.standardOutput = h
        p.standardError = h
        p.standardInput = FileHandle.nullDevice
        var timedOut = false
        p.terminationHandler = { t in
            try? h.close()
            let out = (try? String(contentsOf: outURL, encoding: .utf8)) ?? ""
            try? FileManager.default.removeItem(at: outURL)
            var text = Self.clip(out.trimmed, 8000)
            let failed = t.terminationStatus != 0
            if timedOut { text += "\n(timed out after \(Int(timeout)) s)" } else if failed { text += "\n(exit code \(t.terminationStatus))" }
            DispatchQueue.main.async { done(text.trimmed, failed, []) }
        }
        do { try p.run() } catch {
            try? h.close()
            return done("error: \(error.localizedDescription)", true, [])
        }
        shell = p
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak p] in
            guard let p, p.isRunning else { return }
            timedOut = true
            p.terminate()
        }
    }

    /// The frontmost app that isn't us.
    static func frontPid() -> Int? {
        guard let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }
        return Int(f.processIdentifier)
    }

    /// list_windows lines: `- Safari (pid 54544) "(10) Home / X" [window_id: 10068]`.
    static func parseWindows(_ t: String) -> [(app: String, pid: Int, title: String, wid: Int)] {
        let re = try! NSRegularExpression(pattern: #"^- (.+?) \(pid (\d+)\) "(.*)" \[window_id: (\d+)\]"#, options: .anchorsMatchLines)
        let ns = t as NSString
        return re.matches(in: t, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard let pid = Int(ns.substring(with: m.range(at: 2))), let wid = Int(ns.substring(with: m.range(at: 4))) else { return nil }
            return (ns.substring(with: m.range(at: 1)), pid, ns.substring(with: m.range(at: 3)), wid)
        }
    }

    // MARK: turn bookkeeping

    private func stopWork() {
        turn += 1
        busy = false
        let lost = steers.compactMap(\.wake)
        if !lost.isEmpty { DispatchQueue.main.async { self.onLostWakes?(lost) } }
        Shot.cancelWaits()
        steers = []
        toolRunning = false
        stream?.cancel()
        stream = nil
        if let s = shell, s.isRunning { killTree(s.processIdentifier) }   // and whatever the command started
        shell = nil
        // Every tool call needs an answer, or the next request confuses the model.
        if let last = messages.last, last["role"] as? String == "assistant", let calls = last["tool_calls"] as? [[String: Any]] {
            for c in calls {
                let n = (c["function"] as? [String: Any])?["name"] as? String ?? ""
                messages.append(["role": "tool", "tool_name": n, "content": "(stopped: the user cut in)"])
            }
        }
    }

    private func endTurn(reply: String?, isErr: Bool) {
        guard busy else { return }
        finishEpisode(reply: reply, error: isErr, stopped: false)
        busy = false
        let lost = steers.compactMap(\.wake)   // arrived as the model finished: run them as their own task
        if !lost.isEmpty { DispatchQueue.main.async { self.onLostWakes?(lost) } }
        steers = []
        toolRunning = false
        lastActivity = Date()
        onEvent?(.done(reply, isErr))
    }

    private func finishEpisode(reply: String?, error: Bool, stopped: Bool) {
        guard var e = episode else { return }
        episode = nil
        e["secs"] = (Date().timeIntervalSince(episodeStart) * 10).rounded() / 10
        if let reply, !reply.isEmpty { e["reply"] = String(reply.prefix(200)) }
        if error { e["failed"] = true }
        if stopped { e["stopped"] = true }
        e["model"] = Ollama.model ?? "?"
        if !Self.headless { Memory.record(e) }   // test runs stay out of the history the Learner and RECENT TASKS read
    }

    private func noteTool(_ full: String, _ input: [String: Any]) {
        var name = full.replacingOccurrences(of: "mcp__cua-driver__", with: "")
        if full == "Bash", let cmd = input["command"] as? String {
            name = "Bash: " + cmd.replacingOccurrences(of: "\n", with: "; ").prefix(160)
        }
        if var e = episode, var tools = e["tools"] as? [String], tools.count < 40 {
            tools.append(name)
            e["tools"] = tools
            episode = e
        }
        if let x = (input["x"] as? NSNumber)?.doubleValue, let y = (input["y"] as? NSNumber)?.doubleValue, input["window_id"] == nil {
            onCursor?(CGPoint(x: x, y: y))
        }
    }

    private func noteError(_ tool: String, _ text: String) {
        let line = tool + ": " + text.replacingOccurrences(of: "\n", with: " ").prefix(220)
        if var e = episode, var errs = e["errors"] as? [String], errs.count < 10 {
            errs.append(line)
            e["errors"] = errs
            episode = e
        }
    }

    private func explain(_ p: LocalSetup.Problem) {
        guard !Self.headless else { return print("setup problem: \(LocalSetup.spoken(p))") }
        DispatchQueue.main.async {
            LocalSetup.showCard(p)
            guard !self.problemShown else { return }
            self.problemShown = true
            Ollie.shared.note(LocalSetup.spoken(p), icon: "exclamationmark.triangle")
        }
    }

    /// Both apps listen to the same talk key; say so once if Ollie is open too.
    private func warnIfOllieRunning() {
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "local.ollie.agent").first != nil else { return }
        Ollie.shared.note("Ollie is running too. Quit one, or pick another Talk Key in the menu.", icon: "exclamationmark.triangle")
    }

    /// Load the model and the persona + tools into Ollama's prompt cache (one token generated).
    private func prime() {
        guard let model = Ollama.model else { return }
        if system.isEmpty { system = Self.systemPrompt(fresh: messages.isEmpty) }
        var body: [String: Any] = ["model": model, "stream": false, "keep_alive": "30m", "tools": Self.toolSpecs,
                                   "messages": [["role": "system", "content": system], ["role": "user", "content": "hi"]],
                                   "options": ["num_ctx": Ollama.numCtx, "num_predict": 1]]
        if let t = Ollama.think(for: model) { body["think"] = t }
        let started = Date()
        Ollama.post("api/chat", body, timeout: 300) { obj in
            olog("local: primed \(model) in \(String(format: "%.1f", Date().timeIntervalSince(started))) s"
                 + (obj?["error"].map { " (error: \($0))" } ?? ""))
        }
    }

    // MARK: headless test (`OllieLocal --local-ask "open calculator" [--local-ask "…"]`)

    /// Run asks through the brain in one conversation, printing events, then quit. No UI, no voice, no screen server.
    static var headless = false
    static func runHeadless(_ asks: [String]) -> Never {
        headless = true
        let b = LocalBridge()
        let t0 = Date()
        func ts() -> String { String(format: "%6.2f", Date().timeIntervalSince(t0)) }
        var left = asks
        func next() {
            guard !left.isEmpty else { exit(0) }
            let a = left.removeFirst()
            print("\(ts()) ASK  \(a)"); fflush(stdout)
            b.send(a)
        }
        var line = ""
        b.onEvent = { e in
            switch e {
            case .messageStart: line = ""
            case .delta(let d): line += d
            case .text(let t): print("\(ts()) TEXT \(t)")
            case .action(_, let l): print("\(ts()) STEP \(l)")
            case .steered(let w, _): print("\(ts()) TOOK \(w)")
            case .progress(let r): print("\(ts()) MORE \(r ?? "")")
            case .done(let r, let err):
                print("\(ts()) \(err ? "ERR " : "DONE") \(r ?? "")\n")
                fflush(stdout)
                DispatchQueue.main.async { next() }
            }
            fflush(stdout)
        }
        Ollama.refresh { _ in
            print("model: \(Ollama.model ?? "none"), tool models: \(Ollama.toolModels.map(\.name))")
            next()
        }
        _ = line
        dispatchMain()
    }

    static let nudge = "[Note from Ollie's app, not the user: you answered without using a tool. If the request needs anything "
        + "done or checked on the Mac, call the tool now instead of describing it. If it truly needs no tool, reply again in one short line.]"

    /// Does this ask want something done or checked on the Mac (so the first move should be a tool call)?
    static func isActionable(_ ask: String) -> Bool {
        var a = ask.lowercased().replacingOccurrences(of: #"[^a-z0-9' ]"#, with: " ", options: .regularExpression)
        if a.hasPrefix("[") { return false }
        for lead in ["hey ", "ollie ", "olly ", "okay ", "ok ", "yo ", "please ", "can you ", "could you ", "would you ", "will you ",
                     "go ahead and ", "i want you to ", "i need you to ", "i'd like you to ", "just ", "now "] {
            while a.trimmed.hasPrefix(lead.trimmed + " ") { a = String(a.trimmed.dropFirst(lead.count)) }
        }
        let first = a.trimmed.split(separator: " ").first.map(String.init) ?? ""
        let verbs: Set<String> = ["open", "pull", "launch", "start", "play", "pause", "resume", "skip", "close", "quit", "show",
                                  "check", "text", "message", "send", "email", "call", "search", "google", "look", "find",
                                  "remind", "set", "turn", "make", "add", "delete", "remove", "put", "go", "take", "draw",
                                  "read", "write", "type", "click", "scroll", "switch", "mute", "unmute", "clear", "run",
                                  "install", "download", "summarize", "save", "move", "rename", "copy", "paste", "lock",
                                  "screenshot", "volume", "minimize", "hide", "organize", "tidy", "bring", "navigate"]
        if verbs.contains(first) { return true }
        // Questions about the Mac's current state need a fresh look, not memory.
        let state = ["free space", "disk space", "storage", "battery", "windows open", "window open", "tabs open", "apps open",
                     "my messages", "my texts", "my email", "my gmail", "my to do", "my todo", "my list", "on my screen",
                     "what's playing", "wifi", "my calendar", "downloads folder", "desktop"]
        return state.contains { a.contains($0) }
    }

    // MARK: text helpers

    /// What the model wrote, minus any <think>…</think> (an unclosed one hides the rest).
    static func visible(_ raw: String) -> String {
        var s = raw
        if let close = s.range(of: "</think>", options: .backwards), s.range(of: "<think>") == nil {
            s = String(s[close.upperBound...])
        }
        while let a = s.range(of: "<think>") {
            if let b = s.range(of: "</think>", range: a.upperBound..<s.endIndex) {
                s.removeSubrange(a.lowerBound..<b.upperBound)
            } else {
                s.removeSubrange(a.lowerBound..<s.endIndex)
            }
        }
        // No emoji (the persona forbids them, small models add them anyway, and the voice would read them out).
        s = String(String.UnicodeScalarView(s.unicodeScalars.filter {
            !($0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 0x2100) || $0.value == 0xFE0F || $0.value == 0x200D)
        }))
        return s.hasPrefix("\n") || s.hasPrefix(" ") ? String(s.drop { $0 == "\n" || $0 == " " }) : s
    }

    /// Text that is really a tool call (don't speak it).
    static func looksLikeToolText(_ s: String) -> Bool {
        let t = s.trimmed
        return t.hasPrefix("{") || t.hasPrefix("[{") || t.hasPrefix("<tool") || t.hasPrefix("```") || t.hasPrefix("<|")
    }

    /// A tool call written as text: `{"name": "bash", "arguments": {…}}` or inside <tool_call>…</tool_call> / a code fence.
    static func toolCallsInText(_ s: String) -> [[String: Any]]? {
        guard looksLikeToolText(s) else { return nil }
        var body = s
        for tag in ["<tool_call>", "</tool_call>", "```json", "```"] { body = body.replacingOccurrences(of: tag, with: "") }
        body = body.trimmed
        let known = Set(toolSpecs.compactMap { ($0["function"] as? [String: Any])?["name"] as? String })
        func one(_ o: [String: Any]) -> [String: Any]? {
            guard let n = o["name"] as? String, known.contains(n) else { return nil }
            let args = o["arguments"] ?? o["parameters"] ?? [String: Any]()
            return ["function": ["name": n, "arguments": args]]
        }
        guard let d = body.data(using: .utf8), let any = try? JSONSerialization.jsonObject(with: d) else { return nil }
        if let o = any as? [String: Any], let c = one(o) { return [c] }
        if let a = any as? [[String: Any]] { let cs = a.compactMap(one); return cs.isEmpty ? nil : cs }
        return nil
    }

    static func clip(_ s: String, _ n: Int) -> String {
        s.count > n ? String(s.prefix(n)) + "\n…(cut, \(s.count - n) more chars)" : s
    }

    static func friendly(_ err: String, model: String) -> String {
        let l = err.lowercased()
        if l.contains("could not connect") || l.contains("connection refused") || l.contains("offline") {
            return "Ollama stopped answering. Open the Ollama app and try again."
        }
        if l.contains("not found") && l.contains("model") { return "The model \(model) isn't pulled. Run: ollama pull \(model)" }
        if l.contains("does not support tools") { return "\(model) can't use tools. Pick another model in the Model menu." }
        if l.contains("memory") { return "Not enough memory for \(model). Try a smaller model in the Model menu." }
        if l.contains("timed out") { return "The model took too long. Try a smaller model in the Model menu." }
        return String(err.prefix(200))
    }

    /// Local tool → the Claude Code name/input the chat chips and the task log already understand.
    static func asClaudeTool(_ name: String, _ a: [String: Any]) -> (String, [String: Any]) {
        switch name {
        case "bash": return ("Bash", a)
        case "read_window": return ("mcp__cua-driver__get_window_state", a)
        case "press_keys":
            let keys = (a["keys"] as? [Any])?.map { "\($0)" } ?? []
            return keys.count == 1 ? ("mcp__cua-driver__press_key", ["key": keys[0]]) : ("mcp__cua-driver__hotkey", ["keys": keys])
        default: return ("mcp__cua-driver__" + name, a)
        }
    }

    // MARK: tools + prompt

    static let toolSpecs: [[String: Any]] = {
        func fn(_ name: String, _ desc: String, _ props: [String: [String: Any]], _ req: [String]) -> [String: Any] {
            ["type": "function", "function": ["name": name, "description": desc,
                                              "parameters": ["type": "object", "properties": props, "required": req]]]
        }
        let token: [String: Any] = ["type": "string", "description": "element_token from read_window, like \"12:7\""]
        return [
            fn("bash", "Run a shell command on this Mac (bash). Use it for most things: open -a \"App\", open \"https://…\", "
               + "osascript, curl to Ollie's screen server, files. Returns the output.",
               ["command": ["type": "string", "description": "The command"],
                "timeout_seconds": ["type": "integer", "description": "Default 120, max 600"]], ["command"]),
            fn("list_windows", "List the open windows (which apps have windows open, and their titles).",
               ["app": ["type": "string", "description": "App name, e.g. Safari (optional)"]], []),
            fn("read_window", "Read what's in a window: the front window, or the named app's. Use it for \"what's on my screen\", "
               + "\"this page\", \"this email\". Rows have element_tokens to click or type into.",
               ["app": ["type": "string", "description": "App name, e.g. Safari (leave out for the front window)"],
                "query": ["type": "string", "description": "Only rows matching these words (keeps it short)"]], []),
            fn("click", "Click an element (element_token from read_window), or a point (x, y in the window) when there's no element. "
               + "Acts in the window read last.",
               ["element_token": token, "x": ["type": "number"], "y": ["type": "number"]], []),
            fn("type_text", "Type text into an element (element_token) or whatever is focused in the app.",
               ["text": ["type": "string"], "element_token": token], ["text"]),
            fn("press_keys", "Press a key or shortcut in an app: [\"return\"], [\"cmd\",\"t\"], [\"cmd\",\"shift\",\"n\"].",
               ["keys": ["type": "array", "items": ["type": "string"]]], ["keys"]),
            fn("scroll", "Scroll a window up or down.",
               ["direction": ["type": "string", "enum": ["up", "down", "left", "right"]],
                "element_token": token, "amount": ["type": "integer", "description": "Lines, default 5"]], ["direction"]),
        ]
    }()

    /// The persona, adapted for a local model: Claude-app sections dropped (they need Claude), Cua Driver advice
    /// rewritten for the slim tools, the screen server on this app's port, plus date/time and a TOOLS section.
    static func systemPrompt(fresh: Bool) -> String {
        var s = AgentBridge.fullPrompt(fresh: fresh)
        let dropSections = ["CLAUDE (", "CLAUDE CHATS", "PRECISE EYES", "GAMES (", "BIG JOBS"]
        let dropLines = ["8180/claude", "claude_chat.py", "With cua-driver:", "Pass session \"Ollie\"", "Your cua-driver cursor",
                         "Never use another session label", "/shot + /input",
                         "Read the screenshot and the zoomed crop",   // no Read tool (no image viewing) here
                         "- The web: WebSearch"]   // no WebSearch/WebFetch here: the curl fallback line stays
        var out: [String] = []
        var skipping = false
        for line in s.components(separatedBy: "\n") {
            let head = String(line.prefix(while: { $0 != "(" })).trimmed
            let isHeader = !line.hasPrefix(" ") && !line.hasPrefix("-") && line.first?.isUppercase == true && head == head.uppercased()
            if isHeader { skipping = dropSections.contains { line.hasPrefix($0) } }
            if skipping || dropLines.contains(where: { line.contains($0) }) { continue }
            out.append(line)
        }
        s = out.joined(separator: "\n")
        let swaps: [(String, String)] = [
            ("localhost:8180", "localhost:\(Variant.port)"),
            ("named Ollie. That's you.", "named \(Variant.name). That's you."),
            ("Prefer keyboard shortcuts (hotkey) and menus (invoke_menu) over hunting for buttons.",
             "Prefer keyboard shortcuts (press_keys) over hunting for buttons."),
            ("Click, type and press keys in apps with cua-driver (click, type_text, press_key, hotkey)",
             "Click, type and press keys in apps with your tools (click, type_text, press_keys)"),
            ("1. A keyboard shortcut or menu (hotkey, invoke_menu) when there is one.", "1. A keyboard shortcut (press_keys) when there is one."),
            ("Several known clicks: one run_steps.", "Several known clicks: one click call each."),
            ("then click by element_token", "then click by element_token (your click tool)"),
            ("get_browser_state", "read_window"),
            ("get_window_state {pid, window_id, include_accessibility_tree:false, max_image_dimension:800, session:\"Ollie\"}",
             "read_window {pid, window_id}"),
            ("get_window_state", "read_window"),
            ("use bring_to_front", "use open -a \"App\""),
            ("Then list_windows for that app and read_window on its front window", "Then read_window (app: the app they named, if any)"),
            ("Bash", "bash"),
            ("- No search tool, or it failed: facts", "- The web: facts"),
            ("Give Ollie Full Disk Access", "Give \(Variant.name) Full Disk Access"),
            ("Allow Ollie screen recording", "Allow \(Variant.name) screen recording"),
        ]
        for (a, b) in swaps { s = s.replacingOccurrences(of: a, with: b) }
        s = s.replacingOccurrences(of: #"read_window \{pid, window_id, include_accessibility_tree:false,\s+max_image_dimension:800, session:"Ollie"\}"#,
                                   with: "read_window {pid, window_id}", options: .regularExpression)
        let vision = Ollama.model.map { Ollama.caps($0).contains("vision") } ?? false
        let now = Date()
        let df = DateFormatter()
        df.dateFormat = "EEEE, MMMM d, yyyy 'at' h:mm a"
        s += """


        TOOLS (you run on a local model on this Mac)
        - Today is \(df.string(from: now)). Your shell's folder is \(Variant.dataDir) (memory.md lives here).
        - bash runs any shell command: most requests are ONE bash call (open -a "App", open "url", osascript, curl).
        - To see or work inside a window: read_window (nothing = the front window; app: "Safari" for another app's) gives \
        its text and rows with element_tokens; then click / type_text / press_keys / scroll act in that same window. \
        "What's on my screen" = read_window, then answer from it. Check once at the end.
        - ACT, DON'T PROMISE. When the user asks you to open, do, check, show, find or send anything, your FIRST move is a \
        tool call. Never reply "I'll…", "Opening…" or "Done" without having run the tool in this turn.
        - Things that change (disk space, windows, apps, files, messages, prices, the to-do list) are never answered from \
        memory, RECENT TASKS or earlier messages: check again with a tool every time.
        - Websites by name open in Safari: X or Twitter = https://x.com, YouTube = https://youtube.com, Reddit, Amazon, \
        Netflix = https://<name>.com. Apps by name: open -a "Name" (Spotify, Messages, Notes, Calculator, Finder…). \
        Unsure if it's an app or a site? ls /Applications | grep -i name; no app → open the site.
        - Examples of a first move (bash):
          "pull up x" → open -a Safari "https://x.com"
          "open spotify" → open -a Spotify
          "play some music" → osascript -e 'tell application "Music" to play'
          "how much free space do I have" → df -h / | tail -1
          "close Safari" → osascript -e 'quit app "Safari"'
          "turn it up" → osascript -e 'set volume output volume ((output volume of (get volume settings)) + 15)'
          "what do I have today" / "what's on my to do list" → ONE bash call that reads the "To do" note and posts its \
        tasks as a /show card titled "Today" (see TO-DO LIST), then say how many there are
          "pull up x" done → reply in the past tense: "X is up."
          "remind me in 10 minutes to stretch" → nohup sh -c 'sleep 600; curl -s localhost:\(Variant.port)/say --data-binary "Time to stretch."' >/dev/null 2>&1 &
        - Use the tool interface to call tools. Never write a tool call, JSON or code as your reply.
        - \(vision ? "You can see images: read_window shows you the window's picture, and [BOX] requests come with one."
                   : "This model can't see images. For questions only a picture answers (what am I holding, what's in this box), say so in a few words and suggest a vision model from the Model menu.")
        - Never invent results: if a command fails, read the error and fix it once, else say what's blocking you.
        - When you're done, reply with one short spoken line (see REPLIES).
        """
        return s
    }

    /// One-shot completion (the Learner): no tools, no streaming. `done(nil)` on failure.
    static func complete(system: String, user: String, _ done: @escaping (String?) -> Void) {
        LocalSetup.check { problem in
            guard problem == nil, let model = Ollama.model else { return done(nil) }
            var body: [String: Any] = ["model": model, "stream": false, "keep_alive": "30m",
                                       "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
                                       "options": ["num_ctx": Ollama.numCtx, "temperature": 0.3]]
            if let t = Ollama.think(for: model) { body["think"] = t }
            Ollama.post("api/chat", body, timeout: 600) { obj in
                let text = (obj?["message"] as? [String: Any])?["content"] as? String
                done(text.map { visible($0).trimmed })
            }
        }
    }
}
#endif
