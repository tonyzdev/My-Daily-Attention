import Foundation
import GRDB
import Testing
@testable import MDACore

/// A reminder or to-do with a time shows on the timeline at that time: clock reminders as markers, condition
/// reminders at their expected time (marked estimated), to-dos with a slot as plan blocks. None is a focus block.
@Suite struct TimelineMarkerTests {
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
    func remind(_ db: AppDatabase, id: String, text: String, trigger: ReminderTrigger, due: String, created: String, block: String? = nil) throws {
        try db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO reminders (id, entry_id, kind, text, due_at, created_at, trigger, block_id) VALUES (?, NULL, 'remind', ?, ?, ?, ?, ?)
                """, arguments: [id, text, bj(due).unix, bj(created).unix, trigger.rawValue, block])
        }
    }
    func snap(_ db: AppDatabase, _ now: String) throws -> TodaySnapshot { try db.writer.read { try TodayReader.snapshot($0, now: bj(now)) } }

    @Test func clockReminderIsAMarkerAtItsTime() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-08 08:00", "2026-12-08 23:00")
        try present(db, "2026-12-09 08:00", "2026-12-09 15:00")
        try remind(db, id: "r", text: "看资料", trigger: .at, due: "2026-12-09 20:00", created: "2026-12-09 14:00")
        let s = try snap(db, "2026-12-09 15:00")
        let m = try #require(s.markers.first)
        #expect(m.at == bj("2026-12-09 20:00") && m.text == "看资料" && !m.estimated && !m.sent)
        #expect(s.plan.isEmpty && s.focus == nil && s.pendingFocus == nil)
        // Sent: still on the timeline, as sent.
        try InboxStore(db).markNotified(["r"], at: bj("2026-12-09 20:00"))
        #expect(try snap(db, "2026-12-09 20:05").markers.first?.sent == true)
    }

    @Test func conditionRemindersAtTheirExpectedTime() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-08 08:00", "2026-12-08 23:00")
        try present(db, "2026-12-09 08:00", "2026-12-09 15:00")
        try db.writer.write { db in
            let d = Derivation(kind: "plan", producer: .user, scopeStart: bj("2026-12-09 15:00").unix, scopeEnd: bj("2026-12-09 16:00").unix)
            try d.insert(db)
            try db.execute(sql: "INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, source, title, is_focus) VALUES ('b1',?,?,?,?,'user','写',0)",
                           arguments: [d.id, "2026-12-09", bj("2026-12-09 15:00").unix, bj("2026-12-09 16:00").unix])
        }
        try remind(db, id: "blk", text: "休息一下", trigger: .afterBlock, due: "2026-12-09 16:00", created: "2026-12-09 14:50", block: "b1")
        // Made last night "睡醒后": the user woke 08:00, has been here since — met at 08:25.
        try remind(db, id: "wake", text: "回邮件", trigger: .afterWake, due: "2026-12-08 22:00", created: "2026-12-08 22:00")
        // 回到电脑前 while the user is here: no basis for a time, not placed.
        try remind(db, id: "ret", text: "拿快递", trigger: .onReturn, due: "2026-12-09 14:00", created: "2026-12-09 14:00")
        let s = try snap(db, "2026-12-09 15:00")
        let byID = Dictionary(uniqueKeysWithValues: s.markers.map { ($0.id, $0) })
        #expect(byID["blk"]?.at == bj("2026-12-09 16:00") && byID["blk"]?.estimated == true)
        #expect(byID["wake"]?.at == bj("2026-12-09 08:25") && byID["wake"]?.estimated == false)
        #expect(byID["ret"] == nil)
        #expect(s.focus == nil)
    }

    /// "20:00 看资料" pasted as a to-do with the user's own time: a block of theirs at 20:00 (not a suggestion, not focus).
    @Test func todoWithTheUsersTimeIsAPlanBlock() async throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-08 08:00", "2026-12-08 23:00")
        try present(db, "2026-12-09 08:00", "2026-12-09 15:00")
        try await db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO llm_calls (id, task_name, prompt_version, tier, backend, model, reasoning_effort, web_search, image_count,
                                       started_at, finished_at, duration_ms, status, input_json, prompt_text)
                VALUES ('c','QuickTidy','t','fast','fake','m','low',0,0,0,0,0,'ok','{}','')
                """)
        }
        let e = Entry(kind: .text, text: "20:00 看资料")
        try await db.writer.write { db in try e.insert(db) }
        var o = QuickTidy.OutItem(entry_id: e.id, sphere_id: nil, proposed_sphere_name: nil, material_type: "task", title: "看资料",
                                  summary: "", next_step: "看资料", tags: [], content_read: true, completed_step_ids: [], completes_sphere_id: nil,
                                  intents: ["todo"])
        o.todo_slot = .init(start: "2026-12-09 20:00", end: "2026-12-09 21:00", reason: "用户说的", by_user: true)
        try await QuickTidyJob.apply(QuickTidy.Output(items: [o]), callID: "c", entries: [e], spheres: [], db: db)
        let s = try snap(db, "2026-12-09 15:00")
        let b = try #require(s.plan.first)
        #expect(b.start == bj("2026-12-09 20:00") && b.source == "user" && !b.suggested && !b.isFocus && b.title == "看资料")
        #expect(s.todos.first?.scheduledStart == bj("2026-12-09 20:00") && s.todos.first?.hintByUser == true)
        #expect(QuickTidy.outputSchema.contains("by_user"))
    }

    /// The --demo seed shows each kind on the timeline.
    @Test func demoHasMarkersAndASuggestion() throws {
        let db = try AppDatabase.inMemory()
        let now = bj("2026-12-09 16:00")
        try DemoFragmentedDay.seed(db, now: now)
        let s = try db.writer.read { try TodayReader.snapshot($0, now: now) }
        #expect(s.markers.contains { $0.text == "看资料" && $0.at == bj("2026-12-09 20:00") && !$0.estimated })
        #expect(s.markers.contains { $0.text == "起来走走" && $0.at == bj("2026-12-09 21:00") && $0.estimated })
        #expect(s.plan.contains { $0.suggested && $0.title == "买回家的火车票" && $0.start == bj("2026-12-09 18:30") })
    }
}
