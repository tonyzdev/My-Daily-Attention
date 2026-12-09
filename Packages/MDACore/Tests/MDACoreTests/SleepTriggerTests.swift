import Foundation
import GRDB
import Testing
@testable import MDACore

/// P6: the review runs when the user goes to sleep (waking mode), not at a clock time.
@Suite struct SleepTriggerTests {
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
    func fire(_ db: AppDatabase, _ now: String) throws -> DayPeriod? {
        try db.writer.read { try Daydream.shouldFirePeriod($0, now: bj(now), settings: DaydreamSettings()) }
    }
    func ran(_ db: AppDatabase, _ p: DayPeriod, until: String) throws {
        try db.writer.write { db in
            try db.execute(sql: "INSERT INTO daydream_runs (id, day, trigger, scope_start, scope_end, started_at, status) VALUES (?,?,'auto',?,?,?,'done')",
                           arguments: [IDs.new(), p.day, p.start.unix, bj(until).unix, bj(until).unix])
        }
    }

    @Test func awayAfterALongDayIsBedtime() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-08 08:00", "2026-12-08 23:00")
        #expect(try fire(db, "2026-12-08 23:30") == nil)                     // away 30 min
        #expect(try fire(db, "2026-12-08 22:00") == nil)                     // still here (no clock rule)
        let p = try #require(try fire(db, "2026-12-09 00:31"))               // away 91 min after 15 h awake
        #expect(p.day == "2026-12-08")
        try ran(db, p, until: "2026-12-09 00:31")
        #expect(try fire(db, "2026-12-09 00:40") == nil)
        // Back after 2 h (same period): the first run was mid-way; the next bedtime runs again over the rest.
        try present(db, "2026-12-09 01:00", "2026-12-09 02:00")
        #expect(try fire(db, "2026-12-09 02:30") == nil)
        #expect(try fire(db, "2026-12-09 03:31")?.day == "2026-12-08")
        // The App wasn't running then: right after the next wake, the period before is reviewed (catch-up).
        try present(db, "2026-12-09 10:00", "2026-12-09 10:30")
        #expect(try fire(db, "2026-12-09 10:30")?.day == "2026-12-08")
    }

    /// Woke 04:21, said at 10:30 they were going to sleep, left 10:48: 6.5 h awake isn't a night by the detector,
    /// but saying so plus 45 min away is.
    @Test func saidSleepAndLeft() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-09 04:21", "2026-12-09 10:48")
        #expect(try fire(db, "2026-12-09 11:34") == nil)                     // 46 min away, nothing said
        try db.writer.write { db in
            try db.execute(sql: "INSERT INTO stated_status (id, kind, text, said_at, expires_at) VALUES ('s','sleep','去睡了',?,?)",
                           arguments: [bj("2026-12-09 10:30").unix, bj("2026-12-10 00:30").unix])
        }
        #expect(try fire(db, "2026-12-09 11:20") == nil)                     // 32 min away
        #expect(try fire(db, "2026-12-09 11:34")?.day == "2026-12-09")
        // 6.5 h awake and 90 min away: bedtime even without saying so.
        let quiet = try AppDatabase.inMemory()
        try present(quiet, "2026-12-09 04:21", "2026-12-09 10:48")
        #expect(try fire(quiet, "2026-12-09 12:19")?.day == "2026-12-09")
    }

    /// A failed run doesn't restart on every tick: at most 2 failed automatic runs per sleep, then it waits for the
    /// next one (the user back and away again).
    @Test func failedRunsBackOff() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-08 08:00", "2026-12-08 23:00")
        func failed(_ p: DayPeriod, at t: String) throws {
            try db.writer.write { db in
                try db.execute(sql: "INSERT INTO daydream_runs (id, day, trigger, scope_start, scope_end, started_at, status) VALUES (?,?,'auto',?,?,?,'failed')",
                               arguments: [IDs.new(), p.day, p.start.unix, bj(t).unix, bj(t).unix])
            }
        }
        let p = try #require(try fire(db, "2026-12-09 00:31"))
        try failed(p, at: "2026-12-09 00:31")
        #expect(try fire(db, "2026-12-09 00:32")?.day == "2026-12-08")        // one retry
        try failed(p, at: "2026-12-09 00:32")
        #expect(try fire(db, "2026-12-09 00:33") == nil)
        #expect(try fire(db, "2026-12-09 03:00") == nil)
        // Back for a while, then away again: the next sleep tries again.
        try present(db, "2026-12-09 03:30", "2026-12-09 04:30")
        #expect(try fire(db, "2026-12-09 06:01")?.day == "2026-12-08")
    }

    /// "Going to sleep" said before the last sleep is over: a lunch break the next day is not bedtime.
    @Test func staleSaidSleepDoesNotTrigger() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-08 08:00", "2026-12-09 01:10")
        try db.writer.write { db in
            try db.execute(sql: "INSERT INTO stated_status (id, kind, text, said_at, expires_at) VALUES ('s','sleep','去睡了',?,?)",
                           arguments: [bj("2026-12-09 01:00").unix, bj("2026-12-09 15:00").unix])
        }
        try present(db, "2026-12-09 09:00", "2026-12-09 12:00")
        // The night before was reviewed.
        let prev = try db.writer.read { try TodayReader.period($0, for: bj("2026-12-08 20:00"), now: bj("2026-12-09 12:46")) }
        #expect(prev.end == bj("2026-12-09 09:00"))
        try ran(db, prev, until: "2026-12-09 09:00")
        #expect(try fire(db, "2026-12-09 12:46") == nil)                     // lunch, 46 min away
    }

    @Test func reportShowsAfterWaking() {
        let wrote = bj("2026-12-09 00:40")
        let night = DayPeriod(day: "2026-12-08", start: bj("2026-12-08 08:00"), end: nil)
        let morning = DayPeriod(day: "2026-12-09", start: bj("2026-12-09 10:00"), end: nil)
        #expect(!Daydream.shouldShow(createdAt: wrote, shownAt: nil, period: night, reportDay: "2026-12-08", now: bj("2026-12-09 01:00")))
        #expect(Daydream.shouldShow(createdAt: wrote, shownAt: nil, period: morning, reportDay: "2026-12-08", now: bj("2026-12-09 10:05")))
        #expect(!Daydream.shouldShow(createdAt: wrote, shownAt: Date(), period: morning, reportDay: "2026-12-08", now: bj("2026-12-09 10:05")))
        // Written after waking (catch-up of the night before): shown too.
        #expect(Daydream.shouldShow(createdAt: bj("2026-12-09 10:25"), shownAt: nil, period: morning, reportDay: "2026-12-08", now: bj("2026-12-09 10:30")))
        // A mid-way review of the period still going on: not yet.
        #expect(!Daydream.shouldShow(createdAt: bj("2026-12-09 10:25"), shownAt: nil, period: morning, reportDay: "2026-12-09", now: bj("2026-12-09 10:30")))
    }
}
