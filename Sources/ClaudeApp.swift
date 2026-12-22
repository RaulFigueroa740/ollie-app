import AppKit
import ApplicationServices

// MARK: - Claude app driver (Accessibility) + Claude Code transcript watcher
//
// Claude mode drives the Claude desktop app's Code tab directly over Accessibility, with no model
// in the loop: the sidebar lists projects ("New session in <folder>") with their recent sessions
// (links) under them, and the main pane has the "Prompt" text area and the "Send" button.
// What Claude says comes from its transcript on disk (~/.claude/projects/*/<session>.jsonl),
// which records every turn's end (stop_reason end_turn) and every AskUserQuestion.

/// One element of the Claude window, read once, in document order.
struct AXNode {
    let el: AXUIElement
    let role: String
    let name: String
    let value: String
    let depth: Int
    let enabled: Bool
}

struct ClaudeProject {
    var name: String          // sidebar heading ("Crypto Bot HQ", "ollie")
    var folder: String        // from "New session in <folder>"
    var newSession: AXUIElement
    var heading: AXUIElement?
    /// Listed chats, most recent first. `status` is what the sidebar says after the title ("Running",
    /// "Unread response", "Needs input"…), "" when idle.
    var sessions: [(title: String, el: AXUIElement, status: String)] = []
}

enum ClaudeApp {
    static let bundleID = "com.anthropic.claudefordesktop"

