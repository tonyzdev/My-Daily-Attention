import Foundation
import GRDB
import Testing

@testable import MDACore

@Suite struct FollowUpContinuityTests {
  let now = bj("2026-12-09 08:30")
  func watch(_ db: Database, _ line: Sphere, experiment: Bool = false) throws -> FollowUp {
    let task = try FollowUp.create(
      db, line: line.id, title: "验收交付", condition: "收到两组结果", now: now.addingTimeInterval(-60))
    return try FollowUp.bind(
      db, step: task.step, expected: task.version, source: experiment ? .experiment : .manual,
      target: experiment ? "batch-a" : nil, condition: task.condition, review: nil, notify: true,
      now: now.addingTimeInterval(-50))
  }
  func batch(_ line: Sphere) -> ConversationBatch {
    .init(
      line: line.id, project: line.name, existing: [],
      rows: [
        .init(
          client: "Claude", thread: "a", text: "早前已交付", at: now.addingTimeInterval(-3600),
          user: false),
        .init(
          client: "Claude", thread: "a", text: "两组测试完成，等验收", at: now.addingTimeInterval(-20),
          user: false),
        .init(
          client: "Codex", thread: "b", text: "接下来继续下一轮", at: now.addingTimeInterval(-10),
          user: true),
      ])
  }
  @Test func deliveryRequiresHumanAndDeduplicates() throws {
    let (store, line) = try ReplanTests().fixture()
    try store.writer.write { db in
      let w = try watch(db, line)
      _ = try watch(db, line, experiment: true)
      let b = batch(line)
      let checks = try b.checks(db)
      #expect(checks.count == 1)
      let check = try #require(checks.first)
      #expect(check.rows.count == 1)
      let signal = FollowUpSignal.Signal(kind: .delivered, index: 0, summary: "两组已完成")
      try w.applySignal(db, check: check, output: signal, now: now)
      try w.applySignal(db, check: check, output: signal, now: now)
      let f = try #require(try FollowUp.load(db, w.step))
      #expect(f.state == .finished)
      #expect(try b.checks(db).isEmpty)
      #expect(try ReminderPolicy.pending(db).count == 1)
      #expect(try TodoTiming.deferredIDs(db).contains(w.step))
      #expect(throws: FollowUp.Failure.self) { try f.act(db, .release, now: now) }
      let ready = try f.act(db, .confirm, now: now)
      #expect(ready?.state == .ready)
    }
  }
  @Test func snoozeSurvivesLateResponse() throws {
    let (store, line) = try ReplanTests().fixture()
    try store.writer.write { db in
      let w = try watch(db, line)
      let b = batch(line)
      let check = try #require(try b.checks(db).first)
      let until = now.addingTimeInterval(3600)
      let delayed = try #require(try w.act(db, .snooze(until), now: now))
      let signal = FollowUpSignal.Signal(kind: .blocked, index: 0, summary: "等待权限")
      try w.applySignal(db, check: check, output: signal, now: now)
      #expect(try FollowUp.load(db, w.step) == delayed)
      let current = try #require(try b.checks(db).first)
      try delayed.applySignal(db, check: current, output: signal, now: now)
      #expect(try ReminderPolicy.pending(db).isEmpty)
      try FollowUp.reconcile(db, now: until)
      #expect(try ReminderPolicy.pending(db).count == 1)
    }
  }
  @Test func oldCommitmentCanBePostponedWithoutChangingTask() throws {
    let (store, _) = try ReplanTests().fixture()
    try store.writer.write { db in
      try db.execute(
        sql: "UPDATE next_steps SET created_at=? WHERE id='t1'", arguments: [now.unix - 6 * 86400])
      let day = try TodayReader.snapshot(db, now: now)
      let item = try #require(try FollowUpReview.items(db, day: day, now: now).first)
      try item.revisit(db, now: now, days: 7)
      #expect(try FollowUpReview.items(db, day: day, now: now).isEmpty)
      #expect(try TodayReader.snapshot(db, now: now).todos == day.todos)
      #expect(
        try FollowUpReview.items(db, day: day, now: now.addingTimeInterval(8 * 86400)).count == 1)
    }
  }
  @Test func proactiveAlternativeAndSkip() throws {
    let (store, line) = try ReplanTests().fixture()
    try SettingsStore(store).set(DayKeys.boundary, DayBoundaryMode.calendar)
    try store.writer.write { db in
      let w = try watch(db, line)
      let check = try #require(try batch(line).checks(db).first)
      try w.applySignal(
        db, check: check, output: .init(kind: .progress, index: 0, summary: "运行中"), now: now)
      let day = try TodayReader.snapshot(db, now: now)
      let slot = try #require(try FollowUpSlot.opportunity(db, day: day, now: now))
      #expect(slot.step == "t1")
      let current = try #require(try FollowUp.load(db, w.step))
      try current.skipSlot(db, proposal: slot, now: now)
      #expect(try FollowUpSlot.opportunity(db, day: day, now: now) == nil)
      #expect(try TodayReader.snapshot(db, now: now).plan.isEmpty)
    }
  }

  @Test func planConflictCannotReplaceUserPlan() throws {
    let (store, line) = try ReplanTests().fixture()
    try store.writer.write { db in
      let w = try watch(db, line)
      let slot = try #require(try FollowUpSlot.preview(db, for: w.step, now: now))
      try db.execute(
        sql: "INSERT INTO next_steps(id,text,created_at) VALUES ('urgent','会议',?)",
        arguments: [now.unix])
      try Replan.placeUserSlot(
        db, stepID: "urgent", sphereID: nil, title: "会议", start: slot.start, end: slot.end,
        reason: "已确认", now: now)
      #expect(throws: FollowUp.Failure.self) { try slot.accept(db, now: now) }
      #expect(try TodayReader.snapshot(db, now: now).plan.map(\.nextStepID) == ["urgent"])
    }
  }
  @Test func newRoundCannotOverwriteDelivery() throws {
    let (_, line) = try ReplanTests().fixture()
    let rows = batch(line).rows
    let events = FollowUpSignal.Output(events: [
      .init(kind: .delivered, index: 1, summary: "本轮结果已交付"),
      .init(kind: .progress, index: 2, summary: "新一轮准备中"),
    ])
    #expect(events.latest(in: rows).kind == .delivered)
  }
}
