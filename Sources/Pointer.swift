// Pointer: answers placed right next to what the user is looking at. The agent POSTs JSON to /point with a short
// note (a summary, an answer) and marks (highlight / circle / underline / box / arrow) on words it names; Ollie finds
// those words on screen itself (ScreenCaptureKit + Vision text recognition), so the agent never needs coordinates.
// The note sits beside the window (or beside the one thing it's about), plain dark box, white text. It goes away
// when its time is up (reading time; hovering keeps it), on a click, Esc, or when the user switches apps. Scrolling
// fades the marks, since the page moved under them.

import AppKit
import SwiftUI
import ScreenCaptureKit
import Vision

/// One thing to mark. `find` is text as it appears on screen; or `rect` in global top-left screen points.
struct PointMarkSpec {
    var kind: String          // highlight, circle, underline, box, arrow
    var find: String?
    var rect: CGRect?
    var inWindow = false      // rect is relative to the window's top-left
    var label: String?
    var color: String?
    var all = false           // every place the text appears (up to 12), not only the first
}

struct PointSpec {
    var app = ""
    var title: String?
    var text: String?
    var items: [String] = []
    var marks: [PointMarkSpec] = []
    var seconds: Double?
    var at = ""               // window | mark | (empty: decide)

    static let kinds = ["highlight", "circle", "underline", "box", "arrow"]

    init(json o: [String: Any]) throws {
        func str(_ k: String) -> String? {
            guard let s = o[k] as? String else { return nil }
            let t = s.trimmed
            return t.isEmpty ? nil : t
        }
        app = str("app") ?? ""
        title = str("title")
        text = str("text") ?? str("note") ?? str("summary")
        items = ((o["items"] as? [Any]) ?? []).compactMap { ($0 as? String)?.trimmed }.filter { !$0.isEmpty }
        seconds = (o["seconds"] as? NSNumber)?.doubleValue
        at = (str("at") ?? "").lowercased()
        for m in (o["marks"] as? [[String: Any]]) ?? [] {
            var s = PointMarkSpec(kind: ((m["kind"] as? String) ?? (m["type"] as? String) ?? "").lowercased())
            s.find = ((m["find"] as? String) ?? (m["text"] as? String))?.trimmed
            if s.find?.isEmpty == true { s.find = nil }
            if let x = (m["x"] as? NSNumber)?.doubleValue, let y = (m["y"] as? NSNumber)?.doubleValue {
                let w = (m["w"] as? NSNumber)?.doubleValue ?? (m["width"] as? NSNumber)?.doubleValue ?? 0
                let h = (m["h"] as? NSNumber)?.doubleValue ?? (m["height"] as? NSNumber)?.doubleValue ?? 0
                s.rect = CGRect(x: x, y: y, width: w, height: h)
            }
            s.inWindow = (m["in"] as? String)?.lowercased() == "window"
            s.label = (m["label"] as? String)?.trimmed
            if s.label?.isEmpty == true { s.label = nil }
            s.color = m["color"] as? String
            s.all = (m["all"] as? Bool) ?? false
            if s.kind.isEmpty { s.kind = s.find != nil ? "highlight" : "box" }
            guard Self.kinds.contains(s.kind) else {
                throw TrackError("unknown mark kind \"\(s.kind)\"; use highlight, circle, underline, box or arrow")
            }
            guard s.find != nil || s.rect != nil else { throw TrackError("each mark needs find (text on screen) or x, y, w, h") }
            marks.append(s)
        }
        // Shorthand: "highlight": ["phrase", …], "circle": ["Reply"], …
        for k in Self.kinds {
            let list = (o[k] as? [Any]) ?? (o[k] as? String).map { [$0] } ?? []
            for case let f as String in list where !f.trimmed.isEmpty {
                marks.append(PointMarkSpec(kind: k, find: f.trimmed))
            }
        }
        if marks.count > 12 { marks = Array(marks.prefix(12)) }
        guard hasNote || !marks.isEmpty else { throw TrackError("send text (the note), items, or marks") }
    }

    var hasNote: Bool { title != nil || text != nil || !items.isEmpty }
    var words: Int { ([title, text].compactMap { $0 } + items).joined(separator: " ").split(separator: " ").count }

