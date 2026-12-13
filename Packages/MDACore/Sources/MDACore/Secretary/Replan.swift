import Foundation
import GRDB

/// The secretary re-plans the rest of the waking period: when the user wakes without a plan, after a missed block,
/// or when a to-do couldn't be placed (or the user asked to move one). The user's own blocks never move; what the
/// user said about a to-do's time comes first. Checked locally (PlanCheck) before anything is written; the result
/// is one plan derivation over [now, expected sleep), so the past plan stays for "计划 vs 实际".
public struct Replan: LLMTask {
    public static let name = "Replan"
    public static let promptVersion = "replan.v5"
    public static let tier = LLMTier.fast

    public struct StepRef: Codable, Sendable {
        public var id: String; public var text: String
        public var estimate_min: Int? = nil; public var when_hint: String? = nil
        /// The user said when (改时间): follow it.
        public var user_said: Bool = false
    }
    public struct LineRef: Codable, Sendable { public var id: String; public var name: String; public var open_steps: [StepRef] }
    public struct TodoRef: Codable, Sendable {
        public var id: String; public var text: String; public var line_id: String?
        public var estimate_min: Int?; public var when_hint: String?
        /// The user said when (改时间): follow it.
        public var user_said: Bool
    }
    public struct Input: Codable, Sendable {
        public var now: String
        /// Date the HH:MM times count from (hours may pass 24).
        public var date: String
        public var window: String
        public var focusMaxMin: Int
        public var deepLeftMin: Int
        public var reason: String
        public var lines: [LineRef]
        /// To-dos without a line.
        public var todos: [TodoRef]
        /// The user's own blocks (fixed) and blocks already under way. (What the user said about a to-do's time is on
        /// the to-do itself: when_hint with user_said.)
        public var fixedBlocks: [String]
        /// The current plan for the rest of the period (keep what still makes sense).
        public var currentPlan: [String]
        public var secretary: String?
        public var problems: [String]
        public var previousAttempt: [Block]?
    }
    public struct Block: Codable, Sendable, Equatable {
        public var start: String; public var end: String
        public var sphere_id: String?; public var next_step_id: String?
        public var title: String; public var is_focus: Bool; public var reason: String
    }
    public struct Output: Codable, Sendable, Equatable { public var blocks: [Block]; public var rationale: String }

    public static let outputSchema = """
    {
      "type": "object", "additionalProperties": false, "required": ["blocks","rationale"],
      "properties": {
        "blocks": {"type": "array", "items": {
          "type": "object", "additionalProperties": false,
          "required": ["start","end","sphere_id","next_step_id","title","is_focus","reason"],
          "properties": {
            "start": {"type": "string", "description": "HH:MM，从 date 当天 0 点算，过了午夜写 24 以上"},
            "end": {"type": "string"},
            "sphere_id": {"type": ["string","null"], "description": "工作线 id；没有归线的待办为 null"},
            "next_step_id": {"type": ["string","null"], "description": "这个块做的待办 id，没有则 null"},
            "title": {"type": "string"},
            "is_focus": {"type": "boolean"},
            "reason": {"type": "string", "description": "一句话：为什么排在这里"}}}},
        "rationale": {"type": "string"}
      }
    }
    """

    public init() {}

    public func prompt(for input: Input) -> String {
        """
        你是用户的私人秘书，现在为当前日期或时段剩下的时间重新安排计划。不要执行命令，不要读写文件。
        触发原因：\(input.reason)
        原则：
        - 只排在可排的时段 \(input.window) 之内（从 \(input.date) 0 点算，超过 24 表示次日凌晨），不早于现在，不排进过去。
        - 用户自己排的块（下面"固定"）不动，也不能与之重叠。用户亲自说过时间的待办（user_said=true），按用户说的放。
        - 用户的时间要求优先。指定未来日期、尚未满足的条件、暂缓或超出本窗口时，不要挪到当前空档；不能安排就返回空列表并在 rationale 解释。不可换标题或去掉待办 ID 绕过这些限制。
        - 旧建议不是用户意图。只为明确待办或有依据的当前目标建议时间，没依据就留空。不得补排未采纳的建议，不根据工作线名称编造收尾任务。
        - 根据秘书的当前认知安排：用户在睡觉或离开时不排；在计划窗口结束前留出收尾时间，缺少睡眠证据时不要猜测作息。
        - 专注块（is_focus）单块不超过 \(input.focusMaxMin) 分钟，本期剩余深度专注合计不超过 \(input.deepLeftMin) 分钟；其余是浅层工作，不标专注。
        - 每个待办最多一个块；next_step_id 填它的 id；没归线的待办 sphere_id 为 null。放不下的就不排，不要硬塞。
        - 每个块写一句 reason，说明为什么放在这里（依据记录和用户说过的话，不编造）。
        - 块不少于 15 分钟，互不重叠。
        \(input.problems.isEmpty ? "" : "上一版没有通过本机检查，问题：\n" + input.problems.map { "- \($0)" }.joined(separator: "\n") + "\n改正这些问题。")
        输入：
        \((try? JSON.string(input)) ?? "{}")
        """
    }

