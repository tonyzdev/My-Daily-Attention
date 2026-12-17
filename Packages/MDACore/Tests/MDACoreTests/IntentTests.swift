import Foundation
import GRDB
import Testing
@testable import MDACore

@Suite struct IntentTests {
    func item(_ e: Entry, intents: [String], sphere: String? = nil, next: String? = nil, remind: String? = nil, due: String? = nil,
              pref: String? = nil) -> QuickTidy.OutItem {
        .init(entry_id: e.id, sphere_id: sphere, proposed_sphere_name: nil, material_type: "other", title: e.text ?? "",
              summary: "", next_step: next, tags: [], content_read: true, completed_step_ids: [], completes_sphere_id: nil,
              intents: intents, remind_at: remind, remind_text: remind == nil ? nil : "回邮件", due_at: due, preference: pref)
    }

    @Test func intentsRouteToInboxRemindersProfile() async throws {
        let db = try AppDatabase.inMemory()
        let agentic = Sphere(name: "Agent 研究", status: .active, slot: 0)
        let now = Date()
        let soon = BeijingTime.iso(now.addingTimeInterval(3600)).prefix(16)   // "yyyy-MM-dd HH:mm"
        let note = Entry(kind: .text, text: "编程提示词示例"), todo = Entry(kind: .text, text: "明天 3 点前回完邮件")
        let pref = Entry(kind: .text, text: "晚上 10 点后别给我排工作"), q = Entry(kind: .text, text: "这周 Kaggle 花了多少时间")
        let log = Entry(kind: .text, text: "在调 agent 的提示词")
        try await db.writer.write { db in
            try agentic.insert(db)
            for e in [note, todo, pref, q, log] { try e.insert(db) }
            try db.execute(sql: """
                INSERT INTO llm_calls (id, task_name, prompt_version, tier, backend, model, reasoning_effort, web_search, image_count,
                                       started_at, finished_at, duration_ms, status, input_json, prompt_text)
                VALUES ('c','QuickTidy','t','fast','fake','m','low',0,0,0,0,0,'ok','{}','')
                """)
        }
        let out = QuickTidy.Output(items: [
            item(note, intents: ["note"]),
            item(todo, intents: ["todo", "deadline", "remind"], next: "回完邮件", remind: String(soon), due: "2099-01-01 15:00"),
            item(pref, intents: ["preference"], pref: "晚上 22:00 后不排工作"),
            item(q, intents: ["inquiry"], next: "误建任务", remind: String(soon)),
            item(log, intents: ["log"], sphere: agentic.id),
        ])
        try await QuickTidyJob.apply(out, callID: "c", entries: [note, todo, pref, q, log], spheres: [agentic], db: db)

        let snap = try await db.writer.read { try TodayReader.snapshot($0, now: now) }
        // Only things to keep that have no line wait in the inbox; a to-do is on the to-do list with or without a line.
        #expect(Set(snap.inbox.map(\.id)) == [note.id, q.id])
        #expect(snap.todos.map(\.text) == ["回完邮件"] && snap.todos[0].sphereId == nil)
        #expect(snap.upcoming.map(\.kind).sorted() == ["deadline", "remind"])
        #expect(try await db.writer.read { try String.fetchAll($0, sql: "SELECT statement FROM profile_facts") } == ["晚上 22:00 后不排工作"])
        #expect(try await db.writer.read { try String.fetchOne($0, sql: "SELECT answer FROM entry_tidies WHERE entry_id = ?", arguments: [q.id]) } == nil)
        #expect(try InboxStore(db).pendingReminders().map(\.text) == ["回邮件"])

        // A re-tidy of the same entry doesn't duplicate the reminder.
        try await QuickTidyJob.apply(QuickTidy.Output(items: [out.items[1]]), callID: "c", entries: [todo], spheres: [agentic], db: db)
        #expect(try InboxStore(db).pendingReminders().count == 1)

        // Filing to a line moves its todo and reminder along; it leaves the inbox.
        try InboxStore(db).file(todo.id, to: agentic.id)
        try InboxStore(db).file(note.id, to: nil)
        let after = try await db.writer.read { try TodayReader.snapshot($0, now: now) }
        #expect(after.inbox.map(\.id) == [q.id])
        #expect(try await db.writer.read { try String.fetchOne($0, sql: """
            SELECT t.sphere_id FROM entry_tidies t JOIN derivations d ON d.id = t.derivation_id WHERE t.entry_id = ? ORDER BY d.created_at DESC LIMIT 1
            """, arguments: [todo.id]) } == agentic.id)
        #expect(try await db.writer.read { try String.fetchOne($0, sql: "SELECT sphere_id FROM next_steps WHERE source_entry_id = ?", arguments: [todo.id]) } == agentic.id)

        // Fired reminders stop being pending.
        let p = try InboxStore(db).pendingReminders()
        try InboxStore(db).markNotified(p.map(\.id), at: now)
        #expect(try InboxStore(db).pendingReminders().isEmpty)
    }

    @Test func parsesBeijingTimes() {
        let d = QuickTidyJob.parseTime("2026-12-08 15:00")
        #expect(d.map { BeijingTime.iso($0) } == "2026-12-08 15:00 (Tue)")
        #expect(QuickTidyJob.parseTime("2026-12-08").map { BeijingTime.iso($0) } == "2026-12-08 23:59 (Tue)")
        #expect(QuickTidyJob.parseTime("明天") == nil)
    }
}

extension IntentTests {
    @Test func captureSchemaHasNoGeneralAnswerChannel() throws {
        let schema = QuickTidy.outputSchema
        #expect(!schema.contains("\"question\""))
        #expect(!schema.contains("\"answer\""))
        #expect(QuickTidy.Intent.inquiry.keeps && QuickTidy.Intent.draft.keeps)
        #expect(QuickTidy.Intent.allCases.allSatisfy { schema.contains("\"\($0.rawValue)\"") })
        let input = QuickTidy.Input(now: "2026-12-17", items: [], spheres: [], profile: [], imagePaths: [])
        #expect(!QuickTidy().prompt(for: input).contains("最近几天每条线的记录时长"))
    }

    @Test func passiveCapturesIgnoreActionFieldsAndKeepOriginalText() async throws {
        let db = try AppDatabase.inMemory()
        let entry = Entry(kind: .text, text: "不同练习间隔会影响保持率吗？", source: "typed")
        try await db.writer.write { d in
            try entry.insert(d)
            try d.execute(sql: "INSERT INTO next_steps(id,text,created_at) VALUES('previous','核对数据',?)", arguments: [entry.createdAt])
            try d.execute(sql: """
                INSERT INTO llm_calls(id,task_name,prompt_version,tier,backend,model,reasoning_effort,web_search,image_count,started_at,finished_at,duration_ms,status,input_json,prompt_text)
                VALUES ('test','QuickTidy','t','fast','fake','m','low',0,0,0,0,0,'ok','{}','')
                """)
        }
        var response = item(entry, intents: ["inquiry"], next: "未经授权的任务", remind: "2099-05-01 09:00")
        response.summary = "推测的结论"
        response.proposed_sphere_name = "擅自立项"
        response.completed_step_ids = ["previous"]
        response.conditional_timing = true
        let output = QuickTidy.Output(items: [response])
        try await QuickTidyJob.apply(output, callID: "test", entries: [entry], spheres: [], db: db, openIDs: ["previous"])
        try await db.writer.read { d in
            let snap = try TodayReader.snapshot(d, now: Date())
            #expect(snap.recent.first?.originalText == entry.text)
            #expect(snap.recent.first?.materialType == "idea")
            #expect(snap.inbox.map(\.id) == [entry.id])
            #expect(snap.todos.map(\.id) == ["previous"])
            #expect(snap.proposed.isEmpty && snap.upcoming.isEmpty)
            #expect(try String.fetchOne(d, sql: "SELECT summary FROM entry_tidies WHERE answer IS NULL AND next_step IS NULL") == entry.text)
        }
    }
}
