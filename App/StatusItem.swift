import AppKit
import SwiftUI

@MainActor
final class StatusItemController: NSObject, NSWindowDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let model: AppModel
    private let widget: WidgetController
    private let navigation = DashboardNavigation()
    private var window: NSWindow?
    private var refreshTask: Task<Void, Never>?
    private let glyph = NSImage(named: "MenuBarIcon") ?? NSImage(systemSymbolName: "timeline.selection", accessibilityDescription: nil)

    init(model: AppModel, widget: WidgetController) {
        self.model = model
        self.widget = widget
        super.init()
        glyph?.isTemplate = true
        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        #if HIERARCHY_PREVIEW
        item.length = NSStatusItem.variableLength
        item.button?.title = HierarchyPreview.name
        item.button?.toolTip = HierarchyPreview.name
        item.button?.setAccessibilityLabel(HierarchyPreview.name)
        #else
        observeStatus()
        if !model.isDemo { navigation.updates.start() }
        #endif
    }

    private func observeStatus() {
        withObservationTracking {
            let issue = model.isDemo ? nil : model.dashboardIssue
            let hint = model.projects.hint != nil
            let symbol = issue != nil ? "exclamationmark.triangle" : hint ? "bell.badge" : nil
            let title = issue ?? (hint ? "有项目动态" : "My Daily Attention")
            item.button?.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: title) } ?? glyph
            item.button?.toolTip = title
            item.button?.setAccessibilityLabel("My Daily Attention")
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeStatus() }
        }
    }

    @objc private func clicked() {
        guard let button = item.button else { return }
        #if !HIERARCHY_PREVIEW
        let event = NSApp.currentEvent
        guard event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true else {
            open()
            return
        }
        #endif
        let menu = quickMenu()
        button.highlight(true)
        defer { button.highlight(false) }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.isFlipped ? button.bounds.maxY + 3 : -3), in: button)
    }

    func quickMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, _ key: String = "") {
            menu.addItem(withTitle: title, action: action, keyEquivalent: key).target = self
        }
        #if HIERARCHY_PREVIEW
        add("退出 " + HierarchyPreview.name, #selector(quit), "q")
        #else
        add("打开运行概览", #selector(open))
        menu.addItem(.separator())
        add(model.recordingPaused ? "恢复记录与截图" : "暂停记录与截图", #selector(toggleRecording))
        add(model.aiPaused ? "恢复 AI 处理" : "暂停 AI 处理", #selector(toggleAI))
        menu.addItem(.separator())
        add("设置…", #selector(settings), ",")
        add("退出 My Daily Attention", #selector(quit), "q")
        #endif
        return menu
    }

    @objc func open() { show(.overview) }
    @objc func settings() { show(.settings) }
    @objc private func toggleRecording() { model.recordingPaused.toggle() }
    @objc private func toggleAI() { model.aiPaused.toggle() }
    @objc private func quit() { NSApp.terminate(nil) }

    static let minimumSize = NSSize(width: 420, height: 510)
    var windowNumber: Int? { window?.windowNumber }

    func show(_ page: DashboardPage) {
        #if HIERARCHY_PREVIEW
        return
        #else
        navigation.reset(page)
        if window == nil {
            let initial = NSSize(width: 440, height: 530)
            let w = NSWindow(contentRect: NSRect(origin: .zero, size: initial),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "My Daily Attention"
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            let host = NSHostingController(rootView: Dashboard(model: model, widget: widget, navigation: navigation))
            host.sizingOptions = []
            w.contentViewController = host
            w.contentMinSize = Self.minimumSize
            w.setContentSize(initial)
            w.center()
            if !model.isDemo { w.setFrameAutosaveName("MDAControlPanel") }
            window = w
        }
        NSApp.activate()
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
        #endif
    }

    func windowDidBecomeKey(_ notification: Notification) {
        model.refreshPermissions()
        model.refreshCodexHealth()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        refreshTask?.cancel()
        guard window?.occlusionState.contains(.visible) == true else { return }
        refreshTask = Task { [model] in
            while !Task.isCancelled {
                await model.refreshCounts()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        refreshTask?.cancel()
        refreshTask = nil
        window = nil // Discard unsaved credential drafts.
    }
}
