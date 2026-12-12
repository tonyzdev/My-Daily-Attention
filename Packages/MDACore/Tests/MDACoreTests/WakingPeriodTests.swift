import Foundation
import GRDB
import Testing
@testable import MDACore

/// "A day" = one waking period. Fixtures follow the shapes seen in the real record (summarised, no content).
@Suite struct WakingPeriodTests {
    /// Presence from a to b, written as one-minute flush chunks like the recorder does.
    func present(_ db: AppDatabase, _ a: String, _ b: String) throws {
        var t = bj(a)
        let e = bj(b)
        while t < e {
            let n = min(t.addingTimeInterval(60), e)
            try db.writer.write { db in
                try SegmentDraft(start: t, end: n, bundleID: "b.X", appName: "X", windowTitle: "w", url: nil, tabTitle: nil,
                                 event: "continue", idleSeconds: nil, extra: [:]).insert(db)
            }
            t = n
        }
    }
    func away(_ db: AppDatabase, _ a: String, _ b: String, _ event: String = "idle") throws {
        try addSegment(db, a, b, event: event)
    }
    func periods(_ db: AppDatabase, now: String) throws -> [DayPeriod] {
        try db.writer.read { try WakingPeriods.all($0, now: bj(now).unix) }
    }
    func hm(_ d: Date?) -> String {
        guard let d else { return "nil" }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = DayKey.timeZone; f.dateFormat = "MM-dd HH:mm"
        return f.string(from: d)
    }

