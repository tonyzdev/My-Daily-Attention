import Foundation
import GRDB

/// One poll of "what is the user doing right now". Produced by the App (NSWorkspace / AX / AppleScript).
public struct ActivitySample: Sendable, Equatable {
    public var at: Date
    public var bundleID: String?
    public var appName: String?
    public var windowTitle: String?
    public var url: String?
    public var tabTitle: String?
    public var idleSeconds: Double
    public var locked: Bool
    public var fullScreen: Bool
    public var mouse: [Double]?
    /// The front app is playing video (it holds a "keep the display awake" power assertion).
    public var mediaPlaying: Bool
    /// Key presses since the previous sample (count only; which keys is never recorded).
    public var keys: Int = 0
    /// Claude Code session's folder name ("a-share-quant"), from the desktop app's session list.
    public var workspace: String?
    /// Ephemeral, only used to notice same-title foreground window changes.
    public var windowID: UInt32?
    public init(at: Date, bundleID: String?, appName: String?, windowTitle: String? = nil, url: String? = nil,
                tabTitle: String? = nil, idleSeconds: Double = 0, locked: Bool = false, fullScreen: Bool = false,
                mouse: [Double]? = nil, mediaPlaying: Bool = false) {
        self.at = at; self.bundleID = bundleID; self.appName = appName; self.windowTitle = windowTitle; self.url = url
        self.tabTitle = tabTitle; self.idleSeconds = idleSeconds; self.locked = locked; self.fullScreen = fullScreen; self.mouse = mouse
        self.mediaPlaying = mediaPlaying
    }
    /// No keyboard/mouse, but watching a video: still at the computer.
    public var watching: Bool { mediaPlaying && idleSeconds >= ActivitySegmenter.idleThreshold }
}

/// A closed stretch, ready to append to `activity_segments` (raw layer, never updated).
public struct SegmentDraft: Sendable, Equatable {
    public var id: String = IDs.new()
    public var start: Date
    public var end: Date
    public var bundleID: String?
    public var appName: String?
    public var windowTitle: String?
    public var url: String?
    public var tabTitle: String?
    /// app_switch / title_change / space_switch / continue / idle / locked / return / start
    public var event: String
    public var idleSeconds: Double?
    public var extra: [String: String]

    public var isAway: Bool { event == "idle" || event == "locked" }

    public static func == (a: SegmentDraft, b: SegmentDraft) -> Bool {
        a.start == b.start && a.end == b.end && a.bundleID == b.bundleID && a.windowTitle == b.windowTitle
            && a.url == b.url && a.event == b.event
    }
}

/// Pure state machine: samples in, closed segments out. Because the raw layer is append-only, an open
/// segment is only written when it ends, or every `flushEvery` seconds as a "continue" chunk (so a crash
/// loses at most one chunk). Consecutive chunks with the same key are merged again in subtitles.
public struct ActivitySegmenter: Sendable {
    public static let idleThreshold: TimeInterval = 120
    public static let flushEvery: TimeInterval = 60
    /// Video with no input for longer than this is treated as away (autoplay / fell asleep).
    public static let maxWatchIdle: TimeInterval = 3 * 3600

    struct Open: Sendable {
        var key: Key
        var start: Date
        var event: String
        var sample: ActivitySample
        var watched = false
        var keys = 0
    }
    enum Key: Equatable, Sendable {
        case active(bundle: String?, title: String?, url: String?)
        case away(String)
    }

    var open: Open?
    var pendingEvent: String?
    public init() {}

    /// The next boundary was caused by this (e.g. "space_switch").
    public mutating func mark(_ event: String) { pendingEvent = event }

    static func clean(_ s: ActivitySample) -> ActivitySample {
        var s = s
        if PrivacyRules.isSensitive(s.bundleID) { s.windowTitle = nil; s.url = nil; s.tabTitle = nil }
        return s
    }

    static func key(_ s: ActivitySample) -> Key {
        if s.locked { return .away("locked") }
        if s.idleSeconds >= idleThreshold, !(s.mediaPlaying && s.idleSeconds < maxWatchIdle) { return .away("idle") }
        return .active(bundle: s.bundleID, title: s.windowTitle, url: s.url)
    }