    static var running: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
    }

    /// Open Claude (or bring it forward). Calls back on main once its sidebar can be read.
    /// `activate: false` leaves it where it is (it's driven over Accessibility, which works in the background):
    /// Claude usually sits full screen on its own desktop, so bringing it forward swipes the user over there.
    static func open(activate: Bool = true, _ done: @escaping (Bool) -> Void) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { done(false); return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = activate
        // Claude running with no usable window (closed by "close everything", minimized, hidden) can't be read,
        // and `open -g` doesn't make Electron build a new one. Then: unhide/unminimize (still background), and if
        // that isn't enough after a few seconds, reopen it for real (that makes a window), then hand the keyboard
        // back to whatever app was in front. Failing to send was worse than a brief swipe.
        //
        // Dec 17-18 audit: "Couldn't get it to Claude. The Claude app won't open" (25-49 s tasks, 5 times). Claude had a
        // window whose page Electron hadn't built an accessibility tree for (15 nodes: "Window:Claude, Group:Claude").
        // Widening it and toggling AX didn't help, and the reopen gave the keyboard back after 1.2 s, before the page
        // was up. The brain's own `open -a Claude` (front, and left there) made it readable within 3 s each time. So
        // now: still unreadable 4 s after the repair (or no window at all), Claude comes forward and stays until it can
        // be read; then whatever was in front gets the keyboard back.
        func ready(escalated: Bool) {
            let start = Date()
            let screen = primaryScreen()
            var unhid = false
            var repaired: Date?
            var forced = escalated
            var front: NSRunningApplication?
            var noted = false
            func giveBack() {
                guard let f = front, f.bundleIdentifier != bundleID, f.processIdentifier != getpid() else { return }
                front = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { f.activate() }
            }
            func check() {
                DispatchQueue.global(qos: .userInitiated).async {
                    let ok = sidebarReady()
                    if !ok && !unhid { unhid = true; wakeWindows() }
                    let hasWindow = ok || usableWindowCount() > 0
                    // A window that's there but can't be read (it came back too narrow after being closed, so the
                    // sidebar with the Code switcher folded away, or its accessibility tree went stale): widen it,
                    // open the sidebar and refresh accessibility, all in the background.
                    if !ok && hasWindow && repaired == nil && Date().timeIntervalSince(start) > 1.0 {
                        repaired = Date()
                        olog("claude app: window there but unreadable (\(windowReport())); repairing it")
                        repairWindows(screen: screen)
                    }
                    DispatchQueue.main.async {
                        let waited = Date().timeIntervalSince(start)
                        if ok {
                            if forced || repaired != nil {
                                olog("claude app: readable after \(forced ? "bringing it forward" : "repairing") (\(String(format: "%.1f", waited)) s)")
                            }
                            giveBack()
                            done(true)
                        } else if !forced && ((!hasWindow && waited > 3.5)
                                              || (repaired.map { Date().timeIntervalSince($0) > 4 } ?? false)) {
                            forced = true
                            olog("claude app: can't read it in the background (\(windowReport())); bringing it forward")
                            front = NSWorkspace.shared.frontmostApplication
                            let c = NSWorkspace.OpenConfiguration()
                            c.activates = true
                            NSWorkspace.shared.openApplication(at: url, configuration: c) { _, _ in
                                DispatchQueue.main.async { check() }
                            }
                        } else if waited > 24 {
                            olog("claude app: still can't read it (\(windowReport())); sees: \(describeWindows())")
                            giveBack()
                            done(false)
                        } else {
                            if !noted && waited > 2 { noted = true; olog("claude app: not readable yet (\(windowReport()))") }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: check)
                        }
                    }
                }
            }
            check()
        }
        if !activate, running != nil { DispatchQueue.main.async { ready(escalated: false) }; return }
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in
            DispatchQueue.main.async { ready(escalated: activate) }
        }
    }

    /// Unhide Claude and unminimize its windows, without bringing it forward.
    private static func wakeWindows() {
        if running?.isHidden == true { _ = running?.unhide() }
        guard let app = appElement(), let ws = attr(app, kAXWindowsAttribute) as? [AXUIElement] else { return }
        for w in ws where (attr(w, kAXMinimizedAttribute) as? Bool) == true {
            AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
    }

    /// For the log: what Claude's windows look like when it can't be read.
    private static func windowReport() -> String {
        guard let r = running else { return "not running" }
        guard let app = appElement() else { return "no AX" }
        let ws = attr(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        let list = ws.map { w -> String in
            let t = (attr(w, kAXTitleAttribute) as? String) ?? ""
            let m = (attr(w, kAXMinimizedAttribute) as? Bool) == true ? " minimized" : ""
            let f = (attr(w, "AXFullScreen") as? Bool) == true ? " full screen" : ""
            let sz = size(of: w).map { " \(Int($0.width))x\(Int($0.height))" } ?? ""
            return "\"\(t.prefix(30))\"\(sz)\(m)\(f)"
        }
        return "hidden \(r.isHidden), \(ws.count) window(s) \(list.joined(separator: ", "))"
    }

    /// For the log: the first few named things in each window, so an unreadable window says what it shows.
    private static func describeWindows() -> String {
        guard let app = appElement() else { return "no AX" }
        return windows(app).map { w -> String in
            let nodes = walkTree(w, maxNodes: 300)
            let named = nodes.filter { !$0.name.isEmpty }.prefix(12).map { "\($0.role.replacingOccurrences(of: "AX", with: "")):\($0.name.prefix(24))" }
            return "[\(nodes.count) nodes: \(named.joined(separator: ", "))]"
        }.joined(separator: " ")
    }

    private static func windows(_ app: AXUIElement) -> [AXUIElement] {
        attr(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    }

    private static func size(of w: AXUIElement) -> CGSize? {
        guard let v = attr(w, kAXSizeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }

    /// Windows that could be Claude's main one: not minimized, and not the thin strip it keeps when full screen.
    private static func usableWindowCount() -> Int {
        guard let app = appElement() else { return 0 }
        return windows(app).filter { w in
            (attr(w, kAXMinimizedAttribute) as? Bool) != true && (size(of: w)?.height ?? 0) > 200
        }.count
    }

    /// The primary screen's height and usable area (read on main; AX wants top-left coordinates).
    private static func primaryScreen() -> (height: CGFloat, visible: CGRect)? {
        guard let s = NSScreen.screens.first else { return nil }
        return (s.frame.height, s.visibleFrame)
    }

    /// Make an open-but-unreadable Claude window readable again, without bringing Claude forward:
    /// turn Electron's accessibility off and on (rebuilds the tree for a window made after it was enabled),
    /// widen a too-narrow window to the screen (a narrow window folds the sidebar away), and open the
    /// sidebar if it's closed.
    private static func repairWindows(screen: (height: CGFloat, visible: CGRect)?) {
        guard let pid = running?.processIdentifier else { return }
        let raw = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(raw, 1.5)
        AXUIElementSetAttributeValue(raw, "AXManualAccessibility" as CFString, kCFBooleanFalse)
        Thread.sleep(forTimeInterval: 0.2)
        AXUIElementSetAttributeValue(raw, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        Thread.sleep(forTimeInterval: 0.6)
        guard let app = appElement() else { return }
        for w in windows(app) {
            if (attr(w, kAXMinimizedAttribute) as? Bool) == true { continue }
            guard let sz = size(of: w), sz.height > 200 else { continue }
            let full = (attr(w, "AXFullScreen") as? Bool) == true
            if !full, sz.width < 1100, let screen {
                let vf = screen.visible
                var pos = CGPoint(x: vf.minX, y: screen.height - vf.maxY)
                var newSize = CGSize(width: vf.width, height: vf.height)
                if let pv = AXValueCreate(.cgPoint, &pos) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv) }
                if let sv = AXValueCreate(.cgSize, &newSize) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv) }
                olog("claude app: widened its window from \(Int(sz.width))x\(Int(sz.height))")
                Thread.sleep(forTimeInterval: 0.6)
            }
            let nodes = walkTree(w, maxNodes: 1500)
            if !hasSwitcher(nodes), !nodes.contains(where: { $0.role == "AXGroup" && $0.name == "Sidebar" }),
               let b = nodes.first(where: { $0.role == "AXButton" && $0.name.lowercased().contains("sidebar") }) {
                olog("claude app: pressed \"\(b.name)\"")
                _ = press(b.el)
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
    }

    static func activate() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg)
    }

    // MARK: reading the window

    private static func appElement() -> AXUIElement? {
        guard let pid = running?.processIdentifier else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.5)
        // Electron only builds its accessibility tree for clients that ask for it.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return app
    }

    private static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    /// Claude's main window: the main one, else the focused one, else the first standard one.
    /// (Claude also has a thin, untitled strip window when full screen; that one is never it.)
    private static func window(_ app: AXUIElement) -> AXUIElement? {
        if let p = preferred, windows(app).contains(where: { CFEqual($0, p) }) { return p }
        if let w = attr(app, kAXMainWindowAttribute) { return (w as! AXUIElement) }
        if let w = attr(app, kAXFocusedWindowAttribute) { return (w as! AXUIElement) }
        if let ws = attr(app, kAXWindowsAttribute) as? [AXUIElement] {
            return ws.first { (attr($0, kAXSubroleAttribute) as? String) == "AXStandardWindow" } ?? ws.first
        }
        return nil
    }

    /// The window last seen holding the Chat/Cowork/Code switcher (main/focused can point elsewhere after
    /// Claude's window was closed and remade). Read from background queues, so it's behind a lock.
    private static let preferredLock = NSLock()
    private static var _preferred: AXUIElement?
    private static var preferred: AXUIElement? {
        get { preferredLock.lock(); defer { preferredLock.unlock() }; return _preferred }
        set { preferredLock.lock(); _preferred = newValue; preferredLock.unlock() }
    }

    private static let keys = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
                               kAXChildrenAttribute, kAXEnabledAttribute] as CFArray

    /// The whole window, flattened in document order (one IPC round trip per element).
    static func snapshot(maxNodes: Int = 6000) -> [AXNode] {
        guard let app = appElement(), let win = window(app) else { return [] }
        return walkTree(win, maxNodes: maxNodes)
    }

    /// One window's elements, flattened in document order. `until` stops the walk at the first match.
    private static func walkTree(_ win: AXUIElement, maxNodes: Int, until: ((AXNode) -> Bool)? = nil) -> [AXNode] {
        var out: [AXNode] = []
        var found = false
        out.reserveCapacity(1024)
        func str(_ v: AnyObject?) -> String {
            guard let v else { return "" }
            if CFGetTypeID(v) == CFStringGetTypeID() { return (v as! String) }
            if CFGetTypeID(v) == CFNumberGetTypeID() { return "\(v)" }
            return ""
        }
        func walk(_ el: AXUIElement, _ depth: Int) {
            guard !found, out.count < maxNodes, depth < 80 else { return }
            var vals: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(el, keys, [], &vals) == .success,
                  let a = vals as? [AnyObject], a.count == 6 else { return }
            let role = str(a[0])
            let name = [str(a[1]), str(a[2])].first { !$0.isEmpty } ?? ""
            let enabled = (a[5] as? Bool) ?? true
            let node = AXNode(el: el, role: role, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                              value: str(a[3]), depth: depth, enabled: enabled)
            out.append(node)
            if let until, until(node) { found = true; return }
            if let kids = a[4] as? [AXUIElement] { for k in kids { walk(k, depth + 1) } }
        }
        walk(win, 0)
        return out
    }

    /// The nodes inside the first group named `name` ("Sidebar", "Primary pane").
    static func region(_ nodes: [AXNode], _ name: String) -> ArraySlice<AXNode> {
        guard let i = nodes.firstIndex(where: { $0.role == "AXGroup" && $0.name == name }) else { return [] }
        let d = nodes[i].depth
        var j = i + 1
        while j < nodes.count, nodes[j].depth > d { j += 1 }
        return nodes[(i + 1)..<j]
    }

    static func press(_ el: AXUIElement) -> Bool {
        AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
    }

    private static func isSwitcher(_ n: AXNode) -> Bool {
        (n.role == "AXRadioButton" || n.role == "AXTab") && n.name == "Code"
    }
    private static func hasSwitcher(_ nodes: [AXNode]) -> Bool { nodes.contains(where: isSwitcher) }

    /// Claude can be driven once its Code switcher can be read: in the usual window, else in any of its windows
    /// (then that one is remembered as the window to use).
    private static func sidebarReady() -> Bool {
        guard let app = appElement() else { return false }
        let main = window(app)
        if let main, hasSwitcher(walkTree(main, maxNodes: 2000, until: isSwitcher)) { return true }
        for w in windows(app) where main.map({ !CFEqual($0, w) }) ?? true {
            if hasSwitcher(walkTree(w, maxNodes: 2000, until: isSwitcher)) { preferred = w; return true }
        }
        return false
    }

    /// Switch the app to its Code tab (projects + sessions live there).
    static func ensureCodeTab() {
        let n = snapshot(maxNodes: 2000)
        guard let code = n.first(where: isSwitcher) else { return }
        if code.value != "1" { _ = press(code.el); Thread.sleep(forTimeInterval: 0.6) }
    }

    /// Status words the sidebar appends to names ("fern Unread response", "… Running").
    static func clean(_ s: String) -> String {
        var t = s
        let suffixes = [" Unread response", " Running", " Needs input", " Needs your input", " Waiting for input",
                        " Needs permission", " Waiting", " Failed", " Error", " Archived"]
        var changed = true
        while changed {
            changed = false
            for suf in suffixes where t.hasSuffix(suf) { t = String(t.dropLast(suf.count)); changed = true }
        }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// Projects in the Code tab's sidebar, each with its listed sessions (most recent first).
    static func projects() -> [ClaudeProject] {
        let side = Array(region(snapshot(), "Sidebar"))
        var out: [ClaudeProject] = []
        var lastHeading: (String, AXUIElement?)?
        for (i, n) in side.enumerated() {
            if n.role == "AXHeading" {
                let btn = side[(i + 1)...].prefix(2).first { $0.role == "AXButton" }
                lastHeading = (clean(n.name.isEmpty ? label(side, i) : n.name), btn?.el)
                continue
            }
            if n.role == "AXButton", n.name.hasPrefix("New session in ") {
                var folder = String(n.name.dropFirst("New session in ".count))
                if let r = folder.range(of: ", added to ") { folder = String(folder[..<r.lowerBound]) }
                out.append(ClaudeProject(name: lastHeading?.0 ?? folder, folder: folder, newSession: n.el, heading: lastHeading?.1))
                lastHeading = nil
                continue
            }
            if n.role == "AXLink", !out.isEmpty, lastHeading == nil {
                let raw = n.name.isEmpty ? label(side, i) : n.name
                let title = clean(raw)
                let status = String(raw.trimmingCharacters(in: .whitespaces).dropFirst(title.count)).trimmingCharacters(in: .whitespaces)
                if !title.isEmpty { out[out.count - 1].sessions.append((title, n.el, status)) }
            }
        }
        return out
    }

    /// The chat open in the main pane (its title, the pane's first heading that names a sidebar chat).
    static func currentChat() -> String? {
        let nodes = snapshot()
        let side = Array(region(nodes, "Sidebar"))
        var titles = Set<String>()
        for (i, n) in side.enumerated() where n.role == "AXLink" {
            let t = clean(n.name.isEmpty ? label(side, i) : n.name)
            if !t.isEmpty { titles.insert(t) }
        }
        let main = region(nodes, "Primary pane")
        return main.prefix(80).first { $0.role == "AXHeading" && titles.contains(clean($0.name)) }.map { clean($0.name) }
    }

    /// Put the chat titled `title` on screen (press its sidebar link) unless it's already there.
    @discardableResult
    static func show(chat title: String) -> Bool {
        guard !title.isEmpty else { return false }
        if currentChat() == title { return true }
        guard let s = projects().lazy.flatMap(\.sessions).first(where: { $0.title == title }) else { return false }
        guard press(s.el) else { return false }
        for _ in 0..<12 {
            Thread.sleep(forTimeInterval: 0.15)
            if currentChat() == title { return true }
        }
        return true
    }

    /// An element's visible text, from the text inside it (for elements without a name).
    private static func label(_ nodes: [AXNode], _ i: Int) -> String {
        let d = nodes[i].depth
        var parts: [String] = []
        var j = i + 1
        while j < nodes.count, nodes[j].depth > d {
            let n = nodes[j]
            let t = n.role == "AXStaticText" ? n.value : n.name
            if !t.isEmpty, parts.last != t { parts.append(t) }
            j += 1
        }
        return parts.joined(separator: " ")
    }

    // MARK: the composer

    /// The prompt box's current text (nil if there's no prompt box on screen).
    static func promptText() -> String? {
        let main = region(snapshot(), "Primary pane")
        return main.last(where: { $0.role == "AXTextArea" })?.value
    }

    /// Put `text` in the prompt box and send it. Replaces whatever draft was there; returns that draft.
    /// Calls back on main: (sent, oldDraft).
    /// The text is set straight into the box over Accessibility and Send is pressed the same way, so Claude
    /// can stay in the background (no keys, no clipboard). Only if that doesn't take does it fall back to
    /// bringing Claude forward and pasting. `activate: true` brings Claude forward first anyway (Claude mode).
    static func send(_ text: String, activate bringForward: Bool = false, _ done: @escaping (Bool, String) -> Void) {
        if bringForward { activate() }
        DispatchQueue.global(qos: .userInitiated).async {
            let r = sendQuietly(text)
            if let r, r.sent {
                olog("claude app: sent in the background")
                DispatchQueue.main.async { done(true, r.old) }
                return
            }
            // Never swipe the user over to Claude for a background send: say it didn't go instead.
            guard bringForward else {
                olog("claude app: background send failed (\(r == nil ? "text didn't land" : "typed, not submitted"))")
                DispatchQueue.main.async { done(false, r?.old ?? "") }
                return
            }
            olog("claude app: background send didn't take; pasting with Claude in front")
            activate()
            for _ in 0..<30 where running?.isActive != true { Thread.sleep(forTimeInterval: 0.05) }
            var box: AXNode?
            for _ in 0..<20 {   // a new session's composer can take a moment to appear
                box = region(snapshot(), "Primary pane").last { $0.role == "AXTextArea" }
                if box != nil { break }
                Thread.sleep(forTimeInterval: 0.25)
            }
            guard let box else { DispatchQueue.main.async { done(false, "") }; return }
            let old = box.value
            AXUIElementSetAttributeValue(box.el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            Thread.sleep(forTimeInterval: 0.15)
            // Paste, like a person would: works for plain text areas and rich editors alike.
            var saved: String?
            onMain {
                let pb = NSPasteboard.general
                saved = pb.string(forType: .string)
                pb.clearContents()
                pb.setString(text, forType: .string)
            }
            let pid = running?.processIdentifier ?? 0
            key(0x00, cmd: true, pid: pid)   // ⌘A: replace the draft
            Thread.sleep(forTimeInterval: 0.08)
            key(0x09, cmd: true, pid: pid)   // ⌘V
            Thread.sleep(forTimeInterval: 0.35)
            let now = region(snapshot(), "Primary pane")
            let typed = now.last { $0.role == "AXTextArea" }?.value ?? ""
            let landed = norm(typed).contains(norm(String(text.prefix(40))))
            if let sendBtn = now.last(where: { $0.role == "AXButton" && $0.name == "Send" }), sendBtn.enabled, landed {
                _ = press(sendBtn.el)
            } else {
                key(0x24, cmd: false, pid: pid)  // Return
            }
            Thread.sleep(forTimeInterval: 0.6)
            let after = promptText() ?? ""
            let sent = landed && !norm(after).contains(norm(String(text.prefix(40))))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                if let saved { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(saved, forType: .string) }
            }
            DispatchQueue.main.async { done(sent || landed, old) }
        }
    }

    /// The background way: set the box's value, then submit it without focusing Claude. nil if the text never
    /// landed in the box. Submitting: the Send button; while Claude is still working the box has a Stop button
    /// instead (no Send), so then Return goes to Claude's process directly (postToPid: nothing comes forward,
    /// and the app in front gets no key), which sends it into the running turn like typing would.
    private static func sendQuietly(_ text: String) -> (sent: Bool, old: String)? {
        let want = norm(String(text.prefix(40)))
        var old = ""
        var landed = false
        for attempt in 0..<3 where !landed {
            var box: AXNode?
            for _ in 0..<20 {   // a new session's composer can take a moment to appear
                box = region(snapshot(), "Primary pane").last { $0.role == "AXTextArea" }
                if box != nil { break }
                Thread.sleep(forTimeInterval: 0.25)
            }
            guard let box else { return nil }
            if attempt == 0 { old = draftText(box) }
            // Focus the box first (no app comes forward): unfocused, the first set never landed (48 of 54 background
            // sends logged "didn't land (try 1)", ~1.5–3 s each, and then Send did nothing and Return had to send it).
            AXUIElementSetAttributeValue(box.el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            Thread.sleep(forTimeInterval: 0.05)
            guard AXUIElementSetAttributeValue(box.el, kAXValueAttribute as CFString, text as CFString) == .success else {
                Thread.sleep(forTimeInterval: 0.4); continue
            }
            for _ in 0..<8 where !landed {   // a box that was swapped for a new one (new chat loading) loses it
                Thread.sleep(forTimeInterval: 0.15)
                landed = norm(region(snapshot(), "Primary pane").last { $0.role == "AXTextArea" }?.value ?? "").contains(want)
            }
            if !landed { olog("claude app: text didn't land (try \(attempt + 1))") }
        }
        guard landed else { return nil }
        func cleared(_ tries: Int) -> Bool {
            for _ in 0..<tries {
                Thread.sleep(forTimeInterval: 0.15)
                if !norm(promptText() ?? "").contains(want) { return true }
            }
            return false
        }
        let pane = region(snapshot(), "Primary pane")
        let names = ["Send", "Send message", "Queue", "Queue message", "Send now"]
        if let btn = pane.last(where: { $0.role == "AXButton" && $0.enabled && names.contains($0.name) }), press(btn.el) {
            if cleared(12) { return (true, old) }
        }
        // No Send button (Claude is mid-turn): Return, to Claude's process only.
        if let box = region(snapshot(), "Primary pane").last(where: { $0.role == "AXTextArea" }), let pid = running?.processIdentifier {
            AXUIElementSetAttributeValue(box.el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            Thread.sleep(forTimeInterval: 0.1)
            keyToPid(0x24, pid: pid)
            if cleared(10) { olog("claude app: sent with Return (Claude was mid-turn)"); return (true, old) }
        }
        return (false, old)
    }

    /// Press the composer's Stop button (Claude is mid-turn). False if there's none.
    static func pressStop() -> Bool {
        stopButton().map { press($0.el) } ?? false
    }

    /// The composer's own Stop: between the prompt box and the "Folder: … Model: …" row under it. Not further: a
    /// background task in the side panel has a "Stop" too. (It was looked for in the first 8 elements only, and Claude
    /// put "Talk to Claude" and "Dictate" in between: "stop Claude" found nothing, Dec 22.)
    private static func stopButton() -> AXNode? {
        let pane = Array(region(snapshot(), "Primary pane"))
        guard let box = pane.lastIndex(where: { $0.role == "AXTextArea" }) else { return nil }
        return pane[box...].prefix(40)
            .prefix { n in !["Folder:", "Environment:", "Branch:", "Model:"].contains { n.name.hasPrefix($0) } }
            .first { $0.role == "AXButton" && $0.name == "Stop" && $0.enabled }
    }

    /// What's really typed in the prompt box. An empty box reports its hint ("⌘⏎ to queue") as its value.
    private static func draftText(_ box: AXNode) -> String {
        let v = box.value.trimmingCharacters(in: .whitespacesAndNewlines)
        let hint = (attr(box.el, "AXPlaceholderValue") as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return v == hint ? "" : v
    }

    /// The unsent draft in the open chat's prompt box ("" = empty, nil = no prompt box on screen).
    static func draft() -> String? {
        region(snapshot(), "Primary pane").last { $0.role == "AXTextArea" }.map(draftText)
    }

    /// The open chat is mid-turn (its composer has a Stop button).
    static func canStop() -> Bool {
        stopButton() != nil
    }

    /// Press Stop in the open chat and check it stopped. nil = there was no Stop button.
    static func stopOpenChat() -> Bool? {
        guard pressStop() else { return nil }
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.15)
            if !canStop() { return true }
        }
        return false
    }

    /// Empty the open chat's prompt box, in the background. Returns what was in it; nil = it couldn't.
    static func clearDraft() -> String? {
        guard let box = region(snapshot(), "Primary pane").last(where: { $0.role == "AXTextArea" }) else { return nil }
        let old = draftText(box)
        if old.isEmpty { return "" }
        func empty() -> Bool {
            for _ in 0..<6 { Thread.sleep(forTimeInterval: 0.12); if draft() == "" { return true } }
            return false
        }
        AXUIElementSetAttributeValue(box.el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        Thread.sleep(forTimeInterval: 0.05)
        AXUIElementSetAttributeValue(box.el, kAXValueAttribute as CFString, "" as CFString)
        if empty() { return old }
        // The editor ignored that: ⌘A, Delete, to Claude's process only (nothing comes forward).
        guard let pid = running?.processIdentifier else { return nil }
        keyToPid(0x00, pid: pid, flags: .maskCommand)
        keyToPid(0x33, pid: pid)
        return empty() ? old : nil
    }

    /// Claude's own labels for taking a waiting message back (read from the app, Dec 22).
    private static let removeQueued: Set<String> = ["remove queued message", "remove from queue", "discard queued message", "remove message"]
    private static let recallQueued = "cancel and edit message"   // puts its text back in the prompt box

    private static func queuedButtons() -> [AXNode] {
        region(snapshot(), "Primary pane").filter {
            let n = $0.name.lowercased()
            return $0.role == "AXButton" && $0.enabled && (removeQueued.contains(n) || n.hasPrefix(recallQueued))
        }
    }

    /// Take back messages in the open chat that Claude hasn't read yet: the newest, or all. Returns how many went.
    static func cancelQueued(all: Bool) -> Int {
        var gone = 0
        if queuedButtons().isEmpty,   // the list can be folded
           let show = region(snapshot(), "Primary pane").last(where: { $0.role == "AXButton" && $0.name.lowercased().hasPrefix("show queued") }) {
            _ = press(show.el)
            Thread.sleep(forTimeInterval: 0.3)
        }
        while gone < (all ? 20 : 1) {
            let before = queuedButtons()
            guard let b = before.last else { break }
            let recall = b.name.lowercased().hasPrefix(recallQueued)
            let hadDraft = !(draft() ?? "").isEmpty
            guard press(b.el) else { break }
            var went = false
            for _ in 0..<16 where !went {
                Thread.sleep(forTimeInterval: 0.15)
                let nodes = snapshot()
                // "Discard queued message?" / "Remove queued message?": yes, that's what was asked.
                if nodes.contains(where: { ($0.role == "AXStaticText" ? $0.value : $0.name).lowercased().hasSuffix("queued message?") }),
                   let ok = nodes.last(where: { $0.role == "AXButton" && $0.enabled && ["Discard", "Remove"].contains($0.name) }) {
                    _ = press(ok.el)
                    continue
                }
                went = queuedButtons().count < before.count
            }
            guard went else { break }
            gone += 1
            // It came back as a draft; it was to be cancelled, so empty the box (never over a draft you had there).
            if recall && !hadDraft { Thread.sleep(forTimeInterval: 0.2); _ = clearDraft() }
        }
        return gone
    }

    /// A key straight to one app's process: it needn't be in front, and nothing else gets it.
    private static func keyToPid(_ code: CGKeyCode, pid: pid_t, flags: CGEventFlags = []) {
        let src = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) else { continue }
            e.flags = flags
            e.postToPid(pid)
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    private static func norm(_ s: String) -> String {
        s.lowercased().components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func key(_ code: CGKeyCode, cmd: Bool, pid: pid_t) {
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) else { continue }
            e.flags = cmd ? .maskCommand : []
            if running?.isActive == true { e.post(tap: .cghidEventTap) } else { e.postToPid(pid) }
        }
    }

    // MARK: questions and permission prompts on screen

    /// Press the on-screen choice whose label best matches `label` (an AskUserQuestion option).
    static func pickOption(_ label: String) -> Bool {
        let main = Array(region(snapshot(), "Primary pane"))
        let target = ClaudeMatch.key(label)
        let clickable: Set<String> = ["AXButton", "AXRadioButton", "AXCheckBox", "AXMenuItem", "AXLink"]
        let hit = main.last { clickable.contains($0.role) && !$0.name.isEmpty && ClaudeMatch.key($0.name).hasPrefix(target) }
            ?? main.last { clickable.contains($0.role) && !$0.name.isEmpty && ClaudeMatch.key($0.name).contains(target) }
        guard let hit, press(hit.el) else { return false }
        // Some cards need a final submit.
        Thread.sleep(forTimeInterval: 0.3)
        let after = Array(region(snapshot(), "Primary pane"))
        if let submit = after.last(where: { $0.role == "AXButton" && $0.enabled && ["submit", "submit answers", "continue", "done"].contains($0.name.lowercased()) }) {
            _ = press(submit.el)
        }
        return true
    }

    /// A permission prompt waiting on screen ("Allow once"/"Deny" buttons): its question, if any.
    static func permissionPrompt() -> String? {
        let main = Array(region(snapshot(), "Primary pane"))
        guard let i = main.lastIndex(where: { $0.role == "AXButton" && $0.enabled && $0.name.hasPrefix("Deny") }),
              main.contains(where: { $0.role == "AXButton" && $0.enabled && $0.name.hasPrefix("Allow") }) else { return nil }
        // The card's question ("Allow Claude to switch this session to Sonnet 5.5?") sits just above its buttons.
        let above = main[max(0, i - 25)..<i]
        let q = above.last { ($0.role == "AXStaticText" ? $0.value : $0.name).trimmed.hasSuffix("?") }
        return q.map { ($0.role == "AXStaticText" ? $0.value : $0.name).trimmed } ?? "Claude wants permission."
    }

    static func permissionPending() -> Bool { permissionPrompt() != nil }

    /// Press Allow (once, or always if offered and asked) or Deny on the waiting permission card.
    static func answerPermission(allow: Bool, always: Bool = false) -> Bool {
        let main = Array(region(snapshot(), "Primary pane"))
        let buttons = main.filter { $0.role == "AXButton" && $0.enabled }
        let pick: AXNode?
        if !allow {
            pick = buttons.last { $0.name.hasPrefix("Deny") }
        } else if always, let a = buttons.last(where: { $0.name.lowercased().hasPrefix("always allow") || $0.name.lowercased().hasPrefix("allow always") }) {
            pick = a
        } else {
            pick = buttons.last { $0.name.hasPrefix("Allow once") } ?? buttons.last { $0.name.hasPrefix("Allow") }
        }
        guard let pick else { return false }
        return press(pick.el)
    }

    /// Press "Send now" on a queued message.
    static func sendNow() -> Bool {
        guard let b = region(snapshot(), "Primary pane").last(where: { $0.role == "AXButton" && $0.enabled && $0.name.lowercased().hasPrefix("send now") })
        else { return false }
        return press(b.el)
    }

    /// Choose a model and/or effort in the composer's "Model: …" menu. Returns what it managed to set.
    static func setModel(_ model: String?, effort: String?) -> (model: Bool, effort: Bool) {
        func openMenu() -> Bool {
            guard let pop = region(snapshot(), "Primary pane").last(where: { $0.role == "AXPopUpButton" && $0.name.hasPrefix("Model") })
            else { return false }
            _ = press(pop.el)
            Thread.sleep(forTimeInterval: 0.45)
            return true
        }
        func choose(_ want: String) -> Bool {
            let k = ClaudeMatch.key(want)
            let roles: Set<String> = ["AXMenuItem", "AXRadioButton", "AXButton", "AXCheckBox", "AXMenuButton", "AXCell", "AXRow"]
            let all = snapshot(maxNodes: 9000)
            let hit = all.last { roles.contains($0.role) && $0.enabled && !$0.name.hasPrefix("Model") && ClaudeMatch.key($0.name).hasPrefix(k) }
                ?? all.last { roles.contains($0.role) && $0.enabled && !$0.name.hasPrefix("Model") && ClaudeMatch.key($0.name).contains(k) }
            guard let hit else { return false }
            return press(hit.el)
        }
        func menuOpen() -> Bool { snapshot(maxNodes: 9000).contains { $0.role == "AXMenu" || $0.role == "AXMenuItem" } }
        var done = (model: false, effort: false)
        if let model, openMenu() {
            done.model = choose(model)
            Thread.sleep(forTimeInterval: 0.35)
        }
        if let effort {
            if !menuOpen() { _ = openMenu() }
            done.effort = choose(effort)
            Thread.sleep(forTimeInterval: 0.3)
        }
        if menuOpen() { key(0x35, cmd: false, pid: running?.processIdentifier ?? 0) }   // Esc: close what's left open
        return done
    }
}

// MARK: - Fuzzy matching of spoken names

enum ClaudeMatch {
    /// Lowercased letters and digits only ("crypto-bot-hq" == "Crypto Bot HQ").
    static func key(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    static func words(_ s: String) -> [String] {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }

    /// 0…1: how well the spoken `heard` names `name`.
    static func score(_ heard: String, _ name: String) -> Double {
        let h = key(heard), n = key(name)
        guard !h.isEmpty, !n.isEmpty else { return 0 }
        if h == n { return 1 }
        if h.contains(n) { return 0.92 }
        if n.contains(h), h.count >= 3 { return 0.85 }
        let ratio = 1 - Double(distance(h, n)) / Double(max(h.count, n.count))
        let hw = Set(words(heard)), nw = Set(words(name))
        let overlap = nw.isEmpty ? 0 : Double(hw.intersection(nw).count) / Double(nw.count)
        return max(ratio, overlap * 0.9)
    }

    /// The best match above `floor`, by score.
    static func best<T>(_ heard: String, _ items: [T], floor: Double = 0.6, name: (T) -> [String]) -> T? {
        var top: (T, Double)?
        for it in items {
            let s = name(it).map { score(heard, $0) }.max() ?? 0
            if s >= floor, s > (top?.1 ?? 0) { top = (it, s) }
        }
        return top?.0
    }

    static let ordinals: [String: Int] = [
        "one": 1, "first": 1, "1": 1, "1st": 1, "two": 2, "second": 2, "2": 2, "2nd": 2,
        "three": 3, "third": 3, "3": 3, "3rd": 3, "four": 4, "fourth": 4, "4": 4, "4th": 4, "five": 5, "fifth": 5, "5": 5, "5th": 5,
    ]
}

// MARK: - Transcript watcher

/// Follows one Claude Code session's transcript and reports when Claude finishes a turn,
/// asks a question (AskUserQuestion) or seems to wait on a tool (likely a permission prompt).
final class ClaudeWatcher {
    enum Update {
        case finished(String)
        case asking(question: String, options: [String])
        case waitingOnTool(String)
    }

    struct Snapshot {
        var update: Update?
        var key: String       // dedupe: one announcement per turn end / question
    }

    var onUpdate: ((Update) -> Void)?
    /// Called once the session's transcript has been found.
    var onFound: ((URL) -> Void)?

    private(set) var file: URL?
    private var lookFor: String?
    private var since = Date()
    private var timer: Timer?
    private var seen = Set<String>()
    private var lastSize: UInt64 = 0
    private var lastChange = Date()
    private var cached: (size: UInt64, snap: Snapshot)?
    private let q = DispatchQueue(label: "ollie.claude-watcher")

    static let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/projects")

    /// Watch whichever session receives `prompt` (sent just now).
    func follow(prompt: String) {
        stop()
        file = nil
        cached = nil
        lookFor = String(prompt.trimmed.prefix(50))
        since = Date().addingTimeInterval(-5)
        start()
    }

    /// Watch a known session file; what's already in it isn't announced (unless `announceNow`: a chat
    /// found by `ClaudeJobs.scout` the moment it asked something). `skipKey` = a state already handled.
    func follow(file url: URL, announceNow: Bool = false, skipKey: String? = nil) {
        stop()
        file = url
        cached = nil
        lookFor = nil
        if let k = skipKey { seen.insert(k) }
        if !announceNow, let s = Self.analyze(url) { seen.insert(s.key) }
        start()
    }

    /// The key of the last state this watcher passed on (so a later watcher of the same chat skips it).
    private(set) var lastKey: String?

    var isRunning: Bool { timer != nil }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Stop and drop the session (a different chat was opened).
    func forget() {
        stop()
        file = nil
        lookFor = nil
    }

    private func start() {
        lastChange = Date()
        timer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in self?.tick() }
    }

    private var ticking = false
    private func tick() {
        guard !ticking else { return }
        ticking = true
        q.async { [weak self] in
            guard let self else { return }
            defer { DispatchQueue.main.async { self.ticking = false } }
            if self.file == nil, let want = self.lookFor {
                if let f = Self.findSession(containing: want, since: self.since) {
                    DispatchQueue.main.async { self.file = f; self.onFound?(f) }
                    olog("claude mode: following \(f.lastPathComponent)")
                } else if Date().timeIntervalSince(self.since) > 180 {
                    DispatchQueue.main.async { self.stop() }
                }
                return
            }
            guard let f = self.file else { return }
            let size = (try? FileManager.default.attributesOfItem(atPath: f.path)[.size] as? UInt64) ?? 0
            if size != self.lastSize { self.lastSize = size; self.lastChange = Date() }
            let quiet = Date().timeIntervalSince(self.lastChange)
            guard quiet > 1.2 else { return }
            // Parse the transcript once per change, not every tick (a quiet chat can be followed for hours).
            let s: Snapshot
            if let c = self.cached, c.size == size { s = c.snap }
            else { guard let a = Self.analyze(f) else { return }; s = a; self.cached = (size, a) }
            guard let u = s.update else { return }
            if case .waitingOnTool = u, quiet < 5 { return }   // most tools finish quickly
            guard !self.seen.contains(s.key) else { return }
            self.seen.insert(s.key)
            DispatchQueue.main.async { self.lastKey = s.key; self.onUpdate?(u) }
        }
    }

    // MARK: reading transcripts

    /// The last ~600 KB of a transcript, as parsed JSON entries.
    static func tail(_ url: URL, bytes: UInt64 = 6_000_000) -> [[String: Any]] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? h.close() }
        let end = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: end > bytes ? end - bytes : 0)
        guard let data = try? h.readToEnd() else { return [] }
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
        if end > bytes, !lines.isEmpty { lines.removeFirst() }  // probably cut mid-line
        // Only the conversation: skip the huge request dumps and bookkeeping entries.
        return lines.compactMap { line -> [String: Any]? in
            let head = String(decoding: line.prefix(2000), as: UTF8.self)
            guard !head.hasPrefix("{\"type\":\"api-request"),
                  head.contains("\"role\":\"user\"") || head.contains("\"role\":\"assistant\"") else { return nil }
            return try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
        }
    }

    /// The text of a user entry that is a real prompt (not a tool result), else nil.
    static func promptText(_ e: [String: Any]) -> String? {
        guard e["type"] as? String == "user", e["isMeta"] as? Bool != true,
              let m = e["message"] as? [String: Any] else { return nil }
        if let s = m["content"] as? String { return s }
        guard let blocks = m["content"] as? [[String: Any]] else { return nil }
        if blocks.contains(where: { $0["type"] as? String == "tool_result" }) { return nil }
        let t = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        return t.isEmpty ? nil : t
    }

    /// When the running turn's prompt was sent (nil: not in the part of the transcript that was read).
    static func turnStarted(_ url: URL) -> Date? {
        guard let t = tail(url).last(where: { promptText($0) != nil })?["timestamp"] as? String else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: t) ?? ISO8601DateFormatter().date(from: t)
    }

    static func findSession(containing prompt: String, since: Date) -> URL? {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return nil }
        let want = ClaudeMatch.key(prompt)
        guard !want.isEmpty else { return nil }
        var best: (URL, Date)?
        // Ollie's own brain is Claude Code too, and its transcript quotes what was sent ("send hi to Claude"):
        // never take that one. A short prompt must be the whole message, not just somewhere inside one.
        let ollie = ["-Application-Support-Ollie", "-Application-Support-Ollie-Local"]
        for d in dirs where !ollie.contains(where: { d.lastPathComponent.hasSuffix($0) }) {
            guard let files = try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for f in files where f.pathExtension == "jsonl" {
                guard let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      m >= since else { continue }
                let hit = tail(f).reversed().contains { e in
                    guard let p = promptText(e) else { return false }
                    let k = ClaudeMatch.key(p)
                    return want.count < 24 ? (k == want || k.hasPrefix(want)) : k.contains(want)
                }
                if hit, m > (best?.1 ?? .distantPast) { best = (f, m) }
            }
        }
        return best?.0
    }

    /// The transcript of the session titled `title` (newest first), if one was changed in the last 60 days.
    static func findSession(titled title: String) -> URL? {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return nil }
        let cutoff = Date().addingTimeInterval(-60 * 86400)
        var files: [(URL, Date)] = []
        for d in dirs {
            for f in (try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            where f.pathExtension == "jsonl" {
                if let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, m > cutoff {
                    files.append((f, m))
                }
            }
        }
        guard let enc = try? JSONSerialization.data(withJSONObject: [title]),
              var needle = String(data: enc, encoding: .utf8) else { return nil }
        needle = "\"customTitle\":" + needle.dropFirst().dropLast()   // ["x"] → "customTitle":"x"
        let nd = Data(needle.utf8)
        for (f, _) in files.sorted(by: { $0.1 > $1.1 }) {
            if let data = try? Data(contentsOf: f, options: .alwaysMapped), data.range(of: nd) != nil { return f }
        }
        return nil
    }

    /// Ollie's own agent runs Claude Code too; its transcripts are never a Claude app chat.
    static let ollieDir = "-" + (NSHomeDirectory() + "/Library/Application Support/Ollie")
        .dropFirst().replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: " ", with: "-")

    /// The transcript changed most recently (skipping Ollie's own), if within `within` seconds.
    static func newestSession(within: TimeInterval = 7 * 86400) -> URL? {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return nil }
        var best: (URL, Date)?
        let cutoff = Date().addingTimeInterval(-within)
        for d in dirs where d.lastPathComponent != ollieDir {
            for f in (try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            where f.pathExtension == "jsonl" {
                guard let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      m > cutoff, m > (best?.1 ?? .distantPast) else { continue }
                best = (f, m)
            }
        }
        return best?.0
    }

    /// The chat's title as the Claude app shows it (the transcript's latest "customTitle"), if it has one yet.
    static func title(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped),
              let r = data.range(of: Data("\"customTitle\":".utf8), options: .backwards) else { return nil }
        let start = data[..<r.lowerBound].lastIndex(of: 0x0A).map { $0 + 1 } ?? data.startIndex
        let end = data[r.upperBound...].firstIndex(of: 0x0A) ?? data.endIndex
        guard let e = try? JSONSerialization.jsonObject(with: data[start..<end]) as? [String: Any],
              let t = e["customTitle"] as? String, !t.trimmed.isEmpty else { return nil }
        return t.trimmed
    }

    /// What the session is doing now, judged from its latest turn.
    static func analyze(_ url: URL) -> Snapshot? {
        let entries = tail(url)
        guard !entries.isEmpty else { return nil }
        // The turn starts at the last prompt (or before the tail we read, for a long turn).
        let anchor = entries.lastIndex(where: { promptText($0) != nil }) ?? -1
        let prompt = anchor >= 0 ? promptText(entries[anchor]) ?? "" : ""
        let anchorId = anchor >= 0 ? entries[anchor]["uuid"] as? String ?? "\(anchor)" : "tail"
        if prompt.hasPrefix("[Request interrupted") {
            return Snapshot(update: nil, key: anchorId)
        }
        var pending: [String: (name: String, input: [String: Any])] = [:]
        var order: [String] = []
        var lastStop: String?
        var lastId = anchorId
        var finalText: [String] = []    // text since the last tool result
        for e in entries[(anchor + 1)...] where anchor + 1 < entries.count {
            guard let type = e["type"] as? String, type == "user" || type == "assistant",
                  let m = e["message"] as? [String: Any] else { continue }
            let blocks = m["content"] as? [[String: Any]] ?? []
            if type == "assistant" {
                lastStop = m["stop_reason"] as? String
                lastId = e["uuid"] as? String ?? lastId
                for b in blocks {
                    switch b["type"] as? String {
                    case "text":
                        if let t = b["text"] as? String, !t.trimmed.isEmpty { finalText.append(t) }
                    case "tool_use":
                        if let id = b["id"] as? String {
                            pending[id] = (b["name"] as? String ?? "", b["input"] as? [String: Any] ?? [:])
                            order.append(id)
                        }
                    default: break
                    }
                }
            } else {
                for b in blocks where b["type"] as? String == "tool_result" {
                    if let id = b["tool_use_id"] as? String { pending[id] = nil }
                    finalText = []
                }
            }
        }
        if let id = order.last(where: { pending[$0] != nil }), let tool = pending[id] {
            if tool.name == "AskUserQuestion" {
                let qs = tool.input["questions"] as? [[String: Any]] ?? []
                let first = qs.first ?? [:]
                let question = first["question"] as? String ?? "Claude has a question."
                let options = (first["options"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }
                return Snapshot(update: .asking(question: question, options: options), key: id)
            }
            return Snapshot(update: .waitingOnTool(tool.name), key: id)
        }
        if let stop = lastStop, stop != "tool_use" {
            return Snapshot(update: .finished(finalText.joined(separator: "\n")), key: lastId)
        }
        return Snapshot(update: nil, key: lastId)
    }
}

