import Foundation
import GRDB
import Testing
@testable import MDACore

@Suite struct ProfileFactSourceTests {
    @Test func statedAlwaysObservedOnlyAfterSeveralPeriods() async throws {
        let db = try AppDatabase.inMemory()
        try await db.writer.write { db in
            for (s, src, days, conf) in [("晚上 22:00 后不排工作", "stated", 1, 0.9), ("一天的现象", "observed", 1, 0.8),
                                         ("三个清醒期都出现", "observed", 3, 0.6)] {
                try ProfileFact(id: IDs.new(), statement: s, confidence: conf, evidence: "[]", derivationId: nil, createdAt: 1,
                                supersededBy: nil, source: src, evidenceDays: days).insert(db)
            }
        }
        let lines = try await db.writer.read { try ProfileFacts.lines($0) }
        #expect(lines == ["【自述】晚上 22:00 后不排工作", "【观察 · 3 天】三个清醒期都出现（置信度 0.60）"])
    }

    @Test func preferencePasteIsStated() async throws {
        let db = try AppDatabase.inMemory()
        let e = Entry(kind: .text, text: "晚上 10 点后别给我排工作")
        try await db.writer.write { db in
            try e.insert(db)
            try db.execute(sql: """
                INSERT INTO llm_calls (id, task_name, prompt_version, tier, backend, model, reasoning_effort, web_search, image_count,
                                       started_at, finished_at, duration_ms, status, input_json, prompt_text)
                VALUES ('c','QuickTidy','t','fast','fake','m','low',0,0,0,0,0,'ok','{}','')
                """)
        }
        let item = QuickTidy.OutItem(entry_id: e.id, sphere_id: nil, proposed_sphere_name: nil, title: "t", summary: "", next_step: nil,
                                     tags: [], content_read: true, intents: ["preference"], preference: "晚上 22:00 后不排工作")
        try await QuickTidyJob.apply(.init(items: [item]), callID: "c", entries: [e], spheres: [], db: db)
        #expect(try await db.writer.read { try String.fetchAll($0, sql: "SELECT source FROM profile_facts") } == ["stated"])
        // The label is set here, not by the model.
        #expect(try await db.writer.read { try String.fetchOne($0, sql: "SELECT material_type FROM entry_tidies") } == "other")
    }

    @Test func materialTypeComesFromTheEntry() {
        #expect(QuickTidyJob.materialType(of: Entry(kind: .link, url: "https://arxiv.org/abs/1"), intents: [.note]) == "paper")
        #expect(QuickTidyJob.materialType(of: Entry(kind: .link, url: "https://example.com/a"), intents: [.note]) == "link")
        #expect(QuickTidyJob.materialType(of: Entry(kind: .text, text: "x"), intents: [.todo, .deadline]) == "task")
        #expect(QuickTidyJob.materialType(of: Entry(kind: .text, text: "x"), intents: [.draft]) == "idea")
        #expect(QuickTidyJob.materialType(of: Entry(kind: .text, text: "x"), intents: [.note]) == "other")
        #expect(!QuickTidy.outputSchema.contains("material_type"))
    }
}

@Suite struct DeadlineBackfillTests {
    @Test func oldPasteGetsTheDeadlineStillAheadOnce() async throws {
        let db = try AppDatabase.inMemory()
        let pasted = Date().addingTimeInterval(-2 * 86_400)
        let old = Entry(createdAt: pasted, kind: .text, text: "会议投稿还有 28 天截止")
        let fresh = Entry(kind: .text, text: "新粘贴")
        try await db.writer.write { db in
            try old.insert(db); try fresh.insert(db)
            let d = Derivation(kind: "entry_tidy", producer: .aiQuick, promptVersion: "quick_tidy.v2")
            try d.insert(db)
            try db.execute(sql: "INSERT INTO entry_tidies (id, derivation_id, entry_id, material_type, title, summary, tags) VALUES (?,?,?,'other','t','s','[]')",
                           arguments: [IDs.new(), d.id, old.id])
        }
        #expect(try await db.writer.read { try DeadlineBackfill.candidates($0, now: Date()) } == [old.id])

        let due = BeijingTime.iso(pasted.addingTimeInterval(28 * 86_400)).prefix(16)
        let past = BeijingTime.iso(pasted.addingTimeInterval(3600)).prefix(16)
        let backend = FakeBackend { _ in """
            {"items":[{"entry_id":"\(old.id)","intents":["deadline","remind"],"sphere_id":null,"proposed_sphere_name":null,
             "title":"会议投稿截止","summary":"s","next_step":null,"tags":[],"content_read":true,"completed_step_ids":[],
             "completes_sphere_id":null,"remind_at":"\(past)","remind_text":"r","due_at":"\(due)","preference":null,"answer":null,
             "status":null,"remind_trigger":"at","remind_delay_min":null,"todo_estimate_min":null,"todo_slot":null,"todo_when_hint":null}]}
            """ }
        let runner = LLMRunner(db: db, backend: backend, archiveRoot: nil)
        let job = DeadlineBackfillJob(db: db, runner: runner)
        let payload = try JSON.string(DeadlineBackfillJob.Payload(entryID: old.id))
        let r = try await job.handle(Job(id: 1, kind: DeadlineBackfillJob.kind, priority: 0, payload: payload, attempts: 0))
        #expect(r?.contains("deadline") == true)
        // Read as of the paste time; the reminder that already passed is not written.
        #expect(backend.requests.first?.prompt.contains(String(BeijingTime.iso(pasted).prefix(16))) == true)
        #expect(try await db.writer.read { try String.fetchAll($0, sql: "SELECT kind FROM reminders") } == ["deadline"])
        // Done once: no longer a candidate, a second job makes no call.
        #expect(try await db.writer.read { try DeadlineBackfill.candidates($0, now: Date()) }.isEmpty)
        _ = try await job.handle(Job(id: 2, kind: DeadlineBackfillJob.kind, priority: 0, payload: payload, attempts: 0))
        #expect(backend.requests.count == 1)
    }
}

@Suite struct ProfileFactMigrationTests {
    /// Facts written before v16: from a paste or by hand (no derivation) → stated; from a review → observed.
    @Test func existingFactsAreClassified() throws {
        let q = try DatabaseQueue()
        try Schema.migrator().migrate(q, upTo: "v15_stated_status_retidy")
        try q.write { db in
            try db.execute(sql: "INSERT INTO derivations (id, kind, producer, created_at) VALUES ('t','entry_tidy','ai_quick',0), ('r','profile','daydream',0)")
            try db.execute(sql: """
                INSERT INTO profile_facts (id, statement, confidence, evidence, derivation_id, created_at) VALUES
                ('a','粘贴的规则',0.9,'[]','t',0), ('b','手写的规则',1.0,'[]',NULL,0), ('c','复盘看到的',0.5,'[]','r',0)
                """)
        }
        try Schema.migrator().migrate(q)
        let rows = try q.read { try Row.fetchAll($0, sql: "SELECT id, source FROM profile_facts ORDER BY id") }.map { "\($0["id"] as String)=\($0["source"] as String)" }
        #expect(rows == ["a=stated", "b=stated", "c=observed"])
    }
}
