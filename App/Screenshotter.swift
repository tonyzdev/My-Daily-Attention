import AppKit
import Carbon.HIToolbox
import MDACore
import Observation
import ScreenCaptureKit

/// Periodic screenshots of the display the user is working on (the one holding the front app's
/// window, else the one under the mouse). Exclusions are decided *before* capturing; this App's own
/// windows are filtered out of the image. Everything after capture is MDACore's ScreenshotPipeline.
@MainActor @Observable
final class Screenshotter {
    var recordingWidget = false
    private var timer: Timer?
    private var inFlight = false
    private var retry: Timer?
    let pipeline: ScreenshotPipeline
    let context: () -> (reading: WindowSnapshot.Reading?, incognito: Bool, url: String?)
    private(set) var running = false
    private(set) var skips: [String: Int] = [:]
    private(set) var lastError: String?

    init(pipeline: ScreenshotPipeline, context: @escaping () -> (reading: WindowSnapshot.Reading?, incognito: Bool, url: String?)) {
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
        retry?.invalidate(); retry = nil
        timer?.invalidate()
        guard running else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func stop() { running = false; reschedule() }

    private func retryAfterInteraction() {
        guard running else { return }
        retry?.invalidate()
        retry = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func tick() {
        guard running, !recordingWidget, !inFlight, CGPreflightScreenCaptureAccess() else { return }
        retry?.invalidate()
        retry = nil
        let now = ProcessInfo.processInfo.systemUptime
        if PointerActivity.interrupted(since: now, motion: true) { retryAfterInteraction(); return }
        guard let front = NSWorkspace.shared.frontmostApplication,
              let snapshot = WindowSnapshot.current(), !snapshot.windows.isEmpty else { return }
        let pid = front.processIdentifier
        if snapshot.missingForeground(pid:pid,bundle:front.bundleIdentifier,ownPID:ProcessInfo.processInfo.processIdentifier) != nil { return }
        let window = snapshot.front(pid)
        let screens = NSScreen.screens
        let primaryH = screens.first?.frame.height ?? 0
        let center = window.map { NSPoint(x: $0.frame.midX, y: primaryH - $0.frame.midY) } ?? NSEvent.mouseLocation
        guard let screen = screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main,
              let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return }
        let display = CGDisplayBounds(displayID)
        let visible = Set(snapshot.visiblePIDs(on: display).compactMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier })
        let ctx = context()
        // The same window may hold a different chat after a click.
        let maxAge = ActivityRecorder.pollInterval + 0.5
        let age = PointerQuietPeriod.readingAge(sinceRelease: PointerActivity.sinceRelease, maxAge: maxAge)
        let fresh = window.map { ctx.reading?.matches($0, now: now, maxAge: age) == true } ?? false
        // Wait for the recorder to identify the new conversation, with a
        // bounded fallback for unavailable titles and missing AX permission.
        if !fresh, age < maxAge,
           TitleProbe.isLark(front.bundleIdentifier) || front.bundleIdentifier == ActivityRecorder.egoBundle {
            retryAfterInteraction()
            return
        }
        // Never reuse a different browser window's privacy context.
        if front.bundleIdentifier == ActivityRecorder.egoBundle {
            guard fresh else { return }
        }
        let decision = ScreenshotRules.decide(frontBundle: front.bundleIdentifier,
                                              visibleBundles: visible,
                                              url: front.bundleIdentifier == ActivityRecorder.egoBundle ? ctx.url : nil,
                                              incognito: front.bundleIdentifier == ActivityRecorder.egoBundle && ctx.incognito,
                                              userExcluded: Self.userExcluded, paused: false)
        if case .skip(let reason) = decision {
            let k = reason.split(separator: ":").first.map(String.init) ?? reason
            skips[k, default: 0] += 1
            SelfTest.log("shot skip \(reason)")
            return
        }
        inFlight = true
        let bundle = front.bundleIdentifier
        let appName = front.localizedName
        let title = window.flatMap { ctx.reading?.resolvedTitle(for: $0, now: now, maxAge: age) ?? $0.title }
        let ocrRect = snapshot.crop(pid: pid, on: display)
        let pipeline = self.pipeline
        Task.detached(priority: .utility) {
            let r: Result<ScreenshotPipeline.Outcome, Error>
            do {
                let at = Date()   // capture start, not when OCR finishes
                guard let img = try await Self.capture(displayID: displayID, since: now),
                      !PointerActivity.interrupted(since: now, motion: true) else {
                    await MainActor.run {
                        self.inFlight = false
                        self.retryAfterInteraction()
                    }
                    return
                }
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

    nonisolated static func capture(displayID: CGDirectDisplayID, since start: TimeInterval) async throws -> CGImage? {
        guard !PointerActivity.interrupted(since: start, motion: true) else { return nil }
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
        guard !PointerActivity.interrupted(since: start, motion: true) else { return nil }
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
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