    // MARK: When to re-plan

    public static let minGap: TimeInterval = 30 * 60
    /// Failed attempts (the call errored, nothing written) per waking period before re-planning stops until the next one.
    public static let maxFailedPerPeriod = 3

    /// Notes on `plan_attempt` derivations: one is written before every model call ("start"), and one when the model
    /// had nothing to plan ("empty"). An attempt with neither a plan nor "empty" after it failed.
    static let attemptNote = "start:", emptyNote = "empty:"

    /// When the last re-plan was attempted (successful or not); 0 = never.
    static func lastAttempt(_ db: Database) throws -> Double {
        try Double.fetchOne(db, sql: "SELECT max(created_at) FROM derivations WHERE kind IN ('plan','plan_attempt') AND prompt_version = ?",
                            arguments: [promptVersion]) ?? 0
    }

    /// Attempts since `from` that wrote nothing (the model call failed).
    static func failedAttempts(_ db: Database, since from: Double) throws -> Int {
        let started = try Int.fetchOne(db, sql: """
            SELECT count(*) FROM derivations WHERE kind = 'plan_attempt' AND prompt_version = ? AND created_at >= ? AND note LIKE ?
            """, arguments: [promptVersion, from, attemptNote + "%"]) ?? 0
        let finished = try Int.fetchOne(db, sql: """
            SELECT count(*) FROM derivations WHERE prompt_version = ? AND created_at >= ?
              AND (kind = 'plan' OR (kind = 'plan_attempt' AND note LIKE ?))
            """, arguments: [promptVersion, from, emptyNote + "%"]) ?? 0
        return max(0, started - finished)
    }

