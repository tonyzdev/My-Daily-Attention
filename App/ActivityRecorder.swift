import AppKit
import ApplicationServices
import MDACore

/// Polls every 2 s (plus immediately on app/Space switches): front app, focused window title (AX),
/// ego lite active tab (AppleScript, only while ego lite is frontmost), idle seconds, lock/sleep, full-screen.
/// Samples go through the pure `ActivitySegmenter`; closed segments are appended to the raw layer.
@MainActor
final class ActivityRecorder {
    nonisolated static let egoBundle = "com.citrolabs.ego.lite"
    static let pollInterval: TimeInterval = 2

    private var segmenter = ActivitySegmenter()
    private var timer: Timer?
    private var locked = false
    private var busy = false
    private let scriptQueue = DispatchQueue(label: "mda.applescript")
    private var observers: [NSObjectProtocol] = []
    let sink: ([SegmentDraft]) -> Void
    private(set) var running = false
    private(set) var lastSample: ActivitySample?
    private(set) var lastScriptError: String?
    /// Key presses since the last sample. Only counted, never which key (password fields with secure input aren't delivered at all).
    private var keyCount = 0
    private var keyMonitors: [Any] = []

    /// Every sample (for the header chip "记录中 · App").
    var onSample: ((ActivitySample) -> Void)?
    init(sink: @escaping ([SegmentDraft]) -> Void) { self.sink = sink }

