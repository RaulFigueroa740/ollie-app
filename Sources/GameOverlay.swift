import AppKit
import WebKit

/// Games Ollie makes are played right on the screen, not in a browser tab.
/// `POST /game?title=…` with the game's HTML as the body (or `GET /game?file=/path/game.html`) puts it in a transparent,
/// full-screen window that takes the keyboard and mouse. Esc, the small × at the top right, "close the game" or /clear
/// ends it; switching to another app tucks it away ("back to the game" brings it back where it was).
/// The page gets `ollie.close()` and `ollie.say("…")` (Ollie speaks it once it's free).
final class GameOverlay: NSObject, WKScriptMessageHandler {
    static let shared = GameOverlay()

    private var win: GameWindow?
    private var web: WKWebView?
    private var closeButton: NSButton?
    private var escMonitor: Any?
    private var resignObserver: Any?
    private var timerGen = 0
    private(set) var title = ""
    /// A game is loaded (shown, or tucked away after switching apps).
    private(set) var loaded = false
    var isShowing: Bool { win?.isVisible ?? false }

    static let runtime = """
    window.ollie = window.ollie || {};
    ollie.close = function(){ webkit.messageHandlers.ollieGame.postMessage({close: true}); };
    ollie.say = function(t){ webkit.messageHandlers.ollieGame.postMessage({say: String(t)}); };
    """

    /// The folder games are saved in (and the page's base URL, so localStorage high scores stick).
    static var folder: URL {
        let u = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/Ollie/games", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    func open(html: String?, file: URL?, title: String, seconds: Double) {
        guard let screen = ScreenShow.targetScreen() else { return }
        let w = win ?? make()
        win = w
        // Games span every display (the Mac and the monitor side by side), so a car can drive across.
        let all = NSScreen.screens.reduce(screen.frame) { $0.union($1.frame) }
        w.setFrame(all, display: false)
        layoutClose()
        self.title = title
        if let file {
            web?.loadFileURL(file, allowingReadAccessTo: file.deletingLastPathComponent())
        } else if let html {
            web?.loadHTMLString(ScreenShow.page(html), baseURL: Self.folder)
        }
        loaded = true
        reveal()
        timerGen += 1
        let g = timerGen
        if seconds > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
                guard let self, self.timerGen == g else { return }
                self.close()
            }
        }
        olog("game: \(title.isEmpty ? "untitled" : title), \(file?.path ?? "\(html?.count ?? 0) chars"), secs=\(seconds)")
    }

    /// Bring a tucked-away game back (and give it the keyboard).
    func reveal() {
        guard let w = win, loaded else { return }
        // A non-activating panel takes the keyboard without Ollie becoming the active app (macOS refuses activation
        // that isn't the user's own click, so a game opened from a request used to leave the keys with Safari).
        w.alphaValue = 1
        w.makeKeyAndOrderFront(nil)
        if let web { w.makeFirstResponder(web) }
        watchFocus()
        olog("game: on screen, has keyboard: \(w.isKeyWindow)")
    }

    func close() {
        timerGen += 1
        stopWatching()
        guard let w = win, loaded else { return }
        loaded = false
        olog("game: closed")
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; w.animator().alphaValue = 0 }) { [weak self] in
            guard let self, !self.loaded else { return }
            w.orderOut(nil)
            self.web?.loadHTMLString("", baseURL: nil)   // stop its loop and sounds
        }
    }

    /// Another app came forward: tuck the game away so it doesn't sit over everything and eat clicks.
    private func tuck() {
        guard let w = win, w.isVisible else { return }
        stopWatching()
        w.orderOut(nil)
        web?.evaluateJavaScript("window.dispatchEvent(new Event('blur'))", completionHandler: nil)
        olog("game: tucked away (another app came forward)")
    }

    private func watchFocus() {
        stopWatching()
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.window === self.win, e.keyCode == 53 else { return e }   // Esc
            self.close()
            return nil
        }
        // The keyboard went to another app (⌘-Tab, a click in the Dock…): tuck the game away.
        // Another Ollie window taking it (the notch's type box) keeps the game up.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: win, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                guard let self, NSApp.keyWindow == nil, self.win?.isKeyWindow == false else { return }
                self.tuck()
            }
        }
    }

    private func stopWatching() {
        if let m = escMonitor { NSEvent.removeMonitor(m) }
        escMonitor = nil
        if let o = resignObserver { NotificationCenter.default.removeObserver(o) }
        resignObserver = nil
    }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let d = message.body as? [String: Any] else { return }
        if d["close"] as? Bool == true { close() }
        if let s = d["say"] as? String, !s.trimmed.isEmpty { Ollie.shared.sayWhenFree(String(s.prefix(200))) }
    }

    private func make() -> GameWindow {
        let w = GameWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.becomesKeyOnlyIfNeeded = false
        w.hidesOnDeactivate = false
        w.title = "Ollie Game"
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = false
        w.acceptsMouseMovedEvents = true
        w.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)   // over the Dock and menu bar, under the notch
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let root = NSView()
        w.contentView = root
        let cfg = WKWebViewConfiguration()
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.userContentController.addUserScript(WKUserScript(source: Self.runtime, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.userContentController.add(self, name: "ollieGame")
        let v = GameWebView(frame: .zero, configuration: cfg)
        v.setValue(false, forKey: "drawsBackground")
        v.autoresizingMask = [.width, .height]
        root.addSubview(v)
        web = v
        let b = NSButton(title: "✕", target: self, action: #selector(closeTapped))
        b.isBordered = false
        b.font = .systemFont(ofSize: 15, weight: .regular)
        b.contentTintColor = .white
        b.wantsLayer = true
        b.layer?.backgroundColor = NSColor(white: 0, alpha: 0.45).cgColor
        b.layer?.cornerRadius = 14
        b.toolTip = "Close the game (Esc)"
        root.addSubview(b)
        closeButton = b
        return w
    }

    private func layoutClose() {
        guard let w = win, let root = w.contentView else { return }
        root.frame = NSRect(origin: .zero, size: w.frame.size)
        web?.frame = root.bounds
        // Below the menu bar / notch strip, top right.
        let top = (NSScreen.screens.first { $0.frame == w.frame }?.safeAreaInsets.top ?? 0) + 40
        closeButton?.frame = NSRect(x: root.bounds.maxX - 28 - 16, y: root.bounds.maxY - 28 - top, width: 28, height: 28)
    }

    @objc private func closeTapped() { close() }
}

/// Borderless windows can't take the keyboard unless they say so; unhandled keys shouldn't beep mid-game.
final class GameWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func noResponder(for eventSelector: Selector) {}
}

/// Keys the page didn't handle would beep (or scroll); a game never wants either.
final class GameWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
