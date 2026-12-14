import Foundation
import GRDB

public struct SegmentRow: Sendable, Equatable, FetchableRecord, Decodable {
    public var id: String
    public var start_at: Double
    public var end_at: Double
    public var app_bundle_id: String?
    public var app_name: String?
    public var window_title: String?
    public var url: String?
    public var tab_title: String?
    public var event: String?
    public var extra: String?

    public var isAway: Bool { event == "idle" || event == "locked" }
    /// Grouping key used by subtitles and by the live rule attribution.
    public var key: String {
        if isAway { return "away:\(event ?? "")" }
        return Self.attributionKey(bundle: app_bundle_id, title: window_title, url: url)
    }
    static func attributionKey(bundle: String?, title: String?, url: String?) -> String {
        let host = url.flatMap { URL(string: $0)?.host() }
        return "\(bundle ?? "?")|\(host ?? title ?? "")"
    }
    var mergeKey: String {
        if isAway { return "away:\(event ?? "")" }
        return "\(app_bundle_id ?? "?")|\(window_title ?? "")|\(url ?? "")|\(codexSphere ?? "")"
    }
}

/// Turns raw segments into "subtitle" text: one line per stretch (time range, app, title / URL, later OCR).
public enum SubtitleBatcher {
    /// An all-absence stretch waits at most this long for activity before it is cut on its own.
    static let maxAwayWait: TimeInterval = 60 * 60

    public struct Line: Sendable, Equatable, Codable {
        public var i: Int
        public var start: Double
        public var end: Double
        public var text: String
        public var segmentIDs: [String]
        /// The same stretch as structured data (what the model reads; see SubtitleRecord).
        public var record: SubtitleRecord? = nil
    }

    static let maxLines = 300

    static func groups(_ segs: [SegmentRow]) -> [[SegmentRow]] {
        var groups: [[SegmentRow]] = []
        for s in segs.sorted(by: { $0.start_at < $1.start_at }) {
            if let last = groups.last?.last, s.event != "window_change", last.mergeKey == s.mergeKey, s.start_at - last.end_at < 5 {
                groups[groups.count - 1].append(s)
            } else {
                groups.append([s])
            }
        }
        // Too many lines: fold runs of very short stretches (< 10 s) into one "quick switching" line.
        if groups.count > maxLines {
            var folded: [[SegmentRow]] = []
            for g in groups {
                let short = g.last!.end_at - g.first!.start_at < 10 && !g[0].isAway
                if short, g[0].event != "window_change", g[0].codexSphere == nil, let prev = folded.last, prev.count > 0, prev.last!.end_at - prev.first!.start_at < 60,
                   prev.allSatisfy({ !$0.isAway && $0.codexSphere == nil }) {
                    folded[folded.count - 1] += g
                } else { folded.append(g) }
            }
            groups = folded
        }
        return groups
    }

    public static func lines(_ segs: [SegmentRow], shots: [ShotRow] = []) -> [Line] {
        let groups = groups(segs)
        let owner = assignShots(shots, to: groups)
        return groups.enumerated().map { i, g in
            let start = g.first!.start_at, end = g.map(\.end_at).max()!
            var text = describe(g)
            let shot = g[0].isAway ? nil : owner[i]
            if let raw = shot?.ocr_text, let o = OCRLayout.flatten(raw, budget: 240) { text += " | 屏幕文字：" + o }
            return Line(i: i, start: start, end: end, text: text, segmentIDs: g.map(\.id), record: SubtitleRecord.make(g, shot: shot))
        }
    }

    static func describe(_ g: [SegmentRow]) -> String {
        let s = g[0]
        if s.isAway { return s.event == "locked" ? "【离开：锁屏/睡眠】" : "【离开：无键鼠操作】" }
        let distinct = Set(g.map(\.mergeKey))
        if distinct.count > 1 {
            let apps = Array(Set(g.compactMap(\.app_name))).sorted().joined(separator: "、")
            let titles = Array(Set(g.compactMap { $0.window_title ?? $0.tab_title })).prefix(4).joined(separator: " / ")
            let ws = Array(Set(g.compactMap { Self.extraValue($0, "workspace") })).sorted()
            return "（快速切换）\(apps) | \(trim(titles, 160))" + (ws.isEmpty ? "" : " | 工作区 " + ws.joined(separator: "、"))
        }
        var parts = [s.app_name ?? s.app_bundle_id ?? "?"]
        if let t = s.window_title, !t.isEmpty { parts.append(trim(t, 120)) }
        if let w = Self.extraValue(s, "workspace") { parts.append("工作区 \(w)") }
        if let tt = s.tab_title, !tt.isEmpty, tt != s.window_title { parts.append("标签页：" + trim(tt, 100)) }
        if let u = s.url { parts.append(trim(u, 160)) }
        if g.contains(where: { ($0.extra ?? "").contains("fullscreen") }) { parts.append("全屏") }
        if g.contains(where: { ($0.extra ?? "").contains("watching") }) { parts.append("播放视频中（无键鼠操作，人在看）") }
        let keys = g.reduce(0) { $0 + Self.keyCount($1) }
        if keys > 0 {
            let mins = max((g.map(\.end_at).max()! - s.start_at) / 60, 1)
            parts.append("打字 \(keys) 键（约 \(Int((Double(keys) / mins).rounded())) 键/分钟）")
        }
        if PrivacyRules.isSensitive(s.app_bundle_id) { parts.append("（隐私应用，未记录标题）") }
        return parts.joined(separator: " | ")
    }

    /// How far a segment boundary can be off from the moment the window really changed (recorder samples
    /// every 2 s), so a screenshot whose window title matches can sit just outside its segment.
    static let titleSlack: Double = 4

