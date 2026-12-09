import Foundation
import GRDB

/// History under the waking-period day: compare old calendar-day totals with waking-period totals (dry run), then
/// append `daily_stats.v2(waking)` per frozen period. Append-only: a backup is taken first (no backup → nothing
/// written), old derivations and stats are never changed, and old morning reports are not re-run (they stay
/// calendar-day reports). `day.boundary = calendar` switches every reader back.
public enum DayRecompute {
    public static let statsVersion = "daily_stats.v2(waking)"

    public struct CalendarDay: Sendable, Equatable, Codable { public var day: String; public var atComputerMin: Int }
    public struct PeriodRow: Sendable, Equatable, Codable {
        public var day: String
        public var start: Date
        public var activeEnd: Date?
        public var end: Date?
        public var fallback: Bool
        public var atComputerMin: Int
        public var workMin: Int
        /// Calendar days this period overlaps, with their old totals.
        public var calendarDays: [String]
    }
    public struct Report: Sendable, Equatable, Codable {
        public var periods: [PeriodRow]
        public var calendar: [CalendarDay]
        public var totalPeriodMin: Int
        public var totalCalendarMin: Int
        /// v2 stats already written / to write.
        public var alreadyWritten: Int
        public var toWrite: Int
    }

    static func minutes(_ s: Double) -> Int { Int((s / 60).rounded()) }

    public static func compare(_ db: Database, now: Date) throws -> Report {
        let ps = try WakingPeriods.all(db, now: now.unix)
        guard let first = ps.first else { return Report(periods: [], calendar: [], totalPeriodMin: 0, totalCalendarMin: 0, alreadyWritten: 0, toWrite: 0) }
        let done = Set(try Double.fetchAll(db, sql: "SELECT scope_start FROM derivations WHERE kind = 'daily_stats' AND prompt_version = ?",
                                           arguments: [statsVersion]))
        var rows: [PeriodRow] = []
        var periodTotal = 0.0
        for p in ps {
            let t = min(p.upper, now)
            let s = try TodayReader.snapshot(db, now: t.addingTimeInterval(-1), period: p)
            periodTotal += s.stats.atComputerSeconds
            var days: [String] = []
            var c = DayPeriod.calendar(for: p.start)
            while c.start < min(p.upper, now) { days.append(c.day); c = .calendar(for: c.end!.addingTimeInterval(3600)) }
            rows.append(PeriodRow(day: p.day, start: p.start, activeEnd: p.activeEnd, end: p.end, fallback: p.fallback,
                                  atComputerMin: minutes(s.stats.atComputerSeconds),
                                  workMin: minutes(s.runs.filter { TodayReader.isWork($0.sphereId) }.reduce(0) { $0 + $1.end - $1.start }),
                                  calendarDays: days))
        }
        var cal: [CalendarDay] = []
        var calTotal = 0.0
        var c = DayPeriod.calendar(for: first.start)
        while c.start < now {
            let s = try TodayReader.snapshot(db, now: min(c.end!, now).addingTimeInterval(-1), period: c)
            calTotal += s.stats.atComputerSeconds
            cal.append(CalendarDay(day: c.day, atComputerMin: minutes(s.stats.atComputerSeconds)))
            c = .calendar(for: c.end!.addingTimeInterval(3600))
        }
        let closed = ps.filter { $0.end.map { now.unix - $0.unix >= WakingPeriods.Config().freezeAfter } ?? false }
        let already = closed.filter { done.contains($0.start.unix) }.count
        return Report(periods: rows, calendar: cal, totalPeriodMin: minutes(periodTotal), totalCalendarMin: minutes(calTotal),
                      alreadyWritten: already, toWrite: closed.count - already)
    }

