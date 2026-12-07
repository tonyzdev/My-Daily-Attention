import Foundation
import GRDB
import Testing
@testable import MDACore

@Suite struct CompletionTests {
    func step(_ db: AppDatabase, _ sphere: String, _ text: String, at: String = "2026-12-07 09:00") throws -> String {
        let id = IDs.new()
        try db.writer.write { try $0.execute(sql: "INSERT INTO next_steps (id, sphere_id, text, created_at) VALUES (?,?,?,?)",
                                             arguments: [id, sphere, text, bj(at).unix]) }
        return id
    }

    @Test func saidDoneTicksStepAndAsksAboutLine() async throws {
        let db = try AppDatabase.inMemory()
        let chores = Sphere(name: "杂务", status: .active, slot: 0), kaggle = Sphere(name: "Kaggle", status: .active, slot: 1)
        try await db.writer.write { try chores.insert($0); try kaggle.insert($0) }
        let reply = try step(db, chores.id, "回复 contribution data")
        let other = try step(db, chores.id, "订机票")
        let e1 = Entry(kind: .text, text: "贡献数据邮件已回复"), e2 = Entry(kind: .text, text: "Kaggle 比赛结束了，这条线完了")
        try await db.writer.write { db in
            try e1.insert(db); try e2.insert(db)
            try db.execute(sql: """
                INSERT INTO llm_calls (id, task_name, prompt_version, tier, backend, model, reasoning_effort, web_search, image_count,
                                       started_at, finished_at, duration_ms, status, input_json, prompt_text)
                VALUES ('c','QuickTidy','t','fast','fake','m','low',0,0,0,0,0,'ok','{}','')
                """)
        }
        let out = QuickTidy.Output(items: [
            .init(entry_id: e1.id, sphere_id: chores.id, proposed_sphere_name: nil, material_type: "task", title: "贡献数据邮件已回复",
                  summary: "", next_step: nil, tags: [], content_read: true, completed_step_ids: [reply, "nope"], completes_sphere_id: nil),
            .init(entry_id: e2.id, sphere_id: kaggle.id, proposed_sphere_name: nil, material_type: "other", title: "Kaggle 比赛结束",
                  summary: "", next_step: nil, tags: [], content_read: true, completed_step_ids: [], completes_sphere_id: kaggle.id),
        ])
        try await QuickTidyJob.apply(out, callID: "c", entries: [e1, e2], spheres: [chores, kaggle], db: db)
        let (done, open, checks, status) = try await db.writer.read { db in
            (try String.fetchOne(db, sql: "SELECT done_entry_id FROM next_steps WHERE id = ?", arguments: [reply]),
             try Bool.fetchOne(db, sql: "SELECT done_at IS NULL FROM next_steps WHERE id = ?", arguments: [other]),
             try String.fetchAll(db, sql: "SELECT kind || ':' || sphere_id FROM sphere_checks WHERE resolved_at IS NULL"),
             try String.fetchOne(db, sql: "SELECT status FROM spheres WHERE id = ?", arguments: [kaggle.id]))
        }
        #expect(done == e1.id)
        #expect(open == true)
        #expect(checks == ["said_done:\(kaggle.id)"])
        #expect(status == "active")    // the line is only archived once the user confirms

        // Snapshot: the step shows as done today, and the pasted row says what it ticked off.
        let snap = try await db.writer.read { try TodayReader.snapshot($0, now: Date()) }
        let card = try #require(snap.active.first { $0.id == chores.id })
        #expect(card.doneSteps.map(\.text) == ["回复 contribution data"] && card.doneSteps.first?.saidEntryID == e1.id)
        #expect(card.nextStepID == other)
        #expect(snap.recent.first { $0.id == e1.id }?.completed.map(\.id) == [reply])
        #expect(snap.checks.map(\.kind) == ["said_done"])

        // Undo.
        try SphereStore(db).reopenNextStep(reply)
        #expect(try await db.writer.read { try Bool.fetchOne($0, sql: "SELECT done_at IS NULL AND done_entry_id IS NULL FROM next_steps WHERE id = ?", arguments: [reply]) } == true)
    }

