import Foundation
import GRDB

extension DaydreamStepJob {
    // MARK: plan (deep, self-checked)

    func plan(run: Run, jobID: Int64) async throws -> String {
        let recon = try await stepOutput(Reconciliation.self, run: run, step: DaydreamStep.reconcile.rawValue)
        let rev = try await stepOutput(ReviewStepOutput.self, run: run, step: DaydreamStep.review.rawValue)
        // Plan the next waking period: from the expected wake (asleep: when they fell asleep + their usual sleep;
        // still up: expected sleep + usual sleep), for their usual waking length. Without a rhythm yet: the next date.
        let planNow = Date(timeIntervalSince1970: run.startedAt)
        let (state, baseline, mode) = try await db.writer.read { db in
            let state = try? SecretaryState.compute(db, now: planNow)
            let baseline = state?.focusBaselineMin ?? (try? FocusBaseline.compute(db, now: planNow)) ?? FocusBaseline.defaultMinutes
            return (state, baseline, try WakingPeriods.mode(db))
        }
        // Already up in a newer period (catch-up after waking, a late or backfill run): the rest of that period.
        let target = PlanCheck.target(now: planNow, state: state, runPeriodStart: run.period.start, baselineMin: baseline,
                                      waking: mode == .waking, next: run.nextDate)
        let (tomorrow, t0) = (target.day, target.t0)
        let deferred = run.trigger == "auto" && mode == .adaptive
        let rules: PlanCheck.Rules = {
            var rules=target.rules
            if deferred { rules.windowStart = DecisionHabits.earliestDraft(rules) }
            return rules
        }()
        let (spheres, todos, facts, fixed, deadlines) = try await db.writer.read { db in
            // Every open to-do: on an active line, or without a line ("" below). A to-do of a line that isn't active
            // waits with its line.
            let blocked = try DecisionHabits.cooldowns(db,now:planNow)
            var open: [String: [DaydreamPlan.StepRef]] = [:]
            for r in try Row.fetchAll(db, sql: """
                SELECT id, sphere_id, text, estimate_min, when_hint, hint_by FROM next_steps WHERE done_at IS NULL AND dropped_at IS NULL ORDER BY created_at
                """) {
                if blocked.contains(r["id"] as String) {continue}
                open[(r["sphere_id"] as String?) ?? "", default: []].append(.init(id: r["id"], text: r["text"], estimate_min: r["estimate_min"],
                                                                                  when_hint: r["when_hint"], user_said: (r["hint_by"] as String?) == "user"))
            }
            let spheres = try Sphere.fetchAll(db, sql: "SELECT * FROM spheres WHERE status = 'active' AND id NOT IN (SELECT sphere_id FROM project_briefs WHERE waiting <> '') ORDER BY slot")
                .map { DaydreamPlan.SphereRef(id: $0.id, name: $0.name, open_steps: open[$0.id] ?? []) }
            let todos = Array((open[""] ?? []).prefix(30))
            let facts = try ProfileFacts.lines(db) + ProjectBrief.context(db) + [DecisionHabits.read(db,now:planNow).explanation]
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
            return try await commit(run) { _ in (try JSON.string(o), [], "skipped") }
        }
        // "" is "no line": only for a block that does a lineless to-do.
        let active = Set(spheres.map(\.id)).union(todos.isEmpty ? [] : [""])
        var stepsOf = Dictionary(uniqueKeysWithValues: spheres.map { ($0.id, Set($0.open_steps.map(\.id))) })
        stepsOf[""] = Set(todos.map(\.id))
        let fixedIv = fixed.map { TodayReader.Interval($0.0 - t0, $0.1 - t0) }
        var context = state
        let eligible = Set(stepsOf.values.flatMap { $0 })
        context?.todos.removeAll { !eligible.contains($0.id) }
        var input = DaydreamPlan.Input(
            today: run.day, tomorrow: tomorrow, spheres: spheres, reconciliation: recon.rows, hourly: recon.hourly,
            notes: rev.review.notes_for_planner, patterns: rev.review.patterns.map(\.statement), facts: facts,
            fixedBlocks: fixed.map { "\(Daydream.hm($0.0))–\(Daydream.hm($0.1)) \($0.2)" }, deadlines: deadlines, problems: [], previousAttempt: nil,
            window: rules.windowText, focusMaxMin: baseline, secretary: context?.promptBlock(.full), todos: todos)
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
        // Never detach a blocked or invalid step and silently re-offer it as a generic time box.
        let final = (problems.isEmpty ? result.output.blocks : PlanCheck.sanitize(result.output.blocks, active: active, fixed: fixedIv, rules: rules)).compactMap { b -> DaydreamPlan.Block? in
            if let s = b.next_step_id, stepsOf[b.sphere_id]?.contains(s) != true { return nil }
            // A block with no line is only for a lineless to-do.
            return b.sphere_id.isEmpty && b.next_step_id == nil ? nil : b
        }
        let callID = result.callID
        var o = PlanStepOutput(skipped: nil, versions: calls.count, problems: problemsLog, output: result.output, final: final, trace: trace)
        o.planDay = tomorrow
        o.awaitingPresentation = deferred
        let json = try JSON.string(o)
        return try await commit(run) { [calls] db in
            if deferred { return (json,calls,"晨报待展示，暂不写入计划") }
            let d = Derivation(kind: "plan", producer: .daydream, promptVersion: DaydreamPlan.promptVersion, llmCallId: callID,
                               scopeStart: rules.windowStart, scopeEnd: rules.windowEnd, note: "daydream:\(run.id)")
            try d.insert(db)
            let held=try TodoTiming.deferredIDs(db)
            for b in final {
                if let step=b.next_step_id,held.contains(step) {continue}
                try db.execute(sql: """
                    INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, sphere_id, source, title, is_focus, next_step_id)
                    VALUES (?,?,?,?,?,?,'daydream',?,?,?)
                    """, arguments: [IDs.new(), d.id, tomorrow, t0 + PlanCheck.seconds(b.start)!, t0 + PlanCheck.seconds(b.end)!,
                                     b.sphere_id.isEmpty ? nil : b.sphere_id, b.title, b.is_focus, b.next_step_id])
            }
            return (json, calls, "\(final.count) blocks, v\(calls.count)")
        }
    }
}
