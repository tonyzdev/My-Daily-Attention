import Foundation
import GRDB

// M5 日梦: a deep re-derivation of one whole day, then a plan for the next day and a morning report.
// It is not a separate system: it is five steps on the same job queue, using the same LLMRunner
// (every call archived), writing derivations with producer = daydream that win over daytime results
// on read. Steps:
//   attribution (deep, per chunk of the day's subtitles) → reconcile (local) → review (deep, with a few
//   representative screenshots; writes profile facts) → plan (deep, self-checked) → report (local).
// Each step's output is appended to `daydream_steps` (the decision process), so a step that already
// ran is never re-run when the queue retries or the App restarts.

public enum DaydreamKey {
    public static let enabled = "daydream.enabled"
    public static let afterHour = "daydream.after_hour"
    public static let awayMinutes = "daydream.away_minutes"
    /// Away this long (after ≥ 6 h awake) counts as having gone to sleep: the review runs.
    public static let sleepAwayMinutes = "daydream.sleep_away_minutes"
}

public struct DaydreamSettings: Sendable, Equatable {
    public var enabled: Bool
    public var afterHour: Int
    /// Calendar mode: away this long after afterHour. Waking mode: away this long after saying "going to sleep".
    public var awayMinutes: Int
    /// Waking mode: away this long, after at least `minAwakeHours` awake, is falling asleep.
    public var sleepAwayMinutes: Int
    public static let minAwakeHours: Double = 6
    public init(enabled: Bool = true, afterHour: Int = 22, awayMinutes: Int = 45, sleepAwayMinutes: Int = 90) {
        self.enabled = enabled; self.afterHour = min(max(afterHour, 12), 23); self.awayMinutes = max(awayMinutes, 5)
        self.sleepAwayMinutes = min(max(sleepAwayMinutes, 30), 6 * 60)
    }
    public static func load(_ s: SettingsStore) -> DaydreamSettings {
        DaydreamSettings(enabled: s.get(DaydreamKey.enabled, default: true),
                         afterHour: s.get(DaydreamKey.afterHour, default: 22),
                         awayMinutes: s.get(DaydreamKey.awayMinutes, default: 45),
                         sleepAwayMinutes: s.get(DaydreamKey.sleepAwayMinutes, default: 90))
    }
}

public enum DaydreamStep: String, Codable, Sendable, CaseIterable {
    case attribution, reconcile, review, plan, report
    public var title: String {
        switch self {
        case .attribution: "重算归线"
        case .reconcile: "对账"
        case .review: "复盘"
        case .plan: "排下一天的计划"
        case .report: "写晨报"
        }
    }
}

public enum DaydreamError: Error, CustomStringConvertible {
    case alreadyRunning(String)
    case noActivity(String)
    case missingStep(String)
    public var description: String {
        switch self {
        case .alreadyRunning(let d): "日梦已在运行（\(d)）"
        case .noActivity(let d): "\(d) 没有活动记录"
        case .missingStep(let s): "缺少步骤输出：\(s)"
        }
    }
}

public enum Daydream {
    public static let morningHour = 6
    public static let minActiveSeconds: Double = 30 * 60
    public static let chunkLines = 240