    /// Each screenshot (with text) goes to exactly one line; each line gets its last one.
    /// 1. By title: a line holding a segment of the same app + window title as the screenshot, within the slack
    ///    (the line covering the time first, else the nearest).
    /// 2. By time, half-open [start, end): a screenshot on a boundary belongs to the line that starts there.
    static func assignShots(_ shots: [ShotRow], to groups: [[SegmentRow]]) -> [Int: ShotRow] {
        let spans = groups.map { (start: $0.first!.start_at, end: $0.map(\.end_at).max()!, away: $0[0].isAway) }
        var out: [Int: ShotRow] = [:]
        for shot in shots.sorted(by: { $0.captured_at < $1.captured_at }) where !(shot.ocr_text ?? "").isEmpty {
            let t = shot.captured_at
            func covers(_ i: Int) -> Bool { spans[i].start <= t && t < spans[i].end }
            var pick: Int?
            if let title = shot.window_title, !title.isEmpty {
                let cands = groups.indices.filter { i in
                    !spans[i].away && spans[i].start - titleSlack <= t && t < spans[i].end + titleSlack
                        && groups[i].contains { $0.window_title == title && $0.app_bundle_id == shot.app_bundle_id }
                }
                func dist(_ i: Int) -> Double { covers(i) ? 0 : min(abs(spans[i].start - t), abs(t - spans[i].end)) }
                pick = cands.min { dist($0) < dist($1) }
            }
            if pick == nil { pick = groups.indices.first { !spans[$0].away && covers($0) } }
            if let i = pick { out[i] = shot }   // later shots overwrite: the line keeps its last one
        }
        return out
    }

    static func extraValue(_ s: SegmentRow, _ k: String) -> String? {
        guard let e = s.extra, let d = try? JSON.decode([String: String].self, e) else { return nil }
        return d[k].flatMap { $0.isEmpty ? nil : $0 }
    }

    static func keyCount(_ s: SegmentRow) -> Int {
        guard let e = s.extra, let d = try? JSON.decode([String: String].self, e) else { return 0 }
        return Int(d["keys"] ?? "") ?? 0
    }

    static func trim(_ s: String, _ n: Int) -> String { s.count > n ? String(s.prefix(n)) + "…" : s }

    public static func render(_ lines: [Line]) -> String {
        lines.map { l in
            let dur = Int(l.end - l.start)
            return "[\(l.i)] \(hms(l.start))–\(hms(l.end)) (\(dur / 60)m\(dur % 60)s) \(l.text)"
        }.joined(separator: "\n")
    }

    static func hms(_ t: Double) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = DayKey.timeZone; f.dateFormat = "HH:mm:ss"
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    /// Cut a batch from the end of the previous batch up to `until` (only segments fully closed by then).
    /// Writes the raw `subtitle_batches` row. Returns nil when there is nothing new.
    public static func cut(_ db: Database, until: Date, now: Date = Date()) throws -> (id: String, lines: [Line])? {
        let from = try Double.fetchOne(db, sql: "SELECT max(range_end) FROM subtitle_batches") ?? 0
        let segs = try SegmentRow.fetchAll(db, sql: """
            SELECT id, start_at, end_at, app_bundle_id, app_name, window_title, url, tab_title, event, extra
            FROM activity_segments WHERE start_at >= ? AND end_at <= ? ORDER BY start_at
            """, arguments: [from, until.unix])
        guard !segs.isEmpty else { return nil }
        // Nothing but absence (idle / locked) and not long: wait, the next cut takes it along (no model call for
        // an empty stretch). A long absence is still cut so the record moves on.
        if segs.allSatisfy(\.isAway), until.unix - segs[0].start_at < maxAwayWait { return nil }
        let rangeEnd = segs.map(\.end_at).max()!
        let shots = try ShotRow.fetchAll(db, sql: ShotRow.select + " AND s.captured_at >= ? AND s.captured_at < ? ORDER BY s.captured_at",
                                         arguments: [segs[0].start_at, rangeEnd])
        let ls = lines(segs, shots: shots)
        let id = IDs.new()
        try db.execute(sql: """
            INSERT INTO subtitle_batches (id, created_at, range_start, range_end, text, segment_ids, screenshot_ids)
            VALUES (?,?,?,?,?,?,?)
            """, arguments: [id, now.unix, segs[0].start_at, rangeEnd, render(ls), try JSON.string(segs.map(\.id)),
                             try JSON.string(shots.map(\.id))])
        return (id, ls)
    }

    /// Lines of an existing batch (recomputed from its raw segments; deterministic).
    public static func lines(ofBatch id: String, _ db: Database) throws -> [Line] {
        guard let row = try Row.fetchOne(db, sql: "SELECT segment_ids, screenshot_ids FROM subtitle_batches WHERE id = ?", arguments: [id]) else { return [] }
        let segIDs = try JSON.decode([String].self, row["segment_ids"])
        let shotIDs = try JSON.decode([String].self, row["screenshot_ids"] as String? ?? "[]")
        let shots = shotIDs.isEmpty ? [] : try ShotRow.fetchAll(db, sql: ShotRow.select + " AND s.id IN (\(databaseQuestionMarks(count: shotIDs.count)))",
                                                               arguments: StatementArguments(shotIDs))
        let segs = try SegmentRow.fetchAll(db, sql: """
            SELECT id, start_at, end_at, app_bundle_id, app_name, window_title, url, tab_title, event, extra
            FROM activity_segments WHERE id IN (\(databaseQuestionMarks(count: segIDs.count))) ORDER BY start_at
            """, arguments: StatementArguments(segIDs))
        return try lines(CodexReplay.annotated(db, segs), shots: shots)
    }
}
