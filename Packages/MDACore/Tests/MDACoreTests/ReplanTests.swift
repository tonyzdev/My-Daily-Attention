import Foundation
import GRDB
import Testing
@testable import MDACore

/// P4: every open to-do is on the list; the secretary suggests times and re-plans the rest of the period.
@Suite struct ReplanTests {
    func present(_ db: AppDatabase, _ a: String, _ b: String) throws {
        var t = bj(a)
        while t < bj(b) {
            let n = min(t.addingTimeInterval(60), bj(b))
            try db.writer.write { db in
                try SegmentDraft(start: t, end: n, bundleID: "b.X", appName: "X", windowTitle: "w", url: nil, tabTitle: nil,
                                 event: "continue", idleSeconds: nil, extra: [:]).insert(db)
            }
            t = n
        }
    }
    func block(_ db: Database, _ d: Derivation, _ a: String, _ b: String, sphere: String?, source: String, focus: Bool = false, id: String = IDs.new()) throws {
        try db.execute(sql: "INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, sphere_id, source, title, is_focus) VALUES (?,?,?,?,?,?,?,?,?)",
                       arguments: [id, d.id, "2026-12-09", bj(a).unix, bj(b).unix, sphere, source, "x", focus])
    }
    /// Woke 08:00 (yesterday on record so it is a real wake), one active line, one inbox to-do.
    func fixture() throws -> (AppDatabase, Sphere) {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-08 08:00", "2026-12-08 23:00")
        try present(db, "2026-12-09 08:00", "2026-12-09 08:30")
        let a = Sphere(name: "线A", status: .active, slot: 0)
        try db.writer.write { db in
            try a.insert(db)
            try db.execute(sql: "INSERT INTO next_steps (id, sphere_id, text, created_at) VALUES ('t1', NULL, '买票', ?)", arguments: [bj("2026-12-09 08:05").unix])
        }
        return (db, a)
    }

    @Test func preparationResolvesTheCurrentPlanOnce() throws {
        let store = try AppDatabase.inMemory()
        let now = bj("2026-12-09 11:00")
        try store.writer.read { db in
            // No history in this fixture. A second plan resolution would mean
            // the secretary and the planner each built their own snapshot.
            var reads = 0
            db.trace { event in
                if event.description.contains("FROM derivations d JOIN plan_blocks p") { reads += 1 }
            }
            defer { db.trace(nil) }
            _ = try Replan.prepare(db, now: now, reason: "test")
            #expect(reads == 1)
        }
    }

