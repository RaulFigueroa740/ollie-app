#!/usr/bin/env swift
// Floating chat bar. Not connected to anything: just a glass typing bar.
// Run:  swift chatbar.swift      Enter = send (clears), Esc = quit, drag the bar to move it.
import Cocoa

final class BarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

final class Bar: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
    var panel: BarPanel!
    var field: NSTextField!
    var send: NSButton!

    func applicationDidFinishLaunching(_ n: Notification) {
        let w: CGFloat = 520, h: CGFloat = 56
        let screen = NSScreen.main!.visibleFrame
        let frame = NSRect(x: screen.midX - w / 2, y: screen.minY + 120, width: w, height: h)

        panel = BarPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                         backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let glass = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.wantsLayer = true
        glass.layer?.cornerRadius = h / 2
        glass.layer?.masksToBounds = true
        glass.layer?.borderWidth = 0.5
        glass.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        panel.contentView = glass

        field = NSTextField(frame: NSRect(x: 24, y: (h - 24) / 2, width: w - 24 - 64, height: 24))
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 17, weight: .regular)
        field.textColor = .labelColor
        field.placeholderAttributedString = NSAttributedString(
            string: "Ask anything…",
            attributes: [.foregroundColor: NSColor.secondaryLabelColor,
                         .font: NSFont.systemFont(ofSize: 17)])
        field.delegate = self
        field.target = self
        field.action = #selector(submit)
        glass.addSubview(field)

        send = NSButton(frame: NSRect(x: w - 48, y: (h - 32) / 2, width: 32, height: 32))
        send.isBordered = false
        send.bezelStyle = .regularSquare
        send.image = NSImage(systemSymbolName: "arrow.up.circle.fill", accessibilityDescription: "Send")?
            .withSymbolConfiguration(.init(pointSize: 28, weight: .regular))
        send.contentTintColor = .tertiaryLabelColor
        send.target = self
        send.action = #selector(submit)
        glass.addSubview(send)

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
    }

    func controlTextDidChange(_ n: Notification) {
        send.contentTintColor = field.stringValue.isEmpty ? .tertiaryLabelColor : .controlAccentColor
    }

    @objc func submit() {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        print(text)                      // goes to the terminal; remove if you don't want it
        field.stringValue = ""
        send.contentTintColor = .tertiaryLabelColor
        panel.makeFirstResponder(field)
    }

    // Esc closes the bar
    func control(_ c: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.cancelOperation(_:)) { NSApp.terminate(nil); return true }
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let bar = Bar()
app.delegate = bar
app.run()
