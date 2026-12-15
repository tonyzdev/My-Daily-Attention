import Foundation
import GRDB

extension DaydreamStepJob {
    // MARK: review (deep)

    static let maxShots = 6

    /// daily_stats version for a day: waking periods (`daily_stats.v2(waking)`, as the recompute writes) or calendar days.
    static func statsVersion(waking: Bool) -> String { waking ? DayRecompute.statsVersion : "daily_stats.v1" }

    /// Earlier days' recorded values (latest stats per day, 14 days), only those of the active "day" kind: a calendar
    /// day and a waking period with the same label are different spans and are never mixed.
    static func history(_ db: Database, before day: String, waking: Bool, names: [String: String]) throws -> [String] {
        let version = statsVersion(waking: waking)
        var history: [String] = []
        let rows = try Row.fetchAll(db, sql: """
            WITH days AS (
                SELECT DISTINCT s.day FROM daily_stats s JOIN derivations d ON d.id = s.derivation_id
                WHERE s.day < ? AND d.prompt_version = ? ORDER BY s.day DESC LIMIT 14
            ), latest AS MATERIALIZED (
                SELECT day, (SELECT s.derivation_id FROM daily_stats s JOIN derivations d ON d.id = s.derivation_id
                    WHERE s.day = days.day AND d.prompt_version = ? ORDER BY d.created_at DESC LIMIT 1) AS id
                FROM days
            )
            SELECT l.day, s.sphere_id, s.metric, s.value FROM latest l
            JOIN daily_stats s ON s.day = l.day AND s.derivation_id = l.id
            """, arguments: [day, version, version])
        let byDay = Dictionary(grouping: rows) { $0["day"] as String }
        for day in byDay.keys.sorted() {
            var per: [String: [String: Double]] = [:]
            for r in byDay[day] ?? [] {
                per[(r["sphere_id"] as String?) ?? "", default: [:]][r["metric"]] = r["value"]
            }
            let parts = per.filter { !$0.key.isEmpty }.sorted { ($0.value["actual_seconds"] ?? 0) > ($1.value["actual_seconds"] ?? 0) }.map { sid, m in
                "\(names[sid] ?? "?") 计划 \(Int((m["planned_seconds"] ?? 0) / 60))m 实际 \(Int((m["actual_seconds"] ?? 0) / 60))m 最长 \(Int((m["longest_run_seconds"] ?? 0) / 60))m 切走 \(Int(m["switch_aways"] ?? 0))"
            }
            history.append("\(day)：在电脑前 \(Int((per[""]?["at_computer_seconds"] ?? 0) / 60))m；" + parts.joined(separator: "；"))
        }
        return history
    }

    private struct Gathered: Sendable {
        var spheres: [DaydreamReview.SphereRef]; var keyframes: [String]; var pasted: [String]; var facts: [DaydreamReview.FactRef]
        var history: [String]; var answers: [String]; var shots: [(ShotRow, String)]; var todos: [String]
    }