    /// Long enough to read it comfortably (about 3 words a second, plus a few seconds to find it).
    var autoSeconds: Double { hasNote ? min(90, max(7, 4 + Double(words) / 3)) : 8 }
}

/// One mark, ready to draw: rects in the overlay's coordinates (top-left of the screen it's on).
struct PlacedMark: Identifiable {
    let id = UUID()
    var kind: String
    var rects: [CGRect]
    var label: String?
    var color: Color
}

final class PointState: ObservableObject {
    @Published var out = false
    @Published var marksOut = false
}

final class Pointer {
    static let shared = Pointer()
    private var marksWin: NSWindow?
    private var notePanel: NSPanel?
    private var st = PointState()
    private var gen = 0
    private var monitors: [Any] = []
    private var appObserver: NSObjectProtocol?
    private var targetPID: pid_t = 0
    private var shownAt = Date.distantPast
    private let visQ = DispatchQueue(label: "ollie.point.ocr", qos: .userInteractive)

    // MARK: request (called off the main thread, from ScreenServer)

    func handle(_ spec: PointSpec) throws -> String {
        let t0 = Date()
        let needOCR = spec.marks.contains { $0.find != nil }
        if needOCR, !Tracker.hasPermission() {
            Tracker.askPermission()
            throw TrackError(Tracker.permissionError.replacingOccurrences(of: "error: ", with: ""))
        }
        let win = Self.window(spec.app)
        if !spec.app.isEmpty, win == nil, needOCR { throw TrackError("no open window for \"\(spec.app)\"") }

        // Find the words.
        var lines: [OCRLine] = []
        if needOCR, let win {
            Wow.look(pid: win.pid)
            lines = try ocr(win)
            olog("point ocr: \(lines.count) lines in \(win.owner) \(Int(win.frame.width))x\(Int(win.frame.height)): \(lines.prefix(6).map(\.text).joined(separator: " | ").prefix(200))")
        }

        var placed: [(spec: PointMarkSpec, rects: [CGRect])] = []
        var missing: [String] = []
        for m in spec.marks {
            if let f = m.find {
                let rs = Self.locate(f, in: lines, all: m.all)
                if rs.isEmpty { missing.append(f) } else { placed.append((m, rs)) }
            } else if var r = m.rect {
                if m.inWindow, let win { r = r.offsetBy(dx: win.frame.minX, dy: win.frame.minY) }
                placed.append((m, [r]))
            }
        }

        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        let secs = spec.seconds.map { max(0, $0) } ?? spec.autoSeconds
        let anyShown = spec.hasNote || !placed.isEmpty
        if anyShown {
            DispatchQueue.main.async { self.show(spec, placed: placed, window: win, seconds: secs) }
        }
        olog("point: \(win?.owner ?? "no window"), \(placed.count)/\(spec.marks.count) marks, note=\(spec.words)w, \(ms) ms")

        var out: [String] = []
        if spec.hasNote { out.append("note shown \(win.map { "by \($0.owner)" } ?? "on screen") for \(secs > 0 ? "\(Int(secs))s" : "until clicked")") }
        for (m, rs) in placed {
            out.append("\(m.kind)\(rs.count > 1 ? " ×\(rs.count)" : "") \(m.find.map { "\"\($0)\"" } ?? "at \(Int(rs[0].minX)),\(Int(rs[0].minY))")")
        }
        if !missing.isEmpty {
            out.append("not found on screen: " + missing.map { "\"\($0)\"" }.joined(separator: ", ") +
                       " (use a shorter exact phrase that's visible right now)")
        }
        if !anyShown { return "error: " + out.joined(separator: "; ") }
        return "ok: " + out.joined(separator: "; ")
    }

    // MARK: the window it's about

    struct Win {
        var id: CGWindowID
        var pid: pid_t
        var owner: String
        var frame: CGRect     // global, top-left origin
    }

    /// The named app's front window, else the frontmost app's, else the topmost normal window (never Ollie's).
    static func window(_ app: String) -> Win? {
        let me = ProcessInfo.processInfo.processIdentifier
        let norm = { (s: String) in s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let want = norm(app)
        let front = onMain { NSWorkspace.shared.frontmostApplication }
        let frontPID = front?.processIdentifier ?? 0
        let infos = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        var wins: [Win] = []
        for w in infos {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != me,
                  let owner = w[kCGWindowOwnerName as String] as? String,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let id = w[kCGWindowNumber as String] as? CGWindowID else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            guard r.width > 150, r.height > 120 else { continue }
            wins.append(Win(id: id, pid: pid, owner: owner, frame: r))
        }
        if !want.isEmpty {
            return wins.first { let o = norm($0.owner); return o == want || o.contains(want) || (want.count >= 4 && want.contains(o)) }
        }
        return wins.first { $0.pid == frontPID } ?? wins.first
    }

    // MARK: reading the screen (Vision)

    struct OCRLine {
        var text: String
        var obs: VNRecognizedText
        var frame: CGRect     // window frame at capture time (global top-left)
    }

    func ocr(_ win: Win) throws -> [OCRLine] {
        // What the user actually sees in the window's area (so full-screen apps and anything on top count too),
        // without Ollie's own windows.
        let content = try Tracker.content()
        let center = CGPoint(x: win.frame.midX, y: win.frame.midY)
        guard let d = content.displays.first(where: { $0.frame.contains(center) }) ?? content.displays.first else {
            throw TrackError("no display found")
        }
        let area = win.frame.intersection(d.frame)
        guard !area.isNull, area.width > 20, area.height > 20 else { throw TrackError("that window is off screen") }
        let me = ProcessInfo.processInfo.processIdentifier
        let filter = SCContentFilter(display: d, excludingApplications: content.applications.filter { $0.processID == me },
                                     exceptingWindows: [])
        let screen = Tracker.screen(for: area)   // hops to the main queue itself
        let scale = onMain { screen?.backingScaleFactor ?? 2 }
        let k = min(scale, 3200 / max(area.width, area.height, 1))
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = area.offsetBy(dx: -d.frame.minX, dy: -d.frame.minY)
        cfg.width = max(64, Int(area.width * k))
        cfg.height = max(64, Int(area.height * k))
        cfg.showsCursor = false
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        let sem = DispatchSemaphore(value: 0)
        var img: CGImage?, err: Error?
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) { i, e in
            img = i; err = e; sem.signal()
        }
        if sem.wait(timeout: .now() + 4) == .timedOut { throw TrackError("screenshot timed out") }
        if let err { throw TrackError("screenshot failed: \(err.localizedDescription)") }
        guard let img else { throw TrackError("screenshot failed") }

        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        var out: [OCRLine] = []
        try visQ.sync {
            try VNImageRequestHandler(cgImage: img, orientation: .up, options: [:]).perform([req])
            for o in req.results ?? [] {
                guard let c = o.topCandidates(1).first else { continue }
                out.append(OCRLine(text: c.string, obs: c, frame: area))
            }
        }
        return out
    }

    /// Where `phrase` is on screen: one rect per line it covers (global top-left points). Tolerates case, punctuation,
    /// spacing and line breaks; for a long phrase with an OCR slip, falls back to its first (or last) six words.
    static func locate(_ phrase: String, in lines: [OCRLine], all: Bool) -> [CGRect] {
        // One searchable key over every line: lowercase letters/digits, any other run = one space.
        var key: [Character] = []
        var map: [(line: Int, idx: String.Index)?] = []
        for (i, l) in lines.enumerated() {
            if !key.isEmpty, key.last != " " { key.append(" "); map.append(nil) }
            var idx = l.text.startIndex
            while idx < l.text.endIndex {
                let ch = l.text[idx]
                if ch.isLetter || ch.isNumber {
                    for lc in String(ch).lowercased() { key.append(lc); map.append((i, idx)) }
                } else if key.last != " " {
                    key.append(" "); map.append(nil)
                }
                idx = l.text.index(after: idx)
            }
        }
        func keyOf(_ s: String) -> [Character] {
            var k: [Character] = []
            for ch in s {
                if ch.isLetter || ch.isNumber { k.append(contentsOf: String(ch).lowercased()) }
                else if k.last != " " { k.append(" ") }
            }
            while k.first == " " { k.removeFirst() }
            while k.last == " " { k.removeLast() }
            return k
        }
        func find(_ p: [Character], from start: Int) -> Int? {
            guard !p.isEmpty, p.count <= key.count else { return nil }
            var i = start
            while i <= key.count - p.count {
                // Word start only, so "art" doesn't match inside "start".
                if key[i] == p[0], i == 0 || key[i - 1] == " ", Array(key[i..<(i + p.count)]) == p { return i }
                i += 1
            }
            return nil
        }
        let p = keyOf(phrase)
        guard !p.isEmpty else { return [] }
        var spans: [Range<Int>] = []
        var from = 0
        while let a = find(p, from: from) {
            spans.append(a..<(a + p.count))
            if !all || spans.count >= 12 { break }
            from = a + p.count
        }
        if spans.isEmpty {
            let w = p.split(separator: " ")
            if w.count >= 8 {
                let head = Array(w.prefix(6).joined(separator: " "))
                let tail = Array(w.suffix(6).joined(separator: " "))
                if let a = find(head, from: 0) {
                    spans = [a..<min(key.count, a + p.count)]
                } else if let b = find(tail, from: 0) {
                    spans = [max(0, b + tail.count - p.count)..<(b + tail.count)]
                }
            }
        }
        var rects: [CGRect] = []
        for s in spans {
            // Per line: the first and last original character inside the span.
            var byLine: [Int: (String.Index, String.Index)] = [:]
            var order: [Int] = []
            for j in s {
                guard let m = map[j] else { continue }
                if let cur = byLine[m.line] { byLine[m.line] = (min(cur.0, m.idx), max(cur.1, m.idx)) }
                else { byLine[m.line] = (m.idx, m.idx); order.append(m.line) }
            }
            for li in order {
                guard let (a, b) = byLine[li] else { continue }
                let l = lines[li]
                let range = a..<l.text.index(after: b)
                guard let bb = (try? l.obs.boundingBox(for: range))?.boundingBox else { continue }
                let f = l.frame
                rects.append(CGRect(x: f.minX + bb.minX * f.width, y: f.minY + (1 - bb.maxY) * f.height,
                                    width: bb.width * f.width, height: bb.height * f.height))
            }
        }
        return rects
    }

    // MARK: showing it (main thread)

    private func show(_ spec: PointSpec, placed: [(spec: PointMarkSpec, rects: [CGRect])], window: Win?, seconds: Double) {
        gen += 1
        let g = gen
        removeMonitors()
        let st = PointState()
        self.st = st
        targetPID = window?.pid ?? 0
        shownAt = Date()
        let ph = NSScreen.screens.first?.frame.height ?? 0
        let anchor = placed.first?.rects.first ?? window?.frame
        let screen = anchor.flatMap { r in NSScreen.screens.first { s in
            let f = s.frame
            return CGRect(x: f.minX, y: ph - f.maxY, width: f.width, height: f.height).contains(CGPoint(x: r.midX, y: r.midY))
        } } ?? ScreenShow.targetScreen() ?? NSScreen.main
        guard let screen else { return }
        let sf = screen.frame
        let top = CGPoint(x: sf.minX, y: ph - sf.maxY)   // this screen's top-left, global top-left coordinates

        if let r = placed.first?.rects.first { Wow.fly(to: CGPoint(x: r.midX, y: r.midY)) }   // the light goes to what it's about

        // Marks: full-screen, click-through.
        if placed.isEmpty {
            marksWin?.orderOut(nil)
            marksWin?.contentView = nil
        } else {
            let marks = placed.map { m in
                PlacedMark(kind: m.spec.kind, rects: m.rects.map { $0.offsetBy(dx: -top.x, dy: -top.y) },
                           label: m.spec.label, color: Self.color(m.spec.color, kind: m.spec.kind))
            }
            let w = marksWin ?? makeMarksWindow()
            marksWin = w
            w.setFrame(sf, display: false)
            let host = NSHostingView(rootView: PointMarksView(marks: marks, st: st))
            host.sizingOptions = []
            host.frame = NSRect(origin: .zero, size: sf.size)
            host.autoresizingMask = [.width, .height]
            w.contentView = host
            w.orderFrontRegardless()
        }

        // Note: a small clickable panel beside the window, or beside the one thing it's about.
        if spec.hasNote {
            let vf = screen.visibleFrame
            let gvf = CGRect(x: vf.minX, y: ph - vf.maxY, width: vf.width, height: vf.height)
            var width = PointNoteView.width
            if let w = window?.frame {   // narrower (down to 220) if that lets it sit beside the window instead of on it
                let side = max(gvf.maxX - w.maxX, w.minX - gvf.minX) - 24
                if side < width, side >= 220 { width = side }
            }
            let host = FirstMouseHost(rootView: AnyView(PointNoteView(title: spec.title, text: spec.text, items: spec.items, width: width, st: st)))
            let size = host.fittingSize
            host.sizingOptions = []
            host.frame = NSRect(origin: .zero, size: size)
            let p = notePanel ?? makeNotePanel()
            notePanel = p
            p.contentView = host
            let pad = PointNoteView.pad
            let box = CGSize(width: size.width - pad * 2, height: size.height - pad * 2)
            let nearMark = spec.at == "mark" || (spec.at != "window" && placed.count == 1 && placed[0].rects.count == 1 && spec.words <= 25)
            let avoid = placed.flatMap { m in m.rects.map { $0.insetBy(dx: -10, dy: -8) } }
            var o = Self.place(box, near: nearMark ? placed.first?.rects.first : nil, window: window?.frame, in: gvf, avoid: avoid)
            o.x -= pad; o.y -= pad
            // global top-left → AppKit bottom-left
            p.setFrame(NSRect(x: o.x, y: ph - o.y - size.height, width: size.width, height: size.height), display: true)
            Wow.arrive(p, room: .all(pad), radius: 14) { p.orderFrontRegardless() }
        } else {
            notePanel?.orderOut(nil)
            notePanel?.contentView = nil
        }

        addMonitors(g)
        if seconds > 0 { scheduleClose(g, after: seconds) }
    }

    /// Top-left of the note's box (global top-left points): beside `mark` if given, else beside the window (right, then
    /// left), else inside the window in the first corner that doesn't cover a mark, else the screen's top-right.
    static func place(_ box: CGSize, near mark: CGRect?, window: CGRect?, in v: CGRect, avoid: [CGRect] = []) -> CGPoint {
        let gap: CGFloat = 12
        func clamp(_ p: CGPoint) -> CGPoint {
            CGPoint(x: min(max(p.x, v.minX + 8), v.maxX - box.width - 8),
                    y: min(max(p.y, v.minY + 8), v.maxY - box.height - 8))
        }
        func fits(_ p: CGPoint) -> Bool { v.insetBy(dx: 4, dy: 4).contains(CGRect(origin: p, size: box)) }
        func clear(_ p: CGPoint) -> Bool { !avoid.contains { $0.intersects(CGRect(origin: p, size: box)) } }
        var spots: [CGPoint] = []
        if let r = mark {
            spots = [CGPoint(x: r.maxX + gap + 6, y: r.midY - 22), CGPoint(x: r.minX - gap - 6 - box.width, y: r.midY - 22),
                     CGPoint(x: r.minX, y: r.maxY + gap), CGPoint(x: r.minX, y: r.minY - gap - box.height)]
        } else if let w = window {
            let y = max(w.minY + 56, v.minY + 8)
            let a = w.intersection(v).isNull ? v : w.intersection(v)
            spots = [CGPoint(x: w.maxX + gap, y: y), CGPoint(x: w.minX - gap - box.width, y: y),
                     CGPoint(x: a.maxX - box.width - 20, y: y + 24), CGPoint(x: a.maxX - box.width - 20, y: a.maxY - box.height - 20),
                     CGPoint(x: a.minX + 20, y: a.maxY - box.height - 20), CGPoint(x: a.minX + 20, y: y + 24)]
        } else {
            spots = [CGPoint(x: v.maxX - box.width - 24, y: v.minY + 24), CGPoint(x: v.maxX - box.width - 24, y: v.maxY - box.height - 24)]
        }
        return spots.first { fits($0) && clear($0) } ?? spots.first(where: fits) ?? clamp(spots[0])
    }

    static func color(_ name: String?, kind: String) -> Color {
        switch (name ?? "").lowercased() {
        case "yellow": return Color(red: 1, green: 0.84, blue: 0.04)
        case "red": return Color(red: 1, green: 0.27, blue: 0.23)
        case "blue": return Color(red: 0.04, green: 0.52, blue: 1)
        case "green": return Color(red: 0.2, green: 0.78, blue: 0.35)
        case "orange": return Color(red: 1, green: 0.62, blue: 0.04)
        case "purple": return Color(red: 0.69, green: 0.32, blue: 0.87)
        case "white": return .white
        case "black": return .black
        case let h where h.hasPrefix("#") && h.count == 7:
            let v = Int(h.dropFirst(), radix: 16) ?? 0
            return Color(red: Double((v >> 16) & 255) / 255, green: Double((v >> 8) & 255) / 255, blue: Double(v & 255) / 255)
        default:
            return kind == "highlight" ? Color(red: 1, green: 0.84, blue: 0.04) : Color(red: 1, green: 0.27, blue: 0.23)
        }
    }

    // MARK: going away

    private func scheduleClose(_ g: Int, after s: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + s) { [weak self] in
            guard let self, self.gen == g else { return }
            // Still reading it (mouse on the note)? Keep it a little longer.
            if let p = self.notePanel, p.isVisible, NSMouseInRect(NSEvent.mouseLocation, p.frame, false) {
                self.scheduleClose(g, after: 2)
                return
            }
            self.clear()
        }
    }

    private func addMonitors(_ g: Int) {
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in
            if e.keyCode == 53 { self?.clear() }   // Esc
        }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] e in
            guard let self, self.gen == g, abs(e.scrollingDeltaY) + abs(e.scrollingDeltaX) > 2,
                  Date().timeIntervalSince(self.shownAt) > 0.4 else { return }
            self.st.marksOut = true            // the page moved; the marks would point at the wrong thing
        }) { monitors.append(m) }
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] n in
            guard let self, self.gen == g, self.targetPID != 0,
                  let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != self.targetPID,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                  Date().timeIntervalSince(self.shownAt) > 1 else { return }
            self.clear()                       // the user moved on to another app
        }
    }

    private func removeMonitors() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors = []
        if let o = appObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        appObserver = nil
    }

    var isShowing: Bool { (notePanel?.isVisible ?? false) || (marksWin?.isVisible ?? false) }

    func clear() {
        guard isShowing else { return }
        gen += 1
        let g = gen
        removeMonitors()
        if let p = notePanel { Wow.leave(p, room: .all(PointNoteView.pad)) { [weak self] in if self?.gen == g { p.orderOut(nil) } } }
        st.out = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.gen == g else { return }
            self.notePanel?.orderOut(nil)
            self.notePanel?.contentView = nil
            self.marksWin?.orderOut(nil)
            self.marksWin?.contentView = nil
        }
    }

    private func makeMarksWindow() -> NSWindow {
        let w = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        w.title = "Ollie Marks"
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.level = .screenSaver
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return w
    }

    private func makeNotePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.title = "Ollie Note"
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .screenSaver
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return p
    }
}

