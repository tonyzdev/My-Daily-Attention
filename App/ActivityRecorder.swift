import AppKit
@preconcurrency import ApplicationServices
import MDACore

/// Polls every 2 s (plus immediately on app/Space switches): front app, window title (WindowServer, then AX if needed),
/// ego lite active tab (AppleScript, only while ego lite is frontmost), idle seconds, lock/sleep, full-screen.
/// Samples go through the pure `ActivitySegmenter`; closed segments are appended to the raw layer.
@MainActor
final class ActivityRecorder {
    nonisolated static let egoBundle = "com.citrolabs.ego.lite"
    static let pollInterval: TimeInterval = 2

    private var segmenter = ActivitySegmenter()
    private var timer: Timer?
    private var locked = false
    private var widget = WidgetInteraction()

    private func widgetSample() {
        pending?.cancel()
        pending = nil
        reading = nil
        finish(ActivitySample(at:Date(),bundleID:Bundle.main.bundleIdentifier,
                              appName:"My Daily Attention",windowTitle:"桌面组件"))
    }

    private func localInput(_ event: NSEvent) {
        guard running, !locked else { return }
        guard event.window is WidgetPanel else { widget.reset(); return }
        widget.received(at:event.timestamp)
        if lastSample?.windowTitle != "桌面组件" || lastSample?.bundleID != Bundle.main.bundleIdentifier {
            widgetSample()
        }
    }
    private let titles = TitleProbe()
    private var pending: Task<Void, Never>?
    private var retry: Timer?
    private var waitingForQuietPID: pid_t?
    private(set) var reading: WindowSnapshot.Reading?
    private var gate = InteractionGate()
    private var scriptRunning = false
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
            MainActor.assumeIsolated { self?.widget.reset(); self?.tick() }
        })
        observers.append(ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.widget.reset(); self?.segmenter.mark("space_switch"); self?.tick() }
        })
        for (name, lock) in [(NSWorkspace.willSleepNotification, true), (NSWorkspace.screensDidSleepNotification, true),
                             (NSWorkspace.didWakeNotification, false), (NSWorkspace.screensDidWakeNotification, false)] {
            observers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.widget.reset(); self?.locked = lock; self?.tick() }
            })
        }
        let dnc = DistributedNotificationCenter.default()
        for (name, lock) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            observers.append(dnc.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.widget.reset(); self?.locked = lock; self?.tick() }
            })
        }
        if Self.axTrusted, let g = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.keyCount += 1 }
        }) { keyMonitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in self?.keyCount += 1; return e }) { keyMonitors.append(l) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown,.rightMouseDown,.keyDown,.scrollWheel], handler: { [weak self] event in
            MainActor.assumeIsolated { self?.localInput(event) }
            return event
        }) { keyMonitors.append(local) }
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    func stop() {
        guard running else { return }
        running = false
        widget.reset()
        gate = InteractionGate()
        keyCount = 0
        pending?.cancel()
        pending = nil
        retry?.invalidate()
        retry = nil
        reading = nil
        lastSample = nil
        timer?.invalidate(); timer = nil
        for o in observers { NSWorkspace.shared.notificationCenter.removeObserver(o); DistributedNotificationCenter.default().removeObserver(o) }
        observers = []
        keyMonitors.forEach(NSEvent.removeMonitor); keyMonitors = []
        sink(segmenter.stop(at: Date()))
    }

    private func deferSample(forProbe pid: pid_t? = nil) {
        waitingForQuietPID = pid
        reading = nil
        retry?.invalidate()
        retry = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func tick() {
        guard running else { return }
        let retrying = retry != nil
        retry?.invalidate()
        retry = nil
        let front = NSWorkspace.shared.frontmostApplication
        let bundle = front?.bundleIdentifier
        let pid = front?.processIdentifier
        if locked || lastSample?.bundleID != bundle { reading = nil }
        let now = ProcessInfo.processInfo.systemUptime
        if !locked, widget.active(at:now,sinceOtherInput:.infinity) {
            let elapsed = [CGEventType.leftMouseDown,.rightMouseDown,.keyDown,.scrollWheel].map {
                CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType:$0)
            }.min() ?? 0
            if widget.active(at:now,sinceOtherInput:elapsed) { widgetSample(); return }
            widget.reset()
        }
        // Give a moving pointer the first chance to start a drag, before
        // enumerating windows. On a retry allow cheap native titles through.
        let requiresQuiet = TitleProbe.isLark(bundle) || bundle == Self.egoBundle ||
            (retrying && waitingForQuietPID == pid)
        let busy = !locked && PointerActivity.interrupted(since: now, motion: !retrying || requiresQuiet)
        let action = gate.action(active: busy, now: now)
        if action != .full {
            // Coalesce activation, Space changes and timer firings into one post-drag read.
            pending?.cancel()
            pending = nil
            deferSample(forProbe: requiresQuiet ? pid : nil)
            if action == .appOnly, lastSample == nil || lastSample?.locked == true || lastSample?.bundleID != bundle {
                finish(ActivitySample(at: Date(), bundleID: bundle, appName: front?.localizedName))
            }
            return
        }
        // A slow browser must not build up a backlog of Apple events.
        if !locked, bundle == Self.egoBundle, scriptRunning, pending?.isCancelled == false { return }
        pending?.cancel()
        let snapshot = locked ? nil : WindowSnapshot.current()
        let window = pid.flatMap { snapshot?.front($0) }
        let mouse = NSEvent.mouseLocation
        var sample = ActivitySample(
            at: Date(), bundleID: bundle, appName: front?.localizedName,
            windowTitle: window?.title,
            idleSeconds: CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!),
            locked: locked, fullScreen: window.map { w in NSScreen.screens.contains { $0.frame.size == w.frame.size } } ?? false,
            mouse: [mouse.x, mouse.y],
            mediaPlaying: !locked && (front.map { MediaPlayback.frontAppIsPlayingVideo($0) } ?? false))
        sample.windowID = window?.id
        if locked || PrivacyRules.isSensitive(bundle) {
            sample.windowTitle = nil
            reading = nil
            finish(sample)
            return
        }
        if sample.idleSeconds >= ActivitySegmenter.idleThreshold && !sample.mediaPlaying {
            reading = nil
            sample.windowTitle = nil
            finish(sample)
            return
        }
        if let pid, let label = snapshot?.missingForeground(pid:pid,bundle:bundle,ownPID:ProcessInfo.processInfo.processIdentifier) {
            reading = nil
            sample.bundleID = WindowSnapshot.desktopBundle
            sample.appName = label
            sample.windowTitle = nil
            finish(sample)
            return
        }
        // Native titles (including Codex) require no remote calls and remain
        // usable during ordinary mouse movement. Defer expensive probes only.
        let probe = pid != ProcessInfo.processInfo.processIdentifier &&
            TitleProbe.needsProbe(window: window, bundle: bundle, appName: sample.appName)
        let quiet = probe || bundle == Self.egoBundle
        if PointerActivity.interrupted(since: now, motion: quiet) { deferSample(forProbe: quiet ? pid : nil); return }
        let electron = probe && (front.map(Self.isElectron) ?? false)
        pending = Task(priority: .utility) { [weak self, titles, claudeSessions] in
            if let pid, probe {
                sample.windowTitle = await titles.resolve(pid: pid, window: window, bundle: bundle,
                                                          appName: sample.appName, electron: electron, since: now)
            }
            guard !Task.isCancelled, let self else { return }
            // A click during an AX query can invalidate its result. Use the
            // same coalesced retry as a click at the start of a poll.
            if PointerActivity.interrupted(since: now, motion: quiet) { deferSample(forProbe: quiet ? pid : nil); return }
            if bundle == Self.egoBundle {
                guard !scriptRunning else { return }
                scriptRunning = true
                let result = await withCheckedContinuation { continuation in
                    scriptQueue.async { continuation.resume(returning: Self.egoActiveTab()) }
                }
                scriptRunning = false
                guard !Task.isCancelled else { return }
                if PointerActivity.interrupted(since: now, motion: true) { deferSample(forProbe: pid); return }
                switch result {
                case .success(let tab): sample.url = tab.url; sample.tabTitle = tab.title; lastScriptError = nil
                case .failure(let e): lastScriptError = e.message
                }
            }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { tick(); return }
            sample.workspace = claudeSessions.workspace(forWindowTitle: sample.windowTitle)
            reading = bundle == Self.egoBundle && lastScriptError != nil ? nil : window.map { WindowSnapshot.Reading(window: $0, title: sample.windowTitle, at: now) }
            finish(sample)
        }
    }

    private func finish(_ raw: ActivitySample) {
        var sample = raw
        sample.keys = keyCount
        lastKeys = keyCount
        keyCount = 0
        ingest(sample)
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

    private static var electron: [pid_t: Bool] = [:]
    static func isElectron(_ app: NSRunningApplication) -> Bool {
        if let v = electron[app.processIdentifier] { return v }
        let v = app.bundleURL.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path) } ?? false
        electron[app.processIdentifier] = v
        return v
    }

    struct Tab: Sendable { var url: String?; var title: String? }
    struct ScriptError: Error { var message: String }

    /// Active tab of ego lite's front window. Incognito windows: URL and title are not recorded.
    nonisolated static func egoActiveTab() -> Result<Tab, ScriptError> {
        guard egoAutomationStatus(ask: false) == noErr else {
            return .failure(ScriptError(message: "未授权读取 ego lite 标签页"))
        }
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

    static func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// Only an explicit button press should pass ask: true.
    nonisolated static func egoAutomationStatus(ask: Bool) -> OSStatus {
        var target = AEAddressDesc()
        let id = egoBundle.data(using: .utf8)!
        _ = id.withUnsafeBytes { AECreateDesc(typeApplicationBundleID, $0.baseAddress, id.count, &target) }
        defer { AEDisposeDesc(&target) }
        return AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, ask)
    }
}
