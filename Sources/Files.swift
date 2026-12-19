// Files: getting a file into an app or a web page in one step, instead of the brain fighting the file dialog
// with screenshots and clicks (which is where "post this video" and "change my profile picture" used to die).
//
//   GET /pick?app=Safari&file=<path>[&file=…][&click=<button words>][&timeout=8]
//        Chooses the file(s) in the app's open-file dialog. `click` presses the page's or app's own button first
//        ("Choose File", "Add photos or video", "Attach files"), so one call opens the dialog and answers it.
//        The dialog is driven the way a person does it fast: ⌘⇧G, the path, Return, Return. Keyboard only, so the
//        user's pointer never moves. Several files are staged in one folder and picked together (⌘A).
//   GET /copy?file=<path>    puts a file on the clipboard (as a file, plus the picture itself for images), so ⌘V
//        drops it into a message box. POST /copy with a text body copies text.
//
// Also here: `AXQ`, a small Accessibility reader shared with Post.swift, and `Toolbox`, which tells the brain which
// command-line tools this Mac really has, so it stops spending steps on `which ffmpeg` and `brew install`.

import AppKit
import ApplicationServices
import UniformTypeIdentifiers

// MARK: - Accessibility reader

enum AXQ {
    struct Node {
        let el: AXUIElement
        let role: String, subrole: String, name: String, value: String, id: String
        let depth: Int
        let enabled: Bool
        /// The other label, when an element has both a title and a description.
        var alt = ""
        /// A web page's file field (Safari calls it "no file selected", not "Choose File").
        var isFileField: Bool { subrole == "AXFileUploadButton" }
    }

    static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    static func string(_ v: AnyObject?) -> String {
        guard let v else { return "" }
        if CFGetTypeID(v) == CFStringGetTypeID() { return (v as! String) }
        if CFGetTypeID(v) == CFNumberGetTypeID() { return "\(v)" }
        return ""
    }

    static func str(_ el: AXUIElement, _ name: String) -> String { string(attr(el, name)) }