// MARK: - What to say out loud about Claude's reply

enum ClaudeDigest {
    /// Plain text: no code blocks, markdown, links or paths.
    static func plain(_ s: String) -> String {
        var t = s
        t = t.replacingOccurrences(of: "```[\\s\\S]*?```", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\[([^\\]]+)\\]\\([^)]*\\)", with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: "`([^`]*)`", with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?m)^\\s*(#+|[-*•]|\\d+[.)])\\s+", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "[*_#>|]", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return t.trimmed
    }

    static func sentences(_ s: String) -> [String] {
        var out: [String] = []
        s.enumerateSubstrings(in: s.startIndex..., options: .bySentences) { sub, _, _, _ in
            if let sub = sub?.trimmed, !sub.isEmpty { out.append(sub) }
        }
        return out
    }

    static func cap(_ s: String, words n: Int) -> String {
        let w = s.split(separator: " ")
        return w.count > n ? w.prefix(n).joined(separator: " ") + "…" : s
    }

    /// The question Claude ended on, if its reply asks one.
    static func question(_ reply: String) -> String? {
        let ss = sentences(plain(reply))
        guard let q = ss.last(where: { $0.hasSuffix("?") }) else { return nil }
        return cap(q, words: 30)
    }

    /// One short spoken line: the question Claude asked, else its first sentence.
    static func spoken(_ reply: String) -> String {
        if let q = question(reply) { return q }
        return cap(sentences(plain(reply)).first ?? "", words: 25)
    }
}
