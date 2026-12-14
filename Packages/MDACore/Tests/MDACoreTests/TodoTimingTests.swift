import Foundation
import GRDB
import Testing

@testable import MDACore

func modelSchedules(_ store: AppDatabase, id: String, now: Date) throws {
  try store.writer.write { db in
    let r = try #require(
      try Row.fetchOne(
        db, sql: "SELECT revision,raw,state FROM todo_intents WHERE step=?", arguments: [id]))
    #expect((r["state"] as String) == "pending")
    try TodoTiming.apply(
      db, revision: r["revision"], output: .init(action: .schedule, explanation: r["raw"]), now: now
    )
  }
}

@Suite struct TodoTimingTests {
  @Test func arbitraryLanguageAlwaysWaitsForModel() throws {
    let (store, _) = try ReplanTests().fixture()
    let now = bj("2026-12-09 08:30")
    for text in [
      "以后", "之后有空再说吧。", "暂不安排", "先不排了", "以后再看", "有空再说", "下午三点以后", "以后每周三", "今天有空时排一下", "明天下午",
      "一小时之后", "15:30", "下周一有空再说", "忙完那个再戳我🪁", "不是说暂缓，照旧",
    ] {
      try InboxStore(store).retimeTodo("t1", when: text, now: now)
      try store.writer.read { db in
        #expect(try TodoTiming.deferredIDs(db).contains("t1"))
        let rev = try #require(try String.fetchOne(db, sql: "SELECT revision FROM todo_intents"))
        #expect(try TodoTiming.prepare(db, revision: rev, now: now)?.message == text)
      }
    }
    #expect(
      SchemaCheck.strictProblems(
        try JSONSerialization.jsonObject(with: Data(TimingTask.outputSchema.utf8))
      ).isEmpty)
  }

  @Test func contextAndDependencyAreRechecked() throws {
    let (store, project) = try ReplanTests().fixture()
    let now = bj("2026-12-09 08:29")
    try InboxStore(store).retimeTodo("t1", when: "等那个弄完", now: now)
    try store.writer.write { db in
      func rev() throws -> String {
        try #require(try String.fetchOne(db, sql: "SELECT revision FROM todo_intents"))
      }
      let old = try rev()
      try TodoTiming.apply(
        db, revision: old, output: .init(action: .clarify, explanation: "指哪个？"), now: now)
      try TodoTiming.request(db, id: "t1", text: "线A", now: now)
      try TodoTiming.apply(
        db, revision: old, output: .init(action: .schedule, explanation: "旧的"), now: now)
      let input = try #require(try TodoTiming.prepare(db, revision: rev(), now: now))
      #expect(input.history.first?.contains("指哪个？") == true)
      try TodoTiming.apply(
        db, revision: rev(),
        output: .init(
          action: .wait, explanation: "等线A完成", review_at: "2026-12-09 08:30",
          after_project: project.id), now: now)
      let later = now.addingTimeInterval(60)
      #expect(try TodoTiming.prepare(db, revision: rev(), now: later) == nil)
      try db.execute(
        sql: "UPDATE spheres SET completed_at=? WHERE id=?", arguments: [later.unix, project.id])
      #expect(try TodoTiming.prepare(db, revision: rev(), now: now) == nil)
      #expect(try TodoTiming.prepare(db, revision: rev(), now: later)?.previousCondition == "等线A完成")
      #expect(try TodoTiming.deferredIDs(db).contains("t1"))
      try TodoTiming.apply(
        db, revision: rev(), output: .init(action: .schedule, explanation: "线A已完成，今天可排"), now: later
      )
      #expect(try !TodoTiming.deferredIDs(db).contains("t1"))
    }
  }

  @Test func runnerUsesModelEvenForFormerKeyword() async throws {
    let (store, _) = try ReplanTests().fixture()
    let backend = FakeBackend { _ in
      #"{"action":"clarify","explanation":"等什么条件？","review_at":null,"after_project":null}"#
    }
    let core = await AppCore(db: store, backend: backend, archiveRoot: nil)
    try InboxStore(store).retimeTodo("t1", when: "以后")
    let revision = try await store.writer.read {
      try #require(try String.fetchOne($0, sql: "SELECT revision FROM todo_intents"))
    }
    _ = try await TimingJob(db: store, runner: core.runner, queue: core.queue).handle(
      .init(id: 1, kind: TimingJob.kind, priority: 30, payload: revision, attempts: 1))
    #expect(backend.requests.first?.prompt.contains("以后") == true)
    let state = try await store.writer.read {
      try String.fetchOne($0, sql: "SELECT state FROM todo_intents")
    }
    #expect(state == "clarify")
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
      let rev = try #require(try String.fetchOne(db, sql: "SELECT revision FROM todo_intents"))
      try TodoTiming.apply(
        db, revision: rev, output: .init(action: .manual, explanation: "等用户主动恢复"), now: later)
      #expect(
        try TodoTiming.prepare(db, revision: rev, now: later.addingTimeInterval(86400 * 8)) == nil)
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
    try modelSchedules(store, id: "t1", now: next)
    try store.writer.read { db in
      #expect(try Replan.reason(db, now: next) == "用户改了待办的时间")
      let p = try Replan.prepare(db, now: next, reason: "time")
      #expect(p.input.todos.first?.when_hint == "下午三点以后")
      #expect(p.input.todos.first?.user_said == true)
      #expect(try TodayReader.snapshot(db, now: next).todos.first?.awaitingReplan == true)
    }
  }
}

