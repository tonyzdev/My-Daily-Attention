import Foundation
import GRDB
import Testing
@testable import MDACore

/// P3: reminders hang on states/events and wait for a moment the user can take them.
/// Fixture (summarised from the audit): woke 04:21, said at 08:40 "睡醒后提醒我…", stayed until 10:48, slept, back 19:00.
@Suite struct ReminderPolicyTests {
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
    func remind(_ db: AppDatabase, id: String = "r", trigger: ReminderTrigger, due: String, created: String,
                delay: Int? = nil, block: String? = nil) throws {
        try db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO reminders (id, entry_id, kind, text, due_at, created_at, trigger, delay_min, block_id)
                VALUES (?, NULL, 'remind', '提醒', ?, ?, ?, ?, ?)
                """, arguments: [id, bj(due).unix, bj(created).unix, trigger.rawValue, delay, block])
        }
    }
    func decisions(_ db: AppDatabase, _ now: String) throws -> [String: ReminderPolicy.Decision] {
        Dictionary(uniqueKeysWithValues: try db.writer.read { try ReminderPolicy.evaluate($0, now: bj(now)) }.map { ($0.0.id, $0.1) })
    }

    @Test func afterWakeWaitsForTheRealWakeAndSleepInertia() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-08 08:00", "2026-12-08 11:40")
        try present(db, "2026-12-09 04:21", "2026-12-09 10:48")
        try remind(db, trigger: .afterWake, due: "2026-12-09 08:40", created: "2026-12-09 08:40")
        // Still the same morning: not yet (the old clock guess would have fired here).
        #expect(try decisions(db, "2026-12-09 09:30")["r"] == .wait)
        // Asleep: still waiting (no wake yet).
        #expect(try decisions(db, "2026-12-09 15:00")["r"] == .wait)
        try present(db, "2026-12-09 19:00", "2026-12-09 19:40")
        #expect(try decisions(db, "2026-12-09 19:20")["r"] == .wait)              // 20 min up
        #expect(try decisions(db, "2026-12-09 19:26")["r"] == .fire(missed: false)) // 25 min up
        // Setting: 40 min.
        try SettingsStore(db).set(ReminderKeys.afterWakeMinutes, 40)
        #expect(try decisions(db, "2026-12-09 19:26")["r"] == .wait)
    }

    @Test func heldDuringFocusUntilTheBlockEnds() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-09 09:00", "2026-12-09 10:50")
        try db.writer.write { db in
            let d = Derivation(kind: "plan", producer: .user, scopeStart: bj("2026-12-09 10:00").unix, scopeEnd: bj("2026-12-09 10:40").unix)
            try d.insert(db)
            try db.execute(sql: "INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, source, title, is_focus) VALUES ('b1',?,?,?,?,'user','写',1)",
                           arguments: [d.id, "2026-12-09", bj("2026-12-09 10:00").unix, bj("2026-12-09 10:40").unix])
        }
        try remind(db, id: "at", trigger: .at, due: "2026-12-09 10:15", created: "2026-12-09 09:00")
        try remind(db, id: "blk", trigger: .afterBlock, due: "2026-12-09 10:05", created: "2026-12-09 10:05", delay: 5, block: "b1")
        var d = try decisions(db, "2026-12-09 10:20")
        #expect(d["at"] == .hold("focus"))
        #expect(d["blk"] == .wait)
        d = try decisions(db, "2026-12-09 10:41")
        #expect(d["at"] == .fire(missed: true))
        #expect(d["blk"] == .wait)                    // block end + 5 min
        #expect(try decisions(db, "2026-12-09 10:46")["blk"] == .fire(missed: false))
    }

    @Test func awayHoldsThenSendsAsMissedOnReturn() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-09 09:00", "2026-12-09 10:00")
        try remind(db, id: "at", trigger: .at, due: "2026-12-09 10:30", created: "2026-12-09 09:00")
        try remind(db, id: "ret", trigger: .onReturn, due: "2026-12-09 09:30", created: "2026-12-09 09:30")
        var d = try decisions(db, "2026-12-09 10:40")
        #expect(d["at"] == .hold("away"))
        #expect(d["ret"] == .wait)
        try present(db, "2026-12-09 11:30", "2026-12-09 11:32")
        d = try decisions(db, "2026-12-09 11:31")
        #expect(d["at"] == .fire(missed: true))
        #expect(d["ret"] == .fire(missed: false))
        // The store records why it was held, and keeps it however long the user is away (nothing dropped silently).
        let store = InboxStore(db)
        #expect(try store.dueReminders(now: bj("2026-12-09 10:40")).isEmpty)
        let held = try db.writer.read { try String.fetchOne($0, sql: "SELECT held_reason FROM reminders WHERE id = 'at'") }
        #expect(held == "away")
        #expect(try store.dueReminders(now: bj("2026-12-11 11:31")).isEmpty)   // two days away: still held
        let left = try db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM reminders WHERE notified_at IS NULL") }
        #expect(left == 2)
        // Back after two days: it goes out (missed), and stays due until it is marked seen.
        try present(db, "2026-12-11 12:00", "2026-12-11 12:05")
        #expect(try store.dueReminders(now: bj("2026-12-11 12:04")).map(\.id).contains("at"))
        #expect(try store.dueReminders(now: bj("2026-12-11 12:05")).first { $0.id == "at" }?.missed == true)
    }

    /// "这段做完提醒我" with no plan at all: it waits for a block instead of going out right away.
    @Test func afterBlockWithoutAPlanWaits() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-09 09:00", "2026-12-09 11:00")
        try remind(db, id: "blk", trigger: .afterBlock, due: "2026-12-09 09:10", created: "2026-12-09 09:10")
        #expect(try decisions(db, "2026-12-09 09:11")["blk"] == .wait)
        #expect(try decisions(db, "2026-12-09 10:30")["blk"] == .wait)
        // A block appears (re-plan): it goes out when that block ends.
        try db.writer.write { db in
            let d = Derivation(kind: "plan", producer: .user, scopeStart: bj("2026-12-09 10:00").unix, scopeEnd: bj("2026-12-09 10:45").unix)
            try d.insert(db)
            try db.execute(sql: "INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, source, title, is_focus) VALUES ('b2',?,?,?,?,'user','写',0)",
                           arguments: [d.id, "2026-12-09", bj("2026-12-09 10:00").unix, bj("2026-12-09 10:45").unix])
        }
        #expect(try decisions(db, "2026-12-09 10:40")["blk"] == .wait)
        #expect(try decisions(db, "2026-12-09 10:46")["blk"] == .fire(missed: false))
    }

    /// Rows from before v13 are clock reminders and behave as before.
    @Test func oldRowsAreClockReminders() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-09 09:00", "2026-12-09 10:00")
        try db.writer.write { db in
            try db.execute(sql: "INSERT INTO reminders (id, entry_id, kind, text, due_at, created_at) VALUES ('o', NULL, 'remind', 'x', ?, ?)",
                           arguments: [bj("2026-12-09 09:50").unix, bj("2026-12-09 09:00").unix])
        }
        #expect(try db.writer.read { try String.fetchOne($0, sql: "SELECT trigger FROM reminders") } == "at")
        #expect(try decisions(db, "2026-12-09 09:40")["o"] == .wait)
        #expect(try decisions(db, "2026-12-09 09:51")["o"] == .fire(missed: false))
    }

    @Test func tidyWritesTheTrigger() async throws {
        let db = try AppDatabase.inMemory()
        try await db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO llm_calls (id, task_name, prompt_version, tier, backend, model, reasoning_effort, web_search, image_count,
                                       started_at, finished_at, duration_ms, status, input_json, prompt_text)
                VALUES ('c','QuickTidy','t','fast','fake','m','low',0,0,0,0,0,'ok','{}','')
                """)
        }
        let e = Entry(kind: .text, text: "睡醒后提醒我回邮件")
        try await db.writer.write { db in try e.insert(db) }
        var o = QuickTidy.OutItem(entry_id: e.id, sphere_id: nil, proposed_sphere_name: nil, material_type: "other", title: "回邮件",
                                  summary: "", next_step: nil, tags: [], content_read: true, completed_step_ids: [], completes_sphere_id: nil,
                                  intents: ["remind"])
        o.remind_trigger = "after_wake"; o.remind_text = "回邮件"
        try await QuickTidyJob.apply(QuickTidy.Output(items: [o]), callID: "c", entries: [e], spheres: [], db: db)
        let r = try await db.writer.read { try String.fetchAll($0, sql: "SELECT trigger || '|' || text FROM reminders") }
        #expect(r == ["after_wake|回邮件"])
        #expect(QuickTidy.outputSchema.contains("after_wake"))
    }
}
