import AppKit
import Carbon.HIToolbox
import MDACore
import ScreenCaptureKit

/// Periodic screenshots of the display the user is working on (the one holding the front app's
/// window, else the one under the mouse). Exclusions are decided *before* capturing; this App's own
/// windows are filtered out of the image. Everything after capture is MDACore's ScreenshotPipeline.
@MainActor
final class Screenshotter {
    private var timer: Timer?
    private var inFlight = false
    let pipeline: ScreenshotPipeline
    let context: () -> (incognito: Bool, url: String?)
    private(set) var running = false
    private(set) var skips: [String: Int] = [:]
    private(set) var lastError: String?

    init(pipeline: ScreenshotPipeline, context: @escaping () -> (incognito: Bool, url: String?)) {
        self.pipeline = pipeline; self.context = context
    }

    static var interval: TimeInterval {
        let v = UserDefaults.standard.double(forKey: "shot.interval")
        return v >= 5 ? v : 30
    }
    static var userExcluded: Set<String> {
        Set((UserDefaults.standard.string(forKey: "shot.excluded") ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }

    func start() {
        guard !running else { return }
        running = true
        reschedule()
    }

    func reschedule() {
        timer?.invalidate()
        guard running else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func stop() { running = false; timer?.invalidate(); timer = nil }

    func tick() {
        guard running, !inFlight, CGPreflightScreenCaptureAccess() else { return }
        let front = NSWorkspace.shared.frontmostApplication
        let screen = Self.targetScreen(frontPID: front?.processIdentifier)
        let ctx = context()
        let decision = ScreenshotRules.decide(frontBundle: front?.bundleIdentifier,
                                              visibleBundles: Self.visibleBundles(on: screen.frame),
                                              url: front?.bundleIdentifier == ActivityRecorder.egoBundle ? ctx.url : nil,
                                              incognito: front?.bundleIdentifier == ActivityRecorder.egoBundle && ctx.incognito,
                                              userExcluded: Self.userExcluded, paused: false)
        if case .skip(let reason) = decision {
            let k = reason.split(separator: ":").first.map(String.init) ?? reason
            skips[k, default: 0] += 1
            SelfTest.log("shot skip \(reason)")
            return
        }
        inFlight = true
        let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? CGMainDisplayID()
        let bundle = front?.bundleIdentifier
        let appName = front?.localizedName
        // Same title the recorder would give this window (Claude session, Lark chat …), read now, at capture.
        let title = front.flatMap { ActivityRecorder.windowTitle(of: $0) }
        let ocrRect = front.flatMap { Self.frontWindowRect(pid: $0.processIdentifier, displayID: displayID) }
        let pipeline = self.pipeline
        Task.detached(priority: .utility) {
            let r: Result<ScreenshotPipeline.Outcome, Error>
            do {
                let at = Date()   // capture start, not when OCR finishes
                let img = try await Self.capture(displayID: displayID)
                r = .success(try await pipeline.process(img, at: at, bundleID: bundle, appName: appName, windowTitle: title, ocrRect: ocrRect))
            } catch { r = .failure(error) }
            await MainActor.run {
                self.inFlight = false
                switch r {
                case .success(let o): self.lastError = nil; SelfTest.log("shot \(o.duplicate ? "dup" : "kept") ocr=\(o.ocrChars) app=\(bundle ?? "-")")
                case .failure(let e): self.lastError = "\(e)"; SelfTest.log("shot error \(e)")
                }
            }
        }
    }

    nonisolated static func capture(displayID: CGDirectDisplayID) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw NSError(domain: "MDA", code: 1, userInfo: [NSLocalizedDescriptionKey: "no display"])
        }
        let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
        let cfg = SCStreamConfiguration()
        let scale = Int(filter.pointPixelScale)
        cfg.width = display.width * max(scale, 1)
        cfg.height = display.height * max(scale, 1)
        cfg.showsCursor = false
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
    }

    /// The front app's focused window on that display, normalised to the display (origin top-left), so OCR
    /// reads that window only — not the menu bar, the clock or windows behind it. nil: read the whole image.
    static func frontWindowRect(pid: pid_t, displayID: CGDirectDisplayID) -> CGRect? {
        guard pid != ProcessInfo.processInfo.processIdentifier else { return nil }   // our own windows aren't in the image
        var frame: CGRect?
        if AXIsProcessTrusted() {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.25)
            var w: AnyObject?, p: AnyObject?, s: AnyObject?
            if AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &w) == .success, let win = w {
                let e = win as! AXUIElement
                var pt = CGPoint.zero, sz = CGSize.zero
                if AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &p) == .success,
                   AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &s) == .success,
                   AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) {
                    frame = CGRect(origin: pt, size: sz)   // global, top-left origin (same as CG)
                }
            }
        }
        let db = CGDisplayBounds(displayID)
        if frame == nil || frame!.width < 200 || frame!.height < 150 {
            // The front app's own window; failing that (a player with no window up front, …) the topmost
            // normal window on this display — what the user is looking at. List order is front to back.
            let me = ProcessInfo.processInfo.processIdentifier
            let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]]) ?? []
            let wins: [(pid: Int32, r: CGRect)] = list.compactMap { w in
                guard let p = w[kCGWindowOwnerPID as String] as? Int32, p != me, (w[kCGWindowLayer as String] as? Int) == 0,
                      (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                      let d = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: d),
                      r.width >= 200, r.height >= 150, r.intersects(db) else { return nil }
                return (p, r)
            }
            frame = (wins.first { $0.pid == pid } ?? wins.first)?.r
        }
        guard let f = frame else { return nil }
        guard db.width > 0, db.height > 0 else { return nil }
        let r = CGRect(x: (f.minX - db.minX) / db.width, y: (f.minY - db.minY) / db.height,
                       width: f.width / db.width, height: f.height / db.height).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        return r.isNull || r.width < 0.05 || r.height < 0.05 ? nil : r
    }

    static func targetScreen(frontPID: pid_t?) -> NSScreen {
        let screens = NSScreen.screens
        let primaryH = screens.first?.frame.height ?? 0
        if let pid = frontPID {
            let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]]) ?? []
            if let w = list.first(where: { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }),
               let d = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: d) {
                let center = NSPoint(x: r.midX, y: primaryH - r.midY)   // CG (top-left) → Cocoa
                if let s = screens.first(where: { $0.frame.contains(center) }) { return s }
            }
        }
        return screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main ?? screens[0]
    }

    /// Bundles owning a visible window (any normal or floating layer) on that screen.
    static func visibleBundles(on frame: NSRect) -> Set<String> {
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let cgFrame = CGRect(x: frame.minX, y: primaryH - frame.maxY, width: frame.width, height: frame.height)
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]]) ?? []
        var out: Set<String> = []
        for w in list {
            guard let layer = w[kCGWindowLayer as String] as? Int, layer >= 0, layer < 1000,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let d = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: d),
                  r.width > 40, r.height > 40, r.intersects(cgFrame),
                  let pid = w[kCGWindowOwnerPID as String] as? Int32,
                  let b = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { continue }
            out.insert(b)
        }
        return out
    }
}

/// Global "暂停记录" hotkey: ⌃⌥⌘P (Carbon hotkey: no extra permission needed).
@MainActor
final class PauseHotKey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    static var action: (() -> Void)?

    func register(_ action: @escaping () -> Void) {
        Self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { PauseHotKey.action?() } }
            return noErr
        }, 1, &spec, nil, &handler)
        let id = EventHotKeyID(signature: OSType(0x4D444150), id: 1)   // 'MDAP'
        RegisterEventHotKey(UInt32(kVK_ANSI_P), UInt32(cmdKey | optionKey | controlKey), id, GetApplicationEventTarget(), 0, &ref)
    }
}
