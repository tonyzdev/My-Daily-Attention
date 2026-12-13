import AppKit
import SwiftUI

enum WidgetLayer: String, CaseIterable, Identifiable {
    case desktop, normal, floating
    var id: String { rawValue }
    var title: String {
        switch self { case .desktop: "桌面层（在其他窗口下）"; case .normal: "普通层"; case .floating: "浮在最上" }
    }
    /// Desktop layer = just above desktop icons, below every app window.
    var level: NSWindow.Level {
        switch self {
        case .desktop: NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        case .normal: .normal
        case .floating: .floating
        }
    }
}

final class WidgetPanel: NSPanel {
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 528, height: 720),
                   styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        isFloatingPanel = false
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        // All desktops; stays put during Mission Control / Show Desktop; not in ⌘` cycling.
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        minSize = NSSize(width: 528, height: 460)   // narrower squeezes the bars to 0 and clips the fold chips
    }
    override var canBecomeKey: Bool { true }   // typing + ⌘V into the widget
    var onPaste: (() -> Void)?
    var onInteraction: (() -> Void)?

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .scrollWheel: onInteraction?()
        default: break
        }
        super.sendEvent(event)
    }

    /// ⌘V anywhere in the widget captures the clipboard as new material — unless the user is editing
    /// non-empty text in the input field, where ⌘V pastes into the field as usual.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "v" {
            if let tv = firstResponder as? NSTextView, !tv.string.isEmpty { return super.performKeyEquivalent(with: event) }
            onPaste?(); return true
        }
        return super.performKeyEquivalent(with: event)
    }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class WidgetController {
    static let autosaveName = "MDAWidget"
    static let miniSize = NSSize(width: 300, height: 104)

    let panel = WidgetPanel()
    let model: AppModel
    private var expandedFrame: NSRect?

    init(model: AppModel) {
        self.model = model
        let root = WidgetRoot(model: model) { [weak self] collapsed in self?.setCollapsed(collapsed) }
        panel.contentView = NSHostingView(rootView: root)
        panel.onInteraction = { [weak model] in if let model { model.usage.widgetInteraction(model) } }
        panel.onPaste = { Task { @MainActor in await model.pasteFromPasteboard() } }
        if !panel.setFrameUsingName(Self.autosaveName) {
            let vf = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            panel.setFrame(NSRect(x: vf.maxX - 528 - 24, y: vf.maxY - 720 - 24, width: 528, height: 720), display: false)
        }
        // Layout checks (`--demo-size 528x460`): a fixed size, not saved, so the real widget's saved frame is untouched.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--demo-size"), i + 1 < args.count {
            let wh = args[i + 1].split(separator: "x").compactMap { Double($0) }
            if wh.count == 2 {
                let f = panel.frame
                panel.setFrame(NSRect(x: f.minX, y: f.maxY - wh[1], width: max(wh[0], panel.minSize.width), height: max(wh[1], panel.minSize.height)), display: false)
                return
            }
        }
        panel.setFrameAutosaveName(Self.autosaveName)
    }

    func show() {
        applyPrefs()
        if model.widgetVisible { panel.orderFrontRegardless() } else { panel.orderOut(nil) }
    }

    func applyPrefs() {
        panel.alphaValue = model.opacity
        panel.level = model.layer.level
    }

    private func setCollapsed(_ collapsed: Bool) {
        if collapsed, expandedFrame == nil {
            expandedFrame = panel.frame
            panel.setFrameAutosaveName("")
            let f = panel.frame
            panel.minSize = Self.miniSize
            panel.setFrame(NSRect(x: f.minX, y: f.maxY - Self.miniSize.height, width: Self.miniSize.width, height: Self.miniSize.height), display: true, animate: true)
        } else if !collapsed, let f = expandedFrame {
            expandedFrame = nil
            panel.minSize = NSSize(width: 528, height: 460)   // narrower squeezes the bars to 0 and clips the fold chips
            panel.setFrame(f, display: true, animate: true)
            panel.setFrameAutosaveName(Self.autosaveName)
        }
    }
}
