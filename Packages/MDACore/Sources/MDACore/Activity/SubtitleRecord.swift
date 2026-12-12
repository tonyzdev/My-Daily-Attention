import Foundation

/// The subtitle stretch as structured data for the model: every fact has a named field (app, window title,
/// Claude Code session + workspace, Lark chat, web page, typing, screen text by region) instead of being
/// glued into one "a | b | c / d" string. The human-facing `Line.text` is unchanged.
public struct SubtitleRecord: Sendable, Equatable, Codable {
    /// activity: one app/window; away: user not at the computer; rapid_switching: several short stretches folded.
    public var type: String
    /// away only: no_input (idle) / locked_or_asleep.
    public var away_reason: String?
    public var activity: Activity?
    /// rapid_switching only: each distinct app/window, with seconds spent, in order of first appearance.
    public var switching_between: [Activity]?
    /// Text read from the last screenshot taken during this stretch (local OCR of the front window; may have typos).
    public var screen: Screen?

    public struct Activity: Sendable, Equatable, Codable {
        public var app: String?
        public var bundle_id: String?
        public var seconds: Int?
        public var window_title: String?
        /// An existing work line ID, never a local folder path or session identifier.
        public var codex_sphere_id: String?
        public var claude_code: ClaudeCode?
        public var lark: Lark?
        public var web: Web?
        public var typing: Typing?
        public var fullscreen: Bool?
        /// No keyboard/mouse but a video is playing: the user is watching, not away.
        public var watching_video: Bool?
        /// Password manager etc.: title and URL deliberately not recorded.
        public var private_app_title_hidden: Bool?
    }
    public struct ClaudeCode: Sendable, Equatable, Codable {
        public var session_title: String?
        /// Folder (project) the session works in.
        public var workspace: String?
    }
    public struct Lark: Sendable, Equatable, Codable {
        /// The open group or direct chat.
        public var chat: String?
        /// Another Lark module when no chat is open (日历, 云文档 …).
        public var module: String?
    }
    public struct Web: Sendable, Equatable, Codable {
        public var host: String?
        public var url: String?
        public var tab_title: String?
    }
    public struct Typing: Sendable, Equatable, Codable {
        public var keystrokes: Int
        public var keys_per_minute: Int
    }
    public struct Screen: Sendable, Equatable, Codable {
        public var captured_at: String
        /// Main pane of the window (the column with the most text).
        public var main: [String]?
        /// Wide line(s) across the top of the window (title bar, tabs).
        public var top_bar: [String]?
        /// Other columns (session lists, chat lists, preview panes), left to right.
        public var side_panels: [[String]]?
    }

    static let maxScreenLines = 60, maxLineChars = 200

    static func make(_ g: [SegmentRow], shot: ShotRow?) -> SubtitleRecord {
        let s = g[0]
        if s.isAway { return SubtitleRecord(type: "away", away_reason: s.event == "locked" ? "locked_or_asleep" : "no_input") }
        var r: SubtitleRecord
        var keys: [String: Int] = [:], order: [String] = []
        for x in g { if keys[x.mergeKey] == nil { order.append(x.mergeKey) }; keys[x.mergeKey, default: 0] += 1 }
        if order.count > 1 {
            r = SubtitleRecord(type: "rapid_switching")
            r.switching_between = order.map { k in
                let part = g.filter { $0.mergeKey == k }
                var a = activity(part)
                a.seconds = Int(part.reduce(0) { $0 + $1.end_at - $1.start_at }.rounded())
                return a
            }
        } else {
            r = SubtitleRecord(type: "activity", activity: activity(g))
        }
        r.screen = shot.flatMap(screen)
        return r
    }