    @Test func suggestedSlotIsCheckedAndShown() throws {
        let (db, a) = try fixture()
        let now = bj("2026-12-09 08:30")
        try db.writer.write { db in
            let d = Derivation(kind: "plan", producer: .user, scopeStart: bj("2026-12-09 10:00").unix, scopeEnd: bj("2026-12-09 11:00").unix)
            try d.insert(db)
            try block(db, d, "2026-12-09 10:00", "2026-12-09 11:00", sphere: a.id, source: "user")
            // Overlaps the user's block: refused.
            #expect(try !Replan.suggest(db, stepID: "t1", sphereID: nil, title: "买票", start: bj("2026-12-09 10:30"), end: bj("2026-12-09 11:00"),
                                        reason: "r", version: "t", callID: nil, now: now))
            // In the past: refused.
            #expect(try !Replan.suggest(db, stepID: "t1", sphereID: nil, title: "买票", start: bj("2026-12-09 07:00"), end: bj("2026-12-09 07:30"),
                                        reason: "r", version: "t", callID: nil, now: now))
            #expect(try Replan.suggest(db, stepID: "t1", sphereID: nil, title: "买票", start: bj("2026-12-09 11:00"), end: bj("2026-12-09 11:20"),
                                       reason: "上午的空档", version: "t", callID: nil, now: now))
        }
        let s = try db.writer.read { try TodayReader.snapshot($0, now: now) }
        let b = try #require(s.plan.first { $0.suggested })
        #expect(b.reason == "上午的空档" && b.nextStepID == "t1")
        #expect(s.plan.contains { $0.source == "user" })   // untouched
        #expect(s.todos.map(\.id) == ["t1"])
        #expect(s.todos[0].scheduledStart == bj("2026-12-09 11:00") && s.todos[0].suggested)
    }

    /// A pasted slot goes through the same check as a re-plan: past the expected sleep (here no rhythm yet: 16 h
    /// after waking) it is refused.
    @Test func suggestionIsCheckedLikeAPlan() throws {
        let (db, _) = try fixture()
        let now = bj("2026-12-09 08:30")
        func put(_ a: String, _ b: String) throws -> Bool {
            try db.writer.write { db in
                try Replan.suggest(db, stepID: "t1", sphereID: nil, title: "买票", start: bj(a), end: bj(b), reason: "r", version: "t", callID: nil, now: now)
            }
        }
        #expect(try !put("2026-12-10 01:00", "2026-12-10 01:30"))
        #expect(try !put("2026-12-09 09:00", "2026-12-09 09:10"))      // under 15 min
        #expect(try put("2026-12-09 23:00", "2026-12-09 23:30"))
    }

    /// The re-plan sees a lined to-do's estimate and the user's word on its time on the to-do itself; the user's word
    /// is not passed off as a fixed block.
    @Test func lineTodosCarryTheirTimeHints() async throws {
        let (db, a) = try fixture()
        try await db.writer.write { db in
            try db.execute(sql: "INSERT INTO next_steps (id, sphere_id, text, created_at, estimate_min) VALUES ('t2', ?, '写第 3 节', ?, 50)",
                           arguments: [a.id, bj("2026-12-09 08:06").unix])
        }
        try InboxStore(db).retimeTodo("t2", when: "下午 3 点后", now: bj("2026-12-09 08:10"))
        try modelSchedules(db, id: "t2", now: bj("2026-12-09 08:10"))
        let p = try await db.writer.read { try Replan.prepare($0, now: bj("2026-12-09 08:30"), reason: "r") }
        let step = try #require(p.input.lines.first?.open_steps.first { $0.id == "t2" })
        #expect(step.estimate_min == 50 && step.when_hint == "下午 3 点后" && step.user_said)
        #expect(!p.input.fixedBlocks.contains { $0.contains("下午 3 点后") })
    }

    /// A block whose to-do got done (even after the block) is not "missed".
    @Test func doneTodoBlockIsNotMissed() throws {
        let (db, a) = try fixture()
        try present(db, "2026-12-09 08:30", "2026-12-09 10:00")
        try db.writer.write { db in
            let d = Derivation(kind: "plan", producer: .aiQuick, promptVersion: Replan.promptVersion, scopeStart: bj("2026-12-09 08:20").unix,
                               scopeEnd: bj("2026-12-09 23:00").unix, createdAt: bj("2026-12-09 08:20"))
            try d.insert(db)
            try db.execute(sql: "INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, sphere_id, source, title, is_focus, next_step_id) VALUES ('m',?,?,?,?,?,'ai_quick','买票',0,'t1')",
                           arguments: [d.id, "2026-12-09", bj("2026-12-09 09:00").unix, bj("2026-12-09 09:30").unix, a.id])
            try db.execute(sql: "UPDATE next_steps SET done_at = ? WHERE id = 't1'", arguments: [bj("2026-12-09 09:45").unix])
        }
        let s = try db.writer.read { try SecretaryState.compute($0, now: bj("2026-12-09 09:59")) }
        #expect(s.missed.isEmpty)
    }

    @Test func whenToReplan() throws {
        let (db, a) = try fixture()
        func why(_ t: String) throws -> String? { try db.writer.read { try Replan.reason($0, now: bj(t)) } }
        #expect(try why("2026-12-09 08:05") == nil)                    // just woke
        #expect(try why("2026-12-09 08:20") == "醒来后这一天还没有计划")
        // A re-plan ran at 08:20 with a 09:00–09:30 block that then was missed.
        try db.writer.write { db in
            let d = Derivation(kind: "plan", producer: .aiQuick, promptVersion: Replan.promptVersion, scopeStart: bj("2026-12-09 08:20").unix,
                               scopeEnd: bj("2026-12-09 23:00").unix, createdAt: bj("2026-12-09 08:20"))
            try d.insert(db)
            try block(db, d, "2026-12-09 09:00", "2026-12-09 09:30", sphere: a.id, source: "ai_quick")
        }
        try present(db, "2026-12-09 08:30", "2026-12-09 10:00")
        #expect(try why("2026-12-09 08:40") == nil)                    // within 30 min of the last one
        #expect(try why("2026-12-09 09:59") == nil) // unanswered suggestion
        try db.writer.write { db in
            let id = try #require(try String.fetchOne(db, sql: "SELECT id FROM plan_blocks"))
            try PlanAcks.ackBlock(db, blockID: id, at: bj("2026-12-09 08:55"))
        }
        #expect(try why("2026-12-09 09:59")?.hasPrefix("错过了计划块") == true)
        // A re-plan for the missed block ran at 09:59 (an empty one: the old plan stands).
        try db.writer.write { db in
            try Derivation(kind: "plan_attempt", producer: .aiQuick, promptVersion: Replan.promptVersion, createdAt: bj("2026-12-09 09:59"),
                           note: "empty:missed").insert(db)
        }
        try present(db, "2026-12-09 10:00", "2026-12-09 10:10")
        #expect(try why("2026-12-09 10:05") == nil)                    // 6 min after it
        // The user moved a to-do: re-plan now, without waiting out the 30 min.
        try InboxStore(db).retimeTodo("t1", when: "下午出门前", now: bj("2026-12-09 10:06"))
        try modelSchedules(db, id: "t1", now: bj("2026-12-09 10:06"))
        #expect(try why("2026-12-09 10:07") == "用户改了待办的时间")
        // Away: never.
        #expect(try why("2026-12-09 11:00") == nil)
    }

    /// A failing model call still counts as an attempt: no re-queue right after it (the wake-without-plan reason
    /// can't bypass the spacing), a queued or running re-plan blocks a second one, and after 3 failures the period
    /// gets no more.
    @Test func failedReplanDoesNotRunAway() async throws {
        let (db, _) = try fixture()
        try present(db, "2026-12-09 08:30", "2026-12-09 12:00")
        let backend = FakeBackend { _ in throw LLMError.processFailed(code: 1, stderr: "boom") }
        let runner = LLMRunner(db: db, backend: backend, archiveRoot: nil)
        func why(_ t: String) async throws -> String? { try await db.writer.read { try Replan.reason($0, now: bj(t)) } }
        #expect(try await why("2026-12-09 08:20") == "醒来后这一天还没有计划")
        await #expect(throws: (any Error).self) { _ = try await Replan.run(db: db, runner: runner, now: bj("2026-12-09 08:20"), reason: "醒来后这一天还没有计划") }
        #expect(try await why("2026-12-09 08:21") == nil)
        #expect(try await why("2026-12-09 08:49") == nil)
        // A running re-plan: the trigger queues nothing more.
        let queue = JobQueue(db: db)
        try await db.writer.write { db in
            try db.execute(sql: "INSERT INTO jobs (kind, priority, payload, status, attempts, max_attempts, not_before, needs_llm, created_at) VALUES (?, 30, '{}', 'running', 1, 1, 0, 1, 0)",
                           arguments: [ReplanJob.kind])
        }
        try InboxStore(db).retimeTodo("t1", when: "中午", now: bj("2026-12-09 08:55"))
        try modelSchedules(db, id: "t1", now: bj("2026-12-09 08:55"))
        #expect(try await why("2026-12-09 08:56") == "用户改了待办的时间")
        #expect(try await !Replan.enqueueIfDue(db: db, queue: queue, now: bj("2026-12-09 08:56")))
        let jobs = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM jobs WHERE kind = ?", arguments: [ReplanJob.kind]) }
        #expect(jobs == 1)
        // Two more failures (3 in this period): nothing more until the next one.
        for t in ["2026-12-09 09:00", "2026-12-09 09:40"] {
            await #expect(throws: (any Error).self) { _ = try await Replan.run(db: db, runner: runner, now: bj(t), reason: "x") }
        }
        try InboxStore(db).retimeTodo("t1", when: "晚上", now: bj("2026-12-09 11:00"))
        try modelSchedules(db, id: "t1", now: bj("2026-12-09 11:00"))
        #expect(try await why("2026-12-09 11:01") == nil)
    }

    /// The job asks again when it runs: a re-plan queued while due but run once the user has left does nothing.
    @Test func jobRechecksTheReason() async throws {
        let (db, _) = try fixture()
        let calls = LockedLog()
        let backend = FakeBackend { r in calls.add(r.prompt); return #"{"blocks":[],"rationale":"x"}"# }
        // Queued at 08:20 while due; it runs at 11:00, when the user has been away since 08:30.
        let job = ReplanJob(db: db, runner: LLMRunner(db: db, backend: backend, archiveRoot: nil), clock: { bj("2026-12-09 11:00") })
        let out = try await job.handle(Job(id: 1, kind: ReplanJob.kind, priority: 30, payload: try JSON.string(ReplanJob.Payload(reason: "醒来后这一天还没有计划")), attempts: 0))
        #expect(out == "no longer due")
        #expect(calls.items.isEmpty)
    }

    /// A re-plan while a block is under way leaves that block whole (its scope starts where the block ends).
    @Test func replanKeepsTheBlockUnderWay() async throws {
        let (db, a) = try fixture()
        let now = bj("2026-12-09 08:30")
        let running = "run1"
        try await db.writer.write { db in
            let m = Derivation(kind: "plan", producer: .daydream, scopeStart: bj("2026-12-09 00:00").unix, scopeEnd: bj("2026-12-10 00:00").unix,
                               createdAt: bj("2026-12-08 23:30"))
            try m.insert(db)
            try block(db, m, "2026-12-09 08:20", "2026-12-09 09:00", sphere: a.id, source: "daydream", focus: true, id: running)
            try PlanAcks.ackBlock(db, blockID: running, at: bj("2026-12-09 08:21"))
        }
        let calls = LockedLog()
        let backend = FakeBackend { r in
            calls.add(r.prompt)
            return #"{"blocks":[{"start":"09:10","end":"09:40","sphere_id":null,"next_step_id":"t1","title":"买票","is_focus":false,"reason":"空档"}],"rationale":"x"}"#
        }
        let trace = try await Replan.run(db: db, runner: LLMRunner(db: db, backend: backend, archiveRoot: nil), now: now, reason: "r")
        #expect(trace.contains("写入 1 块"))
        #expect(calls.items[0].contains("09:00–"))            // the window starts where the block under way ends
        let s = try await db.writer.read { try TodayReader.snapshot($0, now: bj("2026-12-09 08:45")) }
        let b = try #require(s.plan.first { $0.id == running })
        #expect(b.end == bj("2026-12-09 09:00"))
        #expect(s.focus?.blockID == running)                  // still collapses the widget
    }

    @Test func runKeepsUserBlocksAndThePast() async throws {
        let (db, a) = try fixture()
        let now = bj("2026-12-09 08:30")
        let userID = "u1", oldFocus = "f1"
        try await db.writer.write { db in
            let m = Derivation(kind: "plan", producer: .daydream, scopeStart: bj("2026-12-09 00:00").unix, scopeEnd: bj("2026-12-10 00:00").unix,
                               createdAt: bj("2026-12-08 23:30"))
            try m.insert(db)
            try block(db, m, "2026-12-09 08:00", "2026-12-09 08:20", sphere: a.id, source: "daydream")             // past
            try block(db, m, "2026-12-09 09:00", "2026-12-09 09:25", sphere: a.id, source: "daydream", focus: true, id: oldFocus)
            try PlanAcks.ackBlock(db, blockID: oldFocus, at: bj("2026-12-09 08:10"))
            let u = Derivation(kind: "plan", producer: .user, scopeStart: bj("2026-12-09 10:00").unix, scopeEnd: bj("2026-12-09 11:00").unix,
                               createdAt: bj("2026-12-09 08:15"))
            try u.insert(db)
            try block(db, u, "2026-12-09 10:00", "2026-12-09 11:00", sphere: a.id, source: "user", id: userID)
        }
        let calls = LockedLog()
        let backend = FakeBackend { r in
            calls.add(r.prompt)
            let first = calls.items.count == 1
            // v1 overlaps both fixed blocks. v2 leaves both untouched.
            if !first {
                return """
                {"blocks":[{"start":"11:00","end":"11:20","sphere_id":null,"next_step_id":"t1","title":"买票","is_focus":false,"reason":"空档"}],"rationale":"x"}
                """
            }
            return """
            {"blocks":[{"start":"09:00","end":"09:25","sphere_id":"\(a.id)","next_step_id":null,"title":"写","is_focus":true,"reason":"保留原计划"},
                       {"start":"\(first ? "10:30" : "11:00")","end":"\(first ? "10:50" : "11:20")","sphere_id":null,"next_step_id":"t1","title":"买票","is_focus":false,"reason":"空档"}],
             "rationale":"x"}
            """
        }
        let runner = LLMRunner(db: db, backend: backend, archiveRoot: nil)
        let trace = try await Replan.run(db: db, runner: runner, now: now, reason: "醒来后这一天还没有计划")
        #expect(trace.contains("v2 自检通过"))
        #expect(calls.items[0].contains("醒来后这一天还没有计划"))
        #expect(calls.items[0].contains("买票"))          // the inbox to-do is planned too
        #expect(calls.items[1].contains("和已固定的块重叠"))
        let s = try await db.writer.read { try TodayReader.snapshot($0, now: now) }
        #expect(s.plan.map { BeijingTime.hm($0.start) } == ["08:00", "09:00", "10:00", "11:00"])
        #expect(s.plan.first { $0.id == userID } != nil)
        #expect(s.plan.first { BeijingTime.hm($0.start) == "11:00" }?.reason == "空档")
        #expect(s.plan.first { $0.id == oldFocus }?.suggested == false)
        // The agreed focus block kept its agreement.
        let s9 = try await db.writer.read { try TodayReader.snapshot($0, now: bj("2026-12-09 09:05")) }
        #expect(s9.focus != nil)
    }
}
