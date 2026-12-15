import Foundation
import GRDB

extension DaydreamStepJob {
    // MARK: report (local)

    func report(run: Run) async throws -> String {
        let recon = try await stepOutput(Reconciliation.self, run: run, step: DaydreamStep.reconcile.rawValue)
        let rev = try await stepOutput(ReviewStepOutput.self, run: run, step: DaydreamStep.review.rawValue)
        let plan = try await stepOutput(PlanStepOutput.self, run: run, step: DaydreamStep.plan.rawValue)
        let tomorrow = plan.planDay ?? run.nextDate.day
        return try await commit(run) { db in
            let spheres = Dictionary(uniqueKeysWithValues: try Sphere.fetchAll(db).map { ($0.id, $0) })
            let steps = try Row.fetchAll(db, sql: "SELECT step, llm_call_ids FROM daydream_steps WHERE run_id = ? ORDER BY created_at", arguments: [run.id])
            let callIDs = steps.flatMap { (try? JSON.decode([String].self, $0["llm_call_ids"] as String)) ?? [] }
            var calls: [MorningReport.Call] = []
            var archive: String?
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, task_name, model, reasoning_effort, duration_ms, status, archive_dir
                FROM llm_calls WHERE id IN (SELECT value FROM json_each(?))
                """, arguments: [try JSON.string(callIDs)])
            let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0["id"] as String, $0) })
            for id in callIDs {
                guard let c = byID[id] else { continue }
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
                rows: recon.rows.map { .init(name: $0.name, status: $0.status,
                                             colorToken: $0.sphere_id == Leisure.id ? Leisure.colorToken : spheres[$0.sphere_id]?.displayColorToken,
                                             planned_min: $0.planned_min, actual_min: $0.actual_min,
                                             longest_min: $0.longest_min, switch_aways: $0.switch_aways, includedChildren: $0.includedChildren) },
                atComputerMin: recon.at_computer_min, longestMin: recon.longest_min, switches: recon.switches,
                unattributedMin: recon.unattributed_min, mismatch: rev.review.mismatch, patterns: rev.review.patterns,
                adjustments: plan.output?.adjustments ?? [],
                plan: plan.final.map { .init(start: $0.start, end: $0.end, sphere: $0.sphere_id.isEmpty ? "未归线" : spheres[$0.sphere_id]?.name ?? "?", title: $0.title, is_focus: $0.is_focus) },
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
            return (try JSON.string(["report_id": id]), [], "report \(id)")
        }
    }
}