    func start() {
        guard !running else { return }
        running = true
        let ws = NSWorkspace.shared.notificationCenter
        observers.append(ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        })
        observers.append(ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.segmenter.mark("space_switch"); self?.tick() }
        })
        for (name, lock) in [(NSWorkspace.willSleepNotification, true), (NSWorkspace.screensDidSleepNotification, true),
                             (NSWorkspace.didWakeNotification, false), (NSWorkspace.screensDidWakeNotification, false)] {
            observers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.locked = lock; self?.tick() }
            })
        }
        let dnc = DistributedNotificationCenter.default()
        for (name, lock) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            observers.append(dnc.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.locked = lock; self?.tick() }
            })
        }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.keyCount += 1 }
        }) { keyMonitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in self?.keyCount += 1; return e }) { keyMonitors.append(l) }
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    func stop() {
        guard running else { return }
        running = false
        timer?.invalidate(); timer = nil
        for o in observers { NSWorkspace.shared.notificationCenter.removeObserver(o); DistributedNotificationCenter.default().removeObserver(o) }
        observers = []
        keyMonitors.forEach(NSEvent.removeMonitor); keyMonitors = []
        sink(segmenter.stop(at: Date()))
    }

    func tick() {
        guard running, !busy else { return }
        let front = NSWorkspace.shared.frontmostApplication
        let bundle = front?.bundleIdentifier
        var base = ActivitySample(
            at: Date(), bundleID: bundle, appName: front?.localizedName,
            windowTitle: front.flatMap { Self.windowTitle(of: $0) },
            idleSeconds: CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!),
            locked: locked, fullScreen: front.map { Self.frontIsFullScreen(pid: $0.processIdentifier) } ?? false,
            mouse: [NSEvent.mouseLocation.x, NSEvent.mouseLocation.y],
            mediaPlaying: front.map { MediaPlayback.frontAppIsPlayingVideo($0) } ?? false)
        base.keys = keyCount; keyCount = 0
        base.workspace = claudeSessions.workspace(forWindowTitle: base.windowTitle)
        lastKeys = base.keys
        let sample = base
        guard bundle == Self.egoBundle, !locked else { ingest(sample); return }
        busy = true
        scriptQueue.async {
            let r = Self.egoActiveTab()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.busy = false
                    var s = sample
                    switch r {
                    case .success(let tab): s.url = tab.url; s.tabTitle = tab.title; self.lastScriptError = nil
                    case .failure(let e): self.lastScriptError = e.message
                    }
                    self.ingest(s)
                }
            }
        }
    }

    private func ingest(_ s: ActivitySample) {
        lastSample = s
        onSample?(s)
        let out = segmenter.ingest(s)
        if !out.isEmpty { sink(out) }
    }

    // MARK: probes

    private let claudeSessions = ClaudeSessionIndex()

    static var axTrusted: Bool { AXIsProcessTrusted() }
    private(set) var lastKeys = 0

    /// Window title; for Electron apps whose window title is just the app name (Claude, …), the title of the
    /// web content instead (Claude: the current session, e.g. "理解当前仓库 - Claude Code").
    static func windowTitle(of app: NSRunningApplication) -> String? {
        if let b = app.bundleIdentifier, LarkChat.bundles.contains(b), let v = LarkChat.view(pid: app.processIdentifier) { return v }
        let t = focusedWindowTitle(pid: app.processIdentifier)
        guard t == nil || t == app.localizedName, isElectron(app) else { return t }
        return webAreaTitle(pid: app.processIdentifier) ?? t
    }

    private static var electron: [pid_t: Bool] = [:]
    private static var axEnabled: Set<pid_t> = []
    static func isElectron(_ app: NSRunningApplication) -> Bool {
        if let v = electron[app.processIdentifier] { return v }
        let v = app.bundleURL.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path) } ?? false
        electron[app.processIdentifier] = v
        return v
    }

    /// Chromium builds its accessibility tree only when asked (AXManualAccessibility); then the focused
    /// window holds an AXWebArea whose title is the page title. Breadth-first, bounded.
    static func webAreaTitle(pid: pid_t) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        if !axEnabled.contains(pid) {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            axEnabled.insert(pid)
        }
        func attr(_ e: AXUIElement, _ a: String) -> AnyObject? { var v: AnyObject?; AXUIElementCopyAttributeValue(e, a as CFString, &v); return v }
        guard let w = attr(app, kAXFocusedWindowAttribute) else { return nil }
        var level = [w as! AXUIElement], visited = 0
        for _ in 0..<10 {
            var next: [AXUIElement] = []
            for e in level {
                visited += 1
                if attr(e, kAXRoleAttribute) as? String == "AXWebArea", let t = attr(e, kAXTitleAttribute) as? String, !t.isEmpty { return t }
                next += (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            }
            if next.isEmpty || visited > 300 { return nil }
            level = next
        }
        return nil
    }

    static func focusedWindowTitle(pid: pid_t) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var win: AnyObject?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &win) == .success, let w = win else { return nil }
        var title: AnyObject?
        AXUIElementCopyAttributeValue(w as! AXUIElement, kAXTitleAttribute as CFString, &title)
        return (title as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Full-screen heuristic: an on-screen, layer-0 window of the front app exactly covers a screen.
    static func frontIsFullScreen(pid: pid_t) -> Bool {
        let sizes = NSScreen.screens.map(\.frame.size)
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]]) ?? []
        return list.contains { w in
            guard (w[kCGWindowOwnerPID as String] as? Int32) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
                  let d = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: d) else { return false }
            return sizes.contains(r.size)
        }
    }

    struct Tab: Sendable { var url: String?; var title: String? }
    struct ScriptError: Error { var message: String }

    /// Active tab of ego lite's front window. Incognito windows: URL and title are not recorded.
    nonisolated static func egoActiveTab() -> Result<Tab, ScriptError> {
        let src = """
        tell application id "\(egoBundle)"
          if (count of windows) is 0 then return {"", "", "normal"}
          set w to front window
          return {URL of active tab of w, title of active tab of w, mode of w}
        end tell
        """
        var err: NSDictionary?
        guard let desc = NSAppleScript(source: src)?.executeAndReturnError(&err) else {
            return .failure(ScriptError(message: "\(err?[NSAppleScript.errorNumber] ?? "?") \(err?[NSAppleScript.errorMessage] ?? "")"))
        }
        guard desc.numberOfItems >= 3 else { return .success(Tab()) }
        let url = desc.atIndex(1)?.stringValue, title = desc.atIndex(2)?.stringValue, mode = desc.atIndex(3)?.stringValue
        if mode == "incognito" { return .success(Tab(url: nil, title: "（无痕窗口）")) }
        return .success(Tab(url: url?.isEmpty == false ? url : nil, title: title?.isEmpty == false ? title : nil))
    }

    /// Automation permission for ego lite without prompting. nil = ego lite not running (can't tell).
    nonisolated static func egoAutomationStatus(ask: Bool) -> OSStatus {
        var target = AEAddressDesc()
        let id = egoBundle.data(using: .utf8)!
        _ = id.withUnsafeBytes { AECreateDesc(typeApplicationBundleID, $0.baseAddress, id.count, &target) }
        defer { AEDisposeDesc(&target) }
        return AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, ask)
    }
}

