import AppKit
import WebKit
import ScreenCaptureKit

/// Games Ollie makes are played right on the screen, not in a browser tab.
/// `POST /game?title=…` with the game's HTML as the body (or `GET /game?file=/path/game.html`) puts it in a transparent,
/// full-screen window that takes the keyboard and mouse. Esc, the small × at the top right, "close the game" or /clear
/// ends it; switching to another app tucks it away ("back to the game" brings it back where it was).
/// The page gets `ollie.close()` and `ollie.say("…")` (Ollie speaks it once it's free), and `ollie.screens` /
/// `ollie.home`: each display's rect in page pixels.
/// **Across displays** (`span=1`, or the page has `<meta name="ollie-span" content="all">`): the window covers every
/// display. With "Displays have separate Spaces" (macOS's default) a window is drawn on only one display, the one with
/// most of it (Dec 18: the drift car drove onto the monitor and was gone from the Mac), so every other display gets a
/// `GameMirror`: a click-through panel showing that display's part of the game live (ScreenCaptureKit, 60 fps).
final class GameOverlay: NSObject, WKScriptMessageHandler {
    static let shared = GameOverlay()

    private var win: GameWindow?
    private var web: WKWebView?
    private var closeButton: NSButton?
    private var escMonitor: Any?
    private var resignObserver: Any?
    private var timerGen = 0
    private var mirrors: [GameMirror] = []
    private var spanning = false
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

    /// Every display's area as one window. macOS moves a window whose top-left corner isn't on any display (Dec 18:
    /// the Mac on the left is shorter than the monitor, the union's corner was above it, and the whole window landed
    /// 1512 pt to the right), so the top is the leftmost display's top; a taller display loses its top strip.
    static func spanFrame(from screen: NSScreen) -> NSRect {
        let all = NSScreen.screens.reduce(screen.frame) { $0.union($1.frame) }
        let left = NSScreen.screens.filter { abs($0.frame.minX - all.minX) < 1 }.max { $0.frame.maxY < $1.frame.maxY }
        var f = all
        if let left { f.size.height = left.frame.maxY - all.minY }
        return f
    }

    static func drawnOn(_ frame: NSRect) -> NSScreen? {
        func area(_ s: NSScreen) -> CGFloat { let r = s.frame.intersection(frame); return r.isNull ? 0 : r.width * r.height }
        return NSScreen.screens.max { area($0) < area($1) }
    }

    /// A page that asks to span every display.
    static func wantsSpan(html: String?, file: URL?) -> Bool {
        let text = html ?? file.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        return text.range(of: #"name\s*=\s*["']ollie-span["']"#, options: .regularExpression) != nil
    }

    func open(html: String?, file: URL?, title: String, seconds: Double, span: Bool = false) {
        guard let screen = ScreenShow.targetScreen() else { return }
        let w = win ?? make()
        win = w
        stopMirrors()
        spanning = (span || Self.wantsSpan(html: html, file: file)) && NSScreen.screens.count > 1
        let frame = spanning ? Self.spanFrame(from: screen) : screen.frame
        w.setFrame(frame, display: false)
        // Each display's rect in page pixels (top-left origin), and the one to start on.
        func rect(_ full: NSRect) -> String {
            let f = full.intersection(frame)
            return "{x:\(Int(f.minX - frame.minX)),y:\(Int(frame.maxY - f.maxY)),w:\(Int(f.width)),h:\(Int(f.height))"
        }
        let shown = spanning ? NSScreen.screens : [screen]
        let list = shown.map { s in rect(s.frame) + ",main:\(s == NSScreen.screens.first),name:\(jsString(s.localizedName))}" }
        let ucc = web?.configuration.userContentController
        ucc?.removeAllUserScripts()
        ucc?.addUserScript(WKUserScript(source: Self.runtime + "ollie.screens=[\(list.joined(separator: ","))];ollie.home=\(rect(screen.frame))};",
                                        injectionTime: .atDocumentStart, forMainFrameOnly: true))
        layoutClose()
        self.title = title
        if let file {
            web?.loadFileURL(file, allowingReadAccessTo: file.deletingLastPathComponent())
        } else if let html {
            web?.loadHTMLString(ScreenShow.page(html), baseURL: Self.folder)
        }
        loaded = true
        Wow.entrance()
        reveal()
        timerGen += 1
        let g = timerGen
        if seconds > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
                guard let self, self.timerGen == g else { return }
                self.close()
            }
        }
        olog("game: \(title.isEmpty ? "untitled" : title), \(file?.path ?? "\(html?.count ?? 0) chars"), secs=\(seconds)" +
             (spanning ? ", across \(NSScreen.screens.count) displays" : ""))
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
        olog("game: on screen, has keyboard: \(w.isKeyWindow), frame \(w.frame)")
        startMirrors()
    }

    /// Displays the game window isn't drawn on get a live copy of their part of it.
    private func startMirrors() {
        stopMirrors()
        guard spanning, NSScreen.screensHaveSeparateSpaces, let w = win else { return }
        let frame = w.frame
        // The display macOS draws it on: the one with most of the window (`w.screen` said the Mac while it was drawn on
        // the bigger monitor, Dec 18).
        // macOS draws it on the display with most of it (only there, with "Displays have separate Spaces"). Checked
        // Dec 18 with the Mac (1512x982) left of a 1920x1080 monitor: drawn on the monitor, the Mac's part mirrored.
        let owner = Self.drawnOn(frame)
        let others = NSScreen.screens.filter { $0 != owner && !$0.frame.intersection(frame).isNull }
        guard !others.isEmpty else { return }
        let id = CGWindowID(w.windowNumber)
        mirrors = others.map { s in
            let part = s.frame.intersection(frame)
            return GameMirror(screen: s, area: part, source: CGRect(x: part.minX - frame.minX, y: frame.maxY - part.maxY,
                                                                    width: part.width, height: part.height), window: frame.size)
        }
        let ms = mirrors
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, err in
            guard let sc = content?.windows.first(where: { $0.windowID == id }) else {
                olog("game: couldn't capture the game window for the other display (\(err?.localizedDescription ?? "not listed"))")
                return
            }
            DispatchQueue.main.async { for m in ms where self.mirrors.contains(where: { $0 === m }) { m.start(sc) } }
        }
        olog("game: drawn on \(owner?.localizedName ?? "?"), mirrored to \(others.map(\.localizedName).joined(separator: ", "))")
    }

    private func stopMirrors() {
        for m in mirrors { m.stop() }
        mirrors = []
    }

    func close() {
        timerGen += 1
        stopWatching()
        guard let w = win, loaded else { return }
        loaded = false
        stopMirrors()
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
        stopMirrors()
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
        let x = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close the game")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .bold)) ?? NSImage()
        let b = NSButton(image: x, target: self, action: #selector(closeTapped))
        b.isBordered = false
        b.contentTintColor = .white
        b.wantsLayer = true
        b.layer?.backgroundColor = NSColor(white: 0, alpha: 0.7).cgColor
        b.layer?.borderColor = NSColor(white: 1, alpha: 0.16).cgColor
        b.layer?.borderWidth = 1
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
        // Below the menu bar / notch strip, top right of the display the window is really drawn on.
        let shown = Self.drawnOn(w.frame)
        let s = (shown?.frame ?? w.frame).intersection(w.frame)
        let top = (shown?.safeAreaInsets.top ?? 0) + 40
        closeButton?.frame = NSRect(x: s.maxX - w.frame.minX - 28 - 16, y: s.maxY - w.frame.minY - 28 - top, width: 28, height: 28)
    }

    @objc private func closeTapped() { close() }
}

