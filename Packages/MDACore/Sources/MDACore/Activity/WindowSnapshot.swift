import CoreGraphics
import Foundation

/// A single front-to-back WindowServer snapshot. Coordinates are global, top left.
public struct WindowSnapshot: Sendable {
    public struct Window: Sendable {
        public let pid: Int32
        public let id: UInt32
        public let frame: CGRect
        public let title: String?
        public let layer: Int

        public init(pid: Int32, id: UInt32, frame: CGRect, title: String?, layer: Int) {
            self.pid = pid
            self.id = id
            self.frame = frame
            self.title = title?.isEmpty == false ? title : nil
            self.layer = layer
        }
    }

    public let windows: [Window]
    public init(_ windows: [Window]) { self.windows = windows }

    public func front(_ pid: Int32) -> Window? {
        windows.first { $0.pid == pid && $0.layer == 0 && $0.frame.width > 40 && $0.frame.height > 40 }
    }

    public func visiblePIDs(on display: CGRect) -> Set<Int32> {
        Set(windows.lazy.filter {
            (0..<1000).contains($0.layer) && $0.frame.width > 40 && $0.frame.height > 40 && $0.frame.intersects(display)
        }.map(\.pid))
    }

    public func crop(pid: Int32, on display: CGRect) -> CGRect? {
        guard display.width > 0, display.height > 0, let window = front(pid),
              window.frame.width >= 200, window.frame.height >= 150 else { return nil }
        let f = window.frame.intersection(display)
        guard !f.isNull else { return nil }
        let r = CGRect(x: (f.minX - display.minX) / display.width, y: (f.minY - display.minY) / display.height,
                       width: f.width / display.width, height: f.height / display.height)
        return r.width < 0.05 || r.height < 0.05 ? nil : r
    }

    public struct Reading: Sendable {
        let window: Window
        let title: String?
        let at: TimeInterval
        public init(window: Window, title: String?, at: TimeInterval) {
            self.window = window
            self.title = title
            self.at = at
        }

        /// A changed raw title can mean a new tab in the same native window.
        public func matches(_ current: Window, now: TimeInterval, maxAge: TimeInterval) -> Bool {
            current.pid == window.pid && current.id == window.id && current.title == window.title
                && (0...maxAge).contains(now - at)
        }

        public func resolvedTitle(for current: Window, now: TimeInterval, maxAge: TimeInterval) -> String? {
            matches(current, now: now, maxAge: maxAge) ? title ?? current.title : current.title
        }
    }
}

/// Slow or inaccessible trees should not trigger a full search on every poll.
public struct ProbeBackoff: Sendable {
    private var delay: TimeInterval = 0
    private var next: TimeInterval = 0
    public init() {}
    public func ready(at now: TimeInterval) -> Bool { now >= next }
    public mutating func record(success: Bool, at now: TimeInterval) {
        delay = success ? 0 : min(30, max(4, delay * 2))
        next = now + delay
    }
}

/// A poll can span several async calls. A click that finished while waiting
/// still invalidates that poll, even after the release cooldown has expired.
public enum PointerQuietPeriod {
    public static func readingAge(sinceRelease: TimeInterval, maxAge: TimeInterval) -> TimeInterval {
        min(maxAge, sinceRelease)
    }

    public static func busy(pressed: Bool, sinceRelease: TimeInterval,
                            sinceDrag: TimeInterval = .infinity, sinceMove: TimeInterval? = nil,
                            elapsed: TimeInterval = 0) -> Bool {
        if pressed || min(sinceRelease, sinceDrag) < max(0.2, elapsed) { return true }
        guard let sinceMove else { return false }
        return sinceMove < 0.12 + max(0, elapsed)
    }
}

/// Coalesce rapid clicks, but don't lose an entire app switch during a long drag.
public struct InteractionGate: Sendable {
    public enum Action: Sendable { case wait, appOnly, full }
    private var since: TimeInterval?
    public init() {}
    public mutating func action(active: Bool, now: TimeInterval) -> Action {
        guard active else {
            since = nil
            return .full
        }
        let start = since ?? now
        if now - start >= 2 {
            since = now
            return .appOnly
        }
        since = start
        return .wait
    }
}

/// A non-activating panel can receive input while NSWorkspace still names
/// the previous application. Keep a short, revocable local signal only.
public struct WidgetInteraction: Sendable {
    private var input: TimeInterval?
    public init() {}
    public mutating func received(at now: TimeInterval) { input = now }
    public mutating func reset() { input = nil }
    public func active(at now: TimeInterval, sinceOtherInput: TimeInterval) -> Bool {
        guard let input else { return false }
        let age = now - input
        return (0..<4).contains(age) && sinceOtherInput + 0.05 >= age
    }
}

extension WindowSnapshot {
    public static let desktopBundle = "mda.desktop"
    public func missingForeground(pid: Int32, bundle: String?, ownPID: Int32) -> String? {
        guard (LarkNavigation.isLark(bundle) || bundle == "com.apple.finder"),
              !windows.isEmpty, front(pid) == nil else { return nil }
        let hasOther = windows.contains { $0.pid != ownPID && $0.layer == 0 && $0.frame.width > 40 && $0.frame.height > 40 }
        return hasOther ? "无可见前台窗口" : "桌面"
    }
}