    static var calendar: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = DayKey.timeZone; return c }
    static func hour(_ d: Date) -> Int { calendar.component(.hour, from: d) }

    public struct Candidate: Sendable, Equatable { public var dayStart: Date; public var catchUp: Bool }

    /// Which day an automatic daydream would cover now. After `afterHour` → today. Before 06:00 → yesterday
    /// (still "the night"). Between 06:00 and `afterHour` → yesterday as a catch-up (the computer slept through
    /// the night, the App wasn't running, …): it fires right away instead of waiting for an away stretch.
    public static func candidate(now: Date, afterHour: Int) -> Candidate {
        let today = TodayReader.dayStart(for: now)
        let h = hour(now)
        if h >= afterHour { return Candidate(dayStart: today, catchUp: false) }
        return Candidate(dayStart: today.addingTimeInterval(-86_400), catchUp: h >= morningHour)
    }

    /// Manual "立即日梦": before 06:00 it means yesterday, otherwise today so far.
    public static func manualDayStart(now: Date) -> Date {
        let today = TodayReader.dayStart(for: now)
        return hour(now) < morningHour ? today.addingTimeInterval(-86_400) : today
    }

    /// The period an automatic run would cover now, and whether it is a catch-up. Calendar mode: exactly the
    /// calendar rule above. Waking mode: in the evening or the small hours, the current period (it has not ended at
    /// midnight) unless it began after midnight (a fresh wake: the one before); in the daytime, the previous one.
    /// (P6 replaces this clock rule with "detected falling asleep".)
    public static func candidatePeriod(_ db: Database, now: Date, afterHour: Int) throws -> (period: DayPeriod, catchUp: Bool) {
        let c = candidate(now: now, afterHour: afterHour)
        guard try WakingPeriods.mode(db) == .waking else { return (.calendar(for: c.dayStart.addingTimeInterval(3600)), c.catchUp) }
        let cur = try TodayReader.period(db, for: now, now: now)
        // Asleep now (not up yet): the period that just ended is the night's.
        let prev = { cur.sleepStart != nil ? cur : try TodayReader.period(db, for: cur.start.addingTimeInterval(-1), now: now) }
        let h = hour(now)
        if h >= afterHour { return (cur, false) }
        if h < morningHour { return (cur.start >= TodayReader.dayStart(for: now) && cur.sleepStart == nil ? try prev() : cur, false) }
        return (try prev(), true)
    }

    /// Manual "立即日梦": the current period; one that has barely started (< 30 min at the computer) means the one before.
    public static func manualPeriod(_ db: Database, now: Date) throws -> DayPeriod {
        guard try WakingPeriods.mode(db) == .waking else { return .calendar(for: manualDayStart(now: now).addingTimeInterval(3600)) }
        let cur = try TodayReader.period(db, for: now, now: now)
        if try presentSeconds(db, from: cur.start.unix, to: now.unix).seconds >= minActiveSeconds { return cur }
        return try TodayReader.period(db, for: cur.start.addingTimeInterval(-1), now: now)
    }

    static func presentSeconds(_ db: Database, from: Double, to: Double) throws -> (seconds: Double, lastEnd: Double?) {
        let segs = try SegmentRow.fetchAll(db, sql: """
            SELECT id, start_at, end_at, app_bundle_id, app_name, window_title, url, tab_title, event, extra
            FROM activity_segments WHERE end_at > ? AND start_at < ?
            """, arguments: [from, to]).filter { !$0.isAway }
        return (segs.reduce(0) { $0 + min($1.end_at, to) - max($1.start_at, from) }, segs.map(\.end_at).max())
    }

    /// The automatic trigger's condition. Returns the day start to run, or nil.
    public static func shouldFire(_ db: Database, now: Date, settings: DaydreamSettings) throws -> Date? {
        try shouldFirePeriod(db, now: now, settings: settings)?.start
    }

    /// Activity in `p` not yet covered by a run of it (failed runs don't count): the review is owed when ≥ 30 min.
    static func uncovered(_ db: Database, _ p: DayPeriod, now: Date) throws -> Double {
        let covered = try Double.fetchOne(db, sql: "SELECT max(scope_end) FROM daydream_runs WHERE day = ? AND status != 'failed'",
                                          arguments: [p.day]) ?? p.start.unix
        return try presentSeconds(db, from: max(covered, p.start.unix), to: min(p.upper.unix, now.unix)).seconds
    }

    /// Waking mode: the review runs when the user goes to sleep, not at a clock time.
    /// - Asleep: away ≥ sleepAwayMinutes after ≥ 6 h awake; or said "going to sleep" (not contradicted) and away
    ///   ≥ awayMinutes.
    /// - Came back early (the same period goes on): that run was a mid-way review; once ≥ 30 min more activity is
    ///   on record, the next sleep runs it again over the rest.
    /// - The App wasn't running at bedtime: the period before the current one is reviewed right after waking.
    /// Failed automatic runs of a period's review allowed per sleep (and per catch-up after waking); then it waits for
    /// the next sleep.
    public static let maxFailedAutoRuns = 2

    static func failedAutoRuns(_ db: Database, day: String, since: Double) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT count(*) FROM daydream_runs WHERE day = ? AND trigger = 'auto' AND status = 'failed' AND started_at >= ?",
                         arguments: [day, since]) ?? 0
    }

    public static func sleepTriggered(_ db: Database, now: Date, settings: DaydreamSettings) throws -> (period: DayPeriod, catchUp: Bool)? {
        let cur = try TodayReader.period(db, for: now, now: now)
        let prev = try TodayReader.period(db, for: cur.start.addingTimeInterval(-1), now: now)
        if prev.start < cur.start, prev.upper <= cur.start.addingTimeInterval(1), try uncovered(db, prev, now: now) >= minActiveSeconds,
           try failedAutoRuns(db, day: prev.day, since: cur.start.unix) < maxFailedAutoRuns {
            return (prev, true)
        }
        let last = try presentSeconds(db, from: now.unix - 86_400, to: now.unix).lastEnd ?? 0
        guard last > cur.start.unix else { return nil }
        let away = now.unix - last, awake = last - cur.start.unix
        var asleep = away >= Double(settings.sleepAwayMinutes) * 60 && awake >= DaydreamSettings.minAwakeHours * 3600
        if !asleep, away >= Double(settings.awayMinutes) * 60 {
            // What they said still stands: not contradicted, not over (they haven't already slept and come back), and
            // said in this waking period.
            asleep = try SecretaryState.standingSleep(db, period: cur, now: now)
        }
        // Runs that failed during this absence: at most maxFailedAutoRuns, then wait for the next sleep.
        guard asleep, try failedAutoRuns(db, day: cur.day, since: last) < maxFailedAutoRuns,
              try uncovered(db, cur, now: now) >= minActiveSeconds else { return nil }
        return (cur, false)
    }

    /// The automatic trigger's condition. Returns the period to run, or nil.
    public static func shouldFirePeriod(_ db: Database, now: Date, settings: DaydreamSettings) throws -> DayPeriod? {
        guard settings.enabled else { return nil }
        if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM daydream_runs WHERE status = 'running')") == true { return nil }
        if try WakingPeriods.mode(db) == .adaptive { return try DeskRhythm.review(db,now:now,settings:settings) }
        if try WakingPeriods.mode(db) == .waking { return try sleepTriggered(db, now: now, settings: settings)?.period }
        // Calendar mode (the rollback): the old clock rule.
        let (p, catchUp) = try candidatePeriod(db, now: now, afterHour: settings.afterHour)
        let d0 = p.start.unix
        // One automatic run per day; a manual run late in the day (calendar: after afterHour; waking: 12 h in) counts too.
        let lateFrom = p.isCalendar ? d0 + Double(settings.afterHour) * 3600 : d0 + 12 * 3600
        let done = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM daydream_runs WHERE day = ? AND (trigger = 'auto' OR started_at >= ?))
            """, arguments: [p.day, lateFrom]) ?? false
        guard !done else { return nil }
        let pres = try presentSeconds(db, from: d0, to: min(p.upper.unix, now.unix))
        guard pres.seconds >= minActiveSeconds else { return nil }
        if catchUp { return p }
        // Away long enough: no non-away activity for awayMinutes (segments are flushed every minute while active).
        let last = try presentSeconds(db, from: now.unix - 86_400, to: now.unix).lastEnd ?? 0
        return now.unix - last >= Double(settings.awayMinutes) * 60 ? p : nil
    }

    /// Creates a run and queues its first step. Refuses while another run is going.
    @discardableResult
    public static func start(db: AppDatabase, queue: JobQueue, dayStart: Date, trigger: String, now: Date = Date()) async throws -> String {
        // A calendar date (or an older run's scope start) → the waking period holding most of its activity.
        let p = try await db.writer.read { try WakingPeriods.period($0, mostOf: dayStart, now: now) }
        return try await start(db: db, queue: queue, period: p, trigger: trigger, now: now)
    }

    /// Creates a run over one day (period) and queues its first step. Refuses while another run is going.
    @discardableResult
    public static func start(db: AppDatabase, queue: JobQueue, period: DayPeriod, trigger: String, now: Date = Date()) async throws -> String {
        let day = period.day
        let from = period.start.unix, to = min(period.upper.unix, now.unix)
        let runID = IDs.new()
        try await db.writer.write { db in
            if let running = try String.fetchOne(db, sql: "SELECT day FROM daydream_runs WHERE status = 'running'") {
                throw DaydreamError.alreadyRunning(running)
            }
            if trigger == "auto", try WakingPeriods.mode(db) == .adaptive,
               try Bool.fetchOne(db,sql:"SELECT EXISTS(SELECT 1 FROM daydream_runs WHERE scope_start=? AND scope_end>=? AND status='done')",arguments:[from,to]) == true {
                throw DaydreamError.alreadyRunning(day)
            }
            let p = try presentSeconds(db, from: from, to: to)
            guard p.seconds > 0 else { throw DaydreamError.noActivity(day) }
            try db.execute(sql: """
                INSERT INTO daydream_runs (id, day, trigger, scope_start, scope_end, started_at, status, current_step)
                VALUES (?,?,?,?,?,?,'running',?)
                """, arguments: [runID, day, trigger, from, to, now.unix, DaydreamStep.attribution.rawValue])
            try DaydreamStepJob.enqueue(db, queue, .init(runID: runID, step: .attribution))
        }
        await queue.kick()
        return runID
    }

    // MARK: Status & reports (for the UI)

    public struct RunStatus: Sendable, Equatable {
        public var id: String; public var day: String; public var trigger: String; public var status: String
        public var step: String?; public var startedAt: Date; public var finishedAt: Date?; public var error: String?
        public var reportID: String?
        public var stepTitle: String { step.flatMap { DaydreamStep(rawValue: $0.split(separator: "#").first.map(String.init) ?? $0)?.title } ?? "" }
    }

    public static func latestRun(_ db: Database) throws -> RunStatus? {
        try Row.fetchOne(db, sql: "SELECT * FROM daydream_runs ORDER BY started_at DESC LIMIT 1").map {
            RunStatus(id: $0["id"], day: DayKey.string(for: Date(timeIntervalSince1970: $0["scope_start"])), trigger: $0["trigger"], status: $0["status"], step: $0["current_step"],
                      startedAt: Date(timeIntervalSince1970: $0["started_at"]),
                      finishedAt: ($0["finished_at"] as Double?).map(Date.init(timeIntervalSince1970:)),
                      error: $0["error"], reportID: $0["report_id"])
        }
    }

    public struct StoredReport: Sendable, Equatable, Identifiable {
        public var id: String; public var day: String; public var createdAt: Date; public var shownAt: Date?
        public var report: MorningReport
        public var answers: [String]
    }

    public static func latestReport(_ db: Database) throws -> StoredReport? {
        guard let r = try Row.fetchOne(db, sql: """
            SELECT r.*,d.scope_start,d.scope_end FROM daydream_reports r LEFT JOIN derivations d ON d.id=r.derivation_id
            ORDER BY r.created_at DESC LIMIT 1
            """),
              var rep = try? JSON.decode(MorningReport.self, r["report_json"] as String) else { return nil }
        let id: String = r["id"]
        if !rep.isCalendarDay, let start:Double = r["scope_start"], let end:Double = r["scope_end"] {
            rep.day = DayKey.string(for:Date(timeIntervalSince1970:start))
            rep.coverage = BeijingTime.mdhm(Date(timeIntervalSince1970:start)) + " – " + BeijingTime.mdhm(Date(timeIntervalSince1970:end))
        }
        return StoredReport(id: id, day: rep.day, createdAt: Date(timeIntervalSince1970: r["created_at"]),
                            shownAt: (r["shown_at"] as Double?).map(Date.init(timeIntervalSince1970:)), report: rep,
                            answers: try String.fetchAll(db, sql: "SELECT answer FROM daydream_answers WHERE report_id = ? ORDER BY created_at", arguments: [id]))
    }

    /// Auto-show rule (waking mode): unseen, and the user is up in a later period than the one it reviewed — woken
    /// since it was written, or it was written after waking (a catch-up or late run). A mid-way review of the
    /// period still going on waits.
    public static func shouldShow(createdAt: Date, shownAt: Date?, period: DayPeriod, reportDay: String, now: Date) -> Bool {
        if period.isCalendar { return shouldShow(reportDay: reportDay, shownAt: shownAt, now: now) }
        return shownAt == nil && (period.start > createdAt || reportDay < period.day)
    }

    /// Auto-show rule (calendar mode): an unseen report about an earlier day, once it is morning.
    public static func shouldShow(reportDay: String, shownAt: Date?, now: Date) -> Bool {
        shownAt == nil && reportDay < DayKey.string(for: now) && hour(now) >= 5
    }

    public static func markShown(_ db: AppDatabase, reportID: String, at: Date = Date()) throws {
        try db.writer.write { db in
            try DecisionHabits.publishDraft(db,reportID:reportID,now:at)
            try db.execute(sql: "UPDATE daydream_reports SET shown_at = coalesce(shown_at, ?) WHERE id = ?", arguments: [at.unix, reportID])
        }
    }

    /// The user's answer to the report's one question (raw, append-only; the next review reads it).
    public static func answer(_ db: AppDatabase, reportID: String, question: String, answer: String, at: Date = Date()) throws {
        let a = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty else { return }
        try db.writer.write { db in
            try db.execute(sql: "INSERT INTO daydream_answers (id, report_id, question, answer, created_at) VALUES (?,?,?,?,?)",
                           arguments: [IDs.new(), reportID, question, a, at.unix])
        }
    }

    // MARK: Helpers shared by the steps

    static func hm(_ t: Double) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = DayKey.timeZone; f.dateFormat = "HH:mm"
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    static func daySegments(_ db: Database, from: Double, to: Double) throws -> [SegmentRow] {
        try SegmentRow.fetchAll(db, sql: """
            SELECT id,max(start_at,?) AS start_at,min(end_at,?) AS end_at,app_bundle_id,app_name,window_title,url,tab_title,event,extra
            FROM activity_segments WHERE end_at > ? AND start_at < ? ORDER BY activity_segments.start_at
            """, arguments: [from,to,from,to])
    }

    /// The day's subtitle lines, recomputed from raw segments + screenshot OCR (only closed segments).
    static func dayLines(_ db: Database, from: Double, to: Double) throws -> [SubtitleBatcher.Line] {
        let segs = try daySegments(db, from: from, to: to)
        guard !segs.isEmpty else { return [] }
        let shots = try ShotRow.fetchAll(db, sql: ShotRow.select + " AND s.captured_at >= ? AND s.captured_at < ? ORDER BY s.captured_at",
                                         arguments: [from, to])
        return try SubtitleBatcher.lines(CodexReplay.annotated(db, segs), shots: shots)
    }
}