    /// Why a re-plan is due now, or nil. Only while the user is at the computer; at most every 30 min after the last
    /// attempt (successful or not), except right after the user moved a to-do (改时间); at most
    /// `maxFailedPerPeriod` failed attempts per period.
    public static func reason(_ db: Database, now: Date) throws -> String? {
        let n = now.unix
        guard try SecretaryState.atComputer(db, now: now) else { return nil }
        let hasWork = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM spheres WHERE status = 'active') OR EXISTS (SELECT 1 FROM next_steps WHERE done_at IS NULL AND dropped_at IS NULL)
            """) ?? false
        guard hasWork else { return nil }
        let last = try lastAttempt(db)
        let p = try TodayReader.period(db, for: now, now: now)
        guard try failedAttempts(db, since: p.start.unix) < maxFailedPerPeriod else { return nil }
        // The user said when a to-do should happen: follow it now (each word of theirs triggers at most one attempt).
        if try TodoTiming.hasNewHint(db, since: last, userOnly: true) {
            return "用户改了待办的时间"
        }
        // Woke up, been here 10 min, and nothing planned (nor tried) for the rest of the period.
        let morning: Bool
        if try WakingPeriods.mode(db) == .adaptive {
            guard n + 900 < p.upper.unix, try !DecisionHabits.pendingReport(db,now:now),
                  try DecisionHabits.readyToPresent(db,now:now) else { return nil }
            let present = try DeskRhythm.recentPresence(db,now:now,hours:24)
            let used = DecisionHabits.used(present,since:p.start.unix)
            let continued = present.contains { $0.0 < p.start.unix && $0.1 >= p.start.unix - 1800 } && n-p.start.unix < 3*3600
            morning = !continued && used >= 600 && used < 3*3600 && last < p.start.unix && n-last >= minGap
        } else { morning = n - p.start.unix >= 600 && n - p.start.unix < 3 * 3600 && last < p.start.unix }
        guard morning || n - last >= minGap else { return nil }
        let snapshot = try TodayReader.timeline(db, now: now, period: p)
        let (current, remaining, missed) = SecretaryState.assessPlan(snapshot, names: snapshot.lineNames, now: now)
        if morning, remaining.isEmpty, current == nil {
            return p.isCalendar ? "今天开始使用电脑后还没有计划" : "醒来后这一天还没有计划"
        }
        guard n - last >= minGap else { return nil }
        if let m = missed.last(where: { $0.end.unix > last && $0.end.unix >= n - 3 * 3600 }) {
            return "错过了计划块「\(m.title ?? m.line ?? "")」"
        }
        if try TodoTiming.hasNewHint(db, since: last, userOnly: false) {
            return "有待办还没排进时间"
        }
        return nil
    }

    /// The scheduler's action: queue one re-plan when one is due and none is queued or running.
    @discardableResult
    public static func enqueueIfDue(db: AppDatabase, queue: JobQueue, now: Date) async throws -> Bool {
        let why = try await db.writer.read { db -> String? in
            if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM jobs WHERE kind = ? AND status IN ('queued','running'))",
                                 arguments: [ReplanJob.kind]) == true { return nil }
            return try reason(db, now: now)
        }
        guard let why else { return false }
        try await queue.enqueue(kind: ReplanJob.kind, priority: .paste, payload: try JSON.string(ReplanJob.Payload(reason: why)),
                                dedupeKey: ReplanJob.kind, maxAttempts: 1)
        return true
    }

    // MARK: Writing a single suggested slot (from a paste)

    /// One suggested block for a to-do, if it is at most 4 h and passes the same local check as a re-plan
    /// (PlanCheck: inside [now, expected sleep), at least 15 min, clear of the plan in effect). Its own derivation
    /// covers only its span, so nothing else in the plan changes. Returns whether written.
    @discardableResult
    public static func suggest(_ db: Database, stepID: String, sphereID: String?, title: String, start: Date, end: Date,
                               reason: String, version: String, callID: String?, now: Date) throws -> Bool {
        guard try !DecisionHabits.cooldowns(db,now:now).contains(stepID) else {return false}
        let a = start.unix, e = end.unix, len = e - a
        guard len <= 4 * 3600 else { return false }
        let state = try SecretaryState.compute(db, now: now)
        let n = now.unix
        let horizon = state.planningEnd
        let t0 = TodayReader.dayStart(for: now).unix
        let rules = PlanCheck.Rules(t0: t0, windowStart: n - 60, windowEnd: min(horizon, t0 + 47 * 3600), maxFocusBlock: 0)
        let fixed = try TodayReader.planRows(db, from: n - 60, to: rules.windowEnd + 4 * 3600)
            .map { TodayReader.Interval(($0["start_at"] as Double) - t0, ($0["end_at"] as Double) - t0) }
        let block = DaydreamPlan.Block(start: PlanCheck.hhmm(a - t0), end: PlanCheck.hhmm(e - t0), sphere_id: sphereID ?? "", title: title,
                                       is_focus: false, next_step_id: stepID)
        guard a >= t0, e - t0 < 48 * 3600,
              PlanCheck.validate([block], active: [sphereID ?? ""], fixed: fixed, rules: rules).isEmpty else { return false }
        let period = try TodayReader.period(db, for: start, now: now)
        let d = Derivation(kind: "plan", producer: .aiQuick, promptVersion: version, llmCallId: callID, scopeStart: a, scopeEnd: e,
                           createdAt: now, note: "suggest:\(stepID)")
        try d.insert(db)
        try db.execute(sql: """
            INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, sphere_id, source, title, is_focus, next_step_id, suggested, reason)
            VALUES (?,?,?,?,?,?,'ai_quick',?,0,?,1,?)
            """, arguments: [IDs.new(), d.id, period.day, a, e, sphereID, title, stepID, reason])
        return true
    }

    /// A to-do the user gave a time for ("20:00 看资料"): their own block at that time, whatever else is planned there
    /// (the user's blocks always stand). Not focus. The to-do records the user's word on its time. Refused only when
    /// the span makes no sense (ends before it starts, over 8 h).
    @discardableResult
    public static func placeUserSlot(_ db: Database, stepID: String, sphereID: String?, title: String, start: Date, end: Date,
                                     reason: String, now: Date) throws -> Bool {
        let a = start.unix, e = end.unix
        guard e > a, e - a <= 8 * 3600 else { return false }
        let period = try TodayReader.period(db, for: start, now: now)
        let d = Derivation(kind: "plan", producer: .user, promptVersion: nil, scopeStart: a, scopeEnd: e, createdAt: now, note: "todo:\(stepID)")
        try d.insert(db)
        try db.execute(sql: """
            INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, sphere_id, source, title, is_focus, next_step_id, suggested, reason)
            VALUES (?,?,?,?,?,?,'user',?,0,?,0,?)
            """, arguments: [IDs.new(), d.id, period.day, a, e, sphereID, title, stepID, reason])
        // Already placed: no hint_at, so it doesn't ask for a re-plan.
        try db.execute(sql: "UPDATE next_steps SET when_hint = ?, hint_by = 'user', hint_at = NULL WHERE id = ?",
                       arguments: ["\(BeijingTime.hm(start))–\(BeijingTime.hm(end))", stepID])
        return true
    }

    // MARK: Run

    struct Prepared: Sendable {
        var input: Input; var rules: PlanCheck.Rules; var active: Set<String>; var steps: Set<String>
        var fixed: [TodayReader.Interval]; var period: DayPeriod
    }

    static func prepare(_ db: Database, now: Date, reason: String) throws -> Prepared {
        let snap = try TodayReader.timeline(db, now: now)
        let period = snap.period
        let state = try SecretaryState.compute(db, now: now, period: period, snapshot: snap)
        let t0 = TodayReader.dayStart(for: now).unix
        let n = now.unix
        let horizon = state.planningEnd
        let end = min(horizon, t0 + 47 * 3600)
        let baseline = state.focusBaselineMin ?? FocusBaseline.defaultMinutes
        // A block under way is left as it is: the re-plan starts where it ends (its scope never cuts it short).
        let from = max(n, snap.plan.filter { $0.start.unix <= n && $0.end.unix > n }.map(\.end.unix).max() ?? n)
        // Deep focus already spent or still under way counts against the period's total.
        let deepDone = snap.plan.filter { !$0.suggested && $0.isFocus && $0.start.unix < from }.reduce(0.0) { $0 + min($1.end.unix, from) - $1.start.unix }
        let rules = PlanCheck.Rules(t0: t0, windowStart: from, windowEnd: max(end, from), maxFocusBlock: Double(baseline) * 60,
                                    maxDeep: max(0, FocusBaseline.maxDeepPerDay - deepDone))
        let spheres = try Sphere.fetchAll(db, sql: "SELECT * FROM spheres WHERE status = 'active' AND id NOT IN (SELECT sphere_id FROM project_briefs WHERE waiting <> '') ORDER BY slot")
        let cooldowns = try DecisionHabits.cooldowns(db,now:now)
        let stepRows = try Row.fetchAll(db, sql: """
            SELECT id, sphere_id, text, estimate_min, when_hint, hint_by FROM next_steps
            WHERE done_at IS NULL AND dropped_at IS NULL
              AND (sphere_id IS NULL OR sphere_id IN (SELECT id FROM spheres WHERE status='active'
                   AND id NOT IN (SELECT sphere_id FROM project_briefs WHERE waiting <> '')))
              AND NOT EXISTS (
                SELECT 1 FROM plan_choices c JOIN plan_blocks b ON b.id=c.block_id
                WHERE b.next_step_id=next_steps.id AND c.accepted=0 AND c.at>=?
                  AND (next_steps.hint_by IS NOT 'user' OR coalesce(next_steps.hint_at,0)<=c.at)
              )
            ORDER BY created_at
            """, arguments: [state.period.start.unix]).filter { !cooldowns.contains($0["id"] as String) }
        let activeIDs = Set(spheres.map(\.id))
        let lines = spheres.map { s in
            LineRef(id: s.id, name: s.name, open_steps: stepRows.filter { ($0["sphere_id"] as String?) == s.id }.map {
                StepRef(id: $0["id"], text: $0["text"], estimate_min: $0["estimate_min"], when_hint: $0["when_hint"],
                        user_said: ($0["hint_by"] as String?) == "user")
            })
        }
        let todos = stepRows.filter { r in (r["sphere_id"] as String?).map { !activeIDs.contains($0) } ?? true }.map {
            TodoRef(id: $0["id"], text: $0["text"], line_id: $0["sphere_id"], estimate_min: $0["estimate_min"], when_hint: $0["when_hint"],
                    user_said: ($0["hint_by"] as String?) == "user")
        }
        // Fixed: the user's own blocks, and whatever is under way now.
        let fixedBlocks = snap.plan.filter { $0.end.unix > n && (!$0.suggested || $0.start.unix <= n) }
        let fixed = fixedBlocks.map { TodayReader.Interval(max($0.start.unix, n) - t0, $0.end.unix - t0) }
        let current = snap.plan.filter { $0.start.unix > n && $0.suggested }
        func line(_ b: TimelineBlock) -> String {
            "\(PlanCheck.hhmm(b.start.unix - t0))–\(PlanCheck.hhmm(b.end.unix - t0)) \(b.title ?? "")" + (b.isFocus ? "（专注）" : "")
                + (b.nextStepID.map { "（待办 \($0)）" } ?? "")
        }
        var context = state
        context.todos.removeAll { cooldowns.contains($0.id) }
        let input = Input(now: BeijingTime.iso(now), date: BeijingTime.fmt(now, "yyyy-MM-dd"), window: rules.windowText, focusMaxMin: baseline,
                          deepLeftMin: Int(rules.maxDeep / 60), reason: reason, lines: lines, todos: todos,
                          fixedBlocks: fixedBlocks.map(line), currentPlan: current.map(line),
                          secretary: try ([context.promptBlock(.full), DecisionHabits.read(db,now:now).explanation] + ProjectBrief.context(db)).joined(separator: "\n"), problems: [], previousAttempt: nil)
        return Prepared(input: input, rules: rules, active: activeIDs, steps: Set(stepRows.map { $0["id"] as String }),
                        fixed: fixed, period: state.period)
    }

    /// The model's blocks in PlanCheck's terms (a block without a line checks as the "" line).
    static func asPlan(_ b: Block) -> DaydreamPlan.Block {
        DaydreamPlan.Block(start: b.start, end: b.end, sphere_id: b.sphere_id ?? "", title: b.title, is_focus: b.is_focus, next_step_id: b.next_step_id)
    }

    static func check(_ blocks: [Block], _ p: Prepared) -> [String] {
        var problems = PlanCheck.validate(blocks.map(asPlan), active: p.active.union([""]), fixed: p.fixed, rules: p.rules)
        for b in blocks {
            if b.sphere_id?.isEmpty != false && b.next_step_id == nil { problems.append("建议必须关联工作线或待办") }
            if let s = b.next_step_id, !p.steps.contains(s) { problems.append("\(b.start)–\(b.end)「\(b.title)」的 next_step_id 不是未完成的待办") }
        }
        var seen = Set<String>()
        for b in blocks { if let s = b.next_step_id, !seen.insert(s).inserted { problems.append("待办 \(s) 排了不止一次") } }
        return problems
    }

    /// Run, check (one retry), sanitize, write. Returns a short trace. The attempt is recorded before the model is
    /// called, so a failing call still counts for the 30-min spacing and the per-period cap.
    public static func run(db: AppDatabase, runner: LLMRunner, now: Date, reason: String, jobID: Int64? = nil) async throws -> String {
        var p = try await db.writer.read { try prepare($0, now: now, reason: reason) }
        try await db.writer.write { db in
            try Derivation(kind: "plan_attempt", producer: .aiQuick, promptVersion: promptVersion, createdAt: now, note: attemptNote + reason).insert(db)
        }
        var result = try await runner.run(Replan(), p.input, jobID: jobID)
        var problems = check(result.output.blocks, p)
        var trace = "重排 v1 → 自检" + (problems.isEmpty ? "通过" : "：\(problems.joined(separator: "；"))")
        if !problems.isEmpty {
            p.input.problems = problems
            p.input.previousAttempt = result.output.blocks
            result = try await runner.run(Replan(), p.input, jobID: jobID)
            problems = check(result.output.blocks, p)
            trace += "；v2 自检" + (problems.isEmpty ? "通过" : "：\(problems.joined(separator: "；"))，去掉不合规的块")
        }
        let kept = Set(PlanCheck.sanitize(result.output.blocks.map(asPlan), active: p.active.union([""]), fixed: p.fixed, rules: p.rules)
            .map { "\($0.start)|\($0.end)|\($0.title)|\($0.is_focus)" })
        var used = Set<String>()
        let blocks = result.output.blocks.compactMap { b -> Block? in
            // sanitize may demote focus to shallow: match on either.
            guard kept.contains("\(b.start)|\(b.end)|\(b.title)|\(b.is_focus)") || kept.contains("\(b.start)|\(b.end)|\(b.title)|false") else { return nil }
            var b = b
            if !kept.contains("\(b.start)|\(b.end)|\(b.title)|true") { b.is_focus = false }
            if let s = b.next_step_id, !p.steps.contains(s) || !used.insert(s).inserted { return nil }
            guard b.sphere_id?.isEmpty == false || b.next_step_id != nil else { return nil }
            return b
        }
        let callID = result.callID, prepared = p
        let written = try await db.writer.write { db -> Int in
            try write(db, blocks: blocks, prepared: prepared, callID: callID, reason: reason, now: now)
        }
        return trace + "；写入 \(written) 块"
    }

    /// Replace only suggestions. Explicitly accepted blocks remain pinned by the reader.
    static func write(_ db: Database, blocks: [Block], prepared p: Prepared, callID: String?, reason: String, now: Date) throws -> Int {
        let t0 = p.rules.t0
        let cooldowns = try DecisionHabits.cooldowns(db,now:now)
        let changed = Set(try String.fetchAll(db, sql: """
            SELECT id FROM next_steps WHERE hint_by='user' AND hint_at > ?
            """, arguments:[now.unix]))
        let blocks = blocks.filter { !cooldowns.contains($0.next_step_id ?? "") && !changed.contains($0.next_step_id ?? "") }
        guard !blocks.isEmpty else {
            // The model had nothing to plan: the old plan stands (and the attempt didn't fail).
            try Derivation(kind: "plan_attempt", producer: .aiQuick, promptVersion: promptVersion, llmCallId: callID, createdAt: now, note: emptyNote + reason).insert(db)
            return 0
        }
        // Scope from the end of the block under way (rules.windowStart), so that block keeps its end.
        let d = Derivation(kind: "plan", producer: .aiQuick, promptVersion: promptVersion, llmCallId: callID,
                           scopeStart: p.rules.windowStart, scopeEnd: p.rules.windowEnd, createdAt: now, note: reason)
        try d.insert(db)
        for b in blocks {
            guard let a = PlanCheck.seconds(b.start), let e = PlanCheck.seconds(b.end) else { continue }
            let id = IDs.new()
            let (s, en) = (t0 + a, t0 + e)
            try db.execute(sql: """
                INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, sphere_id, source, title, is_focus, next_step_id, suggested, reason)
                VALUES (?,?,?,?,?,?,'ai_quick',?,?,?,1,?)
                """, arguments: [id, d.id, p.period.day, s, en, b.sphere_id, b.title, b.is_focus, b.next_step_id, b.reason])
        }
        return blocks.count
    }
}

public struct ReplanJob: JobHandler {
    public static let kind = "replan"
    let db: AppDatabase
    let runner: LLMRunner
    let clock: @Sendable () -> Date
    public init(db: AppDatabase, runner: LLMRunner, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.db = db; self.runner = runner; self.clock = clock
    }
    public struct Payload: Codable, Sendable { public var reason: String; public init(reason: String) { self.reason = reason } }

    public func handle(_ job: Job) async throws -> String? {
        _ = try JSON.decode(Payload.self, job.payload)
        // Due when queued is not due now (the user left, a re-plan already ran, the cap was reached): ask again.
        let now = clock()
        guard let why = try await db.writer.read({ try Replan.reason($0, now: now) }) else { return "no longer due" }
        return try await Replan.run(db: db, runner: runner, now: now, reason: why, jobID: job.id)
    }
}
