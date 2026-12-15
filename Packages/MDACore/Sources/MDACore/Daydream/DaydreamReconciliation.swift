import Foundation
import GRDB

extension DaydreamStepJob {
    // MARK: attribution

    func attribution(_ p: Payload, run: Run, jobID: Int64) async throws -> String {
        let (all, spheres, facts) = try await db.writer.read { db in
            (try Daydream.dayLines(db, from: run.d0, to: run.end),
             try Sphere.fetchAll(db, sql: "SELECT * FROM spheres WHERE status IN ('active','shelved','proposed') ORDER BY created_at"),
             try ProfileFacts.lines(db))
        }
        let parts = max(1, (all.count + Daydream.chunkLines - 1) / Daydream.chunkLines)
        let lo = p.chunk * Daydream.chunkLines
        guard lo < all.count else {
            return try await commit(run) { _ in
                (try JSON.string(AttributionStepOutput(part: p.chunk + 1, parts: parts, lines: 0, runs: 0)), [], "no lines")
            }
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
            spheres: spheres.map { .init(id: $0.id, name: $0.name, status: $0.status.rawValue, parent_id: $0.parentID) },
            previous: previous, hints: hints, profile: facts,
            secretary: try? await db.writer.read { try SecretaryState.compute($0, now: Date(timeIntervalSince1970: lines.map(\.end).max()!)).promptBlock(.brief) })
        let result = try await runner.run(DaydreamAttribution(part: p.chunk + 1, parts: parts), input, jobID: jobID)
        return try await commit(run) { db in
            let n = try SubtitleAttributionJob.apply(result.output, callID: result.callID, batchID: batchID, lines: lines,
                                                           range: (lines[0].start, lines.map(\.end).max()!), spheres: spheres,
                                                           producer: .daydream, promptVersion: DaydreamAttribution.promptVersion, db: db)
            let out = AttributionStepOutput(part: p.chunk + 1, parts: parts, lines: lines.count, runs: n)
            return (try JSON.string(out), [result.callID], "part \(p.chunk + 1)/\(parts): \(lines.count) lines → \(n) runs")
        }
    }

    // MARK: reconcile (local)

    func reconcile(run: Run) async throws -> String {
        let d0 = run.d0, d1 = run.end
        return try await commit(run) { db in
            let snap = try TodayReader.timeline(db, now: Date(timeIntervalSince1970: d1 - 1), period: run.period)
            let spheres = Dictionary(uniqueKeysWithValues: snap.allSpheres.map { ($0.id, $0) })
            func name(_ sid: String?) -> String { sid == Leisure.id ? Leisure.name : sid.flatMap { spheres[$0]?.name } ?? "未归线" }
            let rows = snap.perSphere.map { sid, s in
                let details = snap.hierarchy.directChildren(sid).compactMap { child -> String? in
                    guard let detail = snap.direct[child.id] else { return nil }
                    return "\(child.name) \(Int(detail.actualSeconds / 60)) 分钟"
                }
                return ReconRow(sphere_id: sid, name: name(sid), status: sid == Leisure.id ? "leisure" : spheres[sid]?.status.rawValue ?? "?",
                         planned_min: Int(s.plannedSeconds / 60), actual_min: Int(s.actualSeconds / 60),
                         longest_min: Int(s.longestRunSeconds / 60), switch_aways: s.switchAways, includedChildren: details.isEmpty ? nil : details)
            }.sorted { ($0.actual_min, $0.planned_min) > ($1.actual_min, $1.planned_min) }
            let runs = snap.runs
            let unattributed = runs.filter { $0.activityKind == .unknown }.reduce(0) { $0 + $1.end - $1.start }
            let away = runs.filter { $0.label == "away" }.reduce(0) { $0 + $1.end - $1.start }
            // Hourly minutes per sphere.
            var hourly: [Int: [String: Double]] = [:]
            for r in snap.projectRuns where r.sphereId != nil || r.activityKind == .communication || r.activityKind == .upkeep {
                var t = r.start
                while t < r.end {
                    let h = Daydream.hour(Date(timeIntervalSince1970: t))
                    let hourEnd = d0 + Double((Int((t - d0) / 3600) + 1) * 3600)
                    let e = min(r.end, hourEnd)
                    hourly[h, default: [:]][r.sphereId == nil ? (r.activityKind?.label ?? "待确认") : name(r.sphereId), default: 0] += e - t
                    t = e
                }
            }
            let hourlyLines = hourly.keys.sorted().map { h in
                "\(String(format: "%02d", h)):00 " + hourly[h]!.sorted { $0.value > $1.value }.map { "\($0.key) \(Int($0.value / 60))" }.joined(separator: "、")
            }
            // Timeline refs (runs ≥ 1 min, merged view the model can cite).
            var timeline: [TimelineRef] = []
            for (r, project) in zip(runs, snap.projectRuns) where r.end - r.start >= 60 {
                let path = project.sphereId == r.sphereId ? name(r.sphereId) : name(project.sphereId) + " / " + name(r.sphereId)
                timeline.append(TimelineRef(ref: "R\(timeline.count + 1)", time: "\(Daydream.hm(r.start))–\(Daydream.hm(r.end))",
                                            minutes: Int((r.end - r.start) / 60), sphere: r.sphereId == nil ? (r.activityKind?.label ?? "待确认") : path,
                                            label: r.label == "away" ? "" : (r.label ?? ""), is_switch: project.isSwitch, run_id: r.id))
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
            return (try JSON.string(rec), [], "\(rec.rows.count) spheres, \(rec.at_computer_min) min")
        }
    }
}
