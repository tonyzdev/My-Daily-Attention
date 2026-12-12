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
            let st = try SecretaryState.compute(db, now: now)
            asleep = st.said.contains { $0.status.kind == .sleep && $0.conflict == nil && !$0.fulfilled && !$0.stale && $0.status.saidAt >= cur.start }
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
            let p = try presentSeconds(db, from: from, to: to)
            guard p.seconds > 0 else { throw DaydreamError.noActivity(day) }
            try db.execute(sql: """
                INSERT INTO daydream_runs (id, day, trigger, scope_start, scope_end, started_at, status, current_step)
                VALUES (?,?,?,?,?,?,'running',?)
                """, arguments: [runID, day, trigger, from, to, now.unix, DaydreamStep.attribution.rawValue])
        }
        try await DaydreamStepJob.enqueue(queue, .init(runID: runID, step: .attribution, chunk: 0))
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
            RunStatus(id: $0["id"], day: $0["day"], trigger: $0["trigger"], status: $0["status"], step: $0["current_step"],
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
        guard let r = try Row.fetchOne(db, sql: "SELECT * FROM daydream_reports ORDER BY created_at DESC LIMIT 1"),
              let rep = try? JSON.decode(MorningReport.self, r["report_json"] as String) else { return nil }
        let id: String = r["id"]
        return StoredReport(id: id, day: r["day"], createdAt: Date(timeIntervalSince1970: r["created_at"]),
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

    /// The day's subtitle lines, recomputed from raw segments + screenshot OCR (only closed segments).
    static func dayLines(_ db: Database, from: Double, to: Double) throws -> [SubtitleBatcher.Line] {
        let segs = try SegmentRow.fetchAll(db, sql: """
            SELECT id, start_at, end_at, app_bundle_id, app_name, window_title, url, tab_title, event, extra
            FROM activity_segments WHERE start_at >= ? AND start_at < ? AND end_at <= ? ORDER BY start_at
            """, arguments: [from, to, to])
        guard !segs.isEmpty else { return [] }
        let shots = try ShotRow.fetchAll(db, sql: ShotRow.select + " AND s.captured_at >= ? AND s.captured_at < ? ORDER BY s.captured_at",
                                         arguments: [from, to])
        return SubtitleBatcher.lines(segs, shots: shots)
    }
}

// MARK: - Deep tasks

/// Same contract as the daytime SubtitleAttribution (same output schema and judging principles), but run on the
/// deep model over the whole day, with a header telling it this is the nightly recompute.
public struct DaydreamAttribution: LLMTask {
    public typealias Input = SubtitleAttribution.Input
    public typealias Output = SubtitleAttribution.Output
    public static let name = "DaydreamAttribution"
    public static let promptVersion = "daydream_attribution.v4(subtitle_attribution.v10)"
    public static let tier = LLMTier.deep
    public static let outputSchema = SubtitleAttribution.outputSchema
    public var part: Int
    public var parts: Int
    public init(part: Int, parts: Int) { self.part = part; self.parts = parts }

    public func prompt(for input: Input) -> String {
        """
        【夜间日梦 · 整天重算，第 \(part)/\(parts) 段】白天每 20 分钟用快速模型归过一次线，现在用完整一天的上下文重新判断。
        判定原则和白天完全相同（见下文），不要自行放宽或收紧；但请利用更长的上下文修正白天可能的误判，
        例如：一段看似无关的浏览其实是在为某条线查资料，或者短暂的切换其实属于同一条线。

        \(SubtitleAttribution().prompt(for: input))
        """
    }
}

public struct DaydreamReview: LLMTask {
    public static let name = "DaydreamReview"
    public static let promptVersion = "daydream_review.v9"
    public static let tier = LLMTier.deep

    public struct SphereRef: Codable, Sendable {
        public var id: String; public var name: String; public var status: String; public var next_step: String?
        /// Whole days since the line last had attributed work (nil = never).
        public var days_since_active: Int? = nil
        /// An "is it over?" question is already waiting for the user: don't ask again.
        public var check_open: Bool = false
    }
    public struct FactRef: Codable, Sendable {
        public var id: String; public var statement: String; public var confidence: Double; public var evidence_count: Int
        /// "stated" = the user's own rule, "observed" = seen in the records. Optional: older inputs decode.
        public var source: String? = nil
        /// Observed: separate waking periods it has been seen in.
        public var evidence_days: Int? = nil
    }
    public struct ShotRef: Codable, Sendable { public var ref: String; public var time: String; public var sphere: String; public var ocr: String }
    public struct Input: Codable, Sendable {
        public var day: String
        public var spheres: [SphereRef]
        public var reconciliation: Reconciliation
        public var keyframes: [String]
        public var pasted: [String]
        public var facts: [FactRef]
        public var history: [String]
        public var answers: [String]
        public var shots: [ShotRef]
        public var imagePaths: [String]
        /// SecretaryState.promptBlock: where the user is and what they said about themselves (optional: older inputs decode).
        public var secretary: String? = nil
        /// Open to-dos without a line (optional: older inputs decode).
        public var todos: [String]? = nil
    }
    public struct Pattern: Codable, Sendable, Equatable { public var statement: String; public var occurrences: Int; public var evidence: [String] }
    public struct ProfileUpdate: Codable, Sendable, Equatable {
        public var fact_id: String?; public var statement: String; public var confidence: Double; public var evidence: [String]
    }
    public struct Suggestion: Codable, Sendable, Equatable { public var sphere_id: String?; public var text: String }
    public struct ProjectUpdate: Codable, Sendable, Equatable {
        public var sphere_id: String
        public var kind: String
        public var text: String
        public var ref: String
    }
    public struct LineCheck: Codable, Sendable, Equatable { public var sphere_id: String; public var kind: String; public var evidence: String }
    public struct Output: Codable, Sendable, Equatable {
        public var mismatch: String
        public var patterns: [Pattern]
        public var profile_updates: [ProfileUpdate]
        public var suggestions: [Suggestion]
        public var question: String?
        public var notes_for_planner: String
        /// Optional only so review outputs stored before v2 still decode.
        public var line_checks: [LineCheck]? = nil
        public var project_updates: [ProjectUpdate]? = nil
    }

    public static let outputSchema = """
    {
      "type": "object", "additionalProperties": false,
      "required": ["mismatch","patterns","profile_updates","suggestions","question","notes_for_planner","line_checks","project_updates"],
      "properties": {
        "mismatch": {"type": "string", "description": "计划与实际的错位，1–2 句，只用记录值"},
        "patterns": {"type": "array", "items": {
          "type": "object", "additionalProperties": false, "required": ["statement","occurrences","evidence"],
          "properties": {
            "statement": {"type": "string"},
            "occurrences": {"type": "integer"},
            "evidence": {"type": "array", "items": {"type": "string"}}
          }}},
        "profile_updates": {"type": "array", "items": {
          "type": "object", "additionalProperties": false, "required": ["fact_id","statement","confidence","evidence"],
          "properties": {
            "fact_id": {"type": ["string","null"]},
            "statement": {"type": "string"},
            "confidence": {"type": "number"},
            "evidence": {"type": "array", "items": {"type": "string"}}
          }}},
        "suggestions": {"type": "array", "items": {
          "type": "object", "additionalProperties": false, "required": ["sphere_id","text"],
          "properties": {"sphere_id": {"type": ["string","null"]}, "text": {"type": "string"}}}},
        "question": {"type": ["string","null"]},
        "notes_for_planner": {"type": "string"},
        "project_updates": {"type":"array","items":{
          "type":"object","additionalProperties":false,"required":["sphere_id","kind","text","ref"],
          "properties":{"sphere_id":{"type":"string"},"kind":{"type":"string","enum":["progress","decision","blocker"]},
                        "text":{"type":"string"},"ref":{"type":"string"}}}},
        "line_checks": {"type": "array", "items": {
          "type": "object", "additionalProperties": false, "required": ["sphere_id","kind","evidence"],
          "properties": {"sphere_id": {"type": "string"}, "kind": {"type": "string", "enum": ["maybe_done","stale"]}, "evidence": {"type": "string"}}}}
      }
    }
    """

    public init() {}

    public func prompt(for input: Input) -> String {
        """
        你在为用户做夜间复盘（"日梦"）。不要执行命令，不要读写文件，不要上网。下面是 \(input.day)（北京时间）的记录。
        附带的截图按顺序对应 shots 里的 S1、S2…，是每条工作线的代表性画面。

        要做的事：
        1. mismatch：按工作线对比计划和实际，指出最大的错位（用户想把注意力给哪条线，实际给了哪条线），1–2 句。没有计划时，说明实际注意力的分布。
        2. patterns：找出行为模式（例如卡住时转去某类事、某个时段更专注、切走前停在同一处）。每条必须有证据（evidence 填时间线编号 R… 或截图编号 S…）；
           occurrences 是这个模式在历史记录和今天合计出现的次数（结合 history 和偏好档案判断，不确定就只算今天）。没有把握就不写，宁缺毋滥。
        归线和专注时长是根据前台活动推测的，无法证明工作成果。计划分钟只含已确认安排。不要把未安排的活动当成失约，单日行为不能当成用户偏好。
        3. profile_updates：更新长期偏好档案里"观察到的倾向"。和已有 source=observed 的条目是同一个倾向时，填它的 fact_id 并给出新的置信度
           （0–1，有新证据就上调，有反例就下调）；新发现的倾向 fact_id=null。evidence 填 R…/S… 编号。只写对之后分析有用、可被数据检验的倾向，不写评价。
           source=stated 的条目是用户自己说的规则，不要改写，也不要填它的 fact_id；记录和它不符时，在 question 里问用户。
           evidence_days 是这个倾向已经在几个清醒期里出现过；不到几个清醒期的倾向不会交给排计划那一步，所以不必为了凑数重复写同一天的现象。
        4. suggestions：给用户的建议，最多 3 条（会在晨报里标成「建议」）。如果某条搁置线（status=shelved）实际上今天花了不少时间，建议把它换上来。
        5. question：最多一个问题，问记录本身说不清、只有用户知道的事（例如长时间没有记录时是离开了还是在纸上工作）。没有就 null。
        6. notes_for_planner：给排下一天计划那一步的要点（哪段时间适合难的事、哪条线需要保护、要避免什么），3–5 行。
        7. line_checks：工作线是否已经结束，看的是"这件事做没做完"，不是几天没碰。只针对 status 为 active/shelved 且 check_open=false 的线：
           - maybe_done：记录或截图里有完成的迹象（页面或记录里出现了这件事已经交付、提交或收尾的明确状态），evidence 写看到的迹象和编号；
           - stale：days_since_active ≥ 7 且没有任何完成迹象，只是问用户还在不在做，evidence 写"N 天没有记录"。
           只是在等（截止日未到、等审稿、等下一轮）的迹象明显时不要问。没有就给 []。最多 2 条。用户会自己确认，不要据此改计划。

        8. project_updates：只提取有直接证据的新进展、已作出的决定及理由、或具体阻塞。每条给同一工作线的时间线 R 编号 ref。
           不能用时长、打开窗口、计划或自己的建议证明任务已完成。不要记录敏感信息或私人对话。每条最多 100 字，总计最多 3 条，无证据填 []。
           这些只是待核实的草稿，不得当成用户已经确认的项目记忆。
        对账里的「休息/娱乐」(sphere_id=leisure) 是固定类别，不是工作线：如实记录，不评价，不要建议减少它，排计划时也不为它排块。
        原则：数字只引用下面给出的记录值，不要自己编数字；不评价用户；截图里如有聊天、邮件等私人内容，只说活动类型，不转述内容、人名或数字。

        \(input.secretary ?? "秘书的当前认知：（无）")
        工作线：
        \((try? JSON.string(input.spheres)) ?? "[]")
        对账与时间线（R 编号可作为证据引用）：
        \((try? JSON.string(input.reconciliation)) ?? "{}")
        白天看过的关键帧：
        \(input.keyframes.isEmpty ? "（无）" : input.keyframes.joined(separator: "\n"))
        今天粘贴整理的材料：
        \(input.pasted.isEmpty ? "（无）" : input.pasted.joined(separator: "\n"))
        截图（S 编号，附 OCR 片段）：
        \((try? JSON.string(input.shots)) ?? "[]")
        还没归线的待办：
        \((input.todos ?? []).isEmpty ? "（无）" : (input.todos ?? []).joined(separator: "\n"))
        已有偏好档案：
        \((try? JSON.string(input.facts)) ?? "[]")
        过去 14 天对账与已确认项目记忆：
        \(input.history.isEmpty ? "（暂无）" : input.history.joined(separator: "\n"))
        用户对之前问题的回答：
        \(input.answers.isEmpty ? "（暂无）" : input.answers.joined(separator: "\n"))
        """
    }

    public func images(for input: Input) -> [URL] { input.imagePaths.map(URL.init(fileURLWithPath:)) }
}

public struct DaydreamPlan: LLMTask {
    public static let name = "DaydreamPlan"
    public static let promptVersion = "daydream_plan.v11"
    public static let tier = LLMTier.deep

    public struct StepRef: Codable, Sendable {
        public var id: String; public var text: String
        /// Minutes it takes, and when (the user's word when user_said). Optional: older inputs decode.
        public var estimate_min: Int? = nil; public var when_hint: String? = nil; public var user_said: Bool? = nil
    }
    public struct SphereRef: Codable, Sendable { public var id: String; public var name: String; public var open_steps: [StepRef] }
    public struct Input: Codable, Sendable {
        public var today: String
        public var tomorrow: String
        public var spheres: [SphereRef]
        public var reconciliation: [ReconRow]
        public var hourly: [String]
        public var notes: String
        public var patterns: [String]
        public var facts: [String]
        public var fixedBlocks: [String]
        /// Deadlines and reminders from pastes ("MM-dd HH:mm 截止：…"). Optional so v2 inputs still decode.
        public var deadlines: [String]? = nil
        /// Self-check problems of the previous attempt (empty on v1).
        public var problems: [String]
        public var previousAttempt: [Block]?
        /// "HH:MM–HH:MM" (hours may pass 24) and the personal focus-block limit; optional so older inputs decode.
        public var window: String? = nil
        public var focusMaxMin: Int? = nil
        /// SecretaryState.promptBlock: where the user is and what they said about themselves (optional: older inputs decode).
        public var secretary: String? = nil
        /// Open to-dos without a line (sphere_id "" when planned). Optional: older inputs decode.
        public var todos: [StepRef]? = nil
    }
    public struct Block: Codable, Sendable, Equatable {
        public var start: String; public var end: String; public var sphere_id: String; public var title: String; public var is_focus: Bool
        /// The open step this block is for; nil for a time box. Optional so v1 outputs still decode.
        public var next_step_id: String?
    }
    public struct Output: Codable, Sendable, Equatable { public var blocks: [Block]; public var adjustments: [String]; public var rationale: String }

    public static let outputSchema = """
    {
      "type": "object", "additionalProperties": false, "required": ["blocks","adjustments","rationale"],
      "properties": {
        "blocks": {"type": "array", "items": {
          "type": "object", "additionalProperties": false, "required": ["start","end","sphere_id","title","is_focus","next_step_id"],
          "properties": {
            "start": {"type": "string", "description": "HH:MM，北京时间"},
            "end": {"type": "string", "description": "HH:MM；小时数可以超过 24，表示次日凌晨"},
            "sphere_id": {"type": "string", "description": "工作线 id；做没归线的待办时为空字符串"},
            "title": {"type": "string", "description": "≤15 字"},
            "is_focus": {"type": "boolean"},
            "next_step_id": {"type": ["string","null"], "description": "这块要做的那一步（open_steps 里的 id）；集中回消息之类的时间盒填 null"}
          }}},
        "adjustments": {"type": "array", "items": {"type": "string"}},
        "rationale": {"type": "string"}
      }
    }
    """

    public init() {}

    public func prompt(for input: Input) -> String {
        """
        你在为用户排下一个清醒期（醒来到入睡，按北京时间 \(input.tomorrow) 的钟点）的计划。不要执行命令，不要读写文件，不要上网。
        规则（违反会被自检打回）：
        - 这是建议。优先明确待办、截止时间和用户填写的目标。只有项目名或历史耗时不足以排程，没有依据就留空。不要把短期作息当作偏好。
        - 只用下面列出的活跃工作线（sphere_id 必须是其中之一；做"还没归线的待办"时 sphere_id 为空字符串 ""，next_step_id 填它的 id）；时间格式 HH:MM，按 \(input.tomorrow) 的钟点，小时数可以超过 24（表示次日凌晨）。
        - 所有块都落在 \(input.window ?? "用户醒着的时段") 之内：这是从"现在或预计醒来"到"预计入睡"的窗口，按用户自己的作息算出，不要排到窗口外。
          每块至少 15 分钟；块之间不重叠，也不和"已固定的块"重叠。
        - 专注块（is_focus=true）留给最难、最重要的事，放在复盘认为状态最好的时段；单块不超过 \(input.focusMaxMin.map { "\($0)" } ?? "用户能保持的") 分钟（用户自己的基线），
          深度专注全天合计不超过 4 小时（超过后收益很小）。其余块是浅层工作（is_focus=false）。块之间留出余量。
        - 待办带 estimate_min（大概多少分钟）和 when_hint（大概何时；user_said=true 是用户亲口说的，按用户说的放）。
        - 一块只做一件事：要推进某一步就填它的 next_step_id（必须是这条线 open_steps 里的，或还没归线的待办），标题写那一步；不要把几件事塞进同一块。没有具体事项的时间盒（例如"集中回消息"）填 null。这一步提前做完时，对应的块会显示为已完成。
        - adjustments：相对这一天的做法，下一天要做的最多 3 处调整，每条一句，具体可执行（说清哪一块、挪到什么时段或改成什么），依据来自记录。
        - rationale：2–3 句说明依据，只引用给出的记录值。
        \(input.problems.isEmpty ? "" : "\n上一版没有通过自检，问题如下，请修正后重新给出完整计划：\n" + input.problems.map { "- \($0)" }.joined(separator: "\n") + "\n上一版：\((try? JSON.string(input.previousAttempt ?? [])) ?? "[]")\n")
        \(input.secretary ?? "秘书的当前认知：（无）")
        活跃工作线（open_steps 是还没做完的步骤）：
        \((try? JSON.string(input.spheres)) ?? "[]")
        还没归线的待办：
        \((try? JSON.string(input.todos ?? [])) ?? "[]")
        今天（\(input.today)）的对账：
        \((try? JSON.string(input.reconciliation)) ?? "[]")
        今天每小时的投入（分钟）：
        \(input.hourly.isEmpty ? "（无）" : input.hourly.joined(separator: "\n"))
        复盘给排计划的要点：
        \(input.notes.isEmpty ? "（无）" : input.notes)
        行为模式：
        \(input.patterns.isEmpty ? "（无）" : input.patterns.map { "- \($0)" }.joined(separator: "\n"))
        \(ProfileFacts.heading)
        \(input.facts.isEmpty ? "（暂无）" : input.facts.map { "- \($0)" }.joined(separator: "\n"))
        已固定的块（用户自己排的，不要动）：
        \(input.fixedBlocks.isEmpty ? "（无）" : input.fixedBlocks.joined(separator: "\n"))
        用户记下的截止和提醒（有截止的事要倒排：截止前留够时间做完，临近的优先排；提醒的时刻不要排专注块）：
        \((input.deadlines ?? []).isEmpty ? "（无）" : (input.deadlines ?? []).joined(separator: "\n"))
        """
    }
}

/// Deterministic self-check for a generated plan.
public enum PlanCheck {
    /// Where and how long blocks may go. "HH:MM" counts from `t0` (midnight of the plan's date); hours past 24 are the
    /// small hours of the next date, so a night owl's day fits.
    public struct Rules: Sendable, Equatable {
        public var t0: Double
        /// Absolute bounds: not before now or the expected wake, not after the expected sleep.
        public var windowStart: Double
        public var windowEnd: Double
        /// One focus block at most this long (the personal baseline).
        public var maxFocusBlock: Double
        /// Deep focus per day.
        public var maxDeep: Double
        public init(t0: Double, windowStart: Double, windowEnd: Double, maxFocusBlock: Double, maxDeep: Double = FocusBaseline.maxDeepPerDay) {
            self.t0 = t0; self.windowStart = windowStart; self.windowEnd = windowEnd; self.maxFocusBlock = maxFocusBlock; self.maxDeep = maxDeep
        }
        /// "HH:MM–HH:MM" in the plan's own clock (hours may pass 24).
        public var windowText: String { "\(PlanCheck.hhmm(windowStart - t0))–\(PlanCheck.hhmm(windowEnd - t0))" }
    }

    public static func hhmm(_ s: Double) -> String { String(format: "%02d:%02d", Int(s) / 3600, Int(s) % 3600 / 60) }

    /// "HH:MM" → seconds from the plan date's midnight. Hours 0–47 (past 24 = the next date's small hours).
    public static func seconds(_ s: String) -> Double? {
        let p = s.split(separator: ":")
        guard p.count == 2, let h = Int(p[0]), let m = Int(p[1]), (0..<48).contains(h), (0..<60).contains(m) else { return nil }
        return Double(h * 3600 + m * 60)
    }

    /// The user is already up in a newer period than the one a run reviewed (a catch-up, a late or backfill run): the
    /// plan is for the rest of that period, not for the one after the next sleep.
    public static func plansCurrent(state: SecretaryState?, runPeriodStart: Date?) -> Bool {
        guard let s = state, let r = runPeriodStart, !s.period.isCalendar else { return false }
        return s.presence != .asleep && s.period.start > r
    }

    /// Which period a review's plan is for (its label and the midnight its HH:MM count from) and its window.
    public struct Target: Sendable, Equatable { public var day: String; public var t0: Double; public var rules: Rules; public var current: Bool }

    /// `next`: the label/midnight to use when there is no rhythm to go by (the calendar date after the run's day).
    public static func target(now: Date, state: SecretaryState?, runPeriodStart: Date, baselineMin: Int, waking: Bool,
                              next: (day: String, t0: Double)) -> Target {
        if waking, plansCurrent(state: state, runPeriodStart: runPeriodStart), let s = state {
            let from = max(now, s.period.start)
            let t0 = TodayReader.dayStart(for: from).unix
            return Target(day: s.period.day, t0: t0, rules: rules(t0: t0, now: now, state: s, baselineMin: baselineMin, runPeriodStart: runPeriodStart),
                          current: true)
        }
        let (day, t0): (String, Double) = {
            if waking, let w = state?.expectedWake, w > now { return (DayKey.string(for: w), TodayReader.dayStart(for: w).unix) }
            return next
        }()
        return Target(day: day, t0: t0, rules: rules(t0: t0, now: now, state: state, baselineMin: baselineMin, runPeriodStart: runPeriodStart),
                      current: false)
    }

    /// The window for planning the next day: from max(now, expected wake) to the expected sleep (medians of recent days).
    /// Without enough history: from max(now, 06:00 of the plan date) for 18 h. When the user is already up in a newer
    /// period than `runPeriodStart` (see `plansCurrent`): from max(now, that period's wake) to its expected sleep.
    public static func rules(t0: Double, now: Date, state: SecretaryState?, baselineMin: Int, runPeriodStart: Date? = nil) -> Rules {
        if let s = state, plansCurrent(state: s, runPeriodStart: runPeriodStart) {
            let start = max(now.unix, s.period.start.unix)
            var end = s.expectedSleep?.unix ?? s.medianAwake.map { s.period.start.unix + $0 } ?? s.period.start.unix + 16 * 3600
            // Up later than usual: at least 2 h ahead.
            end = min(max(end, start + 2 * 3600), t0 + 47 * 3600)
            return Rules(t0: t0, windowStart: start, windowEnd: end, maxFocusBlock: Double(baselineMin) * 60)
        }
        let fallbackStart = max(now.unix, t0 + 6 * 3600)
        var start = fallbackStart, end = t0 + 24 * 3600
        if let s = state, let awake = s.medianAwake {
            if let w = s.expectedWake?.unix {
                start = max(now.unix, w)
                end = w + awake
            }
        }
        end = min(end, t0 + 47 * 3600)
        if end - start < 3600 { start = fallbackStart; end = max(t0 + 24 * 3600, fallbackStart + 6 * 3600) }
        return Rules(t0: t0, windowStart: start, windowEnd: end, maxFocusBlock: Double(baselineMin) * 60)
    }

    public static func validate(_ blocks: [DaydreamPlan.Block], active: Set<String>, fixed: [TodayReader.Interval], rules r: Rules) -> [String] {
        var problems: [String] = []
        var kept: [(Double, Double, String)] = []
        var deep = 0.0
        for b in blocks {
            let tag = "\(b.start)–\(b.end)「\(b.title)」"
            guard let a = seconds(b.start), let e = seconds(b.end) else { problems.append("\(tag) 时间格式不对"); continue }
            if r.t0 + a < r.windowStart - 59 { problems.append("\(tag) 早于可排的起点 \(hhmm(r.windowStart - r.t0))（现在或预计醒来）") }
            if r.t0 + e > r.windowEnd + 59 { problems.append("\(tag) 晚于预计入睡 \(hhmm(r.windowEnd - r.t0))") }
            if e - a < 15 * 60 { problems.append("\(tag) 不足 15 分钟或结束早于开始") }
            if !active.contains(b.sphere_id) { problems.append("\(tag) 的 sphere_id 不是活跃工作线") }
            if let o = kept.first(where: { $0.0 < e && a < $0.1 }) { problems.append("\(tag) 和 \(o.2) 重叠") }
            if fixed.contains(where: { $0.start < e && a < $0.end }) { problems.append("\(tag) 和已固定的块重叠") }
            if b.is_focus, e - a > r.maxFocusBlock + 59 { problems.append("\(tag) 专注 \(Int((e - a) / 60)) 分钟，超过用户的单块上限 \(Int(r.maxFocusBlock / 60)) 分钟") }
            if b.is_focus { deep += max(0, e - a) }
            kept.append((a, e, tag))
        }
        if deep > r.maxDeep + 59 { problems.append("深度专注合计 \(String(format: "%.1f", deep / 3600)) 小时，超过 \(Int(r.maxDeep / 3600)) 小时") }
        return problems
    }

    /// Last resort after the retry: keep blocks that pass on their own, in order, without overlaps. A focus block
    /// over the personal limit, or past the day's deep-focus total, stays as shallow work.
    public static func sanitize(_ blocks: [DaydreamPlan.Block], active: Set<String>, fixed: [TodayReader.Interval], rules r: Rules) -> [DaydreamPlan.Block] {
        var out: [DaydreamPlan.Block] = []
        var deep = 0.0
        for b in blocks {
            guard let a = seconds(b.start), let e = seconds(b.end), r.t0 + a >= r.windowStart - 59, r.t0 + e <= r.windowEnd + 59,
                  e - a >= 15 * 60, active.contains(b.sphere_id),
                  !fixed.contains(where: { $0.start < e && a < $0.end }),
                  !out.contains(where: { seconds($0.start)! < e && a < seconds($0.end)! }) else { continue }
            var c = b
            if c.is_focus, e - a > r.maxFocusBlock + 59 || deep + e - a > r.maxDeep + 59 { c.is_focus = false }
            if c.is_focus { deep += e - a }
            out.append(c)
        }
        return out
    }
}

// MARK: - Step outputs (stored in daydream_steps.output_json; the report reads them)

public struct ReconRow: Codable, Sendable, Equatable {
    public var sphere_id: String
    public var name: String
    public var status: String
    public var planned_min: Int
    public var actual_min: Int
    public var longest_min: Int
    public var switch_aways: Int
}

public struct TimelineRef: Codable, Sendable, Equatable {
    public var ref: String
    public var time: String
    public var minutes: Int
    public var sphere: String
    public var label: String
    public var is_switch: Bool
    public var run_id: String
}

public struct Reconciliation: Codable, Sendable, Equatable {
    public var day: String
    public var rows: [ReconRow]
    public var at_computer_min: Int
    public var longest_min: Int
    public var switches: Int
    public var unattributed_min: Int
    public var away_min: Int
    public var first_activity: String?
    public var last_activity: String?
    /// Stretches ≥ 30 min without any record between the first and last activity.
    public var gaps: [String]
    public var hourly: [String]
    public var streaks: [String]
    public var timeline: [TimelineRef]
    public var segments: Int
    public var shots_total: Int
    public var shots_kept: Int
}

public struct AttributionStepOutput: Codable, Sendable { public var part: Int; public var parts: Int; public var lines: Int; public var runs: Int }

public struct ReviewStepOutput: Codable, Sendable {
    public var review: DaydreamReview.Output
    public var trace: [String]
    public var newFactIDs: [String]
    public var shotIDs: [String]
}

public struct PlanStepOutput: Codable, Sendable {
    public var skipped: String?
    public var versions: Int
    public var problems: [[String]]
    public var output: DaydreamPlan.Output?
    public var final: [DaydreamPlan.Block]
    public var trace: String
    /// The date the plan's clock times count from (the next waking period's wake date). Optional: older runs.
    public var planDay: String? = nil
}

public struct MorningReport: Codable, Sendable, Equatable {
    public struct Row: Codable, Sendable, Equatable {
        public var name: String; public var status: String
        public var planned_min: Int; public var actual_min: Int; public var longest_min: Int; public var switch_aways: Int
    }
    public struct PlanBlock: Codable, Sendable, Equatable {
        public var start: String; public var end: String; public var sphere: String; public var title: String; public var is_focus: Bool
    }
    public struct Call: Codable, Sendable, Equatable {
        public var id: String; public var task: String; public var model: String; public var seconds: Double; public var status: String
    }
    public var runID: String
    public var day: String
    public var tomorrow: String
    public var trigger: String
    public var generatedAt: Double
    public var rows: [Row]
    public var atComputerMin: Int
    public var longestMin: Int
    public var switches: Int
    public var unattributedMin: Int
    public var mismatch: String
    public var patterns: [DaydreamReview.Pattern]
    public var adjustments: [String]
    public var plan: [PlanBlock]
    public var suggestions: [String]
    public var question: String?
    public var trace: [String]
    public var calls: [Call]
    public var wallSeconds: Double
    public var archiveDir: String?
    /// "Is this line over?" questions raised tonight (answered in the widget). nil in reports before v2.
    public var lineChecks: [String]? = nil
    /// "waking" when the reviewed day was a waking period; nil = an older report about a calendar day (not re-run).
    public var dayKind: String? = nil
    public var isCalendarDay: Bool { dayKind != "waking" }
}

// MARK: - The step job

public struct DaydreamStepJob: JobHandler {
    public static let kind = "daydream_step"
    let db: AppDatabase
    let runner: LLMRunner
    let queue: JobQueue
    public init(db: AppDatabase, runner: LLMRunner, queue: JobQueue) { self.db = db; self.runner = runner; self.queue = queue }

    public struct Payload: Codable, Sendable, Equatable {
        public var runID: String; public var step: DaydreamStep; public var chunk: Int
        public init(runID: String, step: DaydreamStep, chunk: Int = 0) { self.runID = runID; self.step = step; self.chunk = chunk }
        var key: String { step == .attribution ? "attribution#\(chunk)" : step.rawValue }
    }

    static func enqueue(_ queue: JobQueue, _ p: Payload) async throws {
        try await queue.enqueue(kind: kind, priority: .daydream, payload: try JSON.string(p), needsLLM: p.step.needsLLM, maxAttempts: 2)
    }

    struct Run: Sendable {
        var id: String; var day: String; var trigger: String; var d0: Double; var end: Double; var startedAt: Double; var status: String
        /// The day this run covers, as recorded when it started (later boundary moves don't change a run).
        var period: DayPeriod { DayPeriod(day: day, start: Date(timeIntervalSince1970: d0), end: Date(timeIntervalSince1970: end)) }
        /// Midnight of the calendar date after the run's day: plans are still written in that date's HH:MM (P6 moves
        /// them to the next waking period). Equals d0 + 24 h in calendar mode.
        var nextDate: (day: String, t0: Double) {
            let d = WakingPeriods.nextDay(day)
            return (d, TodayReader.dayStart(for: WakingPeriods.noon(of: d) ?? Date(timeIntervalSince1970: d0 + 86_400 + 3600)).unix)
        }
    }

    public func handle(_ job: Job) async throws -> String? {
        let p = try JSON.decode(Payload.self, job.payload)
        guard let run = try await db.writer.read({ db in
            try Row.fetchOne(db, sql: "SELECT * FROM daydream_runs WHERE id = ?", arguments: [p.runID]).map {
                Run(id: $0["id"], day: $0["day"], trigger: $0["trigger"], d0: $0["scope_start"], end: $0["scope_end"],
                    startedAt: $0["started_at"], status: $0["status"])
            }
        }) else { return "no run \(p.runID)" }
        guard run.status == "running" else { return "run \(run.status)" }
        let already = try await db.writer.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM daydream_steps WHERE run_id = ? AND step = ?)", arguments: [run.id, p.key]) ?? false
        }
        if already {
            if let next = try await nextPayload(after: p, run: run) { try await Self.enqueue(queue, next) }
            return "step \(p.key) already done"
        }
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE daydream_runs SET current_step = ? WHERE id = ?", arguments: [p.key, run.id])
        }
        let t0 = Date()
        do {
            let (json, calls, summary) = try await perform(p, run: run, jobID: job.id)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            try await db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO daydream_steps (id, run_id, step, created_at, duration_ms, llm_call_ids, output_json) VALUES (?,?,?,?,?,?,?)
                    """, arguments: [IDs.new(), run.id, p.key, Date().unix, ms, try JSON.string(calls), json])
            }
            if let next = try await nextPayload(after: p, run: run) { try await Self.enqueue(queue, next) }
            return "\(p.key): \(summary) (\(ms / 1000)s)"
        } catch let e as LLMError where e.isDeferral {
            throw e   // paused / waiting for quota: the run stays open and the step runs later
        } catch {
            let maxAttempts = try await db.writer.read { db in
                try Int.fetchOne(db, sql: "SELECT max_attempts FROM jobs WHERE id = ?", arguments: [job.id]) ?? 2
            }
            if job.attempts + 1 >= maxAttempts {
                try await db.writer.write { db in
                    try db.execute(sql: "UPDATE daydream_runs SET status = 'failed', finished_at = ?, error = ? WHERE id = ?",
                                   arguments: [Date().unix, "\(p.key): \(error)", run.id])
                }
            }
            throw error
        }
    }

    func nextPayload(after p: Payload, run: Run) async throws -> Payload? {
        switch p.step {
        case .attribution:
            let parts = try await db.writer.read { db in try Self.attributionParts(db, run: run) }
            return p.chunk + 1 < parts ? Payload(runID: run.id, step: .attribution, chunk: p.chunk + 1) : Payload(runID: run.id, step: .reconcile)
        case .reconcile: return Payload(runID: run.id, step: .review)
        case .review: return Payload(runID: run.id, step: .plan)
        case .plan: return Payload(runID: run.id, step: .report)
        case .report: return nil
        }
    }

    static func attributionParts(_ db: Database, run: Run) throws -> Int {
        let n = try Daydream.dayLines(db, from: run.d0, to: run.end).count
        return max(1, (n + Daydream.chunkLines - 1) / Daydream.chunkLines)
    }

    func stepOutput<T: Decodable>(_ type: T.Type, run: Run, step: String) async throws -> T {
        guard let s = try await db.writer.read({ db in
            try String.fetchOne(db, sql: "SELECT output_json FROM daydream_steps WHERE run_id = ? AND step = ?", arguments: [run.id, step])
        }) else { throw DaydreamError.missingStep(step) }
        return try JSON.decode(T.self, s)
    }

    func perform(_ p: Payload, run: Run, jobID: Int64) async throws -> (String, [String], String) {
        switch p.step {
        case .attribution: return try await attribution(p, run: run, jobID: jobID)
        case .reconcile:
            let r = try await reconcile(run: run)
            return (try JSON.string(r), [], "\(r.rows.count) spheres, \(r.at_computer_min) min")
        case .review: return try await review(run: run, jobID: jobID)
        case .plan: return try await plan(run: run, jobID: jobID)
        case .report: return try await report(run: run)
        }
    }

    // MARK: attribution

    func attribution(_ p: Payload, run: Run, jobID: Int64) async throws -> (String, [String], String) {
        let (all, spheres, facts) = try await db.writer.read { db in
            (try Daydream.dayLines(db, from: run.d0, to: run.end),
             try Sphere.fetchAll(db, sql: "SELECT * FROM spheres WHERE status IN ('active','shelved','proposed') ORDER BY created_at"),
             try ProfileFacts.lines(db))
        }
        let parts = max(1, (all.count + Daydream.chunkLines - 1) / Daydream.chunkLines)
        let lo = p.chunk * Daydream.chunkLines
        guard lo < all.count else {
            return (try JSON.string(AttributionStepOutput(part: p.chunk + 1, parts: parts, lines: 0, runs: 0)), [], "no lines")
        }
        let lines = all[lo..<min(lo + Daydream.chunkLines, all.count)].enumerated().map { i, l in
            SubtitleBatcher.Line(i: i, start: l.start, end: l.end, text: l.text, segmentIDs: l.segmentIDs, record: l.record)
        }
        let (previous, hints) = try await db.writer.read { db in
            (try SubtitleAttributionJob.previousContext(db, before: lines[0].start, spheres: spheres),
             try SubtitleAttributionJob.hints(db, lines: lines, spheres: spheres))
        }
        let batchID = "daydream:\(run.id):\(p.chunk)"
        let input = SubtitleAttribution.Input(
            batchID: batchID, subtitles: SubtitleBatcher.llmJSON(lines), lineCount: lines.count,
            spheres: spheres.map { .init(id: $0.id, name: $0.name, status: $0.status.rawValue) },
            previous: previous, hints: hints, profile: facts,
            secretary: try? await db.writer.read { try SecretaryState.compute($0, now: Date(timeIntervalSince1970: lines.map(\.end).max()!)).promptBlock(.brief) })
        let result = try await runner.run(DaydreamAttribution(part: p.chunk + 1, parts: parts), input, jobID: jobID)
        let n = try await SubtitleAttributionJob.apply(result.output, callID: result.callID, batchID: batchID, lines: lines,
                                                       range: (lines[0].start, lines.map(\.end).max()!), spheres: spheres,
                                                       producer: .daydream, promptVersion: DaydreamAttribution.promptVersion, db: db)
        let out = AttributionStepOutput(part: p.chunk + 1, parts: parts, lines: lines.count, runs: n)
        return (try JSON.string(out), [result.callID], "part \(p.chunk + 1)/\(parts): \(lines.count) lines → \(n) runs")
    }

    // MARK: reconcile (local)

    func reconcile(run: Run) async throws -> Reconciliation {
        let d0 = run.d0, d1 = run.end
        let r = try await db.writer.write { db -> Reconciliation in
            let snap = try TodayReader.snapshot(db, now: Date(timeIntervalSince1970: d1 - 1), period: run.period)
            let spheres = Dictionary(uniqueKeysWithValues: try Sphere.fetchAll(db).map { ($0.id, $0) })
            func name(_ sid: String?) -> String { sid == Leisure.id ? Leisure.name : sid.flatMap { spheres[$0]?.name } ?? "未归线" }
            let rows = snap.perSphere.map { sid, s in
                ReconRow(sphere_id: sid, name: name(sid), status: sid == Leisure.id ? "leisure" : spheres[sid]?.status.rawValue ?? "?",
                         planned_min: Int(s.plannedSeconds / 60), actual_min: Int(s.actualSeconds / 60),
                         longest_min: Int(s.longestRunSeconds / 60), switch_aways: s.switchAways)
            }.sorted { ($0.actual_min, $0.planned_min) > ($1.actual_min, $1.planned_min) }
            let runs = snap.runs
            let unattributed = runs.filter { $0.sphereId == nil && $0.label != "away" }.reduce(0) { $0 + $1.end - $1.start }
            let away = runs.filter { $0.label == "away" }.reduce(0) { $0 + $1.end - $1.start }
            // Hourly minutes per sphere.
            var hourly: [Int: [String: Double]] = [:]
            for r in runs where r.sphereId != nil {
                var t = r.start
                while t < r.end {
                    let h = Daydream.hour(Date(timeIntervalSince1970: t))
                    let hourEnd = d0 + Double((Int((t - d0) / 3600) + 1) * 3600)
                    let e = min(r.end, hourEnd)
                    hourly[h, default: [:]][name(r.sphereId), default: 0] += e - t
                    t = e
                }
            }
            let hourlyLines = hourly.keys.sorted().map { h in
                "\(String(format: "%02d", h)):00 " + hourly[h]!.sorted { $0.value > $1.value }.map { "\($0.key) \(Int($0.value / 60))" }.joined(separator: "、")
            }
            // Timeline refs (runs ≥ 1 min, merged view the model can cite).
            var timeline: [TimelineRef] = []
            for r in runs where r.end - r.start >= 60 {
                timeline.append(TimelineRef(ref: "R\(timeline.count + 1)", time: "\(Daydream.hm(r.start))–\(Daydream.hm(r.end))",
                                            minutes: Int((r.end - r.start) / 60), sphere: r.label == "away" ? "离开" : name(r.sphereId),
                                            label: r.label == "away" ? "" : (r.label ?? ""), is_switch: r.isSwitch, run_id: r.id))
            }
            let streaks = snap.streaks.filter { $0.end.timeIntervalSince($0.start) >= 600 }.map {
                "\(Daydream.hm($0.start.unix))–\(Daydream.hm($0.end.unix)) \(name($0.sphereId)) \(Int($0.end.timeIntervalSince($0.start) / 60)) 分钟"
            }
            let present = runs.filter { $0.label != "away" }.sorted { $0.start < $1.start }
            var gaps: [String] = []
            for (a, b) in zip(present, present.dropFirst()) where b.start - a.end >= 1800 {
                gaps.append("\(Daydream.hm(a.end))–\(Daydream.hm(b.start)) 无记录")
            }
            let segCount = try Int.fetchOne(db, sql: "SELECT count(*) FROM activity_segments WHERE start_at >= ? AND start_at < ?", arguments: [d0, run.end]) ?? 0
            let shots = try Row.fetchOne(db, sql: "SELECT count(*) AS n, sum(path IS NOT NULL) AS k FROM screenshots WHERE captured_at >= ? AND captured_at < ?",
                                         arguments: [d0, run.end])
            let rec = Reconciliation(
                day: run.day, rows: rows, at_computer_min: Int(snap.stats.atComputerSeconds / 60),
                longest_min: Int(snap.stats.longestRunSeconds / 60), switches: snap.stats.switches,
                unattributed_min: Int(unattributed / 60), away_min: Int(away / 60),
                first_activity: present.first.map { Daydream.hm($0.start) }, last_activity: present.last.map { Daydream.hm($0.end) },
                gaps: gaps, hourly: hourlyLines, streaks: streaks, timeline: Array(timeline.prefix(200)),
                segments: segCount, shots_total: shots?["n"] ?? 0, shots_kept: shots?["k"] ?? 0)

            // Recorded values → daily_stats (derived layer, producer daydream), labelled by what "a day" was.
            let waking = try WakingPeriods.mode(db) == .waking && !run.period.isCalendar
            let d = Derivation(kind: "daily_stats", producer: .daydream, promptVersion: Self.statsVersion(waking: waking),
                               scopeStart: d0, scopeEnd: d1, note: "daydream:\(run.id)")
            try d.insert(db)
            func stat(_ sid: String?, _ metric: String, _ v: Double) throws {
                try db.execute(sql: "INSERT INTO daily_stats (id, derivation_id, day, sphere_id, metric, value) VALUES (?,?,?,?,?,?)",
                               arguments: [IDs.new(), d.id, run.day, sid, metric, v])
            }
            for (sid, s) in snap.perSphere {
                try stat(sid, "planned_seconds", s.plannedSeconds); try stat(sid, "actual_seconds", s.actualSeconds)
                try stat(sid, "longest_run_seconds", s.longestRunSeconds); try stat(sid, "switch_aways", Double(s.switchAways))
            }
            try stat(nil, "at_computer_seconds", snap.stats.atComputerSeconds)
            try stat(nil, "longest_run_seconds", snap.stats.longestRunSeconds)
            try stat(nil, "switches", Double(snap.stats.switches))
            try stat(nil, "unattributed_seconds", unattributed)
            return rec
        }
        return r
    }

    // MARK: review (deep)

    static let maxShots = 6

    /// daily_stats version for a day: waking periods (`daily_stats.v2(waking)`, as the recompute writes) or calendar days.
    static func statsVersion(waking: Bool) -> String { waking ? DayRecompute.statsVersion : "daily_stats.v1" }

    /// Earlier days' recorded values (latest stats per day, 14 days), only those of the active "day" kind: a calendar
    /// day and a waking period with the same label are different spans and are never mixed.
    static func history(_ db: Database, before day: String, waking: Bool, names: [String: String]) throws -> [String] {
        let version = statsVersion(waking: waking)
        var history: [String] = []
        let days = try String.fetchAll(db, sql: """
            SELECT DISTINCT s.day FROM daily_stats s JOIN derivations d ON d.id = s.derivation_id
            WHERE s.day < ? AND d.prompt_version = ? ORDER BY s.day DESC LIMIT 14
            """, arguments: [day, version])
        for day in days.reversed() {
            guard let did = try String.fetchOne(db, sql: """
                SELECT s.derivation_id FROM daily_stats s JOIN derivations d ON d.id = s.derivation_id
                WHERE s.day = ? AND d.prompt_version = ? ORDER BY d.created_at DESC LIMIT 1
                """, arguments: [day, version]) else { continue }
            var per: [String: [String: Double]] = [:]
            for r in try Row.fetchAll(db, sql: "SELECT sphere_id, metric, value FROM daily_stats WHERE derivation_id = ?", arguments: [did]) {
                per[(r["sphere_id"] as String?) ?? "", default: [:]][r["metric"]] = r["value"]
            }
            let parts = per.filter { !$0.key.isEmpty }.sorted { ($0.value["actual_seconds"] ?? 0) > ($1.value["actual_seconds"] ?? 0) }.map { sid, m in
                "\(names[sid] ?? "?") 计划 \(Int((m["planned_seconds"] ?? 0) / 60))m 实际 \(Int((m["actual_seconds"] ?? 0) / 60))m 最长 \(Int((m["longest_run_seconds"] ?? 0) / 60))m 切走 \(Int(m["switch_aways"] ?? 0))"
            }
            history.append("\(day)：在电脑前 \(Int((per[""]?["at_computer_seconds"] ?? 0) / 60))m；" + parts.joined(separator: "；"))
        }
        return history
    }

    func review(run: Run, jobID: Int64) async throws -> (String, [String], String) {
        let recon = try await stepOutput(Reconciliation.self, run: run, step: DaydreamStep.reconcile.rawValue)
        let d0 = run.d0
        struct Gathered: Sendable {
            var spheres: [DaydreamReview.SphereRef]; var keyframes: [String]; var pasted: [String]; var facts: [DaydreamReview.FactRef]
            var history: [String]; var answers: [String]; var shots: [(ShotRow, String)]; var todos: [String]
        }
        let g = try await db.writer.read { db -> Gathered in
            let all = try Sphere.fetchAll(db)
            let names = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0.name) })
            var next: [String: String] = [:]
            for r in try Row.fetchAll(db, sql: "SELECT sphere_id, text FROM next_steps WHERE done_at IS NULL AND dropped_at IS NULL AND sphere_id IS NOT NULL ORDER BY created_at") {
                next[r["sphere_id"]] = r["text"]
            }
            let seen = Set(recon.rows.map(\.sphere_id))
            var lastWork: [String: Double] = [:]
            for r in try Row.fetchAll(db, sql: "SELECT sphere_id, max(end_at) AS t FROM attributed_runs WHERE sphere_id IS NOT NULL AND start_at < ? GROUP BY sphere_id",
                                      arguments: [run.end]) { lastWork[r["sphere_id"]] = r["t"] }
            let openChecks = Set(try String.fetchAll(db, sql: "SELECT sphere_id FROM sphere_checks WHERE resolved_at IS NULL"))
            let spheres = all.filter { [.active, .shelved, .proposed].contains($0.status) || seen.contains($0.id) }
                .map { DaydreamReview.SphereRef(id: $0.id, name: $0.name, status: $0.status.rawValue, next_step: next[$0.id],
                                                days_since_active: lastWork[$0.id].map { max(0, Int((run.end - $0) / 86_400)) },
                                                check_open: openChecks.contains($0.id)) }
            let keyframes = try Row.fetchAll(db, sql: """
                SELECT k.description, k.sphere_id, s.captured_at FROM keyframe_notes k JOIN screenshots s ON s.id = k.screenshot_id
                WHERE s.captured_at >= ? AND s.captured_at < ? ORDER BY s.captured_at LIMIT 40
                """, arguments: [d0, run.end]).map {
                    "\(Daydream.hm($0["captured_at"])) \($0["description"] as String? ?? "")（\(($0["sphere_id"] as String?).flatMap { names[$0] } ?? "未归线")）"
                }
            let pasted = try Row.fetchAll(db, sql: """
                SELECT t.title, t.material_type, t.sphere_id FROM entry_tidies t JOIN entries e ON e.id = t.entry_id
                WHERE e.created_at >= ? AND e.created_at < ? ORDER BY e.created_at LIMIT 30
                """, arguments: [d0, run.end]).map {
                    "\($0["title"] as String? ?? "")（\($0["material_type"] as String? ?? "")，\(($0["sphere_id"] as String?).flatMap { names[$0] } ?? "未归线")）"
                }
            let facts = try Row.fetchAll(db, sql: """
                SELECT id, statement, confidence, evidence, source, evidence_days FROM profile_facts WHERE superseded_by IS NULL
                ORDER BY source = 'stated' DESC, confidence DESC LIMIT 40
                """).map {
                DaydreamReview.FactRef(id: $0["id"], statement: $0["statement"], confidence: $0["confidence"],
                                       evidence_count: ((try? JSON.decode([[String: String]].self, $0["evidence"] as String)) ?? []).count,
                                       source: $0["source"], evidence_days: $0["evidence_days"])
            }
            let history = try Self.history(db, before: run.day, waking: try WakingPeriods.mode(db) == .waking, names: names) + ProjectBrief.context(db)
            let todos = try String.fetchAll(db, sql: "SELECT text FROM next_steps WHERE done_at IS NULL AND dropped_at IS NULL AND sphere_id IS NULL ORDER BY created_at LIMIT 30")
            let answers = try Row.fetchAll(db, sql: """
                SELECT a.question, a.answer, r.day FROM daydream_answers a JOIN daydream_reports r ON r.id = a.report_id ORDER BY a.created_at DESC LIMIT 10
                """).map { "\($0["day"] as String? ?? "")「\($0["question"] as String? ?? "")」→ \($0["answer"] as String? ?? "")" }
            // Representative screenshots: per sphere with ≥ 10 min, frames from the middle of its longest streaks.
            var shots: [(ShotRow, String)] = []
            let streaksBySphere = Dictionary(grouping: try TodayReader.snapshot(db, now: Date(timeIntervalSince1970: run.end - 1), period: run.period).streaks, by: \.sphereId)
            for row in recon.rows where row.actual_min >= 10 && row.sphere_id != Leisure.id {
                let longest = (streaksBySphere[row.sphere_id] ?? []).sorted { $0.end.timeIntervalSince($0.start) > $1.end.timeIntervalSince($1.start) }.prefix(2)
                for s in longest {
                    let cands = try ShotRow.fetchAll(db, sql: ShotRow.select + " AND s.path IS NOT NULL AND s.captured_at >= ? AND s.captured_at <= ? ORDER BY s.captured_at",
                                                     arguments: [s.start.unix, s.end.unix]).filter { !$0.purged && FileManager.default.fileExists(atPath: $0.path!) }
                    if let c = cands.isEmpty ? nil : cands[cands.count / 2] { shots.append((c, row.name)) }
                }
                if shots.count >= Self.maxShots { break }
            }
            return Gathered(spheres: spheres, keyframes: keyframes, pasted: pasted, facts: facts, history: history, answers: answers,
                            shots: Array(shots.prefix(Self.maxShots)), todos: todos)
        }
        var shotRefs: [DaydreamReview.ShotRef] = [], paths: [String] = [], shotIDs: [String] = []
        for (s, sphere) in g.shots {
            let up = URL(fileURLWithPath: s.path!).deletingLastPathComponent().appendingPathComponent("upload", isDirectory: true)
                .appendingPathComponent(s.id + ".jpg")
            if !FileManager.default.fileExists(atPath: up.path) { try ImageDownscale.uploadCopy(of: URL(fileURLWithPath: s.path!), to: up) }
            paths.append(up.path); shotIDs.append(s.id)
            let ocr = OCRLayout.flatten(s.ocr_text ?? "", budget: 120) ?? ""
            shotRefs.append(.init(ref: "S\(paths.count)", time: Daydream.hm(s.captured_at), sphere: sphere, ocr: ocr))
        }
        let input = DaydreamReview.Input(day: run.day, spheres: g.spheres, reconciliation: recon, keyframes: g.keyframes, pasted: g.pasted,
                                         facts: g.facts, history: g.history, answers: g.answers, shots: shotRefs,
                                         imagePaths: runner.textOnly ? [] : paths,   // text-only: the S refs keep their OCR
                                         secretary: try? await db.writer.read { try SecretaryState.compute($0, now: Date(timeIntervalSince1970: run.end)).promptBlock(.full) },
                                         todos: g.todos)
        let result = try await runner.run(DaydreamReview(), input, jobID: jobID)
        let out = result.output
        let refs = Dictionary(uniqueKeysWithValues: recon.timeline.map { ($0.ref, $0.run_id) })
        let shotByRef = Dictionary(uniqueKeysWithValues: zip(shotRefs.map(\.ref), shotIDs))
        let oldFacts = Dictionary(uniqueKeysWithValues: g.facts.map { ($0.id, $0) })
        let ids = shotIDs
        let (trace, newIDs) = try await db.writer.write { db -> ([String], [String]) in
            let d = Derivation(kind: "profile", producer: .daydream, promptVersion: DaydreamReview.promptVersion, llmCallId: result.callID,
                               scopeStart: d0, scopeEnd: run.end, note: "daydream:\(run.id)")
            try d.insert(db)
            // Evidence → raw layer: R refs → the run's activity segments (+ the run row), S refs → screenshots.
            func evidence(_ refList: [String]) throws -> [[String: String]] {
                var out: [[String: String]] = []
                for ref in refList {
                    let key = ref.trimmingCharacters(in: .whitespaces).uppercased()
                    if let sid = shotByRef[key] { out.append(["table": "screenshots", "id": sid, "ref": key]); continue }
                    guard let runID = refs[key] else { continue }
                    if runID.hasPrefix("rule-") {
                        out.append(["table": "activity_segments", "id": String(runID.dropFirst(5)), "ref": key]); continue
                    }
                    out.append(["table": "attributed_runs", "id": runID, "ref": key])
                    let segs = (try? JSON.decode([String].self, try String.fetchOne(db, sql: "SELECT segment_ids FROM attributed_runs WHERE id = ?", arguments: [runID]) ?? "[]")) ?? []
                    for s in segs.prefix(10) { out.append(["table": "activity_segments", "id": s, "ref": key]) }
                }
                return out
            }
            var trace: [String] = [], newIDs: [String] = []
            for u in out.profile_updates {
                let conf = min(max(u.confidence, 0), 1)
                // Only an observed tendency is revised; the user's own rule is never rewritten (the update becomes a new observation).
                let old = u.fact_id.flatMap { oldFacts[$0] }.flatMap { $0.source == ProfileFacts.stated ? nil : $0 }
                // Seen again in another waking period → one more day of evidence; a rerun over the same period adds none.
                var days = 1
                if let old {
                    let oldStart = try Double.fetchOne(db, sql: """
                        SELECT d.scope_start FROM profile_facts f JOIN derivations d ON d.id = f.derivation_id WHERE f.id = ?
                        """, arguments: [old.id])
                    days = (old.evidence_days ?? 1) + (oldStart.map { abs($0 - d0) < 60 } == true ? 0 : 1)
                }
                let fact = ProfileFact(id: IDs.new(), statement: u.statement, confidence: conf, evidence: try JSON.string(try evidence(u.evidence)),
                                       derivationId: d.id, createdAt: Date().unix, supersededBy: nil,
                                       source: ProfileFacts.observed, evidenceDays: days)
                try fact.insert(db)
                newIDs.append(fact.id)
                if let fid = old?.id {
                    try db.execute(sql: "UPDATE profile_facts SET superseded_by = ? WHERE id = ? AND superseded_by IS NULL", arguments: [fact.id, fid])
                    trace.append("偏好档案：「\(u.statement)」置信度 \(String(format: "%.2f", old!.confidence)) → \(String(format: "%.2f", conf))（\(days) 个清醒期）")
                } else {
                    trace.append("偏好档案：新增「\(u.statement)」(\(u.evidence.count) 条证据, 置信度 \(String(format: "%.2f", conf)))")
                }
            }
            // An inferred update always stays outside the planner until explicitly confirmed.
            let kinds: [String: ProjectMemory.Kind] = ["progress": .proposedProgress, "decision": .proposedDecision, "blocker": .proposedBlocker]
            for update in (out.project_updates ?? []).prefix(3) {
                guard let kind = kinds[update.kind], let row = recon.timeline.first(where: { $0.ref == update.ref }),
                      let line = g.spheres.first(where: { $0.id == update.sphere_id && $0.name == row.sphere }),
                      g.spheres.filter({ $0.name == row.sphere }).count == 1 else { continue }
                try ProjectMemory.add(db, sphere: line.id, kind: kind, text: String(update.text.prefix(120)),
                                      now: Date(timeIntervalSince1970: run.end), origin: "日梦 " + row.ref + " · " + row.time,
                                      id: "draft:\(run.day):\(line.id):\(update.kind):\(row.run_id)")
            }
            for (index, suggestion) in out.suggestions.prefix(3).enumerated() {
                guard let sid = suggestion.sphere_id, g.spheres.contains(where: { $0.id == sid }) else { continue }
                try ProjectMemory.add(db, sphere: sid, kind: .review, text: suggestion.text, now: Date(timeIntervalSince1970: run.end),
                                      origin: "日梦 " + run.day, id: "review:\(run.id):\(index)")
            }
            // "Is this line over?" — only questions; the user answers in the widget.
            let eligible = Set(g.spheres.filter { ($0.status == "active" || $0.status == "shelved") && !$0.check_open }.map(\.id))
            for c in (out.line_checks ?? []).prefix(2) where eligible.contains(c.sphere_id) && ["maybe_done", "stale"].contains(c.kind) {
                if try SphereStore.addCheck(db, sphere: c.sphere_id, kind: c.kind, evidence: c.evidence, source: "daydream:\(run.id)", now: Date()) {
                    let n = g.spheres.first { $0.id == c.sphere_id }?.name ?? "?"
                    trace.append("工作线状态：「\(n)」\(c.kind == "maybe_done" ? "可能已完成" : "很久没动") → 等你确认（\(c.evidence)）")
                }
            }
            return (trace, newIDs)
        }
        let stepOut = ReviewStepOutput(review: out, trace: trace, newFactIDs: newIDs, shotIDs: ids)
        return (try JSON.string(stepOut), [result.callID], "\(out.patterns.count) patterns, \(newIDs.count) facts, \(ids.count) shots")
    }

    // MARK: plan (deep, self-checked)

    func plan(run: Run, jobID: Int64) async throws -> (String, [String], String) {
        let recon = try await stepOutput(Reconciliation.self, run: run, step: DaydreamStep.reconcile.rawValue)
        let rev = try await stepOutput(ReviewStepOutput.self, run: run, step: DaydreamStep.review.rawValue)
        // Plan the next waking period: from the expected wake (asleep: when they fell asleep + their usual sleep;
        // still up: expected sleep + usual sleep), for their usual waking length. Without a rhythm yet: the next date.
        let planNow = Date(timeIntervalSince1970: run.startedAt)
        let (state, baseline, waking) = try await db.writer.read { db in
            (try? SecretaryState.compute(db, now: planNow), (try? FocusBaseline.compute(db, now: planNow)) ?? FocusBaseline.defaultMinutes,
             try WakingPeriods.mode(db) == .waking)
        }
        // Already up in a newer period (catch-up after waking, a late or backfill run): the rest of that period.
        let target = PlanCheck.target(now: planNow, state: state, runPeriodStart: run.period.start, baselineMin: baseline,
                                      waking: waking, next: run.nextDate)
        let (tomorrow, t0, rules) = (target.day, target.t0, target.rules)
        let (spheres, todos, facts, fixed, deadlines) = try await db.writer.read { db in
            // Every open to-do: on an active line, or without a line ("" below). A to-do of a line that isn't active
            // waits with its line.
            var open: [String: [DaydreamPlan.StepRef]] = [:]
            for r in try Row.fetchAll(db, sql: """
                SELECT id, sphere_id, text, estimate_min, when_hint, hint_by FROM next_steps WHERE done_at IS NULL AND dropped_at IS NULL ORDER BY created_at
                """) {
                open[(r["sphere_id"] as String?) ?? "", default: []].append(.init(id: r["id"], text: r["text"], estimate_min: r["estimate_min"],
                                                                                  when_hint: r["when_hint"], user_said: (r["hint_by"] as String?) == "user"))
            }
            let spheres = try Sphere.fetchAll(db, sql: "SELECT * FROM spheres WHERE status = 'active' AND id NOT IN (SELECT sphere_id FROM project_briefs WHERE waiting <> '') ORDER BY slot")
                .map { DaydreamPlan.SphereRef(id: $0.id, name: $0.name, open_steps: open[$0.id] ?? []) }
            let todos = Array((open[""] ?? []).prefix(30))
            let facts = try ProfileFacts.lines(db) + ProjectBrief.context(db)
            var fixed: [(Double, Double, String)] = []
            // The user's own blocks in that window (by time, not by day label).
            fixed = try TodayReader.planRows(db, from: rules.windowStart, to: rules.windowEnd).filter { ($0["source"] as String) == "user" || ($0["accepted"] as Bool?) == true }
                .map { ($0["start_at"], $0["end_at"], $0["title"] ?? "") }
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = DayKey.timeZone; f.dateFormat = "MM-dd HH:mm"
            let names = Dictionary(uniqueKeysWithValues: try Sphere.fetchAll(db).map { ($0.id, $0.name) })
            let deadlines = try Row.fetchAll(db, sql: """
                SELECT kind, text, due_at, sphere_id FROM reminders WHERE cancelled_at IS NULL AND due_at >= ? AND due_at < ?
                  AND (kind = 'deadline' OR notified_at IS NULL) ORDER BY due_at LIMIT 30
                """, arguments: [t0, t0 + 14 * 86_400]).map { r -> String in
                let line = (r["sphere_id"] as String?).flatMap { names[$0] }.map { "（线：\($0)）" } ?? ""
                return "\(f.string(from: Date(timeIntervalSince1970: r["due_at"]))) \((r["kind"] as String) == "deadline" ? "截止" : "提醒")：\(r["text"] as String)\(line)"
            }
            return (spheres, todos, facts, fixed, deadlines)
        }
        guard !spheres.isEmpty || !todos.isEmpty else {
            let o = PlanStepOutput(skipped: "没有活跃工作线和待办", versions: 0, problems: [], output: nil, final: [], trace: "下一天的计划：没有活跃工作线和待办，跳过")
            return (try JSON.string(o), [], "skipped")
        }
        // "" is "no line": only for a block that does a lineless to-do.
        let active = Set(spheres.map(\.id)).union(todos.isEmpty ? [] : [""])
        var stepsOf = Dictionary(uniqueKeysWithValues: spheres.map { ($0.id, Set($0.open_steps.map(\.id))) })
        stepsOf[""] = Set(todos.map(\.id))
        let fixedIv = fixed.map { TodayReader.Interval($0.0 - t0, $0.1 - t0) }
        var input = DaydreamPlan.Input(
            today: run.day, tomorrow: tomorrow, spheres: spheres, reconciliation: recon.rows, hourly: recon.hourly,
            notes: rev.review.notes_for_planner, patterns: rev.review.patterns.map(\.statement), facts: facts,
            fixedBlocks: fixed.map { "\(Daydream.hm($0.0))–\(Daydream.hm($0.1)) \($0.2)" }, deadlines: deadlines, problems: [], previousAttempt: nil,
            window: rules.windowText, focusMaxMin: baseline, secretary: state?.promptBlock(.full), todos: todos)
        var calls: [String] = [], problemsLog: [[String]] = []
        var result = try await runner.run(DaydreamPlan(), input, jobID: jobID)
        calls.append(result.callID)
        var problems = PlanCheck.validate(result.output.blocks, active: active, fixed: fixedIv, rules: rules)
        problemsLog.append(problems)
        var trace = "生成计划 v1 → 自检" + (problems.isEmpty ? "通过" : "：\(problems.joined(separator: "；"))")
        if !problems.isEmpty {
            input.problems = problems; input.previousAttempt = result.output.blocks
            result = try await runner.run(DaydreamPlan(), input, jobID: jobID)
            calls.append(result.callID)
            problems = PlanCheck.validate(result.output.blocks, active: active, fixed: fixedIv, rules: rules)
            problemsLog.append(problems)
            trace += " → v2" + (problems.isEmpty ? " 自检通过" : "（仍有问题，丢弃不合格的块）")
        }
        // A step id the model made up (or from another line) just unlinks the block; it stays a plain time box.
        let final = (problems.isEmpty ? result.output.blocks : PlanCheck.sanitize(result.output.blocks, active: active, fixed: fixedIv, rules: rules)).compactMap { b -> DaydreamPlan.Block? in
            var b = b
            if let s = b.next_step_id, stepsOf[b.sphere_id]?.contains(s) != true { b.next_step_id = nil }
            // A block with no line is only for a lineless to-do.
            return b.sphere_id.isEmpty && b.next_step_id == nil ? nil : b
        }
        let callID = result.callID
        try await db.writer.write { db in
            let d = Derivation(kind: "plan", producer: .daydream, promptVersion: DaydreamPlan.promptVersion, llmCallId: callID,
                               scopeStart: rules.windowStart, scopeEnd: rules.windowEnd, note: "daydream:\(run.id)")
            try d.insert(db)
            for b in final {
                try db.execute(sql: """
                    INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, sphere_id, source, title, is_focus, next_step_id)
                    VALUES (?,?,?,?,?,?,'daydream',?,?,?)
                    """, arguments: [IDs.new(), d.id, tomorrow, t0 + PlanCheck.seconds(b.start)!, t0 + PlanCheck.seconds(b.end)!,
                                     b.sphere_id.isEmpty ? nil : b.sphere_id, b.title, b.is_focus, b.next_step_id])
            }
        }
        var o = PlanStepOutput(skipped: nil, versions: calls.count, problems: problemsLog, output: result.output, final: final, trace: trace)
        o.planDay = tomorrow
        return (try JSON.string(o), calls, "\(final.count) blocks, v\(calls.count)")
    }

    // MARK: report (local)

    func report(run: Run) async throws -> (String, [String], String) {
        let recon = try await stepOutput(Reconciliation.self, run: run, step: DaydreamStep.reconcile.rawValue)
        let rev = try await stepOutput(ReviewStepOutput.self, run: run, step: DaydreamStep.review.rawValue)
        let plan = try await stepOutput(PlanStepOutput.self, run: run, step: DaydreamStep.plan.rawValue)
        let tomorrow = plan.planDay ?? run.nextDate.day
        let reportID = try await db.writer.write { db -> String in
            let names = Dictionary(uniqueKeysWithValues: try Sphere.fetchAll(db).map { ($0.id, $0.name) })
            let steps = try Row.fetchAll(db, sql: "SELECT step, llm_call_ids FROM daydream_steps WHERE run_id = ? ORDER BY created_at", arguments: [run.id])
            let callIDs = steps.flatMap { (try? JSON.decode([String].self, $0["llm_call_ids"] as String)) ?? [] }
            var calls: [MorningReport.Call] = []
            var archive: String?
            for id in callIDs {
                guard let c = try Row.fetchOne(db, sql: "SELECT * FROM llm_calls WHERE id = ?", arguments: [id]) else { continue }
                calls.append(.init(id: id, task: c["task_name"], model: "\(c["model"] as String)/\(c["reasoning_effort"] as String)",
                                   seconds: Double(c["duration_ms"] as Int) / 1000, status: c["status"]))
                if archive == nil, let dir = c["archive_dir"] as String? { archive = URL(fileURLWithPath: dir).deletingLastPathComponent().path }
            }
            let attributionParts = steps.filter { ($0["step"] as String).hasPrefix("attribution") }.count
            // Trace (the expandable "决策过程").
            var trace: [String] = []
            let md = String(run.day.suffix(5)).replacingOccurrences(of: "-", with: "/")
            trace.append("activity_log \(md)：\(recon.segments) 个窗口片段，\(recon.shots_total) 张截图（\(recon.shots_kept) 张保留原图）→ 本地 OCR")
            let present = max(1, recon.at_computer_min)
            let shares = recon.rows.filter { $0.actual_min > 0 }.map { "\($0.name) \(Int((Double($0.actual_min) / Double(present) * 100).rounded()))%" }
                + (recon.unattributed_min > 0 ? ["未归属 \(Int((Double(recon.unattributed_min) / Double(present) * 100).rounded()))%"] : [])
            trace.append("归线（日梦整天重算，\(attributionParts) 段）：" + (shares.isEmpty ? "无" : shares.joined(separator: "、")))
            trace += rev.trace
            if !rev.shotIDs.isEmpty { trace.append("复盘看了 \(rev.shotIDs.count) 张代表性截图（长边 ≤1280）") }
            trace.append(plan.trace)
            let total = calls.reduce(0) { $0 + $1.seconds }
            trace.append("调用 codex \(calls.count) 次（\(Set(calls.map(\.model)).sorted().joined(separator: "、"))），合计 \(Int(total) / 60) 分 \(Int(total) % 60) 秒；输入输出完整存档")

            var rep = MorningReport(
                runID: run.id, day: run.day, tomorrow: tomorrow, trigger: run.trigger, generatedAt: Date().unix,
                rows: recon.rows.map { .init(name: $0.name, status: $0.status, planned_min: $0.planned_min, actual_min: $0.actual_min,
                                             longest_min: $0.longest_min, switch_aways: $0.switch_aways) },
                atComputerMin: recon.at_computer_min, longestMin: recon.longest_min, switches: recon.switches,
                unattributedMin: recon.unattributed_min, mismatch: rev.review.mismatch, patterns: rev.review.patterns,
                adjustments: plan.output?.adjustments ?? [],
                plan: plan.final.map { .init(start: $0.start, end: $0.end, sphere: $0.sphere_id.isEmpty ? "未归线" : names[$0.sphere_id] ?? "?", title: $0.title, is_focus: $0.is_focus) },
                suggestions: rev.review.suggestions.map(\.text), question: rev.review.question, trace: trace, calls: calls,
                wallSeconds: Date().unix - run.startedAt, archiveDir: archive,
                lineChecks: try Row.fetchAll(db, sql: """
                    SELECT c.kind, c.evidence, s.name FROM sphere_checks c JOIN spheres s ON s.id = c.sphere_id WHERE c.source = ? ORDER BY c.created_at
                    """, arguments: ["daydream:\(run.id)"]).map {
                        ($0["kind"] as String) == "maybe_done" ? "「\($0["name"] as String)」看起来已经完成了？（\($0["evidence"] as String)）"
                            : "「\($0["name"] as String)」\($0["evidence"] as String)，还在进行吗？"
                    })
            if try WakingPeriods.mode(db) == .waking, !run.period.isCalendar { rep.dayKind = "waking" }
            let d = Derivation(kind: "daydream_report", producer: .daydream, promptVersion: "morning_report.v1",
                               scopeStart: run.d0, scopeEnd: run.end, note: "daydream:\(run.id)")
            try d.insert(db)
            let id = IDs.new()
            try db.execute(sql: "INSERT INTO daydream_reports (id, day, derivation_id, created_at, report_json) VALUES (?,?,?,?,?)",
                           arguments: [id, run.day, d.id, Date().unix, try JSON.string(rep)])
            try db.execute(sql: "UPDATE daydream_runs SET status = 'done', finished_at = ?, report_id = ?, current_step = NULL WHERE id = ?",
                           arguments: [Date().unix, id, run.id])
            return id
        }
        return (try JSON.string(["report_id": reportID]), [], "report \(reportID)")
    }
}

extension DaydreamStep {
    var needsLLM: Bool { self == .attribution || self == .review || self == .plan }
}
