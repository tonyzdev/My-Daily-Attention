import Foundation
import GRDB
import Testing

@testable import MDACore

@Suite struct TodoTimingTests {
  @Test func distinguishesIndefiniteFromTimeRequests() {
    for text in ["以后", " 之后有空再说吧。", "之后有空再说", "暂不安排", "先不排了", "以后再看", "有空再说"] {
      #expect(TodoTiming.deferred(text))
    }
    for text in ["下午三点以后", "以后每周三", "今天有空时排一下", "明天下午", "一小时之后", "15:30", "下周一有空再说"] {
      #expect(!TodoTiming.deferred(text))
    }
  }

  @Test func deferThenResumePreservesTodoAndSuppressesStaleAnswer() throws {
    let (store, _) = try ReplanTests().fixture()
    let now = bj("2026-12-09 08:30")
    let prepared = try store.writer.read { try Replan.prepare($0, now: now, reason: "time") }
    let slot = Replan.Block(
      start: "09:00", end: "09:30", sphere_id: nil, next_step_id: "t1", title: "买票",
      is_focus: false, reason: "test")
    try store.writer.write { db throws -> Void in
      #expect(
        try Replan.write(
          db, blocks: [slot], prepared: prepared, callID: nil, reason: "time", now: now) == 1)
    }
    let later = now.addingTimeInterval(5)
    try InboxStore(store).retimeTodo("t1", when: "之后有空再说吧", now: later)
    try store.writer.write { db throws -> Void in
      #expect(
        try Replan.write(
          db, blocks: [slot], prepared: prepared, callID: nil, reason: "time", now: now) == 0)
      let snap = try TodayReader.snapshot(db, now: later)
      #expect(snap.todos.first?.isDeferred == true)
      #expect(snap.todos.first?.scheduledStart == nil)
      #expect(snap.plan.isEmpty)
      #expect(try Replan.reason(db, now: later) == nil)
      #expect(try !Replan.prepare(db, now: later, reason: "test").steps.contains("t1"))
      #expect(
        try DecisionHabits.cooldowns(db, now: later.addingTimeInterval(86400 * 8)).contains("t1"))
    }
    let next = later.addingTimeInterval(10)
    try InboxStore(store).retimeTodo("t1", when: "下午三点以后", now: next)
    try store.writer.read { db in
      #expect(try Replan.reason(db, now: next) == "用户改了待办的时间")
      let p = try Replan.prepare(db, now: next, reason: "time")
      #expect(p.input.todos.first?.when_hint == "下午三点以后")
      #expect(p.input.todos.first?.user_said == true)
      #expect(try TodayReader.snapshot(db, now: next).todos.first?.awaitingReplan == true)
    }
  }
}