    /// Markdown table: each period next to the calendar days it spans.
    public static func render(_ r: Report) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = DayKey.timeZone; f.dateFormat = "MM-dd HH:mm"
        let calMin = Dictionary(uniqueKeysWithValues: r.calendar.map { ($0.day, $0.atComputerMin) })
        func h(_ m: Int) -> String { String(format: "%.1fh", Double(m) / 60) }
        var out = ["| 清醒期 | 醒来 | 停止活动 | 在电脑前（新） | 跨到的日历日（旧口径在电脑前） |", "|---|---|---|---|---|"]
        for p in r.periods {
            let days = p.calendarDays.map { "\($0.suffix(5)) \(h(calMin[$0] ?? 0))" }.joined(separator: "，")
            out.append("| \(p.day)\(p.fallback ? "（30h 兜底切分）" : "")\(p.end == nil ? "（进行中）" : "") | \(f.string(from: p.start)) | "
                       + "\(p.activeEnd.map { f.string(from: $0) } ?? "—") | \(h(p.atComputerMin)) | \(days) |")
        }
        out.append("")
        out.append("合计在电脑前：新口径 \(h(r.totalPeriodMin))，旧口径 \(h(r.totalCalendarMin))（应相等：只换切法，不改记录）。")
        out.append("v2 统计：已写 \(r.alreadyWritten) 期，待写 \(r.toWrite) 期（只写已冻结的期）。")
        return out.joined(separator: "\n")
    }

    /// `VACUUM INTO` a fresh file. Throws when it can't (then nothing else may run).
    public static func backup(_ db: AppDatabase, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard !FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileWriteFileExists) }
        try db.writer.writeWithoutTransaction { try $0.execute(sql: "VACUUM INTO ?", arguments: [url.path]) }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard size > 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    public struct Applied: Sendable, Equatable { public var backup: URL; public var frozen: Int; public var written: Int }

    /// Backup, freeze what can be frozen, append v2 stats for frozen periods that don't have them. Idempotent.
    public static func apply(_ db: AppDatabase, now: Date, backup url: URL) throws -> Applied {
        try backup(db, to: url)
        return try db.writer.write { db in
            let frozenNow = try WakingPeriods.refresh(db, now: now)
            let done = Set(try Double.fetchAll(db, sql: "SELECT scope_start FROM derivations WHERE kind = 'daily_stats' AND prompt_version = ?",
                                               arguments: [statsVersion]))
            var written = 0
            for p in try WakingPeriods.frozen(db) where !done.contains(p.start.unix) {
                try writeStats(db, period: p)
                written += 1
            }
            return Applied(backup: url, frozen: frozenNow, written: written)
        }
    }

    static func writeStats(_ db: Database, period p: DayPeriod) throws {
        let end = p.end ?? p.upper
        let snap = try TodayReader.snapshot(db, now: end.addingTimeInterval(-1), period: p)
        let d = Derivation(kind: "daily_stats", producer: .rule, promptVersion: statsVersion, scopeStart: p.start.unix, scopeEnd: end.unix,
                           note: "recompute:waking")
        try d.insert(db)
        func stat(_ sid: String?, _ metric: String, _ v: Double) throws {
            try db.execute(sql: "INSERT INTO daily_stats (id, derivation_id, day, sphere_id, metric, value) VALUES (?,?,?,?,?,?)",
                           arguments: [IDs.new(), d.id, p.day, sid, metric, v])
        }
        for (sid, s) in snap.perSphere {
            try stat(sid, "planned_seconds", s.plannedSeconds); try stat(sid, "actual_seconds", s.actualSeconds)
            try stat(sid, "longest_run_seconds", s.longestRunSeconds); try stat(sid, "switch_aways", Double(s.switchAways))
        }
        try stat(nil, "at_computer_seconds", snap.stats.atComputerSeconds)
        try stat(nil, "longest_run_seconds", snap.stats.longestRunSeconds)
        try stat(nil, "switches", Double(snap.stats.switches))
        try stat(nil, "unattributed_seconds", snap.runs.filter { $0.sphereId == nil && $0.label != "away" }.reduce(0) { $0 + $1.end - $1.start })
    }
}