extension TodoTimingTests {
  @Test func typedUpdatesAndCorrectionProposalsStayScoped() async throws {
    let (store, _) = try ReplanTests().fixture()
    let entries = ["typed", "paste", "typed", "typed", "paste"].enumerated().map {
      Entry(
        createdAt: Date().addingTimeInterval(Double($0.offset)), kind: .text,
        text: "输入 \($0.offset)", source: $0.element)
    }
    try await store.writer.write { db in for entry in entries { try entry.insert(db) } }
    var items = entries.map {
      QuickTidy.OutItem(
        entry_id: $0.id, sphere_id: nil, proposed_sphere_name: nil, title: "测试", summary: "",
        next_step: nil, tags: [], content_read: true)
    }
    for index in [0, 1] {
      items[index].retime_step_id = "t1"
      items[index].next_step = "重复"
      items[index].completed_step_ids = ["t1"]
    }
    items[2].next_step = "等反馈"
    items[2].conditional_timing = true
    for index in [3, 4] { items[index].correction = .init(minutes: 12, target: "leisure") }
    let reply = try JSON.string(QuickTidy.Output(items: items))
    let backend = FakeBackend { _ in reply }
    let runner = LLMRunner(db: store, backend: backend, archiveRoot: nil)
    _ = try await QuickTidyJob(db: store, runner: runner).handle(
      Job(id: 1, kind: QuickTidyJob.kind, priority: 30, payload: "{}", attempts: 0))
    #expect(backend.requests.first?.prompt.contains("买票") == true)
    try await store.writer.read { db throws -> Void in
      #expect(
        try String.fetchOne(db, sql: "SELECT raw FROM todo_intents WHERE step='t1'") == "输入 0")
      #expect(
        try Int.fetchOne(db, sql: "SELECT count(*) FROM next_steps WHERE done_at IS NULL") == 2)
      #expect(try TodoTiming.deferredIDs(db).count == 2)
      #expect(
        try String.fetchAll(
          db, sql: "SELECT entry_id FROM entry_tidies WHERE correction IS NOT NULL") == [
            entries[3].id
          ])
      #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM plan_blocks") == 0)
    }
  }

  @Test func malformedAnswerCannotScheduleOrLoop() async throws {
    let (store, _) = try ReplanTests().fixture()
    let backend = FakeBackend { _ in "invalid" }
    let core = await AppCore(db: store, backend: backend, archiveRoot: nil)
    try InboxStore(store).retimeTodo("t1", when: "按之前讲的来")
    let revision = try await store.writer.read {
      try #require(try String.fetchOne($0, sql: "SELECT revision FROM todo_intents"))
    }
    let job = Job(id: 1, kind: TimingJob.kind, priority: 30, payload: revision, attempts: 1)
    await #expect(throws: (any Error).self) {
      _ = try await TimingJob(db: store, runner: core.runner, queue: core.queue).handle(job)
    }
    try await store.writer.read { db throws -> Void in
      #expect(try String.fetchOne(db, sql: "SELECT state FROM todo_intents") == "failed")
      #expect(try TodoTiming.prepare(db, revision: revision, now: Date()) == nil)
      #expect(try TodoTiming.deferredIDs(db).contains("t1"))
    }
  }
}

extension TodoTimingTests {
  @Test func missingReviewTimeIsReturnedToModelForRepair() async throws {
    let store = try AppDatabase.inMemory()
    let backend = QuotaFake(reset: Date(), enforces: false) { request, attempt in
      if attempt == 1 {
        return #"{"action":"wait","explanation":"待复核","review_at":null,"after_project":null}"#
      }
      #expect(request.prompt.contains("wait 必须给出下一次复核"))
      return
        #"{"action":"wait","explanation":"待复核","review_at":"2026-12-15 10:00","after_project":null}"#
    }
    backend.back = true
    let input = TimingTask.Input(
      task: "读资料", saidAt: "2026-12-14 10:00", message: "稍后再议",
      history: [], previousCondition: nil, now: "2026-12-14 10:00", context: "", projects: [:])
    let runner = LLMRunner(db: store, backend: backend, archiveRoot: nil)
    let result = try await runner.run(TimingTask(), input)
    #expect(backend.calls == 2)
    #expect(result.output.review_at == "2026-12-15 10:00")
  }
}

extension TodoTimingTests {
  @Test func silenceRequiresIndependentAgreement() async throws {
    let (store, _) = try ReplanTests().fixture()
    let backend = FakeBackend { request in
      if request.prompt.contains("撤销了今后所有主动提醒") {
        #expect(!request.prompt.contains("第一轮的猜测"))
        return
          #"{"action":"wait","explanation":"仅推迟","review_at":"2027-01-01 10:00","after_project":null}"#
      }
      return #"{"action":"manual","explanation":"第一轮的猜测","review_at":null,"after_project":null}"#
    }
    let core = await AppCore(db: store, backend: backend, archiveRoot: nil)
    try InboxStore(store).retimeTodo("t1", when: "以后")
    let rev = try await store.writer.read {
      try #require(try String.fetchOne($0, sql: "SELECT revision FROM todo_intents"))
    }
    let job = TimingJob(db: store, runner: core.runner, queue: core.queue)
    _ = try await job.handle(
      .init(id: 1, kind: TimingJob.kind, priority: 30, payload: rev, attempts: 0))
    #expect(backend.requests.count == 2)
    let state = try await store.writer.read {
      try String.fetchOne($0, sql: "SELECT state FROM todo_intents WHERE review IS NOT NULL")
    }
    #expect(state == "wait")
  }
}