    static func children(_ el: AXUIElement) -> [AXUIElement] { (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }

    /// The app's Accessibility element. Chromium and Electron apps only build their page tree when asked.
    static func app(_ run: NSRunningApplication) -> AXUIElement {
        let a = AXUIElementCreateApplication(run.processIdentifier)
        AXUIElementSetMessagingTimeout(a, 1.5)
        let id = (run.bundleIdentifier ?? "").lowercased()
        if !id.hasPrefix("com.apple.") {
            AXUIElementSetAttributeValue(a, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            if id.contains("chrome") || id.contains("brave") || id.contains("edge") || id.contains("chromium") || id.contains("arc") {
                AXUIElementSetAttributeValue(a, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            }
        }
        return a
    }

    /// The app's windows, the focused one first.
    static func windows(_ app: AXUIElement) -> [AXUIElement] {
        var out: [AXUIElement] = []
        for k in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let w = attr(app, k), CFGetTypeID(w) == AXUIElementGetTypeID() {
                let el = w as! AXUIElement
                if !out.contains(where: { CFEqual($0, el) }) { out.append(el) }
            }
        }
        for w in (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] where !out.contains(where: { CFEqual($0, w) }) {
            out.append(w)
        }
        return out
    }

    /// The window with the page or document in it. A file dialog's sheet can be the "focused window", and a
    /// full-screen Safari has a toolbar window of its own; neither has the page.
    static func contentWindow(_ app: AXUIElement) -> AXUIElement? {
        let all = windows(app)
        return all.first { str($0, kAXRoleAttribute) == "AXWindow" && str($0, kAXSubroleAttribute) == "AXStandardWindow" }
            ?? all.first { str($0, kAXRoleAttribute) == "AXWindow" } ?? all.first
    }

    private static let keys = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                               kAXValueAttribute, kAXChildrenAttribute, kAXEnabledAttribute, "AXIdentifier"] as CFArray

    /// Everything under `root`, flattened in document order. Stops at `maxNodes` or after `seconds`.
    static func walk(_ root: AXUIElement, maxNodes: Int = 6000, seconds: Double = 3) -> [Node] {
        var out: [Node] = []
        out.reserveCapacity(512)
        let deadline = Date().addingTimeInterval(seconds)
        func go(_ el: AXUIElement, _ depth: Int) {
            guard out.count < maxNodes, depth < 90, Date() < deadline else { return }
            guard let (n, kids) = read(el, depth: depth) else { return }
            out.append(n)
            for k in kids { go(k, depth + 1) }
        }
        go(root, 0)
        return out
    }

    /// One element as a Node, plus its children.
    static func read(_ el: AXUIElement, depth: Int) -> (Node, [AXUIElement])? {
        var vals: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(el, keys, [], &vals) == .success,
              let a = vals as? [AnyObject], a.count == 8 else { return nil }
        let title = string(a[2]), desc = string(a[3])
        let name = (title.isEmpty ? desc : title).trimmingCharacters(in: .whitespacesAndNewlines)
        return (Node(el: el, role: string(a[0]), subrole: string(a[1]), name: name, value: string(a[4]),
                     id: string(a[7]), depth: depth, enabled: (a[6] as? Bool) ?? true,
                     alt: title.isEmpty ? "" : desc.trimmingCharacters(in: .whitespacesAndNewlines)),
                (a[5] as? [AXUIElement]) ?? [])
    }

    /// A web page's own search (WebKit and Chromium, what VoiceOver uses): the elements whose text contains `text`,
    /// in page order. ~20–40 ms on a long Wikipedia page, where walking the whole tree took ~0.3 s.
    static func search(_ web: AXUIElement, text: String, limit: Int = 200) -> [Node] {
        let pred: [String: Any] = ["AXSearchKey": "AXAnyTypeSearchKey", "AXSearchText": text,
                                   "AXDirection": "AXDirectionNext", "AXResultsLimit": limit,
                                   "AXVisibleOnly": false, "AXImmediateDescendantsOnly": false]
        var v: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(web, "AXUIElementsForSearchPredicate" as CFString,
                                                         pred as CFDictionary, &v) == .success,
              let els = v as? [AXUIElement] else { return [] }
        return els.compactMap { read($0, depth: 0)?.0 }
    }

    static func press(_ el: AXUIElement) -> Bool {
        SmartClick.showCursor(on: el)   // Ollie's cursor shows on what it presses (visual only)
        return AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
    }

    /// Lowercased, punctuation and extra spaces dropped ("Add photos or video" == "add photos or video…").
    static func norm(_ s: String) -> String {
        let kept = s.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    static let pressable: Set<String> = ["AXButton", "AXLink", "AXMenuButton", "AXPopUpButton", "AXMenuItem",
                                         "AXCheckBox", "AXRadioButton", "AXTab"]

    /// The control whose label is (or contains) one of `labels`, best match first: an exact label beats a partial
    /// one, a button beats a link, an enabled one beats a disabled one.
    static func find(_ nodes: [Node], _ labels: [String], roles: Set<String> = pressable) -> Node? {
        var best: (Int, Node)?
        for want in labels.map(norm) where !want.isEmpty {
            for n in nodes where roles.contains(n.role) {
                var score = 0
                for have in [norm(n.name), norm(n.alt)] where !have.isEmpty {
                    if have == want { score = max(score, 100) }
                    else if have.hasPrefix(want + " ") || have.hasSuffix(" " + want) { score = max(score, 70) }
                    else if want.count >= 4, have.contains(want), have.count <= want.count * 3 { score = max(score, 50) }
                }
                guard score > 0 else { continue }
                if n.role == "AXButton" { score += 8 }
                if n.enabled { score += 4 }
                if best == nil || score > best!.0 { best = (score, n) }
            }
            if let b = best, b.0 >= 100 { break }
        }
        return best?.1
    }

    /// Short list of the labelled controls in view, for error messages ("I can see: Post, Reply, …").
    static func names(_ nodes: [Node], limit: Int = 14) -> String {
        var seen = Set<String>(), out: [String] = []
        for n in nodes where pressable.contains(n.role) && !n.name.isEmpty && n.name.count <= 40 {
            if seen.insert(norm(n.name)).inserted { out.append(n.name) }
            if out.count >= limit { break }
        }
        return out.joined(separator: ", ")
    }

    /// A running app by spoken name ("Safari", "chrome", "Google Chrome"); empty = the frontmost app that isn't Ollie.
    static func running(_ name: String) throws -> NSRunningApplication {
        let me = ProcessInfo.processInfo.processIdentifier
        let want = name.lowercased().filter { $0.isLetter || $0.isNumber }
        let apps: [NSRunningApplication] = onMain {
            if want.isEmpty {
                if let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier != me { return [f] }
                return []
            }
            return NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != me }
        }
        if want.isEmpty {
            guard let a = apps.first else { throw PlayError.msg("no app is in front; add app=<name>") }
            return a
        }
        func key(_ a: NSRunningApplication) -> String { (a.localizedName ?? "").lowercased().filter { $0.isLetter || $0.isNumber } }
        if let a = apps.first(where: { key($0) == want }) { return a }
        if let a = apps.first(where: { key($0).contains(want) || (want.count >= 4 && want.contains(key($0)) && !key($0).isEmpty) }) { return a }
        throw PlayError.msg("\(name) isn't open. Open it first (open -a \"\(name)\")")
    }
}

// MARK: - /pick

enum FilePicker {
    static let stageDir = URL(fileURLWithPath: Variant.dataDir).appendingPathComponent("pick", isDirectory: true)
    private static let lock = NSLock()      // one dialog at a time