/// Borderless windows can't take the keyboard unless they say so; unhandled keys shouldn't beep mid-game.
final class GameWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func noResponder(for eventSelector: Selector) {}
    /// Stay exactly where it's put: AppKit pulled a window spanning two displays onto one when it came forward
    /// (the Mac's part landed on the monitor, shifted).
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// Keys the page didn't handle would beep (or scroll); a game never wants either.
final class GameWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}


/// A JavaScript string literal.
private func jsString(_ s: String) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
    return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
}

/// One display's part of a game window that macOS draws on another display: a click-through panel over that display
/// whose layer shows ScreenCaptureKit frames of the game window, cropped to that display (`sourceRect`).
final class GameMirror: NSObject, SCStreamOutput, SCStreamDelegate {
    private let panel: NSPanel
    private let layer = CALayer()
    private let source: CGRect
    private let windowSize: CGSize
    private let scale: CGFloat
    private var window: SCWindow?
    private var cropped = true
    private var stream: SCStream?
    private let q = DispatchQueue(label: "ollie.game.mirror", qos: .userInteractive)
    private var frames = 0

    init(screen: NSScreen, area: NSRect, source: CGRect, window: CGSize) {
        self.source = source
        windowSize = window
        scale = screen.backingScaleFactor
        panel = NSPanel(contentRect: area, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.isReleasedWhenClosed = false
        let v = NSView(frame: NSRect(origin: .zero, size: area.size))
        v.wantsLayer = true
        layer.frame = v.bounds
        layer.contentsGravity = .resize
        v.layer?.addSublayer(layer)
        panel.contentView = v
        panel.setFrame(area, display: false)
    }

    func start(_ window: SCWindow) {
        self.window = window
        let cfg = SCStreamConfiguration()
        if cropped {
            cfg.sourceRect = source
            cfg.width = Int(source.width * scale)
            cfg.height = Int(source.height * scale)
            layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        } else {
            // The whole window at 1x, this display's part shown by the layer (ScreenCaptureKit refused the crop).
            cfg.width = Int(windowSize.width)
            cfg.height = Int(windowSize.height)
            layer.contentsRect = CGRect(x: source.minX / windowSize.width, y: source.minY / windowSize.height,
                                        width: source.width / windowSize.width, height: source.height / windowSize.height)
        }
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.showsCursor = false
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.queueDepth = 4
        if #available(macOS 14.0, *) { cfg.ignoreShadowsSingleWindow = true }
        let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: cfg, delegate: self)
        do {
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
        } catch {
            olog("game mirror: \(error.localizedDescription)")
            return
        }
        stream = s
        panel.orderFrontRegardless()
        let wasCropped = cropped
        s.startCapture { [weak self] err in
            guard let err else { olog("game mirror: capturing (\(wasCropped ? "cropped" : "whole window"))"); return }
            olog("game mirror: couldn't start \(wasCropped ? "cropped" : "whole window") (\(err.localizedDescription))")
            DispatchQueue.main.async {
                guard let self, wasCropped, self.stream === s, let w = self.window else { return }
                self.cropped = false
                self.start(w)
            }
        }
    }

    func stop() {
        stream?.stopCapture(completionHandler: nil)
        stream = nil
        window = nil
        panel.orderOut(nil)
    }

    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = atts.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb),
              let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = surface
        CATransaction.commit()
        frames += 1
        if frames == 1 { olog("game mirror: first frame \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb))") }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        olog("game mirror: stopped (\(error.localizedDescription))")
    }
}
