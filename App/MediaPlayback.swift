import AppKit
import Darwin
import IOKit.pwr_mgt

/// "Is the front app playing video?" Video players and browsers playing a video hold a power assertion that keeps
/// the display awake (Chromium "Video Wake Lock", Safari, IINA, bilibili…). Only assertions owned by the front app
/// or one of its helper processes (inside its bundle) count, so `caffeinate -d` or a background app doesn't.
/// Audio-only playback (music) takes a system-sleep assertion, not a display one, and doesn't count.
enum MediaPlayback {
    static let displayTypes: Set<String> = ["PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion"]

    static func frontAppIsPlayingVideo(_ app: NSRunningApplication) -> Bool {
        guard let bundlePath = app.bundleURL?.path else { return false }
        var ref: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&ref) == kIOReturnSuccess,
              let dict = ref?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return false }
        for (pidNum, list) in dict where list.contains(where: { displayTypes.contains($0[kIOPMAssertionTypeKey] as? String ?? "") }) {
            let pid = pidNum.int32Value
            if pid == app.processIdentifier || path(of: pid)?.hasPrefix(bundlePath + "/") == true { return true }
        }
        return false
    }

    static func path(of pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