    public mutating func ingest(_ raw: ActivitySample) -> [SegmentDraft] {
        let s = Self.clean(raw)
        let k = Self.key(s)
        // Keys typed since the last sample happened in the stretch that is open now.
        if s.keys > 0 { open?.keys += s.keys }
        guard var cur = open else {
            let start: Date
            if case .away("idle") = k { start = s.at.addingTimeInterval(-s.idleSeconds) } else { start = s.at }
            open = Open(key: k, start: start, event: pendingEvent ?? (k == .away("idle") ? "idle" : "start"), sample: s, watched: s.watching)
            if case .away(let r) = k { open?.event = r }
            pendingEvent = nil
            return []
        }
        // Two full-screen Codex windows can have exactly the same title.
        let switchedSpace = pendingEvent == "space_switch" && s.bundleID == CodexWorkspace.bundle && !s.locked && s.idleSeconds < Self.idleThreshold
        let changedWindow = s.bundleID == CodexWorkspace.bundle && s.windowID != nil &&
            cur.sample.windowID != nil && s.windowID != cur.sample.windowID
        if k != cur.key || switchedSpace || changedWindow {
            var boundary = s.at
            var event: String
            switch (cur.key, k) {
            case (_, .away(let reason)):
                event = reason
                if reason == "idle" { boundary = s.at.addingTimeInterval(-s.idleSeconds) }
            case (.away, .active):
                event = "return"
                boundary = s.at.addingTimeInterval(-min(s.idleSeconds, s.at.timeIntervalSince(cur.start)))
            case (.active(let b0, _, _), .active(let b1, _, _)):
                event = pendingEvent ?? (b0 != b1 ? "app_switch" : "title_change")
            }
            boundary = min(max(boundary, cur.start), s.at)
            var out: [SegmentDraft] = []
            if boundary.timeIntervalSince(cur.start) >= 0.5 { out.append(Self.draft(cur, end: boundary)) }
            if case .active = k, let p = pendingEvent, event != "return" { event = p }
            if changedWindow && k == cur.key { event = "window_change" }
            open = Open(key: k, start: boundary, event: event, sample: s, watched: s.watching)
            pendingEvent = nil
            return out
        }
        // Same key: keep the latest sample's extras (fullscreen, mouse) and flush periodically.
        cur.sample.fullScreen = cur.sample.fullScreen || s.fullScreen
        cur.watched = cur.watched || s.watching
        if let id=s.windowID {cur.sample.windowID=id}
        cur.sample.mediaPlaying = s.mediaPlaying
        cur.sample.mouse = s.mouse
        cur.sample.tabTitle = s.tabTitle ?? cur.sample.tabTitle
        cur.sample.appName = s.appName ?? cur.sample.appName
        if s.at.timeIntervalSince(cur.start) >= Self.flushEvery {
            let d = Self.draft(cur, end: s.at)
            open = Open(key: cur.key, start: s.at, event: cur.key == .away("idle") || cur.key == .away("locked") ? cur.event : "continue",
                        sample: s, watched: s.watching)
            return [d]
        }
        open = cur
        return []
    }

    /// Close whatever is open (quit, pause).
    public mutating func stop(at: Date) -> [SegmentDraft] {
        defer { open = nil; pendingEvent = nil }
        guard let cur = open, at.timeIntervalSince(cur.start) >= 0.5 else { return [] }
        return [Self.draft(cur, end: at)]
    }

    static func draft(_ o: Open, end: Date) -> SegmentDraft {
        var extra: [String: String] = [:]
        if o.sample.fullScreen { extra["fullscreen"] = "1" }
        if o.watched || (o.sample.bundleID == ForegroundEvidence.wechat && o.sample.mediaPlaying) {
            extra["watching"] = "1"
        }
        if o.keys > 0 { extra["keys"] = "\(o.keys)" }
        if let m = o.sample.mouse, m.count == 2 { extra["mouse"] = "\(Int(m[0])),\(Int(m[1]))" }
        if let w = o.sample.workspace { extra["workspace"] = w }
        switch o.key {
        case .away(let r):
            return SegmentDraft(start: o.start, end: end, bundleID: nil, appName: nil, windowTitle: nil, url: nil, tabTitle: nil,
                                event: o.event == "continue" ? r : o.event, idleSeconds: r == "idle" ? end.timeIntervalSince(o.start) : nil,
                                extra: extra)
        case .active(let b, let t, let u):
            return SegmentDraft(start: o.start, end: end, bundleID: b, appName: o.sample.appName, windowTitle: t, url: u,
                                tabTitle: o.sample.tabTitle, event: o.event, idleSeconds: nil, extra: extra)
        }
    }
}

public extension SegmentDraft {
    func insert(_ db: Database) throws {
        try db.execute(sql: """
            INSERT INTO activity_segments (id, start_at, end_at, app_bundle_id, app_name, window_title, url, tab_title, event, idle_seconds, extra)
            VALUES (?,?,?,?,?,?,?,?,?,?,?)
            """, arguments: [id, start.unix, end.unix, bundleID, appName, windowTitle, url, tabTitle, event, idleSeconds,
                             extra.isEmpty ? nil : try JSON.string(extra)])
    }
}