    @Test func afternoonGapStaysInTheDay() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-07 04:00", "2026-12-07 13:00")
        try away(db, "2026-12-07 13:00", "2026-12-07 15:00")             // 4.6 h gap: idle, then no record
        try present(db, "2026-12-07 17:36", "2026-12-07 23:30")
        try away(db, "2026-12-07 23:30", "2026-12-08 01:00", "locked")    // night: locked, then no record
        try present(db, "2026-12-08 08:00", "2026-12-08 09:00")
        let ps = try periods(db, now: "2026-12-08 09:00")
        #expect(ps.count == 2)
        #expect(hm(ps[0].start) == "12-07 04:00")
        #expect(hm(ps[0].sleepStart) == "12-07 23:30")
        #expect(hm(ps[0].end) == "12-08 08:00")
        #expect(ps[0].day == "2026-12-07")
        #expect(hm(ps[1].start) == "12-08 08:00" && ps[1].end == nil && ps[1].day == "2026-12-08")
    }

    /// A long absence beats an earlier short one that it is too close to (most sleep wins).
    @Test func longAbsenceIsTheBoundaryNotTheMorningNap() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-07 12:00", "2026-12-08 07:00")
        try away(db, "2026-12-08 07:00", "2026-12-08 10:00")              // 3 h
        try present(db, "2026-12-08 10:00", "2026-12-08 11:40")
        try present(db, "2026-12-09 04:21", "2026-12-09 10:48")           // 16.7 h without any record before this
        let ps = try periods(db, now: "2026-12-09 10:48")
        #expect(ps.count == 2)
        #expect(hm(ps[0].sleepStart) == "12-08 11:40")
        #expect(hm(ps[0].end) == "12-09 04:21")
        #expect(ps[1].day == "2026-12-09")
    }

    @Test func nightOwlAcrossMidnightIsOnePeriod() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-07 14:00", "2026-12-08 04:00")
        try present(db, "2026-12-08 13:00", "2026-12-09 03:30")
        try present(db, "2026-12-09 12:30", "2026-12-09 13:00")
        let ps = try periods(db, now: "2026-12-09 13:00")
        #expect(ps.map { hm($0.start) } == ["12-07 14:00", "12-08 13:00", "12-09 12:30"])
        #expect(ps.map(\.day) == ["2026-12-07", "2026-12-08", "2026-12-09"])
        // 00:00–04:00 belongs to the previous evening's period.
        let p = try db.writer.read { try WakingPeriods.period($0, for: bj("2026-12-08 02:00")) }
        #expect(hm(p.start) == "12-07 14:00")
    }

    @Test func asleepNowAndNextWake() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-08 08:00", "2026-12-08 23:00")
        let ps = try periods(db, now: "2026-12-09 03:00")              // 4 h without activity, still going
        #expect(ps.count == 1)
        #expect(hm(ps[0].sleepStart) == "12-08 23:00" && ps[0].end == nil)
        // Not enough yet: 2 h in, still awake.
        #expect(try periods(db, now: "2026-12-09 01:00")[0].sleepStart == nil)
    }

    @Test func noSleepFor30HoursIsCutAtTheLongestAbsence() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-07 08:00", "2026-12-07 20:00")
        try present(db, "2026-12-07 21:00", "2026-12-08 05:00")          // 1 h gap
        try present(db, "2026-12-08 07:00", "2026-12-08 16:00")          // 2 h gap (longest)
        let ps = try periods(db, now: "2026-12-08 16:00")
        #expect(ps.count == 2)
        #expect(ps[0].fallback)
        #expect(hm(ps[0].end) == "12-08 07:00")
    }

    @Test func atComputerTimeIsConserved() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-07 04:00", "2026-12-07 13:00")
        try present(db, "2026-12-07 17:36", "2026-12-07 23:30")
        try present(db, "2026-12-08 08:00", "2026-12-08 11:40")
        try present(db, "2026-12-09 04:21", "2026-12-09 10:48")
        let ps = try periods(db, now: "2026-12-09 10:48")
        let total = try db.writer.read { try WakingPeriods.presence($0, from: 0) }.reduce(0) { $0 + $1.1 - $1.0 }
        let sum = try ps.reduce(0.0) { acc, p in
            try acc + db.writer.read { try WakingPeriods.presence($0, from: p.start.unix) }
                .reduce(0) { $0 + max(0, min($1.1, p.upper.unix) - max($1.0, p.start.unix)) }
        }
        #expect(abs(sum - total) < 1)
        // Both absences are nights: they start 23:30 and 11:40, 12 h 10 min apart (sleep onset to sleep onset).
        #expect(ps.count == 3)
    }

    /// Night 23:30→08:00, then no record from 11:40 to 04:21 the next day: both are boundaries (onsets ≥ 12 h apart),
    /// though the user was up only 3 h 40 min in between.
    @Test func sleepsAreSpacedOnsetToOnset() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-07 10:00", "2026-12-07 23:30")
        try present(db, "2026-12-08 08:00", "2026-12-08 11:40")
        try present(db, "2026-12-09 04:21", "2026-12-09 05:00")
        let ps = try periods(db, now: "2026-12-09 05:00")
        #expect(ps.map { hm($0.sleepStart) } == ["12-07 23:30", "12-08 11:40", "nil"])
        #expect(ps.map { hm($0.start) } == ["12-07 10:00", "12-08 08:00", "12-09 04:21"])
        #expect(!ps.contains { $0.fallback })
    }

    /// A short day (up 08:00, asleep 19:30 after a night that began at midnight) ends at its real sleep, not at the
    /// 30 h fallback — computed live and again after the boundary before it is frozen.
    @Test func shortDayIsCutAtTheRealSleep() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-07 10:00", "2026-12-08 00:00")
        try present(db, "2026-12-08 08:00", "2026-12-08 19:30")
        try present(db, "2026-12-09 06:00", "2026-12-09 07:00")
        let ps = try periods(db, now: "2026-12-09 07:00")
        #expect(ps.map { hm($0.start) } == ["12-07 10:00", "12-08 08:00", "12-09 06:00"])
        #expect(hm(ps[1].sleepStart) == "12-08 19:30" && !ps[1].fallback)
        // Freeze 12-07 (its next period has run > 12 h by 12-08 20:30), then compute from that known wake.
        #expect(try db.writer.write { try WakingPeriods.refresh($0, now: bj("2026-12-08 20:30")) } == 1)
        let again = try periods(db, now: "2026-12-09 07:00")
        #expect(again.map { hm($0.start) } == ["12-07 10:00", "12-08 08:00", "12-09 06:00"])
        #expect(hm(again[1].sleepStart) == "12-08 19:30" && !again[1].fallback)
    }

    @Test func refreshFreezesAndIsIdempotent() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-07 08:00", "2026-12-07 23:00")
        try present(db, "2026-12-08 07:00", "2026-12-08 20:00")
        // 12-08 period has run 13 h: the 12-07 period is frozen.
        #expect(try db.writer.write { try WakingPeriods.refresh($0, now: bj("2026-12-08 20:00")) } == 1)
        #expect(try db.writer.write { try WakingPeriods.refresh($0, now: bj("2026-12-08 20:00")) } == 0)
        let n = try db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM derivations WHERE kind = 'waking_periods'") }
        #expect(n == 1)
        let fr = try db.writer.read { try WakingPeriods.frozen($0) }
        #expect(fr.count == 1 && hm(fr[0].end) == "12-08 07:00")
        // Same result whether read from storage or computed.
        #expect(try periods(db, now: "2026-12-08 20:00").map(\.start) == [bj("2026-12-07 08:00"), bj("2026-12-08 07:00")])
    }

    @Test func calendarModeIsTheRollback() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-07 14:00", "2026-12-08 04:00")
        try SettingsStore(db).set(DayKeys.boundary, DayBoundaryMode.calendar)
        let p = try db.writer.read { try WakingPeriods.period($0, for: bj("2026-12-08 02:00")) }
        #expect(p.isCalendar && hm(p.start) == "12-08 00:00" && p.day == "2026-12-08")
    }

    /// The real record starts mid-day, then a 4.6 h afternoon gap: not a night, the first record counts as a wake.
    @Test func firstRecordCountsAsAWake() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-07 10:10", "2026-12-07 13:42")
        try present(db, "2026-12-07 18:18", "2026-12-08 11:40")
        try present(db, "2026-12-09 04:21", "2026-12-09 05:00")
        let ps = try periods(db, now: "2026-12-09 05:00")
        #expect(ps.map { hm($0.start) } == ["12-07 10:10", "12-09 04:21"])
    }

    @Test func minSleepSetting() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-08 08:00", "2026-12-08 21:00")
        try present(db, "2026-12-08 23:00", "2026-12-08 23:30")
        #expect(try periods(db, now: "2026-12-08 23:30").count == 1)
        try SettingsStore(db).set(DayKeys.minSleepMinutes, 90)
        #expect(try periods(db, now: "2026-12-08 23:30").count == 2)
    }

    @Test func snapshotUsesThePeriod() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-07 14:00", "2026-12-08 04:00")
        try present(db, "2026-12-08 13:00", "2026-12-08 14:00")
        let s = try db.writer.read { try TodayReader.snapshot($0, now: bj("2026-12-08 03:00")) }
        #expect(hm(s.dayStart) == "12-07 14:00" && s.day == "2026-12-07")
        #expect(abs(s.stats.atComputerSeconds - 13 * 3600) < 120)
        let t = try db.writer.read { try TodayReader.snapshot($0, now: bj("2026-12-08 14:00")) }
        #expect(hm(t.dayStart) == "12-08 13:00")
    }

    /// A re-plan from now replaces only the rest of the day; what was planned earlier stays for "计划 vs 实际".
    @Test func replanFromNowKeepsThePastPlan() throws {
        typealias R = TodayReader
        let h = { (x: Double) in 1_000_000 + x * 3600 }
        let morning = R.PlanDeriv(id: "m", producer: "daydream", createdAt: 1, scopeStart: h(0), scopeEnd: h(24))
        let replan = R.PlanDeriv(id: "r", producer: "ai_quick", createdAt: 2, scopeStart: h(13), scopeEnd: h(24))
        let user = R.PlanDeriv(id: "u", producer: "user", createdAt: 0, scopeStart: h(16), scopeEnd: h(17))
        let blocks = [R.PlanRow(id: "a", derivationId: "m", start: h(9), end: h(11)),
                      R.PlanRow(id: "b", derivationId: "m", start: h(12), end: h(14)),     // runs across the re-plan's start
                      R.PlanRow(id: "c", derivationId: "m", start: h(15), end: h(16)),
                      R.PlanRow(id: "d", derivationId: "r", start: h(14), end: h(15)),
                      R.PlanRow(id: "e", derivationId: "r", start: h(15.5), end: h(16.5)), // overlaps the user's block
                      R.PlanRow(id: "f", derivationId: "u", start: h(16), end: h(17))]
        let out = R.resolvePlan([morning, replan, user], blocks)
        #expect(out.map(\.id) == ["a", "b", "d", "f"])
        #expect(out[1].end == h(13))
    }

    @Test func snapshotPlanSpansThePeriod() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-07 14:00", "2026-12-08 03:00")
        try db.writer.write { db in
            let d = Derivation(kind: "plan", producer: .daydream, scopeStart: bj("2026-12-07 00:00").unix, scopeEnd: bj("2026-12-08 00:00").unix)
            try d.insert(db)
            let e = Derivation(kind: "plan", producer: .daydream, scopeStart: bj("2026-12-08 00:00").unix, scopeEnd: bj("2026-12-09 00:00").unix)
            try e.insert(db)
            for (did, day, a, b) in [(d.id, "2026-12-07", "2026-12-07 22:00", "2026-12-07 23:00"), (e.id, "2026-12-08", "2026-12-08 01:00", "2026-12-08 02:00")] {
                try db.execute(sql: "INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, source, title) VALUES (?,?,?,?,?,'daydream','x')",
                               arguments: [IDs.new(), did, day, bj(a).unix, bj(b).unix])
            }
        }
        // Both blocks are in the 12-07 waking period, though the second one was filed under the next date.
        let s = try db.writer.read { try TodayReader.snapshot($0, now: bj("2026-12-08 02:30")) }
        #expect(s.plan.count == 2)
    }

    /// While the period goes on, its plan stops at the expected sleep (not 36 h out): tomorrow's plan isn't today's,
    /// and the axis isn't stretched by it.
    @Test func openPeriodPlanStopsAtTheExpectedSleep() throws {
        let db = try AppDatabase.inMemory()
        for d in ["2026-12-05", "2026-12-06", "2026-12-07", "2026-12-08"] { try present(db, "\(d) 08:00", "\(d) 23:59") }
        try present(db, "2026-12-09 08:00", "2026-12-09 10:00")
        try db.writer.write { db in
            let d = Derivation(kind: "plan", producer: .daydream, scopeStart: bj("2026-12-09 08:00").unix, scopeEnd: bj("2026-12-10 23:59").unix)
            try d.insert(db)
            for (a, b) in [("2026-12-09 22:00", "2026-12-09 23:00"), ("2026-12-10 10:00", "2026-12-10 11:00")] {
                try db.execute(sql: "INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, source, title) VALUES (?,?,'x',?,?,'daydream','x')",
                               arguments: [IDs.new(), d.id, bj(a).unix, bj(b).unix])
            }
        }
        let s = try db.writer.read { try TodayReader.snapshot($0, now: bj("2026-12-09 10:00")) }
        #expect(s.plan.map { hm($0.start) } == ["12-09 22:00"])
        // Up past the expected sleep: read to now.
        try present(db, "2026-12-09 10:00", "2026-12-10 10:30")
        let late = try db.writer.read { try TodayReader.snapshot($0, now: bj("2026-12-10 10:30"), period: try TodayReader.period($0, for: bj("2026-12-09 09:00"), now: bj("2026-12-10 10:30"))) }
        #expect(late.plan.count == 2)
    }

    @Test func recomputeIsAppendOnlyBackedUpAndIdempotent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mda-recompute-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase.onDisk(at: dir.appendingPathComponent("a.sqlite"))
        try present(db, "2026-12-07 14:00", "2026-12-08 04:00")
        try present(db, "2026-12-08 13:00", "2026-12-09 02:00")
        try present(db, "2026-12-09 12:00", "2026-12-09 13:00")
        // An old calendar-day stat (as daydream wrote it) must survive untouched.
        try db.writer.write { db in
            let d = Derivation(kind: "daily_stats", producer: .daydream, promptVersion: "daily_stats.v1"); try d.insert(db)
            try db.execute(sql: "INSERT INTO daily_stats (id, derivation_id, day, sphere_id, metric, value) VALUES ('old', ?, '2026-12-07', NULL, 'at_computer_seconds', 36000)", arguments: [d.id])
        }
        let now = bj("2026-12-09 13:00")
        func counts() throws -> [Int] {
            try db.writer.read { db in try ["derivations", "daily_stats", "waking_periods"].map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)")! } }
        }
        let before = try counts()
        let r = try db.writer.read { try DayRecompute.compare($0, now: now) }
        #expect(try counts() == before, "dry run writes nothing")
        #expect(r.periods.count == 3)
        #expect(r.totalPeriodMin == r.totalCalendarMin)
        #expect(r.totalPeriodMin == 14 * 60 + 13 * 60 + 60)
        #expect(r.periods[0].calendarDays == ["2026-12-07", "2026-12-08"])
        // Only the part of each calendar day inside the period: 12-07 14:00–24:00 (10 h), 12-08 00:00–04:00 (4 h).
        #expect(r.periods[0].overlaps.map { "\($0.day) \(BeijingTime.hm($0.from))-\(BeijingTime.hm($0.to)) \($0.atComputerMin)" }
                == ["2026-12-07 14:00-00:00 600", "2026-12-08 00:00-04:00 240"])
        #expect(DayRecompute.render(r).contains("12-08 00:00–04:00 4.0h"))
        #expect(r.toWrite == 1)   // only the 12-07 period is frozen by 12-09 13:00 (12-08's next period has run 1 h)
        #expect(DayRecompute.render(r).contains("| 2026-12-07 |"))

        let a = try DayRecompute.apply(db, now: now, backup: dir.appendingPathComponent("backup.sqlite"))
        #expect(a.written == 1)
        #expect(FileManager.default.fileExists(atPath: a.backup.path))
        let old = try db.writer.read { try Double.fetchOne($0, sql: "SELECT value FROM daily_stats WHERE id = 'old'") }
        #expect(old == 36000)
        let v2 = try db.writer.read { try Double.fetchOne($0, sql: """
            SELECT s.value FROM daily_stats s JOIN derivations d ON d.id = s.derivation_id
            WHERE d.prompt_version = ? AND s.metric = 'at_computer_seconds' AND s.sphere_id IS NULL
            """, arguments: [DayRecompute.statsVersion]) }
        #expect(v2 == 14.0 * 3600)
        // Again: nothing new (a backup that already exists refuses, so use a new name).
        let b = try DayRecompute.apply(db, now: now, backup: dir.appendingPathComponent("backup2.sqlite"))
        #expect(b.written == 0 && b.frozen == 0)
        // No backup possible → nothing written (by 12-10 13:00 the 12-08 period could be frozen and get stats).
        let beforeFail = try counts()
        #expect(throws: (any Error).self) { try DayRecompute.apply(db, now: bj("2026-12-10 13:00"), backup: dir.appendingPathComponent("backup.sqlite")) }
        #expect(try counts() == beforeFail)

    }
}