/// Lark / Feishu (Chromium inside): the window title is always "Lark". With AXManualAccessibility on, the
/// page exposes DOM class names; the open chat's name sits in `.chatWindow_chatName`, the left rail's
/// selected AXTabButton says which module is open (消息 / 日历 / 云文档 …). Only that name is read —
/// never message text. The found element is cached; the tree (~1.5k nodes, ~0.1 s) is walked again
/// only when the cached one stops answering, or every 30 s in case Lark re-rendered.
@MainActor
enum LarkChat {
    static let bundles: Set<String> = ["com.larksuite.larkApp", "com.bytedance.macos.feishu"]
    private static var enabled: Set<pid_t> = []
    private static var cache: (pid: pid_t, name: AXUIElement?, tab: AXUIElement?, at: Date)?

    /// "会话：<chat name>" in a chat, the module name elsewhere ("日历"), nil when nothing is readable.
    static func view(pid: pid_t, now: Date = Date()) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        if !enabled.contains(pid) {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            enabled.insert(pid)
        }
        if cache?.pid != pid || now.timeIntervalSince(cache!.at) > 30 || (cache?.tab).map({ text($0) == nil }) ?? true {
            cache = walk(app).map { (pid, $0.name, $0.tab, now) }
        }
        guard let c = cache else { return nil }
        let tab = c.tab.flatMap(text)
        if tab == nil || tab == "消息" || tab == "Messenger", let n = c.name.flatMap(text) { return "会话：" + n }
        if tab == "消息" || tab == "Messenger" {
            // The chat may have been opened after the last walk.
            if let fresh = walk(app) { cache = (pid, fresh.name, fresh.tab, now); if let n = fresh.name.flatMap(text) { return "会话：" + n } }
        }
        return tab
    }

    private static func attr(_ e: AXUIElement, _ a: String) -> AnyObject? { var v: AnyObject?; return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil }

    /// Title / value of the element or of its first text descendant (two levels).
    private static func text(_ e: AXUIElement) -> String? {
        func own(_ e: AXUIElement) -> String? {
            for k in [kAXTitleAttribute, kAXValueAttribute] { if let s = attr(e, k) as? String, !s.trimmingCharacters(in: .whitespaces).isEmpty { return s } }
            return nil
        }
        guard attr(e, kAXRoleAttribute) != nil else { return nil }   // element is gone
        if let s = own(e) { return s }
        for c in attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            if let s = own(c) { return s }
            for g in attr(c, kAXChildrenAttribute) as? [AXUIElement] ?? [] { if let s = own(g) { return s } }
        }
        return nil
    }

    private static func walk(_ app: AXUIElement) -> (name: AXUIElement?, tab: AXUIElement?)? {
        let wins = attr(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        guard let w = (attr(app, kAXFocusedWindowAttribute) as! AXUIElement?) ?? wins.first else { return nil }
        var name: AXUIElement?, tab: AXUIElement?
        var stack = [w], visited = 0
        while let e = stack.popLast(), visited < 4000, name == nil || tab == nil {
            visited += 1
            if name == nil, let cls = attr(e, "AXDOMClassList") as? [String], cls.contains("chatWindow_chatName") { name = e; continue }
            if tab == nil, attr(e, kAXSubroleAttribute) as? String == "AXTabButton", (attr(e, kAXSelectedAttribute) as? Bool) == true { tab = e; continue }
            stack += (attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? []).reversed()
        }
        return name == nil && tab == nil ? nil : (name, tab)
    }
}