// MARK: - Views (plain: dark box, white text; marks in one flat color)

struct PointNoteView: View {
    let title: String?
    let text: String?
    let items: [String]
    var width: CGFloat = PointNoteView.width
    @ObservedObject var st: PointState
    @State private var on = Wow.on   // Wow Factor brings the note in itself (`Wow.arrive`)
    static let width: CGFloat = 300
    static let pad: CGFloat = 16      // room around the box for its shadow

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let t = title {
                Text(t).font(Ink.font(14, .semibold)).foregroundStyle(Ink.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let t = text {
                Text(t).font(Ink.font(13.5)).foregroundStyle(Ink.text).lineSpacing(2.5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(items.prefix(8).enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Circle().fill(.white.opacity(0.4)).frame(width: 4, height: 4).offset(y: -3)
                    Text(item).foregroundStyle(Ink.text).fixedSize(horizontal: false, vertical: true)
                }
                .font(Ink.font(13.5))
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .frame(width: width, alignment: .leading)
        .background {
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            shape.fill(Ink.card).overlay(shape.strokeBorder(Ink.line, lineWidth: 1))
                .shadow(color: .black.opacity(0.32), radius: 10, y: 4)     // stays inside `pad`
        }
        .opacity(on && !st.out ? 1 : 0)
        .offset(y: on ? 0 : 4)
        .animation(.easeOut(duration: 0.18), value: on)
        .animation(.easeIn(duration: 0.2), value: st.out)
        .padding(Self.pad)
        .contentShape(Rectangle())
        .onTapGesture { Pointer.shared.clear() }
        .environment(\.colorScheme, .dark)
        .onAppear { on = true }
    }
}

struct PointMarksView: View {
    let marks: [PlacedMark]
    @ObservedObject var st: PointState
    @State private var on = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(marks) { m in
                ForEach(Array(m.rects.enumerated()), id: \.offset) { i, r in
                    shape(m, r, delay: Double(i) * 0.05)
                }
                if let l = m.label, let r = m.rects.first { label(l, for: m.kind == "arrow" ? arrowStart(r) : nil, r) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .opacity(st.out || st.marksOut ? 0 : 1)
        .animation(.easeOut(duration: 0.2), value: st.out || st.marksOut)
        .allowsHitTesting(false)
        .onAppear { withAnimation(.easeOut(duration: 0.35)) { on = true } }
    }

    @ViewBuilder private func shape(_ m: PlacedMark, _ r: CGRect, delay: Double) -> some View {
        switch m.kind {
        case "highlight":
            let p = r.insetBy(dx: -2, dy: -1.5)
            RoundedRectangle(cornerRadius: 3).fill(m.color.opacity(0.38))
                .frame(width: p.width, height: p.height)
                .scaleEffect(x: on ? 1 : 0.001, anchor: .leading)
                .position(x: p.midX, y: p.midY)
        case "underline":
            Capsule().fill(m.color)
                .frame(width: r.width + 2, height: 2.5)
                .scaleEffect(x: on ? 1 : 0.001, anchor: .leading)
                .position(x: r.midX, y: r.maxY + 2.5)
        case "circle":
            let p = r.insetBy(dx: -max(10, r.height * 0.4), dy: -max(7, r.height * 0.35))
            Ellipse().trim(from: 0, to: on ? 1 : 0)
                .stroke(m.color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .frame(width: p.width, height: p.height)
                .position(x: p.midX, y: p.midY)
        case "box":
            let p = r.insetBy(dx: -4, dy: -4)
            RoundedRectangle(cornerRadius: 5).trim(from: 0, to: on ? 1 : 0)
                .stroke(m.color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .frame(width: p.width, height: p.height)
                .position(x: p.midX, y: p.midY)
        default: // arrow
            ArrowShape(from: arrowStart(r), to: arrowEnd(r)).trim(from: 0, to: on ? 1 : 0)
                .stroke(m.color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
        }
    }

    /// Arrows come in from the upper left (or upper right near the left edge) and stop just short of the thing.
    private func fromLeft(_ r: CGRect) -> Bool { r.minX > 100 }
    private func arrowEnd(_ r: CGRect) -> CGPoint {
        fromLeft(r) ? CGPoint(x: r.minX - 6, y: r.midY) : CGPoint(x: r.maxX + 6, y: r.midY)
    }
    private func arrowStart(_ r: CGRect) -> CGPoint {
        let e = arrowEnd(r)
        return CGPoint(x: e.x + (fromLeft(r) ? -72 : 72), y: e.y - (r.midY > 70 ? 44 : -44))
    }

    /// A small dark tag with the words, just above the mark (below it near the top of the screen).
    private func label(_ text: String, for point: CGPoint?, _ r: CGRect) -> some View {
        let above = (point?.y ?? r.minY) > 34
        let at = point ?? CGPoint(x: r.minX - 2, y: above ? r.minY - 6 : r.maxY + 6)
        return Color.clear.frame(width: 1, height: 1)
            .overlay(alignment: above ? .bottomLeading : .topLeading) {
                Text(text)
                    .font(Ink.font(12.5, .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(Capsule().fill(Ink.card).overlay(Capsule().strokeBorder(Ink.line, lineWidth: 1)))
                    .fixedSize()
                    .offset(x: point == nil ? 0 : -20, y: point == nil ? 0 : (above ? -4 : 4))
            }
            .position(at)
            .opacity(on ? 1 : 0)
    }
}

struct ArrowShape: Shape {
    var from: CGPoint
    var to: CGPoint
    func path(in _: CGRect) -> Path {
        var p = Path()
        p.move(to: from)
        p.addLine(to: to)
        let a = atan2(to.y - from.y, to.x - from.x)
        for s in [-1.0, 1.0] {
            let b = a + .pi - s * 0.5
            p.move(to: to)
            p.addLine(to: CGPoint(x: to.x + 11 * cos(b), y: to.y + 11 * sin(b)))
        }
        return p
    }
}