    private func gatherReview(run: Run, recon: Reconciliation) async throws -> Gathered {
        let d0 = run.d0
        return try await db.writer.read { db -> Gathered in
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
            var history = try Self.history(db, before: run.day, waking: try WakingPeriods.mode(db) == .waking, names: names) + ProjectBrief.context(db)
            for item in try FollowUp.active(db) where item.deferrals >= 2 && item.state != .released {
                guard let title=try String.fetchOne(db,sql:"SELECT text FROM next_steps WHERE id=?",arguments:[item.step]) else {continue}
                history.append("跟进已推迟 \(item.deferrals) 次，\(item.state.label) · \(title)。回顾时建议核实是否继续、改期或搁置，不能推断条件已经满足。")
            }
            let todos = try String.fetchAll(db, sql: "SELECT text FROM next_steps WHERE done_at IS NULL AND dropped_at IS NULL AND sphere_id IS NULL ORDER BY created_at LIMIT 30")
            let answers = try Row.fetchAll(db, sql: """
                SELECT a.question, a.answer, coalesce(date(d.scope_start,'unixepoch','+8 hours'),r.day) AS day
                FROM daydream_answers a JOIN daydream_reports r ON r.id = a.report_id
                LEFT JOIN derivations d ON d.id = r.derivation_id ORDER BY a.created_at DESC LIMIT 10
                """).map { "\($0["day"] as String? ?? "")「\($0["question"] as String? ?? "")」→ \($0["answer"] as String? ?? "")" }
            // Representative screenshots: per sphere with ≥ 10 min, frames from the middle of its longest streaks.
            var shots: [(ShotRow, String)] = []
            let streaksBySphere = Dictionary(grouping: try TodayReader.timeline(db, now: Date(timeIntervalSince1970: run.end - 1), period: run.period).streaks, by: \.sphereId)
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
    }

    struct ReviewShots {
        var refs: [DaydreamReview.ShotRef] = []
        var paths: [String] = []
        var ids: [String] = []
    }

    /// Text-only models use the same evidence numbering and OCR without decoding any files.
    static func prepareShots(_ shots: [(ShotRow, String)], textOnly: Bool) throws -> ReviewShots {
        var result = ReviewShots()
        for (shot, sphere) in shots {
            if !textOnly {
                guard let path = shot.path else { continue }
                let source = URL(fileURLWithPath: path)
                let copy = source.deletingLastPathComponent().appendingPathComponent("upload", isDirectory: true)
                    .appendingPathComponent(shot.id + ".jpg")
                if !FileManager.default.fileExists(atPath: copy.path) {
                    try ImageDownscale.uploadCopy(of: source, to: copy)
                }
                result.paths.append(copy.path)
            }
            result.ids.append(shot.id)
            let ocr = OCRLayout.flatten(shot.ocr_text ?? "", budget: 120) ?? ""
            result.refs.append(.init(ref: "S\(result.ids.count)", time: Daydream.hm(shot.captured_at), sphere: sphere, ocr: ocr))
        }
        return result
    }

    func review(run: Run, jobID: Int64) async throws -> String {
        let recon = try await stepOutput(Reconciliation.self, run: run, step: DaydreamStep.reconcile.rawValue)
        let g = try await gatherReview(run: run, recon: recon)
        let shots = try Self.prepareShots(g.shots, textOnly: !runner.supportsImages(for: DaydreamReview.tier, task: DaydreamReview.name))
        let input = DaydreamReview.Input(day: run.day, spheres: g.spheres, reconciliation: recon, keyframes: g.keyframes, pasted: g.pasted,
                                         facts: g.facts, history: g.history, answers: g.answers, shots: shots.refs,
                                         imagePaths: shots.paths,
                                         secretary: try? await db.writer.read { try SecretaryState.compute($0, now: Date(timeIntervalSince1970: run.end)).promptBlock(.full) },
                                         todos: g.todos)
        let result = try await runner.run(DaydreamReview(), input, jobID: jobID)
        return try await saveReview(result, run: run, recon: recon, gathered: g, shots: shots)
    }

    private func saveReview(_ result: LLMRunner.Result<DaydreamReview.Output>, run: Run,
                            recon: Reconciliation, gathered g: Gathered, shots: ReviewShots) async throws -> String {
        let d0 = run.d0
        let out = result.output
        let refs = Dictionary(uniqueKeysWithValues: recon.timeline.map { ($0.ref, $0.run_id) })
        let shotByRef = Dictionary(uniqueKeysWithValues: zip(shots.refs.map(\.ref), shots.ids))
        let oldFacts = Dictionary(uniqueKeysWithValues: g.facts.map { ($0.id, $0) })
        return try await commit(run) { db in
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
                    trace.append("偏好档案：「\(u.statement)」置信度 \(String(format: "%.2f", old!.confidence)) → \(String(format: "%.2f", conf))（\(days) 个记录周期）")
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
            let stepOut = ReviewStepOutput(review: out, trace: trace, newFactIDs: newIDs, shotIDs: shots.ids)
            return (try JSON.string(stepOut), [result.callID], "\(out.patterns.count) patterns, \(newIDs.count) facts, \(shots.ids.count) shots")
        }
    }
}
