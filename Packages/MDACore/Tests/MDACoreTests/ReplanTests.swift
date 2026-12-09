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
        #expect(try why("2026-12-09 09:59")?.hasPrefix("错过了计划块") == true)
        // The user moved a to-do.
        try InboxStore(db).dropTodo("t1", now: bj("2026-12-09 09:00"))
        try InboxStore(db).restoreTodo("t1")
        try InboxStore(db).retimeTodo("t1", when: "下午出门前", now: bj("2026-12-09 09:58"))
        // The missed block is older news than the user's word only by order; both trigger, missed first.
        #expect(try why("2026-12-09 09:59") != nil)
        // Away: never.
        #expect(try why("2026-12-09 11:00") == nil)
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
            // v1 puts 买票 on the user's block; v2 moves it.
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
        // The agreed focus block kept its agreement.
        let s9 = try await db.writer.read { try TodayReader.snapshot($0, now: bj("2026-12-09 09:05")) }
        #expect(s9.focus != nil)
    }
}