    /// What the "pick a file from this computer" item is called in the menus upload buttons open.
    static let uploadItems = ["Upload", "Upload from computer", "Upload file", "Upload files", "Upload a file", "From computer",
                              "From device", "Choose file", "Choose files", "Browse", "Browse files", "Photo or video", "File upload"]

    static func expand(_ p: String) -> String {
        var s = p.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("file://"), let u = URL(string: s) { s = u.path }
        return URL(fileURLWithPath: (s as NSString).expandingTildeInPath).standardizedFileURL.path
    }

    /// An open-file dialog of this app: a sheet on one of its windows, or a dialog window of its own.
    static func panel(_ app: AXUIElement) -> AXUIElement? {
        for w in AXQ.windows(app) {
            if isFilePanel(w) { return w }
            for c in AXQ.children(w) where AXQ.str(c, kAXRoleAttribute) == "AXSheet" && isFilePanel(c) { return c }
        }
        return nil
    }

    enum PanelState { case open, closed, unknown }

    /// Like `panel`, but a busy app that didn't answer is "unknown", not "closed".
    static func panelState(_ app: AXUIElement) -> PanelState {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v) == .success, v is [AXUIElement] else { return .unknown }
        var unsure = false
        for w in AXQ.windows(app) {
            if isFilePanel(w) { return .open }
            var kids: CFTypeRef?
            guard AXUIElementCopyAttributeValue(w, kAXChildrenAttribute as CFString, &kids) == .success, let list = kids as? [AXUIElement] else {
                unsure = true; continue
            }
            for c in list where AXQ.str(c, kAXRoleAttribute) == "AXSheet" && isFilePanel(c) { return .open }
        }
        return unsure ? .unknown : .closed
    }

    /// Is one of the app's windows on the desktop in view? Keys typed during a switch of desktops land nowhere.
    private static func onScreen(_ pid: pid_t) -> Bool {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        return list.contains { ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }
    }