/// The review's history reads only the stats of the active "day" kind (a 12-07 calendar day ≠ the 12-07 waking period).
@Suite struct DaydreamHistoryTests {
    @Test func historyFollowsTheDayKind() throws {
        let db = try AppDatabase.inMemory()
        try db.writer.write { db in
            for (ver, v) in [("daily_stats.v1", 36000.0), (DayRecompute.statsVersion, 50400.0)] {
                let d = Derivation(kind: "daily_stats", producer: .daydream, promptVersion: ver); try d.insert(db)
                try db.execute(sql: "INSERT INTO daily_stats (id, derivation_id, day, sphere_id, metric, value) VALUES (?, ?, '2026-12-07', NULL, 'at_computer_seconds', ?)",
                               arguments: [IDs.new(), d.id, v])
            }
        }
        let waking = try db.writer.read { try DaydreamStepJob.history($0, before: "2026-12-09", waking: true, names: [:]) }
        #expect(waking == ["2026-12-07：在电脑前 840m；"])
        let cal = try db.writer.read { try DaydreamStepJob.history($0, before: "2026-12-09", waking: false, names: [:]) }
        #expect(cal == ["2026-12-07：在电脑前 600m；"])
        #expect(DaydreamStepJob.statsVersion(waking: true) == DayRecompute.statsVersion)
    }
}

