import AppKit
import SwiftUI

// MARK: - Notch dash
//
// Switching windows or desktops: the notch panel smoothly folds back into the notch while the switch happens, then
// smoothly reappears. Fired as a trackpad swipe between desktops starts (read from the Dock's swipe gesture events),
// by the Eyes window / desktop swipe, and, as a fallback, by any desktop change (Mission Control, etc.).

@_silgen_name("CGSMainConnectionID") private func _CGSMainConnectionID() -> Int32
@_silgen_name("CGSCopyManagedDisplaySpaces") private func _CGSCopyManagedDisplaySpaces(_ cid: Int32) -> Unmanaged<CFArray>?

final class NotchDash {
    static let shared = NotchDash()

    /// Set by the AppDelegate: the panel and whether it's on screen.
    var panel: () -> NSPanel? = { nil }
    var isShown: () -> Bool = { false }

    static let fold = 0.22      // collapse
    static let hold = 0.45      // stays tucked in while a switch without a gesture end slides
    static let rise = 0.42      // reappear (spring response)

    private var collapsed = false
    private var reappearWork: DispatchWorkItem?
    private var lastSpace: Int?
    private var watching = false
    private var gestureTap: CFMachPort?
    private var swipeFired = false              // this trackpad swipe already collapsed the panel
    private var leadAt = Date.distantPast       // collapsed with the swipe itself, ahead of the space change

    /// Follow desktop changes (trackpad swipes, ⌃← / ⌃→) so the panel tucks away with them.
    func watchSpaces() {
        guard !watching else { return }
        watching = true
        lastSpace = Self.spaceIndex()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let now = Self.spaceIndex()
            defer { self.lastSpace = now }
            if let a = self.lastSpace, let b = now, a == b { return }
            // A swipe already collapsed it when it started; this is just the switch landing.
            if Date().timeIntervalSince(self.leadAt) < 3 { self.leadAt = .distantPast; return }
            olog("dash: desktop \(self.lastSpace.map(String.init) ?? "?") → \(now.map(String.init) ?? "?")")
            self.go(0)
        }
        watchSwipes()
    }

    /// Collapse while a desktop switch is still sliding (Eyes' ⌃← / ⌃→): the space-change notice that follows is skipped.
    func lead(_ dir: Int) {
        if !Thread.isMainThread { DispatchQueue.main.async { self.lead(dir) }; return }
        leadAt = Date()
        go(dir)
    }

    /// Fold the panel into the notch and bring it back after `hold` (× `slow`, for checking it by eye).
    /// `dir` is the way the switch went (+1 right, -1 left, 0 unknown); the animation is the same either way.
    func go(_ dir: Int, slow: Double = 1) {
        if !Thread.isMainThread { DispatchQueue.main.async { self.go(dir, slow: slow) }; return }
        guard collapse(slow: slow) else { return }
        reappear(after: Self.fold * slow + Self.hold * slow, slow: slow)
    }

    @discardableResult
    private func collapse(slow: Double = 1) -> Bool {
        guard Prefs.shared.notchFold, !collapsed, isShown(), panel() != nil else { return false }
        collapsed = true
        let o = Ollie.shared
        o.notchOpen = false
        withAnimation(.easeInOut(duration: Self.fold * slow)) { o.revealed = false }
        // never stay tucked away, even if a swipe's end event goes missing
        reappear(after: 3)
        return true
    }

    private func reappear(after: Double, slow: Double = 1) {
        reappearWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.collapsed else { return }
            self.collapsed = false
            let o = Ollie.shared
            // Hidden in the meantime (tap / Hide), or already brought back by Fn: leave it.
            guard self.panel()?.isVisible == true, !o.revealed else { return }
            withAnimation(.spring(response: Self.rise * slow, dampingFraction: 0.86)) { o.revealed = true }
        }
        reappearWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + after, execute: w)
    }

    /// Trackpad swipes between desktops come as Dock swipe gesture events (type 30, HID gesture type 23).
    /// The panel folds away as soon as the fingers have moved the desktop a little, and comes back once they lift.
    private func watchSwipes() {
        guard gestureTap == nil else { return }
        let mask = CGEventMask((1 << 29) | (1 << 30))
        let cb: CGEventTapCallBack = { _, type, event, refcon in
            let me = Unmanaged<NotchDash>.fromOpaque(refcon!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = me.gestureTap { CGEvent.tapEnable(tap: t, enable: true) }
            } else if type.rawValue == 30 {
                me.dockGesture(event)
            }
            return Unmanaged.passUnretained(event)
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                        eventsOfInterest: mask, callback: cb,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            olog("dash: no gesture tap (needs Accessibility); the panel collapses after desktop switches instead")
            return
        }
        gestureTap = t
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, t, 0), .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        olog("dash: gesture tap on")
    }

    private func dockGesture(_ e: CGEvent) {
        guard let fType = CGEventField(rawValue: 110), let fPhase = CGEventField(rawValue: 132),
              let fProg = CGEventField(rawValue: 124), let fMotion = CGEventField(rawValue: 123) else { return }
        guard e.getIntegerValueField(fType) == 23 else { return }       // Dock swipe
        let phase = e.getIntegerValueField(fPhase)                      // 1 began, 2 changed, 4 ended, 8 cancelled
        let motion = e.getIntegerValueField(fMotion)                    // 1 horizontal
        let prog = e.getDoubleValueField(fProg)
        switch phase {
        case 1:
            swipeFired = false
        case 2 where motion == 1 && !swipeFired && abs(prog) > 0.04:
            swipeFired = true
            let dir = prog > 0 ? 1 : -1
            // At the first or last desktop the swipe only rubber-bands: nothing to hide for.
            if let i = Self.spaceIndex(), let n = Self.spaceCount(),
               (dir > 0 && i >= n - 1) || (dir < 0 && i <= 0) { return }
            olog("dash: swipe \(dir > 0 ? "right" : "left") (progress \(String(format: "%.2f", prog)))")
            leadAt = Date()
            collapse()
        case 4, 8:
            // Fingers up: the desktop finishes sliding in about a quarter second, then the panel comes back.
            if swipeFired, collapsed { reappear(after: 0.28) }
            swipeFired = false
        default: break
        }
    }

    static func spaceCount() -> Int? {
        guard let arr = _CGSCopyManagedDisplaySpaces(_CGSMainConnectionID())?.takeRetainedValue() as? [[String: Any]] else { return nil }
        let disp = arr.first { ($0["Display Identifier"] as? String) == "Main" } ?? arr.first
        return (disp?["Spaces"] as? [[String: Any]])?.count
    }

    /// The current desktop's position among this display's desktops, left to right.
    static func spaceIndex() -> Int? {
        guard let arr = _CGSCopyManagedDisplaySpaces(_CGSMainConnectionID())?.takeRetainedValue() as? [[String: Any]] else { return nil }
        let disp = arr.first { ($0["Display Identifier"] as? String) == "Main" } ?? arr.first
        guard let d = disp,
              let cur = (d["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? Int,
              let spaces = d["Spaces"] as? [[String: Any]] else { return nil }
        return spaces.firstIndex { ($0["ManagedSpaceID"] as? Int) == cur }
    }
}
