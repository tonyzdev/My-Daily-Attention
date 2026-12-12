import Foundation
import GRDB
import Testing

@testable import MDACore

@Suite struct DeskRhythmTests {
  func fixture() throws -> AppDatabase {
    let db = try AppDatabase.inMemory()
    try db.writer.write { try WakingPeriods.installDefault($0) }
    return db
  }
  func add(
    _ db: Database, _ a: String, _ b: String, _ event: String = "continue", app: String = "Work"
  ) throws {
    var t = bj(a)
    while t < bj(b) {
      let end = min(t.addingTimeInterval(60), bj(b))
      try SegmentDraft(
        start: t, end: end, bundleID: app, appName: app, windowTitle: nil, url: nil, tabTitle: nil,
        event: event, idleSeconds: nil, extra: [:]
      ).insert(db)
      t = end
    }
  }

  @Test func noDateDriftOnRepeatedDeparturesAndSecurityPrompts() throws {
    let store = try fixture()
    try store.writer.write { db in
      try add(db, "2026-12-09 04:21", "2026-12-09 05:10")
      try add(db, "2026-12-09 15:34", "2026-12-09 21:32", "idle")
      try add(db, "2026-12-09 21:32", "2026-12-09 21:33", app: "SecurityAgent")
      try add(db, "2026-12-09 23:49", "2026-12-10 00:07")
      let t = bj("2026-12-10 00:06")
      let days = try [-1, 0, 1].map { try WakingPeriods.period(db, offset: $0, from: t)?.day }
      #expect(days == ["2026-12-09", "2026-12-10", "2026-12-11"])
      #expect(try WakingPeriods.refresh(db, now: t) == 0)
      let before = try SecretaryState.compute(db, now: bj("2026-12-09 21:33"))
      #expect(before.presence == .away)
      #expect(before.expectedSleep == nil && before.expectedWake == nil)
      #expect(!before.summary.contains("醒了"))
      let state = try SecretaryState.compute(db, now: t)
      #expect(state.deskRhythm?.currentSession == bj("2026-12-09 23:49"))
      #expect(state.planningEnd == bj("2026-12-11 00:00").unix)
    }
  }
  @Test func noMiddayClosureAndOneReviewPerCompletedDate() throws {
    let store = try fixture()
    try store.writer.write { db in
      try add(db, "2026-12-10 05:00", "2026-12-10 12:00")
      try add(db, "2026-12-10 12:00", "2026-12-10 20:00", "idle")
      try add(db, "2026-12-10 20:00", "2026-12-10 23:30")
      try add(db, "2026-12-10 23:30", "2026-12-11 00:45", "locked")
      func review(_ t: String) throws -> DayPeriod? {
        try Daydream.shouldFirePeriod(db, now: bj(t), settings: .init())
      }
      #expect(try review("2026-12-10 19:59") == nil)
      #expect(try review("2026-12-11 00:05") == nil)
      let period = try #require(try review("2026-12-11 00:30"))
      #expect(period.day == "2026-12-10" && period.upper == bj("2026-12-11 00:00"))
      try db.execute(
        sql:
          "INSERT INTO daydream_runs(id,day,trigger,scope_start,scope_end,started_at,status) VALUES ('old','2026-12-11','auto',?,?,?,'done')",
        arguments: [period.start.unix, period.upper.unix, bj("2026-12-11 00:30").unix])
      #expect(try review("2026-12-11 00:45") == nil)
    }
  }
  @Test func noRecordDoesNotTeachSleepOrReleaseWakeReminder() throws {
    let store = try fixture()
    try store.writer.write { db in
      try add(db, "2026-12-09 22:00", "2026-12-09 23:00")
      let gap = bj("2026-12-10 05:00")
      let state = try SecretaryState.compute(db, now: gap)
      #expect(state.deskRhythm?.recordingGap == true && state.presence == .away)
      #expect(state.summary.contains("缺口"))
      #expect(try Daydream.shouldFirePeriod(db, now: gap, settings: .init()) == nil)
      try add(db, "2026-12-10 08:00", "2026-12-10 09:00")
      let t = bj("2026-12-10 09:00")
      let r = ReminderPolicy.Reminder(
        id: "r", text: "test", trigger: .afterWake, due: t, createdAt: bj("2026-12-09 22:30"))
      let c = try ReminderPolicy.context(db, now: t)
      #expect(ReminderPolicy.moment(r, c) == nil)
      try DeskRhythm.markReturn(db, at: bj("2026-12-10 08:01"))
      let confirmed = try ReminderPolicy.context(db, now: t)
      #expect(ReminderPolicy.moment(r, confirmed) == bj("2026-12-10 08:26"))
      #expect(try Daydream.shouldFirePeriod(db, now: t, settings: .init())?.day == "2026-12-09")
    }
  }
  @Test func shortOvernightErrandAndExplicitSleepDiffer() throws {
    let store = try fixture()
    try store.writer.write { db in
      try add(db, "2026-12-12 20:00", "2026-12-12 20:34")
      try add(db, "2026-12-12 20:34", "2026-12-13 01:16", "idle")
      try add(db, "2026-12-13 01:16", "2026-12-13 01:50")
      let t = bj("2026-12-13 01:50")
      let pres = try DeskRhythm.recentPresence(db, now: t)
      #expect(try DeskRhythm.returns(db, now: t, present: pres).isEmpty)
      try db.execute(
        sql:
          "INSERT INTO stated_status(id,kind,text,said_at,expires_at) VALUES ('s','sleep','去睡觉',?,?)",
        arguments: [bj("2026-12-12 20:32").unix, bj("2026-12-13 08:00").unix])
      #expect(try DeskRhythm.returns(db, now: t, present: pres) == [bj("2026-12-13 01:16").unix])
      #expect(try SecretaryState.compute(db, now: bj("2026-12-13 00:35")).presence == .asleep)
      #expect(try SecretaryState.compute(db, now: t).presence == .atComputer)
    }
  }
  @Test func learnsOnlyFromPastComparableDays() throws {
    let store = try fixture()
    try store.writer.write { db in
      for day in ["05", "06", "07", "08"] {
        try add(db, "2026-12-\(day) 11:00", "2026-12-\(day) 12:00")
        try add(db, "2026-12-\(day) 12:00", "2026-12-\(day) 13:00", "idle")
        try add(db, "2026-12-\(day) 13:00", "2026-12-\(day) 13:20")
      }
      let cold = try DeskRhythm.read(db, now: bj("2026-12-07 12:20"))
      #expect(cold.regularHours.isEmpty && cold.likelyReturn == nil)
      let state = try SecretaryState.compute(db, now: bj("2026-12-08 12:20"))
      #expect(state.deskRhythm?.regularHours == [11])
      #expect(state.deskRhythm?.quietHours == [12])
      #expect(state.deskRhythm?.likelyReturn == bj("2026-12-08 13:00"))
      #expect(state.expectedSleep == nil && state.expectedWake == nil)
      let plan = PlanCheck.target(
        now: state.now, state: state, runPeriodStart: state.period.start, baselineMin: 25,
        waking: false, next: ("2026-12-09", bj("2026-12-09 00:00").unix))
      #expect(plan.rules.windowStart == bj("2026-12-09 11:00").unix)
      #expect(plan.rules.windowEnd == bj("2026-12-10 00:00").unix)
    }
  }
  @Test func respectsExplicitModeAndClipsMidnight() throws {
    let store = try fixture()
    try SettingsStore(store).set(DayKeys.boundary, DayBoundaryMode.calendar)
    try store.writer.write { db in
      try WakingPeriods.installDefault(db)
      #expect(try WakingPeriods.mode(db) == .calendar)
      let t = bj("2026-12-13 00:00").unix
      try db.execute(
        sql:
          "INSERT INTO activity_segments(id,start_at,end_at,event) VALUES ('cross',?,?,'continue')",
        arguments: [t - 20, t + 40])
      let before = try Daydream.daySegments(db, from: t - 86400, to: t)
      let after = try Daydream.daySegments(db, from: t, to: t + 86400)
      #expect(before.first?.end_at == t && after.first?.start_at == t)
    }
  }
}
