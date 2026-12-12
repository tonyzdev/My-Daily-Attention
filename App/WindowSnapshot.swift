import AppKit
import MDACore

extension WindowSnapshot {
    static func current() -> WindowSnapshot? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] else { return nil }
        return WindowSnapshot(list.compactMap { w in
            guard let pid = w[kCGWindowOwnerPID as String] as? Int32,
                  let id = w[kCGWindowNumber as String] as? UInt32,
                  let layer = w[kCGWindowLayer as String] as? Int,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let d = w[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: d)
            else { return nil }
            return Window(pid: pid, id: id, frame: frame, title: w[kCGWindowName as String] as? String, layer: layer)
        })
    }
}

enum PointerActivity {
    static var sinceRelease: TimeInterval {
        min(CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseUp),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .rightMouseUp))
    }

    static func interrupted(since start: TimeInterval, motion: Bool = false) -> Bool {
        // Trackpad-generated drag events can outlast a button-state transition.
        let sinceDrag = min(CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDragged),
                            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .rightMouseDragged))
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        return PointerQuietPeriod.busy(
            pressed: CGEventSource.buttonState(.combinedSessionState, button: .left)
                || CGEventSource.buttonState(.combinedSessionState, button: .right),
            sinceRelease: sinceRelease, sinceDrag: sinceDrag,
            sinceMove: motion ? CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved) : nil,
            elapsed: elapsed)
    }
}