    private static func isFilePanel(_ el: AXUIElement) -> Bool {
        let id = AXQ.str(el, "AXIdentifier")
        if id == "open-panel" { return true }
        if id == "save-panel" { return false }
        let role = AXQ.str(el, kAXRoleAttribute), sub = AXQ.str(el, kAXSubroleAttribute)
        guard role == "AXSheet" || sub == "AXDialog" || sub == "AXSystemDialog" else { return false }
        let nodes = AXQ.walk(el, maxNodes: 400, seconds: 1)
        if nodes.contains(where: { $0.id == "open-panel" }) { return true }
        // A file browser (list, columns or sidebar) plus a Cancel button.
        let browser = nodes.contains { ["AXOutline", "AXBrowser", "AXSplitGroup"].contains($0.role) }
        let cancel = nodes.contains { $0.role == "AXButton" && ($0.name == "Cancel" || $0.id == "CancelButton") }
        return browser && cancel
    }

    private static func focusedRole(_ app: AXUIElement) -> String {
        guard let f = AXQ.attr(app, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() else { return "" }
        return AXQ.str(f as! AXUIElement, kAXRoleAttribute)
    }

    private static func focusedValue(_ app: AXUIElement) -> String? {
        guard let f = AXQ.attr(app, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() else { return nil }
        return AXQ.attr(f as! AXUIElement, kAXValueAttribute) as? String
    }

    /// The dialog's Open / Upload / Choose button (and whether it's on), and its Cancel button.
    private static func buttons(_ app: AXUIElement) -> (ok: AXQ.Node?, cancel: AXQ.Node?) {
        guard let p = panel(app) else { return (nil, nil) }
        let nodes = AXQ.walk(p, maxNodes: 600, seconds: 1.2)
        return (nodes.first { $0.role == "AXButton" && $0.id == "OKButton" },
                nodes.first { $0.role == "AXButton" && ($0.id == "CancelButton" || $0.name == "Cancel") })
    }

    private static func isFront(_ pid: pid_t) -> Bool {
        onMain { NSWorkspace.shared.frontmostApplication?.processIdentifier } == pid
    }

    /// Presses the app's own control labelled `words` (in its front window).
    static func press(_ app: AXUIElement, _ words: String, appName: String, nth: Int = 0) throws {
        guard let win = AXQ.contentWindow(app) else { throw PlayError.msg("\(appName) has no window open") }
        var nodes: [AXQ.Node] = []
        var hit: AXQ.Node?
        // A page that just opened may still be loading: look for up to 6 s.
        let deadline = Date().addingTimeInterval(6)
        repeat {
            nodes = AXQ.walk(win, maxNodes: 8000, seconds: 3)
            let allFields = nodes.filter { $0.isFileField && $0.enabled }
            if nth >= 1, nth <= allFields.count { hit = allFields[nth - 1]; break }
            hit = AXQ.find(nodes, [words])
            if hit == nil {
                // A plain <input type=file> has no label of its own in Safari. If the page has exactly one, that's it.
                let fields = nodes.filter { $0.isFileField && $0.enabled }
                if fields.count == 1 { hit = fields[0] }
            }
            if hit != nil { break }
            usleep(400_000)
        } while Date() < deadline
        guard let hit else {
            let seen = AXQ.names(nodes)
            let fields = nodes.filter { $0.isFileField }.count
            throw PlayError.msg("no button called \"\(words)\" in \(appName)'s window" + (seen.isEmpty ? "" : ". I can see: \(seen)") +
                (fields > 1 ? ". The page has \(fields) file fields: add nth=1…\(fields) to pick one" : ""))
        }
        guard AXQ.press(hit.el) else { throw PlayError.msg("couldn't press \"\(hit.name)\" in \(appName)") }
    }

    /// Pastes `text` where the keyboard is, then puts the clipboard back as it was.
    private static func paste(_ text: String) {
        let saved: [[NSPasteboard.PasteboardType: Data]] = onMain {
            let pb = NSPasteboard.general
            let items = (pb.pasteboardItems ?? []).map { item -> [NSPasteboard.PasteboardType: Data] in
                var d: [NSPasteboard.PasteboardType: Data] = [:]
                for t in item.types { if let v = item.data(forType: t) { d[t] = v } }
                return d
            }
            pb.clearContents()
            pb.setString(text, forType: .string)
            return items
        }
        usleep(80_000)
        _ = RealInput.combo("cmd+v")
        usleep(350_000)
        onMain {
            let pb = NSPasteboard.general
            pb.clearContents()
            let items = saved.filter { !$0.isEmpty }.map { d -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (t, v) in d { item.setData(v, forType: t) }
                return item
            }
            if !items.isEmpty { pb.writeObjects(items) }
        }
    }

    /// GET /pick. Call off the main thread.
    /// The dialog didn't take the file. On Dec 16 the same pick went through on the next try 2 times out of 2 (the
    /// dialog was still settling), and "wrong kind of file" sent the brain off converting files. So: what to do.
    static func refused(_ appName: String, _ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return "\(appName)'s file dialog didn't take \(name) (its Open/Upload button stayed off; the dialog was cancelled). " +
            "Run the same /pick once more: it usually goes through the second time. If it fails again the page doesn't " +
            "accept .\((path as NSString).pathExtension.lowercased()) files: use a PNG/JPG picture or an MP4 video instead"
    }

    static func http(_ path: String) throws -> String {
        let q = ScreenServer.query(path)
        let files = ScreenServer.queryAll(path, "file") + ScreenServer.queryAll(path, "path")
        let timeout = min(30, max(1, q["timeout"].flatMap(Double.init) ?? 8))
        return try pick(app: q["app"] ?? "", files: files, click: q["click"] ?? (q["nth"] != nil ? "file field" : nil),
                        timeout: timeout, nth: Int(q["nth"] ?? "") ?? 0)
    }

    static func pick(app name: String, files: [String], click: String?, timeout: Double = 8, nth: Int = 0) throws -> String {
        guard AXIsProcessTrusted() else { throw PlayError.msg("Ollie needs Accessibility permission to use the file dialog") }
        let fm = FileManager.default
        let paths = files.map(expand)
        guard !paths.isEmpty else { throw PlayError.msg("which file? add file=<path>") }
        for p in paths {
            var dir: ObjCBool = false
            guard fm.fileExists(atPath: p, isDirectory: &dir) else { throw PlayError.msg("file not found: \(p)") }
            if dir.boolValue, paths.count > 1 { throw PlayError.msg("\(p) is a folder; pick files, or one folder alone") }
        }
        let run = try AXQ.running(name)
        let appName = run.localizedName ?? name
        let pid = run.processIdentifier
        let app = AXQ.app(run)

        lock.lock(); defer { lock.unlock() }

        if panel(app) == nil, let click, !click.trimmed.isEmpty {
            // "Attach > From computer" presses each in turn.
            let parts = click.split(separator: ">").map { String($0).trimmed }.filter { !$0.isEmpty }
            for (i, part) in parts.enumerated() {
                try press(app, part, appName: appName, nth: i == 0 ? nth : 0)
                if i < parts.count - 1 { usleep(600_000) }
            }
            // Some buttons open a little menu first (X: "Add photos or video" → "Upload"). Take its upload item.
            if parts.count == 1 {
                let t0 = Date()
                while Date().timeIntervalSince(t0) < 2.2, panel(app) == nil {
                    usleep(200_000)
                    guard Date().timeIntervalSince(t0) > 0.4, let w = AXQ.contentWindow(app) else { continue }
                    let nodes = AXQ.walk(w, maxNodes: 8000, seconds: 2.5)
                    if let item = AXQ.find(nodes, uploadItems, roles: ["AXMenuItem"]), panel(app) == nil {
                        _ = AXQ.press(item.el)
                        break
                    }
                }
            }
        }
        // Wait for the dialog to come up.
        let deadline = Date().addingTimeInterval(timeout)
        var sheet = panel(app)
        while sheet == nil {
            if Date() > deadline {
                throw PlayError.msg("no file dialog showed up in \(appName) within \(Int(timeout)) s. " +
                    (click == nil ? "Press the page's upload button first, or add click=<its label>" : "\"\(click!)\" was pressed but opened no file dialog"))
            }
            usleep(120_000)
            sheet = panel(app)
        }
        usleep(350_000)                                   // the sheet's slide-down

        // Several files: stage copies (instant clones on APFS) in one folder and take them all.
        var target = paths[0]
        var many = false
        if paths.count > 1 {
            try? fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
            for old in (try? fm.contentsOfDirectory(at: stageDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
                let d = (try? old.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if Date().timeIntervalSince(d) > 3600 { try? fm.removeItem(at: old) }
            }
            let dir = stageDir.appendingPathComponent("set-\(Int(Date().timeIntervalSince1970))", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            var first = ""
            for p in paths {
                var dest = dir.appendingPathComponent((p as NSString).lastPathComponent)
                var n = 2
                while fm.fileExists(atPath: dest.path) {
                    let base = ((p as NSString).lastPathComponent as NSString)
                    dest = dir.appendingPathComponent("\(base.deletingPathExtension)-\(n).\(base.pathExtension)"); n += 1
                }
                try fm.copyItem(atPath: p, toPath: dest.path)
                if first.isEmpty { first = dest.path }
            }
            // Go to one of them (that lands in the folder with the file list focused), then ⌘A takes the rest.
            target = first
            many = true
        }

        let began = Date()
        var trace: [String] = []
        /// Closes the dialog (so the app isn't left stuck) and gives up.
        func fail(_ why: String) -> PlayError {
            // OLLIE_PICK_DEBUG=<file.png>: keep a picture of the screen as it was when the dialog failed.
            if let shot = ProcessInfo.processInfo.environment["OLLIE_PICK_DEBUG"], !shot.isEmpty {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                p.arguments = ["-x", shot]
                try? p.run(); p.waitUntilExit()
            }
            if let c = buttons(app).cancel, AXQ.press(c.el) { usleep(300_000) }
            if panel(app) != nil, isFront(pid) { _ = RealInput.combo("escape"); usleep(250_000) }
            olog("pick: failed in \(appName): \(why) [\(trace.joined(separator: ", "))]")
            return PlayError.msg(why + (panel(app) == nil ? ". I closed the dialog" : ". The dialog is still open"))
        }

        guard RealInput.front(pid: pid) else { throw fail("couldn't bring \(appName) to the front for its file dialog") }
        // On another desktop (full screen)? Wait for the switch to finish before typing anything.
        var t0 = Date()
        var waited = false
        while !onScreen(pid) {
            waited = true
            if Date().timeIntervalSince(t0) > 4 { throw fail("\(appName)'s window didn't come into view") }
            usleep(100_000)
        }
        if waited { usleep(700_000); trace.append("waited for its desktop") }
        func need() throws {
            if !isFront(pid) { throw fail("\(appName) lost focus while I was in its file dialog; try again") }
            if case .closed = panelState(app) { throw fail("\(appName)'s file dialog closed before I was done") }
        }
        // The "Go to folder" field: a text field with the focus that isn't the one that had it before, the search
        // field, or a name in the file list (those are text fields too, and one of them usually has the focus).
        func focused() -> AXUIElement? {
            guard let f = AXQ.attr(app, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() else { return nil }
            return (f as! AXUIElement)
        }
        let focusBefore = focused()
        func inField() -> Bool {
            guard let f = focused() else { return false }
            if let b = focusBefore, CFEqual(b, f) { return false }
            let r = AXQ.str(f, kAXRoleAttribute)
            guard r == "AXTextField" || r == "AXComboBox" || r == "AXTextArea" else { return false }
            if AXQ.str(f, kAXSubroleAttribute) == "AXSearchField" { return false }
            if let par = AXQ.attr(f, kAXParentAttribute), CFGetTypeID(par) == AXUIElementGetTypeID() {
                let pr = AXQ.str(par as! AXUIElement, kAXRoleAttribute)
                if ["AXList", "AXRow", "AXCell", "AXOutline", "AXBrowser", "AXTable"].contains(pr) { return false }
            }
            return true
        }

        // ⌘⇧G opens "Go to folder"; its text field takes the focus.
        try need()
        var gotField = false
        _ = RealInput.combo("cmd+shift+g")
        t0 = Date()
        while Date().timeIntervalSince(t0) < 2.5 { if inField() { gotField = true; break }; usleep(60_000) }
        if gotField { usleep(150_000) } else { usleep(400_000) }
        trace.append(gotField ? "path field" : "no path field seen")
        try need()
        // The path goes in by paste: Safari's dialog runs in another process and ignores typed characters (it took
        // ⌘⇧G and ⌘V but not one typed letter). The field opens with last time's path selected, so the paste replaces
        // it; ⌘A isn't sent, because there it closes the field. Read back where the app lets us.
        var typedRight = false
        for _ in 0..<2 {
            paste(target)
            usleep(450_000)                               // the field resolves the path
            try need()
            guard gotField, let v = focusedValue(app), !v.isEmpty else { typedRight = true; break }
            if v == target || v.hasPrefix(target) { typedRight = true; break }
            trace.append("path came out as \"\(v.suffix(60))\", pasting again")
            _ = RealInput.combo("cmd+a"); usleep(80_000)
        }
        guard typedRight else { throw fail("the file's path wouldn't go into \(appName)'s file dialog") }
        _ = RealInput.combo("return")                     // go there (a file is selected, a folder is opened)
        t0 = Date()
        while Date().timeIntervalSince(t0) < 2.5 {
            if gotField, !inField(), Date().timeIntervalSince(t0) > 0.3 { break }
            if !gotField, Date().timeIntervalSince(t0) > 0.9 { break }
            usleep(60_000)
        }
        usleep(450_000)
        try need()
        if many { _ = RealInput.combo("cmd+a"); usleep(250_000) }

        // Open / Choose / Upload: press the dialog's own button once it turns on (Return if it has no such button).
        t0 = Date()
        var pressed = false
        while Date().timeIntervalSince(t0) < 4, !pressed {
            guard case .open = panelState(app) else { usleep(150_000); continue }
            if let b = buttons(app).ok {
                if b.enabled { pressed = AXQ.press(b.el); if pressed { trace.append("pressed \(b.name.isEmpty ? "Open" : b.name)") } }
            } else if Date().timeIntervalSince(t0) > 1, isFront(pid) {
                _ = RealInput.combo("return"); pressed = true; trace.append("pressed Return")
            }
            if !pressed { usleep(200_000) }
        }
        guard pressed else {
            let b = buttons(app)
            trace.append(b.ok == nil ? "no OK button found" : "\(b.ok!.name) stayed off")
            throw fail(Self.refused(appName, paths[0]))
        }

        // Done when the dialog is gone, seen three times in a row (a busy app not answering doesn't count).
        t0 = Date()
        var gone = 0
        while Date().timeIntervalSince(t0) < 6 {
            usleep(150_000)
            switch panelState(app) {
            case .closed: gone += 1
            case .open: gone = 0
            case .unknown: break
            }
            if gone >= 3 {
                let what = many ? "\(paths.count) files" : (paths[0] as NSString).lastPathComponent
                olog(String(format: "pick: \(what) → \(appName) in %.1f s [\(trace.joined(separator: ", "))]", Date().timeIntervalSince(began)))
                return "picked \(what) in \(appName)'s file dialog"
            }
        }
        throw fail(Self.refused(appName, paths[0]))
    }

    // MARK: /copy

    /// Puts a file on the clipboard (as a file, and for pictures the image itself), or plain text.
    static func copy(path: String, body: Data) throws -> String {
        let q = ScreenServer.query(path)
        if let f = q["file"] ?? q["path"], !f.trimmed.isEmpty {
            let p = expand(f)
            guard FileManager.default.fileExists(atPath: p) else { throw PlayError.msg("file not found: \(p)") }
            let url = URL(fileURLWithPath: p)
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image),
               let img = NSImage(contentsOf: url), let tiff = img.tiffRepresentation {
                item.setData(tiff, forType: .tiff)
                if let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) { item.setData(png, forType: .png) }
            }
            onMain {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.writeObjects([item])
            }
            return "copied \(url.lastPathComponent) to the clipboard; paste it with cmd+v"
        }
        let text = String(decoding: body, as: UTF8.self)
        let t = text.trimmed.isEmpty ? (q["text"] ?? "") : text
        guard !t.trimmed.isEmpty else { throw PlayError.msg("add file=<path>, or send text as the body") }
        onMain {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(t, forType: .string)
        }
        return "copied \(t.count) characters to the clipboard"
    }
}

// MARK: - What this Mac has

/// The brain used to spend two or three steps per job finding out that ffmpeg or brew isn't installed.
/// This checks once per launch and tells it up front (`AgentBridge.fullPrompt`), and links tools that live in odd
/// places (the ffmpeg inside pip's imageio-ffmpeg) into a folder on the brain's PATH.
enum Toolbox {
    static let binDir = Variant.dataDir + "/bin"
    static var searchDirs: [String] {
        let home = NSHomeDirectory()
        return [binDir, "\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    }
    /// PATH for everything the brain runs.
    static var path: String { searchDirs.joined(separator: ":") }

    static func find(_ tool: String) -> String? {
        let fm = FileManager.default
        return searchDirs.map { $0 + "/" + tool }.first { fm.isExecutableFile(atPath: $0) }
    }

    private static var searchedFfmpeg = false
    /// Links an ffmpeg that's on the Mac but not on the PATH. Cheap; safe to call at every launch.
    static func prepare() {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: binDir, withIntermediateDirectories: true)
        let link = binDir + "/ffmpeg"
        if (try? fm.destinationOfSymbolicLink(atPath: link)).map({ !fm.isExecutableFile(atPath: $0) }) == true {
            try? fm.removeItem(atPath: link)                      // points at something that's gone
        }
        guard find("ffmpeg") == nil else { return }
        // Looked once already and there was none: don't walk the Python folders again at every brain launch.
        guard !searchedFfmpeg else { return }
        searchedFfmpeg = true
        let home = NSHomeDirectory()
        var roots = ["\(home)/Library/Python", "/Library/Python"]
        roots += ["\(Variant.engineDir("kokoro"))/venv/lib"]
        for root in roots {
            guard let e = fm.enumerator(atPath: root) else { continue }
            var depth = 0
            for case let rel as String in e {
                depth += 1
                if depth > 60_000 { break }
                guard rel.contains("imageio_ffmpeg/binaries/ffmpeg") else { continue }
                let full = root + "/" + rel
                if fm.isExecutableFile(atPath: full) {
                    try? fm.createSymbolicLink(atPath: link, withDestinationPath: full)
                    olog("toolbox: linked ffmpeg → \(full)")
                    return
                }
            }
        }
    }

    /// A short prompt section: which common tools are here and which aren't.
    static func prompt() -> String {
        let tools = ["ffmpeg", "brew", "node", "npm", "python3", "pip3", "git", "gh", "yt-dlp", "magick", "jq"]
        var have: [String] = [], missing: [String] = []
        for t in tools { if find(t) != nil { have.append(t) } else { missing.append(t) } }
        var s = "ON THIS MAC (checked just now; don't spend a step on `which`)\n"
        s += "- Installed: \(have.joined(separator: ", ")). Always there: sips, afconvert, avconvert, qlmanage, textutil, ditto, mdfind, osascript, swift, curl.\n"
        if !missing.isEmpty {
            s += "- Not installed: \(missing.joined(separator: ", ")). Don't call them, and don't install things mid-task when a tool above does the job."
            if missing.contains("brew") { s += " There's no Homebrew: never run brew." }
            if missing.contains("ffmpeg") { s += " If only ffmpeg will do: pip3 install --user imageio-ffmpeg, then python3 -c \"import imageio_ffmpeg;print(imageio_ffmpeg.get_ffmpeg_exe())\" gives its path." }
        }
        return s
    }
}