    static func activity(_ g: [SegmentRow]) -> Activity {
        let s = g[0]
        var a = Activity(app: s.app_name, bundle_id: s.app_bundle_id)
        // A title that is just the app's name says nothing.
        let title = s.window_title.flatMap { $0.isEmpty || $0 == s.app_name ? nil : $0 }
        let ws = SubtitleBatcher.extraValue(s, "workspace")
        let isLark = (s.app_bundle_id ?? "").localizedCaseInsensitiveContains("lark") || (s.app_bundle_id ?? "").localizedCaseInsensitiveContains("feishu")
        if s.app_bundle_id == CodexWorkspace.bundle {
            a.window_title = title.map { SubtitleBatcher.trim($0, 300) }
            a.codex_sphere_id = s.codexSphere
        } else if let session = ClaudeSessionIndex.sessionTitle(fromWindowTitle: title) {
            a.claude_code = ClaudeCode(session_title: session, workspace: ws)
        } else if isLark, let t = title {
            a.lark = t.hasPrefix("会话：") ? Lark(chat: String(t.dropFirst(3))) : (t == "Lark" ? nil : Lark(module: t))
        } else {
            a.window_title = title.map { SubtitleBatcher.trim($0, 300) }
            if let ws { a.claude_code = ClaudeCode(workspace: ws) }
        }
        if s.url != nil || (s.tab_title.map { !$0.isEmpty && $0 != title } ?? false) {
            a.web = Web(host: s.url.flatMap { URL(string: $0)?.host() }, url: s.url.map { SubtitleBatcher.trim($0, 300) },
                        tab_title: s.tab_title.flatMap { $0.isEmpty ? nil : $0 })
        }
        let n = g.reduce(0) { $0 + SubtitleBatcher.keyCount($1) }
        if n > 0 {
            let mins = max((g.map(\.end_at).max()! - s.start_at) / 60, 1)
            a.typing = Typing(keystrokes: n, keys_per_minute: Int((Double(n) / mins).rounded()))
        }
        if g.contains(where: { ($0.extra ?? "").contains("fullscreen") }) { a.fullscreen = true }
        if g.contains(where: { ($0.extra ?? "").contains("watching") }) { a.watching_video = true }
        if PrivacyRules.isSensitive(s.app_bundle_id) { a.private_app_title_hidden = true }
        return a
    }

    static func screen(_ shot: ShotRow) -> Screen? {
        guard let raw = shot.ocr_text, !raw.isEmpty else { return nil }
        func clip(_ ls: [String]) -> [String] { ls.prefix(maxScreenLines).map { SubtitleBatcher.trim($0, maxLineChars) } }
        var sc = Screen(captured_at: SubtitleBatcher.hms(shot.captured_at))
        for region in OCRLayout.decode(raw) {
            switch region.title {
            case OCRLayout.top: sc.top_bar = clip(region.lines)
            case OCRLayout.side: sc.side_panels = (sc.side_panels ?? []) + [clip(region.lines)]
            default: sc.main = (sc.main ?? []) + clip(region.lines)   // 正文, or old flat text
            }
        }
        return sc.main == nil && sc.top_bar == nil && sc.side_panels == nil ? nil : sc
    }
}

extension SubtitleBatcher {
    /// What the attribution model reads: {"timezone", "segments": [{line, start, end, duration_seconds, type, …}]}.
    /// `line` is what the model's first_line / last_line refer to. Fields keep their declared order
    /// (when, then what, then screen), nil fields are left out.
    public static func llmJSON(_ lines: [Line]) -> String {
        let segs: [OrderedJSON] = lines.map { l in
            let rec = OrderedJSON.from(l.record ?? SubtitleRecord(type: "activity", activity: .init(window_title: l.text)))
            guard case .object(let fields) = rec else { return rec }
            return .object([("line", .int(l.i)), ("start", .string(hms(l.start))), ("end", .string(hms(l.end))),
                            ("duration_seconds", .int(Int((l.end - l.start).rounded())))] + fields)
        }
        return OrderedJSON.object([("timezone", .string("Asia/Shanghai (北京时间)")), ("segments", .array(segs))]).render()
    }
}

/// Minimal JSON writer that keeps struct field order (Foundation's encoder doesn't guarantee it).
enum OrderedJSON {
    case object([(String, OrderedJSON)]), array([OrderedJSON]), string(String), int(Int), bool(Bool), null

    /// Structs by Mirror (declaration order); nil optionals are dropped.
    static func from(_ v: Any) -> OrderedJSON {
        let m = Mirror(reflecting: v)
        if m.displayStyle == .optional { return m.children.first.map { from($0.value) } ?? .null }
        switch v {
        case let s as String: return .string(s)
        case let b as Bool: return .bool(b)
        case let i as Int: return .int(i)
        case let a as [Any]: return .array(a.map(from))
        default: break
        }
        return .object(m.children.compactMap { c in
            guard let k = c.label else { return nil }
            let j = from(c.value)
            if case .null = j { return nil }
            return (k, j)
        })
    }

    func render(_ indent: Int = 0) -> String {
        let pad = String(repeating: "  ", count: indent + 1), end = String(repeating: "  ", count: indent)
        switch self {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return String(i)
        case .string(let s):
            let d = (try? JSONEncoder().encode(s)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
            return d.replacingOccurrences(of: "\\/", with: "/")
        case .array(let a):
            if a.isEmpty { return "[]" }
            return "[\n" + a.map { pad + $0.render(indent + 1) }.joined(separator: ",\n") + "\n\(end)]"
        case .object(let f):
            if f.isEmpty { return "{}" }
            return "{\n" + f.map { pad + OrderedJSON.string($0.0).render() + ": " + $0.1.render(indent + 1) }.joined(separator: ",\n") + "\n\(end)}"
        }
    }
}
