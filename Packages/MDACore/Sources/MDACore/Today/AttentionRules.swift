import Foundation
import GRDB

/// Resolve explicit rules against foreground evidence after both quick and nightly inference.
/// Never edit recorded segments. A manually assigned interval wins over an app-wide default.
public enum AttentionRules {
    public static func correct(_ db: Database, start: Date, end: Date, sphereID: String?, now: Date, batch: String? = nil) throws {
        guard end > start, end <= now else { return }
        let d = Derivation(kind: "attribution", producer: .user, scopeStart: start.unix, scopeEnd: end.unix, createdAt: now, note: batch)
        try d.insert(db)
        try db.execute(sql: """
            INSERT INTO attributed_runs(id,derivation_id,start_at,end_at,sphere_id,is_switch,label,segment_ids)
            VALUES (?,?,?,?,?,0,'手动修正','[]')
            """, arguments: [IDs.new(), d.id, start.unix, end.unix, sphereID])
    }

    public static func setPrivate(_ db: Database, app: String, excluded: Bool) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO private_apps(name,excluded) VALUES (?,?)", arguments: [app, excluded])
    }

    static func privateApps(_ db: Database) throws -> Set<String> {
        var apps = Set<String>()
        // Import only an unambiguous, user-stated exclusion. No default for any particular app.
        for rule in try String.fetchAll(db, sql: """
            SELECT statement FROM profile_facts WHERE source='stated' AND superseded_by IS NULL
            """) {
            // A named app with a categorical exclusion, not a conditional exception.
            guard let match = rule.wholeMatch(of: /([^，。：: ]{1,60}?)(?:是私人聊天|是私人应用)?[：:]([^。！？]*)[。]?/),
                  !match.2.contains("如果"), !match.2.contains("除外"),
                  match.2.contains("杂务") || match.2.contains("休息"),
                  match.2.hasSuffix("不归到项目工作线") || match.2.hasSuffix("不计入项目") else { continue }
            apps.insert(String(match.1))
        }
        for r in try Row.fetchAll(db, sql: "SELECT name,excluded FROM private_apps") {
            let name: String = r["name"]
            let excluded: Bool = r["excluded"]
            if excluded { apps.insert(name) } else { apps.remove(name) }
        }
        return apps
    }

    typealias Run = TodayReader.RunRow
    static func apply(_ db: Database, runs: [(Run, String)], from: Double, to: Double,
                      claims: Set<String>, spheres: [Sphere]) throws -> [(Run, String)] {
        let apps = try privateApps(db)
        guard !apps.isEmpty else { return runs }
        let chores = Chores.ids(spheres)
        let fallback = spheres.first { $0.status == .active && chores.contains($0.id) }?.id
        let ranges = try Row.fetchAll(db, sql: """
            SELECT start_at,end_at FROM activity_segments WHERE start_at < ? AND end_at > ?
              AND app_name IN (\(databaseQuestionMarks(count: apps.count))) ORDER BY start_at
            """, arguments: StatementArguments([to,from]) + StatementArguments(Array(apps)))
        guard !ranges.isEmpty else { return runs }
        var result: [(Run, String)] = []
        var index = 0
        for (r, source) in runs {
            guard source != "user", !claims.contains(r.derivationId), let line = r.sphereId,
                  line != Leisure.id, !chores.contains(line) else {
                result.append((r, source))
                continue
            }
            while index < ranges.count, (ranges[index]["end_at"] as Double) <= r.start { index += 1 }
            var cursor = r.start
            func append(until end: Double, excluded: Bool) {
                guard end > cursor else { return }
                var piece = r
                piece.start = cursor
                piece.end = end
                piece.isSwitch = !excluded && cursor == r.start && r.isSwitch
                if excluded {
                    piece.sphereId = fallback
                    piece.label = "私人活动"
                }
                result.append((piece, excluded ? "private_app" : source))
                cursor = end
            }
            for range in ranges[index...] {
                let start: Double = range["start_at"]
                if start >= r.end { break }
                append(until: start, excluded: false)
                append(until: min(r.end, range["end_at"]), excluded: true)
            }
            append(until: r.end, excluded: false)
        }
        return result
    }
}

/// Only explicit commands typed in today's widget can initiate a correction.
/// Pasted content and model output have no write authority here.
public struct RecentCorrection: Sendable {
    let minutes: Int
    public let target: String

    public init?(_ text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let m = value.wholeMatch(of: /(?:刚才|过去|最近)\s*([0-9]+)\s*分钟\s*(?:算作|算|归到|归入)\s*(.+?)[。]?/),
              let n = Int(m.1) else { return nil }
        minutes = n
        target = String(m.2).trimmingCharacters(in: .whitespaces)
    }

    public struct Receipt: Sendable {
        let batch: String
        public let seconds: Double
        public func undo(_ db: Database) throws {
            try db.execute(sql: "INSERT OR IGNORE INTO undone_corrections VALUES (?)", arguments: [batch])
        }
    }

    enum Failure: LocalizedError {
        case unknown, empty, range
        var errorDescription: String? {
            switch self {
            case .unknown: "请写完整的活跃工作线名，或用「休息」「未归线」。"
            case .empty: "这段时间还没有在电脑前的记录。"
            case .range: "支持最近 1 到 180 分钟。更早的记录可在字幕中修正。"
            }
        }
    }

    public func apply(_ db: Database, now: Date) throws -> Receipt {
        guard (1...180).contains(minutes) else { throw Failure.range }
        let id: String?
        switch target {
        case Leisure.name, "娱乐", "休息": id = Leisure.id
        case "未归线": id = nil
        default:
            let ids = try String.fetchAll(db, sql: "SELECT id FROM spheres WHERE status='active' AND name=? COLLATE NOCASE", arguments: [target])
            guard ids.count == 1 else { throw Failure.unknown }
            id = ids[0]
        }
        let lower = now.unix - Double(minutes * 60)
        let batch = "manual:" + IDs.new()
        var seconds = 0.0
        let spans = try WakingPeriods.presence(db, from: lower)
        for (start, end) in WakingPeriods.merge(spans) {
            let a = max(lower, start), b = min(now.unix, end)
            guard b > a else { continue }
            try AttentionRules.correct(db, start: Date(timeIntervalSince1970: a), end: Date(timeIntervalSince1970: b),
                                       sphereID: id, now: now, batch: batch)
            seconds += b - a
        }
        guard seconds > 0 else { throw Failure.empty }
        return Receipt(batch: batch, seconds: seconds)
    }
}
