import Foundation
import GRDB
import Testing

@testable import MDACore

@Suite struct DecisionHabitsTests {
  let now = bj("2026-12-09 08:30")
  func proposal(
    _ db: Database, _ id: String, start: Date, step: String? = nil, source: String = "ai_quick"
  ) throws {
    let d = Derivation(
      kind: "plan", producer: source == "user" ? .user : .aiQuick, scopeStart: start.unix,
      scopeEnd: start.unix + 1500, createdAt: start.addingTimeInterval(-600))
    try d.insert(db)
    try db.execute(
      sql:
        "INSERT INTO plan_blocks(id,derivation_id,day,start_at,end_at,source,title,is_focus,next_step_id) VALUES (?,?,?,?,?,?,'Review',0,?)",
      arguments: [id, d.id, DayKey.string(for: start), start.unix, start.unix + 1500, source, step])
  }
  @Test func longReturnUsesActualPresenceAndManualRetimeWins() throws {
    let (store, _) = try ReplanTests().fixture()
    try ReplanTests().present(store, "2026-12-09 17:34", "2026-12-09 17:35")
    try ReplanTests().present(store, "2026-12-09 17:40", "2026-12-09 18:00")
    try store.writer.write { db in
      try WakingPeriods.installDefault(db)
      let t = bj("2026-12-09 17:34").addingTimeInterval(6)
      #expect(try !DecisionHabits.readyToPresent(db, now: t))
      #expect(try Replan.reason(db, now: t) == nil)
      #expect(try !DecisionHabits.readyToPresent(db, now: bj("2026-12-09 17:44")))
      #expect(try DecisionHabits.readyToPresent(db, now: bj("2026-12-09 17:49")))
      try db.execute(
        sql: "UPDATE next_steps SET hint_by='user',hint_at=? WHERE id='t1'", arguments: [t.unix])
      #expect(try Replan.reason(db, now: t) == "用户改了待办的时间")
    }
  }
  @Test func decisionTimeAndTaskTimeAreDifferentAndNeedDistinctDays() throws {
    let store = try AppDatabase.inMemory()
    try store.writer.write { db in
      for (i, day) in ["04", "04", "05", "06"].enumerated() {
        let id = "b\(i)"
        try proposal(db, id, start: bj("2026-12-\(day) 17:10"))
        try PlanAcks.choose(db, blockID: id, accept: true, at: bj("2026-12-\(day) 09:10"))
        if i == 2 { #expect(try DecisionHabits.read(db, now: now).preferredHours.isEmpty) }
      }
      let habits = try DecisionHabits.read(db, now: now)
      #expect(habits.preferredHours == [8])
      #expect(habits.scheduledHours == [16])
      #expect(habits.responses == 4 && habits.days == 3)
    }
  }
  @Test func repeatedSilenceSpacesOffersWithoutTeachingDislike() throws {
    let (store, _) = try ReplanTests().fixture()
    try store.writer.write { db in
      try proposal(db, "x", start: now.addingTimeInterval(-9 * 3600), step: "t1")
      #expect(try DecisionHabits.cooldowns(db, now: now).isEmpty)
      try proposal(db, "y", start: now.addingTimeInterval(-7 * 3600), step: "t1")
      #expect(try DecisionHabits.cooldowns(db, now: now) == ["t1"])
      #expect(try DecisionHabits.read(db, now: now).responses == 0)
      let prepared = try Replan.prepare(db, now: now, reason: "check")
      #expect(!prepared.steps.contains("t1"))
      try db.execute(
        sql: "UPDATE next_steps SET hint_by='user',hint_at=? WHERE id='t1'", arguments: [now.unix])
      #expect(try DecisionHabits.cooldowns(db, now: now).isEmpty)
    }
  }

  @Test func deferredPlanIsPublishedOnceAfterDisplayAndRespectsFixedSlots() throws {
    let (store, _) = try ReplanTests().fixture()
    let day = "2026-12-09"
    try store.writer.write { db in
      try WakingPeriods.installDefault(db)
      let block = DaydreamPlan.Block(
        start: "02:00", end: "02:25", sphere_id: "", title: "buy", is_focus: false,
        next_step_id: "t1")
      var plan = PlanStepOutput(
        skipped: nil, versions: 1, problems: [], output: nil, final: [block], trace: "")
      plan.planDay = day
      plan.awaitingPresentation = true
      let midnight = TodayReader.dayStart(for: now).unix
      try db.execute(
        sql:
          "INSERT INTO daydream_reports(id,day,created_at,report_json) VALUES ('p','2026-12-08',?,'{}')",
        arguments: [midnight])
      try db.execute(
        sql:
          "INSERT INTO daydream_runs(id,day,trigger,scope_start,scope_end,started_at,status,report_id) VALUES ('r','2026-12-08','auto',?,?,?,'done','p')",
        arguments: [midnight - 86400, midnight, midnight])
      try db.execute(
        sql:
          "INSERT INTO daydream_steps(id,run_id,step,created_at,duration_ms,llm_call_ids,output_json) VALUES ('s','r','plan',?,1,'[]',?)",
        arguments: [midnight, try JSON.string(plan)])
      try proposal(db, "fixed", start: bj("2026-12-09 08:45"), source: "user")
      #expect(try DecisionHabits.pendingReport(db, now: now))
      #expect(
        try Int.fetchOne(db, sql: "SELECT count(*) FROM plan_blocks WHERE source='daydream'") == 0)
    }
    try Daydream.markShown(store, reportID: "p", at: now)
    try Daydream.markShown(store, reportID: "p", at: now.addingTimeInterval(300))
    try store.writer.read { db in
      #expect(try !DecisionHabits.pendingReport(db, now: now))
      let starts = try Double.fetchAll(
        db, sql: "SELECT start_at FROM plan_blocks WHERE source='daydream'")
      #expect(starts == [bj("2026-12-09 09:10").unix])
      #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM plan_choices") == 0)
    }
  }