    @Test func completeReopenAndAnswerChecks() async throws {
        let db = try AppDatabase.inMemory()
        let store = SphereStore(db)
        let a = Sphere(name: "投稿", status: .active, slot: 0), b = Sphere(name: "比赛", status: .active, slot: 1)
        try await db.writer.write { db in
            try a.insert(db); try b.insert(db)
            #expect(try SphereStore.addCheck(db, sphere: a.id, kind: "stale", evidence: "9 天没有记录", source: "daydream:r", now: Date()))
            #expect(try !SphereStore.addCheck(db, sphere: a.id, kind: "maybe_done", evidence: "x", source: "daydream:r", now: Date()))
            // The user's own words replace the AI's guess.
            #expect(try SphereStore.addCheck(db, sphere: a.id, kind: "said_done", evidence: "投出去了", source: "entry:e", now: Date()))
            try SphereStore.addCheck(db, sphere: b.id, kind: "stale", evidence: "8 天没有记录", source: "daydream:r", now: Date())
        }
        let checkA = try #require(try await db.writer.read { try String.fetchOne($0, sql: "SELECT id FROM sphere_checks WHERE resolved_at IS NULL AND sphere_id = ?", arguments: [a.id]) })
        let checkB = try #require(try await db.writer.read { try String.fetchOne($0, sql: "SELECT id FROM sphere_checks WHERE resolved_at IS NULL AND sphere_id = ?", arguments: [b.id]) })
        #expect(try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM sphere_checks WHERE resolved_at IS NULL") } == 2)

        try store.answerCheck(checkB, .waiting)
        try store.answerCheck(checkA, .completed)
        let rows = try await db.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT id, status, completed_at IS NOT NULL AS done, slot FROM spheres ORDER BY name").map {
                "\($0["status"] as String)/\($0["done"] as Bool)"
            }
        }
        #expect(Set(rows) == ["archived/true", "active/false"])
        #expect(try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM sphere_checks WHERE resolved_at IS NULL") } == 0)

        // Completed lines don't ask again; reopening brings it back to the active area.
        try store.reopen(a.id)
        let back = try await db.writer.read { try Sphere.fetchOne($0, key: a.id) }
        #expect(back?.status == .active && back?.completedAt == nil && back?.slot != nil)
    }

    @Test func pastDayShowsThatDaysLinesStepsAndPastes() async throws {
        let db = try AppDatabase.inMemory()
        let live = Sphere(name: "论文", status: .active, slot: 0)
        let gone = Sphere(name: "比赛", status: .active, slot: 1)
        try await db.writer.write { db in
            try live.insert(db); try gone.insert(db)
            let d = Derivation(kind: "attribution", producer: .aiQuick, scopeStart: bj("2026-12-06 09:00").unix, scopeEnd: bj("2026-12-06 11:00").unix)
            try d.insert(db)
            try db.execute(sql: "INSERT INTO attributed_runs (id, derivation_id, start_at, end_at, sphere_id, is_switch, label) VALUES (?,?,?,?,?,0,'x')",
                           arguments: [IDs.new(), d.id, bj("2026-12-06 09:00").unix, bj("2026-12-06 10:00").unix, gone.id])
            try db.execute(sql: "INSERT INTO next_steps (id, sphere_id, text, created_at, done_at) VALUES ('s1', ?, '交最后一版', ?, ?)",
                           arguments: [gone.id, bj("2026-12-05 09:00").unix, bj("2026-12-06 10:00").unix])
            let t = Derivation(kind: "entry_tidy", producer: .aiQuick); try t.insert(db)
            for (at, title) in [("2026-12-06 09:30", "昨天的"), ("2026-12-07 09:30", "今天的")] {
                let e = Entry(createdAt: bj(at), kind: .text, text: title); try e.insert(db)
                try db.execute(sql: "INSERT INTO entry_tidies (id, derivation_id, entry_id, sphere_id, material_type, title, summary, tags) VALUES (?,?,?,?,'idea',?,?, '[]')",
                               arguments: [IDs.new(), t.id, e.id, live.id, title, title])
            }
        }
        try SphereStore(db).complete(gone.id, now: bj("2026-12-07 08:00"))
        let past = try await db.writer.read { try TodayReader.snapshot($0, now: bj("2026-12-06 23:59")) }
        let line = try #require(past.dayLines.first { $0.id == gone.id })
        #expect(line.status == "archived" && line.actualSeconds == 3600 && line.doneSteps.map(\.text) == ["交最后一版"])
        #expect(past.active.map(\.id) == [live.id])
        #expect(past.recent.map(\.title) == ["昨天的"])
        let today = try await db.writer.read { try TodayReader.snapshot($0, now: bj("2026-12-07 12:00")) }
        #expect(today.recent.map(\.title) == ["今天的"])
        #expect(today.dayLines.isEmpty && today.completedCount == 1)
    }

    @Test func planBlockShowsDoneEarlyOnlyWhenItsStepWasDoneBeforeIt() async throws {
        let db = try AppDatabase.inMemory()
        let line = Sphere(name: "杂务", status: .active, slot: 0)
        try await db.writer.write { db in
            try line.insert(db)
            try db.execute(sql: "INSERT INTO next_steps (id, sphere_id, text, created_at, done_at) VALUES ('early', ?, '回邮件', ?, ?)",
                           arguments: [line.id, bj("2026-12-07 08:00").unix, bj("2026-12-07 09:00").unix])
            try db.execute(sql: "INSERT INTO next_steps (id, sphere_id, text, created_at, done_at) VALUES ('during', ?, '订机票', ?, ?)",
                           arguments: [line.id, bj("2026-12-07 08:00").unix, bj("2026-12-07 11:10").unix])
            let d = Derivation(kind: "plan", producer: .daydream, scopeStart: bj("2026-12-07 00:00").unix, scopeEnd: bj("2026-12-08 00:00").unix)
            try d.insert(db)
            for (a, b, step) in [("10:00", "10:30", "early"), ("11:00", "11:30", "during"), ("15:00", "15:30", nil)] as [(String, String, String?)] {
                try db.execute(sql: """
                    INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, sphere_id, source, title, is_focus, next_step_id)
                    VALUES (?,?,'2026-12-07',?,?,?,'daydream','x',0,?)
                    """, arguments: [IDs.new(), d.id, bj("2026-12-07 \(a)").unix, bj("2026-12-07 \(b)").unix, line.id, step])
            }
        }
        let snap = try await db.writer.read { try TodayReader.snapshot($0, now: bj("2026-12-07 12:00")) }
        #expect(snap.plan.map(\.doneEarly) == [true, false, false])
    }

    @Test func schemasStrict() throws {
        for s in [QuickTidy.outputSchema, DaydreamReview.outputSchema] {
            #expect(SchemaCheck.strictProblems(try JSONSerialization.jsonObject(with: Data(s.utf8))).isEmpty)
        }
    }
}
