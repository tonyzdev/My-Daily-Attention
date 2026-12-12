import AppKit

/// Acceptance checks that need the real window server (M1): window level / z-order, dashboard,
/// and surviving a switch into and out of a full-screen Space. Prints `SELFTEST …` lines.
@MainActor
enum SelfTest {
    static func log(_ s: String) {
        FileHandle.standardOutput.write(Data("SELFTEST \(s)\n".utf8))
    }

    static func windowInfo(_ options: CGWindowListOption, _ relativeTo: Int = 0) -> [[String: Any]] {
        (CGWindowListCopyWindowInfo(options, CGWindowID(relativeTo)) as? [[String: Any]]) ?? []
    }

    static func isOnScreen(_ wid: Int) -> Bool {
        windowInfo([.optionOnScreenOnly]).contains { ($0[kCGWindowNumber as String] as? Int) == wid }
    }

    static func bounds(_ w: [String: Any]) -> CGRect {
        guard let d = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: d) else { return .zero }
        return r
    }

    static func describe(_ p: NSPanel) -> String {
        let me = windowInfo([.optionIncludingWindow], p.windowNumber).first
        return "wid=\(p.windowNumber) level=\(p.level.rawValue) cg_layer=\(me?[kCGWindowLayer as String] ?? "?") frame=\(NSStringFromRect(p.frame)) visible=\(p.isVisible) on_active_space=\(p.isOnActiveSpace) cg_onscreen=\(isOnScreen(p.windowNumber)) behavior=\(p.collectionBehavior.rawValue) alpha=\(p.alphaValue)"
    }

    /// Heuristic: the active Space is a full-screen app Space if an on-screen normal window covers the whole screen.
    static func isFullScreenSpace() -> Bool {
        guard let screen = NSScreen.screens.first?.frame else { return false }
        return windowInfo([.optionOnScreenOnly]).contains {
            ($0[kCGWindowLayer as String] as? Int) == 0 && bounds($0).size == screen.size
        }
    }

    /// On a desktop Space the widget must be present; on a full-screen Space it is expected to be hidden.
    static func spaceVerdict(_ p: NSPanel) -> String {
        let fs = isFullScreenSpace()
        let present = p.isVisible && p.isOnActiveSpace && isOnScreen(p.windowNumber)
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        return "front=\(front) fullscreen_space=\(fs) widget_present=\(present) ok=\(fs || present)"
    }

    @MainActor private final class MenuProbe: NSObject {
        var opened = false
        @objc func tracking(_ note: Notification) {
            guard let menu = note.object as? NSMenu, menu.items.first?.title == "打开运行概览" else { return }
            opened = true
            menu.perform(#selector(NSMenu.cancelTracking), with: nil, afterDelay: 0.15, inModes: [.eventTracking, .default])
        }
    }

    static func dashboard(_ status: StatusItemController, model: AppModel) async {
        guard model.isDemo else { return }
        // Send in-process events to our own status button, without moving the system pointer.
        guard let button = status.item.button, let bar = button.window else {
            log("dashboard FAIL missing button")
            return
        }
        func click(_ down: NSEvent.EventType, _ up: NSEvent.EventType) {
            let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            for type in [down, up] {
                if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: bar.windowNumber, context: nil,
                                                  eventNumber: 0, clickCount: 1, pressure: 1) {
                    NSApp.postEvent(event, atStart: false)
                }
            }
        }
        click(.leftMouseDown, .leftMouseUp)
        try? await Task.sleep(for: .milliseconds(500))
        guard let number = status.windowNumber, let window = NSApp.window(withWindowNumber: number) else {
            log("dashboard FAIL missing window")
            return
        }
        if CommandLine.arguments.contains("--compact-dashboard") {
            window.setContentSize(StatusItemController.minimumSize)
        }
        let size = window.frame.size
        for page in DashboardPage.allCases {
            status.show(page)
            try? await Task.sleep(for: .milliseconds(320))
            log("dashboard page=\(page) window=\(number) size=\(window.frame.size)")
            try? await Task.sleep(for: .milliseconds(550))
            guard window.isVisible, window.frame.size == size, size.width >= StatusItemController.minimumSize.width, size.height >= StatusItemController.minimumSize.height, status.windowNumber == number else { log("dashboard FAIL navigation"); return }
        }
        window.close()
        let probe = MenuProbe()
        NotificationCenter.default.addObserver(probe, selector: #selector(MenuProbe.tracking(_:)),
                                               name: NSMenu.didBeginTrackingNotification, object: nil)
        click(.rightMouseDown, .rightMouseUp)
        try? await Task.sleep(for: .milliseconds(500))
        NotificationCenter.default.removeObserver(probe)
        guard probe.opened, status.windowNumber == nil else { log("dashboard FAIL right-click routing"); return }
        log("dashboard rightClick=\(probe.opened) window=\(status.windowNumber ?? -1)")
        let recording = model.recordingPaused, ai = model.aiPaused
        let menu = status.quickMenu()
        for index in [2, 3] { menu.performActionForItem(at: index) }
        let toggled = recording != model.recordingPaused && ai != model.aiPaused
        let restore = status.quickMenu()
        for index in [2, 3] { restore.performActionForItem(at: index) }
        guard toggled, model.recordingPaused == recording, model.aiPaused == ai, status.windowNumber == nil else {
            log("dashboard FAIL quick actions")
            return
        }
        restore.performActionForItem(at: 0)
        try? await Task.sleep(for: .milliseconds(500))
        guard let reopened = status.windowNumber, let reopenedWindow = NSApp.window(withWindowNumber: reopened) else {
            log("dashboard FAIL reopen")
            return
        }
        reopenedWindow.close()
        click(.leftMouseDown, .leftMouseUp)
        try? await Task.sleep(for: .milliseconds(700))
        log(status.windowNumber != nil ? "dashboard PASS" : "dashboard FAIL left click after menu")
    }

    static func run(widget: WidgetController, status: StatusItemController) async {
        let p = widget.panel
        try? await Task.sleep(for: .seconds(1.5))
        log("panel " + describe(p))

        // Z-order: which on-screen windows overlap us from above / below?
        let screenH = NSScreen.screens.first?.frame.height ?? 0
        let cgFrame = CGRect(x: p.frame.minX, y: screenH - p.frame.maxY, width: p.frame.width, height: p.frame.height)
        func summarize(_ list: [[String: Any]]) -> String {
            list.filter { bounds($0).intersects(cgFrame) && (($0[kCGWindowAlpha as String] as? Double) ?? 1) > 0 }
                .map { "\($0[kCGWindowOwnerName as String] ?? "?")@\($0[kCGWindowLayer as String] ?? "?")" }
                .joined(separator: ",")
        }
        log("above=[\(summarize(windowInfo([.optionOnScreenAboveWindow], p.windowNumber)))]")
        log("below=[\(summarize(windowInfo([.optionOnScreenBelowWindow], p.windowNumber)))]")
        let center = NSPoint(x: p.frame.midX, y: p.frame.midY)
        let top = NSWindow.windowNumber(at: center, belowWindowWithWindowNumber: 0)
        let topOwner = windowInfo([.optionIncludingWindow], top).first?[kCGWindowOwnerName as String] ?? "?"
        log("hit_at_center wid=\(top) owner=\(topOwner) is_widget=\(top == p.windowNumber)")

        // Clickability: walk down the hit-test stack past normal app windows (layer >= 0); the first
        // window below them that would receive a mouse-down at our center must be the widget.
        var probe = NSWindow.windowNumber(at: center, belowWindowWithWindowNumber: 0)
        var guardCount = 0
        while probe != p.windowNumber, probe > 0, guardCount < 50,
              let layer = windowInfo([.optionIncludingWindow], probe).first?[kCGWindowLayer as String] as? Int, layer >= 0 {
            probe = NSWindow.windowNumber(at: center, belowWindowWithWindowNumber: probe)
            guardCount += 1
        }
        let owner = windowInfo([.optionIncludingWindow], probe).first?[kCGWindowOwnerName as String] ?? "?"
        log("RESULT clickable_below_app_windows=\(probe == p.windowNumber ? "PASS" : "FAIL") first_non_app_hit=\(owner)@\(probe)")

        // Full-screen Space round trip with a throwaway window.
        NSApp.setActivationPolicy(.regular)
        let w = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 500, height: 300),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = "MDA selftest"
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.fullScreenPrimary]
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
        try? await Task.sleep(for: .seconds(1))
        w.toggleFullScreen(nil)
        let entered = await waitUntil(12) { w.styleMask.contains(.fullScreen) }
        try? await Task.sleep(for: .seconds(2))
        log("fullscreen entered=\(entered) widget " + describe(p))
        let isOnScreenDuringFS = isOnScreen(p.windowNumber)
        w.toggleFullScreen(nil)
        let exited = await waitUntil(12) { !w.styleMask.contains(.fullScreen) }
        // Back on the desktop Space (before closing the test window, after which macOS may return to
        // whatever Space the previously active app lives in).
        let back = await waitUntil(8) { p.isOnActiveSpace && isOnScreen(p.windowNumber) }
        log("fullscreen exited=\(exited) back_on_desktop_widget_present=\(back) widget " + describe(p))
        w.close()
        NSApp.setActivationPolicy(.accessory)
        try? await Task.sleep(for: .seconds(1))
        log("after_close " + spaceVerdict(p))
        let hiddenInFS = !isOnScreenDuringFS
        log("RESULT fullscreen_roundtrip=\(entered && exited && back && p.isVisible ? "PASS" : "FAIL") hidden_while_fullscreen=\(hiddenInFS)")
    }

    static func waitUntil(_ seconds: Double, _ cond: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if cond() { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return cond()
    }

    /// M2: ⌘V through the panel's key-equivalent handler, then the sphere actions the buttons call.
    static func runM2(widget: WidgetController, model: AppModel) async {
        func count(_ sql: String) async -> Int { (try? await model.core?.db.writer.read { try Int.fetchOne($0, sql: sql) ?? 0 }) ?? -1 }
        let before = await count("SELECT count(*) FROM entries")
        let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                  windowNumber: widget.panel.windowNumber, context: nil, characters: "v",
                                  charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9)!
        let handled = widget.panel.performKeyEquivalent(with: ev)
        try? await Task.sleep(for: .seconds(1))
        let after = await count("SELECT count(*) FROM entries")
        log("RESULT cmdV handled=\(handled) entries \(before)->\(after) \(after == before + 1 ? "PASS" : "FAIL")")

        await model.refresh()
        guard let props = model.snapshot?.proposed, props.count >= 5 else { log("RESULT m2_spheres SKIP (need 5 proposals)"); return }
        model.confirmSphere(props[2].id, name: nil)
        model.confirmSphere(props[1].id, name: "MDA 桌面小组件")
        model.confirmSphere(props[4].id, name: nil)
        model.confirmSphere(props[3].id, name: nil)          // 4th → shelf
        model.rejectSphere(props[0].id)
        try? await Task.sleep(for: .seconds(0.5)); await model.refresh()
        let s1 = model.snapshot!
        log("after confirm: active=\(s1.active.map(\.name)) shelved=\(s1.shelved.map(\.name)) proposed=\(s1.proposed.count)")
        if let shelf = s1.shelved.first, s1.active.count == 3 {
            model.activateSphere(shelf.id, replacing: s1.active[2].id)
            try? await Task.sleep(for: .seconds(0.5)); await model.refresh()
        }
        let s2 = model.snapshot!
        log("after swap: active=\(s2.active.map { "\($0.name)/\($0.colorToken)/step:\($0.nextStep ?? "-")" }) shelved=\(s2.shelved.map(\.name))")
        let ok = s1.active.count == 3 && s1.shelved.count == 1 && s1.proposed.isEmpty && s1.active.contains { $0.name == "MDA 桌面小组件" }
            && s2.active.count == 3 && s2.shelved.count == 1 && s2.shelved[0].name != s1.shelved[0].name
        log("RESULT m2_spheres=\(ok ? "PASS" : "FAIL")")
    }
}