  @Test func onlyInferWhenIndependentSubjectAndSustainedHistoryAgree() {
    var vocabulary = ProjectVocabulary()
    var context = ProjectVocabulary()
    vocabulary.teach(line: "a", label: "核对光谱分析", sample: "1")
    vocabulary.teach(line: "a", label: "研究光谱图", sample: "2")
    context.observe(title: "临时会话", line: "a", start: 0, end: 180)
    #expect(context.infer(title: "临时会话", label: "整理光谱文件", at: 200, using: vocabulary) == "a")
    #expect(context.infer(title: "临时会话", label: "切换窗口", at: 200, using: vocabulary) == nil)
    #expect(context.infer(title: "临时会话", label: "整理光谱文件", at: 12000, using: vocabulary) == nil)
    vocabulary.teach(line: "b", label: "光谱", sample: "3")
    #expect(context.infer(title: "临时会话", label: "整理光谱文件", at: 200, using: vocabulary) == nil)
  }

  @Test func repeatedInterruptionFeedbackRelaxesAsOldVotesExpire() {
    var book = UsageBook()
    book.record([.later, .acknowledge, .interrupt], at: now)
    #expect(!book.week(ending: now).quieterHints)
    book.record([.interrupt], at: now)
    #expect(book.week(ending: now).quieterHints)
    #expect(!book.week(ending: now.addingTimeInterval(7 * 86400)).quieterHints)
    book.record([.useful, .useful], at: now)
    #expect(!book.week(ending: now).quieterHints)
  }

  @Test func learnedSettlingTimeUsesFirstDecisionAfterBreak() throws {
    let store = try AppDatabase.inMemory()
    try store.writer.write { db in
      for i in 1...3 {
        let day = "2026-12-0" + String(i)
        let choice = bj(day + " 12:20")
        for start in ["08:00", "12:00"] {
          let s = bj(day + " " + start)
          try SegmentDraft(
            start: s, end: s.addingTimeInterval(1200), bundleID: "app", appName: "App",
            windowTitle: nil, url: nil, tabTitle: nil, event: "continue", idleSeconds: nil,
            extra: [:]
          ).insert(db)
        }
        try proposal(db, day, start: choice.addingTimeInterval(3600))
        try PlanAcks.choose(db, blockID: day, accept: true, at: choice)
      }
      #expect(try DecisionHabits.read(db, now: now).settleMinutes == 20)
    }
  }
}
