import Foundation
import GRDB
import Testing

@testable import MDACore

@Suite struct FollowUpTests {
  let now = bj("2026-12-09 08:30")
  func receipt(_ f: FollowUp, _ sequence: Int, _ state: FollowUp.Receipt.Status) -> FollowUp.Receipt
  {
    .init(run: f.run, batch: "run-42", sequence: sequence, status: state)
  }
  func bind(
    _ d: Database, step: String = "t1", previous: FollowUp? = nil,
    source: FollowUp.Source = .experiment, target: String? = "run-42", notify: Bool = true
  ) throws -> FollowUp {
    try FollowUp.bind(
      d, step: step, expected: previous?.version, source: source, target: target,
      condition: "收到结果后复查", review: now.addingTimeInterval(300), notify: notify, now: now)
  }
  @Test func receiptAfterReopenExactlyOnce() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("private.db")
    let token: FollowUp
    do {
      let store = try AppDatabase.onDisk(at: file)
      token = try store.writer.write { d in
        try d.execute(
          sql: "INSERT INTO next_steps(id,text,created_at) VALUES('t1','检查结果',?)",
          arguments: [now.unix])
        return try bind(d)
      }
    }
    let store = try AppDatabase.onDisk(at: file)
    try store.writer.write { d in
      let next = now.addingTimeInterval(90)
      let wrong = FollowUp.Receipt(run: token.run, batch: "run-41", sequence: 7, status: .ready)
      try FollowUp.reconcile(d, now: next, receipts: [wrong])
      #expect(try FollowUp.load(d, "t1")?.state == .waiting)
      try FollowUp.reconcile(d, now: next, receipts: [receipt(token, 2, .offline)])
      try FollowUp.reconcile(d, now: next, receipts: [receipt(token, 1, .ready)])
      #expect(try FollowUp.load(d, "t1")?.state == .offline)
      let ready = receipt(token, 3, .ready)
      try FollowUp.reconcile(d, now: next, receipts: [ready, ready])
      let row = try #require(try FollowUp.load(d, "t1"))
      #expect(row.state == .ready)
      #expect(try TodoTiming.deferredIDs(d).contains("t1"))
      try FollowUp.reconcile(d, now: next, receipts: [ready])
      #expect(
        try Int.fetchOne(d, sql: "SELECT count(*) FROM reminders WHERE cancelled_at IS NULL") == 1)
      #expect(try FollowUp.load(d, "t1") == row)
      #expect(throws: FollowUp.Failure.self) { try token.act(d, .cancel, now: next) }
      let released = try #require(try row.act(d, .release, now: next))
      #expect(try !TodoTiming.deferredIDs(d).contains("t1"))
      try released.undoRelease(d, now: next)
      #expect(try TodoTiming.deferredIDs(d).contains("t1"))
      #expect(try ReminderPolicy.pending(d).isEmpty)
    }
    let again = try AppDatabase.onDisk(at: file)
    try again.writer.write { d in
      try FollowUp.reconcile(
        d, now: now.addingTimeInterval(500), receipts: [receipt(token, 3, .ready)])
      #expect(try ReminderPolicy.pending(d).isEmpty)
    }
  }
  @Test func manualReviewNeedsExplicitConfirmation() throws {
    let (store, _) = try ReplanTests().fixture()
    try store.writer.write { d in
      let start = try bind(d, source: .manual, target: nil)
      let later = now.addingTimeInterval(301)
      try FollowUp.reconcile(d, now: later)
      let review = try #require(try FollowUp.load(d, start.step))
      #expect(review.state == .review)
      #expect(throws: FollowUp.Failure.self) { try review.act(d, .release, now: later) }
      let delay = try #require(
        try review.act(d, .snooze(later.addingTimeInterval(400)), now: later))
      #expect(try ReminderPolicy.pending(d).isEmpty)
      #expect(!delay.requiresAttention)
      try FollowUp.reconcile(d, now: later.addingTimeInterval(401))
      let due = try #require(try FollowUp.load(d, start.step))
      #expect(due.requiresAttention && due.deferrals == 1)
      let ready = try #require(try due.act(d, .confirm, now: later.addingTimeInterval(402)))
      #expect(ready.state == .ready)
      #expect(try ReminderPolicy.pending(d).isEmpty)
      #expect(
        try TodayReader.snapshot(d, now: later.addingTimeInterval(403)).todos.first?.followUp
          == ready)
    }
  }
  @Test func failureReplacementAndCancellation() throws {
    let (store, _) = try ReplanTests().fixture()
    try store.writer.write { d in
      let first = try bind(d)
      try FollowUp.reconcile(d, now: now, receipts: [receipt(first, 1, .failed)])
      try FollowUp.reconcile(d, now: now, receipts: [receipt(first, 2, .ready)])
      let failed = try #require(try FollowUp.load(d, "t1"))
      #expect(failed.state == .failed)
      let second = try bind(d, previous: failed, notify: false)
      try FollowUp.reconcile(d, now: now, receipts: [receipt(first, 2, .ready)])
      #expect(try FollowUp.load(d, "t1") == second)
      try FollowUp.reconcile(d, now: now, receipts: [receipt(second, 1, .finished)])
      let finished = try #require(try FollowUp.load(d, "t1"))
      #expect(finished.state == .finished && finished.requiresAttention)
      #expect(try ReminderPolicy.pending(d).isEmpty)
      try finished.act(d, .cancel, now: now)
      try FollowUp.reconcile(d, now: now, receipts: [receipt(second, 2, .ready)])
      #expect(try FollowUp.load(d, "t1") == nil)
      #expect(try TodoTiming.deferredIDs(d).contains("t1"))
    }
  }
  @Test func manualStepDependencyCycleAndRollback() throws {
    let (store, _) = try ReplanTests().fixture()
    try store.writer.write { d in
      try d.execute(
        sql: "INSERT INTO next_steps(id,text,created_at) VALUES('t2','验收',?)", arguments: [now.unix]
      )
      _ = try bind(d, source: .step, target: "t2")
      #expect(throws: FollowUp.Failure.self) {
        try bind(d, step: "t2", source: .step, target: "t1")
      }
      try d.execute(sql: "UPDATE next_steps SET done_at=? WHERE id='t2'", arguments: [now.unix])
      try FollowUp.reconcile(d, now: now)
      #expect(try FollowUp.load(d, "t1")?.state == .ready)
      try d.execute(sql: "UPDATE next_steps SET done_at=NULL WHERE id='t2'")
      try FollowUp.reconcile(d, now: now)
      #expect(try FollowUp.load(d, "t1")?.state == .waiting)
      #expect(try ReminderPolicy.pending(d).isEmpty)
    }
  }
  @Test func plannerPreviewConfirmUndo() throws {
    let (store, _) = try ReplanTests().fixture()
    try store.writer.write { d in
      let f = try bind(d)
      try FollowUp.reconcile(d, now: now, receipts: [receipt(f, 1, .ready)])
      let preview = try #require(try FollowUpSlot.preview(d, for: "t1", now: now))
      #expect(try TodayReader.snapshot(d, now: now).plan.isEmpty)
      let result = try preview.accept(d, now: now)
      let snapshot = try TodayReader.snapshot(d, now: now)
      #expect(snapshot.plan.contains { $0.nextStepID == "t1" && !$0.suggested })
      try result.undo(d, now: now.addingTimeInterval(1))
      #expect(try TodayReader.snapshot(d, now: now.addingTimeInterval(1)).plan.isEmpty)
      #expect(try FollowUp.load(d, "t1")?.state == .ready)
    }
  }
  @Test func semanticProposalDoesNotStartAWatch() throws {
    let (store, _) = try ReplanTests().fixture()
    try store.writer.write { d in
      try TodoTiming.request(d, id: "t1", text: "等反馈再处理", now: now)
      let version = try #require(try String.fetchOne(d, sql: "SELECT revision FROM todo_intents"))
      try TodoTiming.apply(
        d, revision: version, output: .init(action: .follow, explanation: "等作者反馈"), now: now)
      try FollowUp.reconcile(d, now: now.addingTimeInterval(86400))
      #expect(try FollowUp.load(d, "t1")?.state == .proposed)
      #expect(try ReminderPolicy.pending(d).isEmpty)
      #expect(try TodoTiming.prepare(d, revision: version, now: now) == nil)
    }
  }
  @Test func retryDeliveryAndWithdrawOnClose() throws {
    let (store, _) = try ReplanTests().fixture()
    let id = try store.writer.write { d in
      let f = try bind(d)
      try FollowUp.reconcile(d, now: now, receipts: [receipt(f, 1, .ready)])
      return try #require(
        try String.fetchOne(d, sql: "SELECT reminder FROM follow_ups WHERE step='t1'"))
    }
    let inbox = InboxStore(store)
    #expect(try inbox.reserveDelivery(id, at: now))
    #expect(try !inbox.reserveDelivery(id, at: now))
    try inbox.releaseDelivery(id, at: now)
    #expect(try inbox.reserveDelivery(id, at: now))
    try inbox.releaseDelivery(id, at: now)
    try store.writer.write { d in
      try d.execute(sql: "UPDATE next_steps SET done_at=? WHERE id='t1'", arguments: [now.unix])
    }
    #expect(try !inbox.reserveDelivery(id, at: now))
  }
  @Test func alternateRequiresAvailableTask() throws {
    let (store, _) = try ReplanTests().fixture()
    try store.writer.write { d in
      _ = try bind(d)
      try d.execute(
        sql: "INSERT INTO next_steps(id,text,created_at) VALUES('t2','验收',?),('t3','准备材料',?)",
        arguments: [now.unix, now.unix])
      _ = try bind(d, step: "t2", source: .manual, target: nil)
      let slot = try #require(try FollowUpSlot.preview(d, for: "t1", now: now))
      #expect(slot.step == "t3")
      _ = try bind(d, step: "t3", source: .manual, target: nil)
      #expect(throws: FollowUp.Failure.self) { try slot.accept(d, now: now) }
      #expect(try FollowUpSlot.preview(d, for: "t1", now: now) == nil)
    }
  }
  @Test func excludeOwnProjectFromDependencyChoices() throws {
    let (store, line) = try ReplanTests().fixture()
    try store.writer.write { d in
      try d.execute(sql: "UPDATE next_steps SET sphere_id=? WHERE id='t1'", arguments: [line.id])
      try TodoTiming.request(d, id: "t1", text: "等交接", now: now)
      let rev = try #require(try String.fetchOne(d, sql: "SELECT revision FROM todo_intents"))
      let input = try #require(try TodoTiming.prepare(d, revision: rev, now: now))
      #expect(input.projects[line.id] == nil)
      #expect(input.projects["step:t1"] == nil)
    }
  }
}
