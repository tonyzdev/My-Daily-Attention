import Foundation
import GRDB
import Testing
@testable import MDACore

/// The secretary's picture of "now". Fixture shape from the audit (summarised): woke 04:21, said at 08:40 they were
/// going to sleep, but stayed at the computer until 10:48.
@Suite struct SecretaryTests {
    func present(_ db: AppDatabase, _ a: String, _ b: String, title: String = "w") throws {
        var t = bj(a)
        while t < bj(b) {
            let n = min(t.addingTimeInterval(60), bj(b))
            try db.writer.write { db in
                try SegmentDraft(start: t, end: n, bundleID: "b.X", appName: "X", windowTitle: title, url: nil, tabTitle: nil,
                                 event: "continue", idleSeconds: nil, extra: [:]).insert(db)
            }
            t = n
        }
    }
    func callRow(_ db: AppDatabase) throws {
        try db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO llm_calls (id, task_name, prompt_version, tier, backend, model, reasoning_effort, web_search, image_count,
                                       started_at, finished_at, duration_ms, status, input_json, prompt_text)
                VALUES ('c','QuickTidy','t','fast','fake','m','low',0,0,0,0,0,'ok','{}','')
                """)
        }
    }
    func item(_ e: Entry, intents: [String], sphere: String? = nil, status: QuickTidy.StatusOut? = nil, next: String? = nil) -> QuickTidy.OutItem {
        var o = QuickTidy.OutItem(entry_id: e.id, sphere_id: sphere, proposed_sphere_name: nil, material_type: "other", title: e.text ?? "",
                                  summary: "", next_step: next, tags: [], content_read: true, completed_step_ids: [], completes_sphere_id: nil,
                                  intents: intents)
        o.status = status
        return o
    }
    /// 04:21 → 10:48 at the computer; "going to sleep" said at 08:40.
    func fixture() async throws -> AppDatabase {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-08 08:00", "2026-12-08 11:40")
        try present(db, "2026-12-09 04:21", "2026-12-09 10:48")
        try callRow(db)
        let said = Entry(createdAt: bj("2026-12-09 08:40"), kind: .text, text: "我一会要去睡了")
        try await db.writer.write { db in try said.insert(db) }
        try await QuickTidyJob.apply(QuickTidy.Output(items: [item(said, intents: ["log"], status: .init(kind: "sleep", until: nil, text: "要去睡了"))]),
                                     callID: "c", entries: [said], spheres: [], db: db)
        return db
    }
    func state(_ db: AppDatabase, _ now: String) throws -> SecretaryState {
        try db.writer.read { try SecretaryState.compute($0, now: bj(now)) }
    }

    @Test func saidSleepButStillHereIsAConflict() async throws {
        let db = try await fixture()
        let s = try state(db, "2026-12-09 09:30")
        #expect(s.presence == .atComputer)
        #expect(s.said.count == 1)
        #expect(s.conflicts.count == 1)
        #expect(s.standing.isEmpty)
        let block = s.promptBlock(.full)
        #expect(block.contains("在电脑前"))
        #expect(block.contains("与记录冲突"))
        #expect(block.contains(SecretaryState.principle))
        #expect(s.period.start == bj("2026-12-09 04:21"))
    }

    @Test func afterLeavingTheStatementStandsAndTheyAreAsleep() async throws {
        let db = try await fixture()
        let s = try state(db, "2026-12-09 12:00")   // away 72 min (< 3 h minSleep) after saying "sleep"
        #expect(s.presence == .asleep)
        #expect(s.conflicts.isEmpty)
        #expect(s.since == bj("2026-12-09 10:48"))
        // Without the statement it is only "away" (and 6.5 h after waking the detector won't call it a night).
        let quiet = try AppDatabase.inMemory()
        try present(quiet, "2026-12-08 08:00", "2026-12-08 11:40")
        try present(quiet, "2026-12-09 04:21", "2026-12-09 10:48")
        #expect(try state(quiet, "2026-12-09 12:00").presence == .away)
        // Past minSleep, starting 23 h after the previous sleep's onset (12-08 11:40): the detector calls it a night.
        #expect(try state(quiet, "2026-12-09 16:00").presence == .asleep)
        // 12 h after waking, an absence past minSleep is a night: asleep.
        try present(quiet, "2026-12-09 12:00", "2026-12-09 17:00")
        #expect(try state(quiet, "2026-12-09 20:30").presence == .asleep)
    }

    @Test func statementsExpire() async throws {
        let db = try await fixture()
        let exp = try await db.writer.read { try Double.fetchOne($0, sql: "SELECT expires_at FROM stated_status") }
        #expect(exp == bj("2026-12-09 22:40").unix)   // sleep: 14 h by default
        // Past its expiry it is still shown (with its time) but no longer acted on.
        let late = try state(db, "2026-12-09 23:00")
        #expect(late.said.count == 1 && late.said[0].stale && late.standing.isEmpty)
        #expect(late.promptBlock(.brief).contains("08:40（14.3 小时前）"))
        // A stated return time sets the expiry; never past 24 h.
        #expect(StatedStatus.expiry(kind: .away, saidAt: bj("2026-12-09 10:00"), until: bj("2026-12-09 18:00")) == bj("2026-12-09 21:00"))
        #expect(StatedStatus.expiry(kind: .back, saidAt: bj("2026-12-09 10:00"), until: bj("2026-12-11 18:00")) == bj("2026-12-10 10:00"))
    }

    @Test func saidBackButStillAway() throws {
        let s = StatedStatus(id: "x", entryId: nil, kind: .back, text: "6 点回来", sphereId: nil, saidAt: bj("2026-12-09 15:00"),
                             until: bj("2026-12-09 18:00"), expiresAt: bj("2026-12-09 21:00"))
        let pres = [(bj("2026-12-09 12:00").unix, bj("2026-12-09 15:05").unix)]
        #expect(SecretaryState.judge(s, presence: pres, runs: [], names: [:], now: bj("2026-12-09 18:20").unix).conflict == nil)
        #expect(SecretaryState.judge(s, presence: pres, runs: [], names: [:], now: bj("2026-12-09 18:40").unix).conflict != nil)
    }

    /// "出门，6 点回来" (away with a return time): past 18:30 and not back is a contradiction too.
    @Test func saidAwayUntilButStillAway() throws {
        let s = StatedStatus(id: "x", entryId: nil, kind: .away, text: "出门，6 点回来", sphereId: nil, saidAt: bj("2026-12-09 15:00"),
                             until: bj("2026-12-09 18:00"), expiresAt: bj("2026-12-09 21:00"))
        let pres = [(bj("2026-12-09 12:00").unix, bj("2026-12-09 15:05").unix)]
        #expect(SecretaryState.judge(s, presence: pres, runs: [], names: [:], now: bj("2026-12-09 18:20").unix).conflict == nil)
        let late = SecretaryState.judge(s, presence: pres, runs: [], names: [:], now: bj("2026-12-09 18:40").unix)
        #expect(late.conflict?.contains("18:00 回来") == true)
        // Back at 18:10: no contradiction, and the statement is over.
        let back = pres + [(bj("2026-12-09 18:10").unix, bj("2026-12-09 18:40").unix)]
        let j = SecretaryState.judge(s, presence: back, runs: [], names: [:], now: bj("2026-12-09 18:40").unix)
        #expect(j.conflict == nil && j.fulfilled)
    }

    /// A re-tidy of the same paste states its status again: the newest tidy's statement is the one read.
    @Test func reTidyReplacesTheStatement() async throws {
        let db = try await fixture()
        let entry = try #require(try await db.writer.read { try Entry.fetchOne($0) })
        try await QuickTidyJob.apply(QuickTidy.Output(items: [item(entry, intents: ["log"], status: .init(kind: "away", until: nil, text: "出门一下"))]),
                                     callID: "c", entries: [entry], spheres: [], db: db)
        var s = try state(db, "2026-12-09 09:30")
        #expect(s.said.map(\.status.kind) == [.away])
        #expect(s.said.first?.status.text == "出门一下")
        // Re-tidied as plain notes: no statement stands.
        try await QuickTidyJob.apply(QuickTidy.Output(items: [item(entry, intents: ["note"])]), callID: "c", entries: [entry], spheres: [], db: db)
        s = try state(db, "2026-12-09 09:30")
        #expect(s.said.isEmpty)
    }

    /// A subtitle batch attributed late sees the state as of the batch's end, not of when the job ran.
    @Test func attributionSeesTheStateAtTheBatchEnd() async throws {
        let db = try await fixture()
        let batch = try #require(try await db.writer.write { try SubtitleBatcher.cut($0, until: bj("2026-12-09 05:00"), now: bj("2026-12-09 05:00")) })
        let backend = FakeBackend { _ in throw LLMError.processFailed(code: 1, stderr: "stop") }
        let job = SubtitleAttributionJob(db: db, runner: LLMRunner(db: db, backend: backend, archiveRoot: nil))
        _ = try? await job.handle(Job(id: 1, kind: SubtitleAttributionJob.kind, priority: 0, payload: try JSON.string(["batchID": batch.id]), attempts: 0))
        let p = try #require(backend.requests.first?.prompt)
        let end = try #require(try await db.writer.read { try Double.fetchOne($0, sql: "SELECT range_end FROM subtitle_batches WHERE id = ?", arguments: [batch.id]) })
        #expect(p.contains("现在：\(BeijingTime.iso(Date(timeIntervalSince1970: end)))"))
    }

    @Test func saidDoingXButRecordSaysY() throws {
        let s = StatedStatus(id: "x", entryId: nil, kind: .doing, text: "在写 A", sphereId: "A", saidAt: bj("2026-12-09 15:00"),
                             until: nil, expiresAt: bj("2026-12-09 18:00"))
        let runs = [TodayReader.RunRow(id: "r1", derivationId: "d", start: bj("2026-12-09 15:00").unix, end: bj("2026-12-09 15:05").unix, sphereId: "A", isSwitch: false, label: nil),
                    TodayReader.RunRow(id: "r2", derivationId: "d", start: bj("2026-12-09 15:05").unix, end: bj("2026-12-09 15:30").unix, sphereId: "B", isSwitch: true, label: nil)]
        let j = SecretaryState.judge(s, presence: [], runs: runs, names: ["A": "线A", "B": "线B"], now: bj("2026-12-09 15:30").unix)
        #expect(j.conflict?.contains("线B") == true)
        #expect(SecretaryState.judge(s, presence: [], runs: Array(runs.prefix(1)), names: [:], now: bj("2026-12-09 15:30").unix).conflict == nil)
    }

    @Test func missedBlocksFreeTimeAndInboxTodos() async throws {
        let db = try await fixture()
        let a = Sphere(name: "线A", status: .active, slot: 0)
        try await db.writer.write { db in
            try a.insert(db)
            let d = Derivation(kind: "plan", producer: .daydream, scopeStart: bj("2026-12-09 00:00").unix, scopeEnd: bj("2026-12-10 00:00").unix)
            try d.insert(db)
            for (s, e) in [("05:00", "06:00"), ("12:00", "13:00")] {
                try db.execute(sql: "INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, sphere_id, source, title, is_focus) VALUES (?,?,?,?,?,?,'daydream','x',1)",
                               arguments: [IDs.new(), d.id, "2026-12-09", bj("2026-12-09 \(s)").unix, bj("2026-12-09 \(e)").unix, a.id])
            }
            try PlanAcks.ackPlan(db, derivationID: d.id)
            // A to-do that never got a line (inbox) and one on the line.
            try db.execute(sql: "INSERT INTO next_steps (id, sphere_id, text, created_at) VALUES ('t1', NULL, '买票', ?)", arguments: [bj("2026-12-09 07:00").unix])
            try db.execute(sql: "INSERT INTO next_steps (id, sphere_id, text, created_at) VALUES ('t2', ?, '写第 3 节', ?)", arguments: [a.id, bj("2026-12-09 07:10").unix])
        }
        let s = try state(db, "2026-12-09 09:30")
        #expect(s.missed.map { BeijingTime.hm($0.start) } == ["05:00"])
        #expect(s.remaining.map { BeijingTime.hm($0.start) } == ["12:00"])
        #expect(s.todos.map(\.id) == ["t1", "t2"])
        #expect(s.todos[0].line == nil)
        #expect(s.freeGaps.first?.start == bj("2026-12-09 09:30"))
        #expect(s.freeGaps.allSatisfy { !($0.start < bj("2026-12-09 13:00") && bj("2026-12-09 12:00") < $0.end) })
        let block = s.promptBlock(.full)
        #expect(block.contains("买票（未归线）"))
        #expect(block.contains("错过的计划块"))
        #expect(!s.promptBlock(.brief).contains("买票"))
    }

    @Test func expectationsFromRecentPeriods() throws {
        let db = try AppDatabase.inMemory()
        // Three days: awake 08:00–00:00, asleep 00:00–08:00.
        for d in ["2026-12-05", "2026-12-06", "2026-12-07", "2026-12-08"] {
            try present(db, "\(d) 08:00", "\(d) 23:59")
        }
        try present(db, "2026-12-09 08:00", "2026-12-09 10:00")
        let s = try state(db, "2026-12-09 10:00")
        #expect(s.basis == 3)
        #expect(s.expectedSleep == bj("2026-12-09 23:59"))
        #expect(s.expectedWake == bj("2026-12-10 08:00"))
        #expect(s.summary.contains("预计 23:59 睡"))
    }

    /// Every LLM step gets the block; QuickTidy's prompt has it, and the principle.
    @Test func quickTidyPromptCarriesTheState() async throws {
        let db = try await fixture()
        let backend = FakeBackend(tidyEcho)
        let core = await AppCore(db: db, backend: backend, archiveRoot: nil)
        let e = Entry(kind: .text, text: "x")
        try await db.writer.write { db in try e.insert(db) }
        _ = try await QuickTidyJob(db: db, runner: core.runner).handle(Job(id: 1, kind: QuickTidyJob.kind, priority: 0, payload: "{}", attempts: 0))
        let p = try #require(backend.requests.first?.prompt)
        #expect(p.contains("秘书的当前认知"))
        #expect(p.contains("以实际活动为准"))
    }
}
