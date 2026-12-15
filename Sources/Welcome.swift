import AppKit
import WebKit
import Combine

/// The daily welcome: the first time Ollie opens each day (launch, or the Mac waking on a new day), a screen pops up in
/// the middle of the desktop. The user's grey 3D head spins with "USER" over it, then today's to-do list (Apple Notes
/// "To do") slides in, and Ollie says "Let me know when you're ready." and listens hands-free. "Ready" closes it.
///
/// The page is `Resources/avatar/welcome.html` (+ head.js, three.js), served by `ScreenServer` at /avatar/. The head
/// data (face.png, mesh.json) comes from `Welcome.dataDir`, made once from a photo by `Resources/avatar/make_head.py`.
/// Without it there's no welcome. `ollie.welcomeDay` holds the last day it was shown.
final class Welcome: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    static let shared = Welcome()

    static var dataDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Ollie/avatar")
    }
    static var hasAvatar: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: dataDir.appendingPathComponent("mesh.json").path)
            && fm.fileExists(atPath: dataDir.appendingPathComponent("face.png").path)
    }

    private(set) var active = false
    private var win: NSWindow?
    private var web: WKWebView?
    private var items: [String]?
    private var pageLoaded = false
    private var asked = false
    private var subs = Set<AnyCancellable>()
    private var previousApp: NSRunningApplication?
    private let dayKey = "ollie.welcomeDay"
    private var o: Ollie { Ollie.shared }

    private static var today: String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date())
    }

    // MARK: when

    /// At launch, and whenever the Mac wakes or unlocks: show once per day.
    func watch() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { self.maybeShow() }
        let ws = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self?.maybeShow() }
            }
        }
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self?.maybeShow() }
        }
    }

    func maybeShow() {
        guard !active, Self.hasAvatar, UserDefaults.standard.string(forKey: dayKey) != Self.today else { return }
        show()
    }

    // MARK: show

    func show() {
        guard !active else { return }
        guard Self.hasAvatar else { o.announce("I need your 3D head first."); return }
        active = true
        asked = false
        pageLoaded = false
        items = nil
        UserDefaults.standard.set(Self.today, forKey: dayKey)
        olog("welcome: showing")

        DispatchQueue.global(qos: .userInitiated).async {
            let list = Self.todoItems()
            DispatchQueue.main.async { self.items = list; self.startIfReady() }
        }

        guard let screen = ScreenShow.targetScreen() ?? NSScreen.main else { return }
        let w = KeyWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.level = .floating
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(self, name: "welcome")
        let v = WKWebView(frame: NSRect(origin: .zero, size: screen.frame.size), configuration: cfg)
        v.setValue(false, forKey: "drawsBackground")
        v.autoresizingMask = [.width, .height]
        v.navigationDelegate = self
        w.contentView = v
        win = w; web = v
        v.load(URLRequest(url: URL(string: "http://127.0.0.1:\(ScreenServer.port)/avatar/welcome.html")!))

        previousApp = NSWorkspace.shared.frontmostApplication
        w.setFrame(screen.frame, display: false)
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)

        // Ollie's mouth on the head moves while Ollie talks; once the question is asked, listen when it's done.
        var was = o.state
        o.$state.receive(on: DispatchQueue.main).sink { [weak self] s in
            defer { was = s }
            guard let self, self.active else { return }
            if s == .speaking, was != .speaking { self.js("welcome.speaking(true)") }
            if was == .speaking, s != .speaking {
                self.js("welcome.speaking(false)")
                if self.asked { DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.listen() } }
            }
        }.store(in: &subs)
    }

    private func startIfReady() {
        guard active, pageLoaded, let items else { return }
        let json = (try? JSONSerialization.data(withJSONObject: ["items": items])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        js("welcome.start(\(json))")
    }

    func userContentController(_ uc: WKUserContentController, didReceive m: WKScriptMessage) {
        guard active, let msg = m.body as? String else { return }
        switch msg {
        case "loaded": pageLoaded = true; startIfReady()
        case "shown": ask()
        case "ready": close()
        default: break
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
    private func failed(_ e: Error) { olog("welcome: page failed: \(e.localizedDescription)"); close() }

    private func ask() {
        guard active, !asked else { return }
        asked = true
        o.announce("Let me know when you're ready.")
        if o.state != .speaking {   // muted, or Fn is held: listen now
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.listen() }
        }
    }

    // MARK: listening

    private var listenTimer: Timer?
    private var autoListening = false
    private var tries = 0

    /// Hands-free, like Claude mode: send what's said after a pause; nothing heard in 8 s → try again (about a minute in all).
    /// Holding Fn works too, any time.
    private func listen() {
        guard active, !o.holding else { return }
        if o.io.speaking { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.listen() }; return }
        o.show()
        o.pttBegin()
        autoListening = true
        js("welcome.listening(true)")
        let start = Date()
        var lastText = "", lastChange = Date()
        listenTimer?.invalidate()
        listenTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            guard self.active, self.autoListening, self.o.holding else { t.invalidate(); self.autoListening = false; return }
            let now = Date()
            let p = self.o.partial.trimmed
            if p != lastText { lastText = p; lastChange = now; self.js("welcome.heard(\(Self.jsString(p)))") }
            if !p.isEmpty, now.timeIntervalSince(lastChange) > 1.1 || now.timeIntervalSince(start) > 20 {
                t.invalidate(); self.autoListening = false
                self.o.pttEnd()
            } else if p.isEmpty, now.timeIntervalSince(start) > 8 {
                t.invalidate(); self.autoListening = false
                self.o.pttEnd(cancel: true)
                self.tries += 1
                if self.tries < 8 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.listen() } }
                else { self.js("welcome.listening(false)") }
            }
        }
    }

    /// Fn went down while listening hands-free: the user's in charge now.
    func fnTookOver() {
        guard autoListening else { return }
        autoListening = false
        listenTimer?.invalidate()
    }

    private static let readyWords: Set<String> = ["ready", "reddy", "redy", "already", "go", "yes", "yeah", "yep", "yup", "sure", "okay", "ok", "done", "good"]

    /// What was said while the welcome is up. "Ready" (or close) closes it; anything else closes it and goes on to Ollie.
    func handle(_ text: String, words: [String]) -> Bool {
        guard active else { return false }
        js("welcome.heard(\(Self.jsString(text)))")
        let isReady = words.contains { Self.readyWords.contains($0) } || words.joined(separator: " ").contains("lets go")
        close()
        if isReady { olog("welcome: ready (\(text))") }
        return isReady
    }

    // MARK: close

    func close() {
        guard active else { return }
        active = false
        tries = 0
        listenTimer?.invalidate()
        if autoListening, o.holding { o.pttEnd(cancel: true) }
        autoListening = false
        subs.removeAll()
        js("welcome.outro()")
        let w = win, v = web, prev = previousApp
        win = nil; web = nil; previousApp = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) {
            w?.orderOut(nil)
            v?.configuration.userContentController.removeScriptMessageHandler(forName: "welcome")
            v?.loadHTMLString("", baseURL: nil)
            w?.contentView = nil
            if let prev, prev.bundleIdentifier != Bundle.main.bundleIdentifier { prev.activate() }
        }
        olog("welcome: closed")
    }

    // MARK: helpers

    private func js(_ s: String) { web?.evaluateJavaScript("window.welcome && \(s)", completionHandler: nil) }

    private static func jsString(_ s: String) -> String {
        let d = (try? JSONSerialization.data(withJSONObject: [s])).map { String(decoding: $0, as: UTF8.self) } ?? "[\"\"]"
        return "\(d)[0]"
    }

    /// The lines of the Apple Notes note "To do" (its title line and bullets dropped). Quits Notes again if it wasn't open.
    static func todoItems() -> [String] {
        let wasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Notes").isEmpty
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-l", "JavaScript", "-e", #"Application("Notes").notes.byName("To do").plaintext()"#]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { olog("welcome: to-do read failed: \(error)"); return [] }
        let deadline = Date().addingTimeInterval(20)   // the first time, macOS asks to let Ollie control Notes
        while p.isRunning, Date() < deadline { usleep(50_000) }
        if p.isRunning { p.terminate(); olog("welcome: to-do read timed out"); return [] }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if !wasRunning {
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Notes").forEach { $0.terminate() }
        }
        var lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "•◦▪‣-*–·☐☑✓✔"))) }
            .filter { !$0.isEmpty }
        if let f = lines.first, f.lowercased() == "to do" || f.lowercased() == "to-do" || f.lowercased() == "todo" { lines.removeFirst() }
        olog("welcome: \(lines.count) to-do items")
        return lines
    }
}

/// A borderless window that can take the keyboard (Esc / Return close the welcome).
private final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}