/// P7: the demo has a waking period that runs past midnight; its snapshot knows where it ended.
@Suite struct CrossMidnightDemoTests {
    @Test func previousDemoPeriodCrossesMidnight() throws {
        let db = try AppDatabase.inMemory()
        let now = bj("2026-12-09 16:00")
        try DemoFragmentedDay.seed(db, now: now)
        let (today, prev) = try db.writer.read { db in
            (try TodayReader.period(db, for: now, now: now), try TodayReader.period(db, for: bj("2026-12-09 01:00"), now: now))
        }
        #expect(BeijingTime.mdhm(today.start) == "12-09 08:36")
        #expect(BeijingTime.mdhm(prev.start) == "12-08 14:00" && prev.end == today.start)
        let s = try db.writer.read { try TodayReader.snapshot($0, now: prev.end!.addingTimeInterval(-1), period: prev) }
        #expect(s.dayEnd == today.start)
        #expect(s.actual.contains { $0.end > bj("2026-12-09 00:30") })   // runs past midnight are in that day
        let t = try db.writer.read { try TodayReader.snapshot($0, now: now) }
        #expect(t.dayEnd == nil && t.dayStart == today.start)
    }
}

@Test func calendarLabelsAndPromptTimesShareBeijingMidnight() async {
    let midnight = Date(timeIntervalSince1970: 1_735_660_800)
    await withTaskGroup(of: Void.self) { group in
        for offset in -16..<16 {
            group.addTask {
                let t = midnight.addingTimeInterval(Double(offset))
                #expect(DayKey.string(for: t) == (offset < 0 ? "2024-12-31" : "2025-01-01"))
                #expect(BeijingTime.iso(t) == (offset < 0 ? "2024-12-31 23:59 (Tue)" : "2025-01-01 00:00 (Wed)"))
            }
        }
    }
    #expect(WakingPeriods.nextDay("2024-12-31") == "2025-01-01")
    #expect(WakingPeriods.nextDay("invalid") == "invalid")
    #expect(WakingPeriods.noon(of: "2025-01-01") == midnight.addingTimeInterval(43200))
}
