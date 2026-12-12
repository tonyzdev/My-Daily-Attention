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
    static var active: Bool {
        CGEventSource.buttonState(.combinedSessionState, button: .left)
            || CGEventSource.buttonState(.combinedSessionState, button: .right)
            || CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseUp) < 0.2
            || CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .rightMouseUp) < 0.2
    }
}
