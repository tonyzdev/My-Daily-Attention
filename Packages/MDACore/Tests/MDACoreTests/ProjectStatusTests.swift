import Foundation
import GRDB
import Testing

@testable import MDACore

@Suite struct ProjectStatusTests {
  let now = bj("2026-12-15 16:08")
  func fact(
    _ phase: ProjectProgress.Phase, _ text: String, id: String = "task", line: String = "p",
    ago: Double = 0
  ) -> ProjectProgress {
    .init(
      line: line, id: id, source: "test", phase: phase, actor: .agent,
      next: phase == .decision ? .user : .unknown, time: now.addingTimeInterval(-ago), detail: text,
      destination: .project)
  }

  @Test func oldDecisionCannotResurface() {
    let tree = SphereHierarchy([])
    let decision = fact(.decision, "选择版本", ago: 2)
    let run = fact(.running, "测试互动效果")
    #expect(decision.needsUser)
    #expect(!run.needsUser)
    #expect(
      ProjectProgress.select([run, decision], card: "p", expanded: true, hierarchy: tree, now: now)
        == run)
    #expect(run.rendered(subject: nil, child: "宠物互动").hasPrefix("AI 正在测试互动效果"))
    let queued = fact(.queued, "生成模型")
    #expect(!queued.needsUser && !queued.text.contains("正在"))
    let done = fact(.completed, "模型生成", id: "step", ago: 10)
    #expect(run.rendered(subject: nil, child: nil, preceding: done) == "已完成模型生成，AI 正在测试互动效果")
  }

  @Test func expiryAndReports() throws {
    var phase = Delegation.Phase.active
    func read(_ time: Date) -> ProjectProgress? {
      let item = Delegation(
        id: "x", number: 17, title: "测试", created: now.unix - 100, changed: now.unix, phase: phase,
        line: "p")
      return ProjectProgress.delegation(item, now: time, dayStart: TodayReader.dayStart(for: now))
    }
    #expect(read(now)?.phase == .running)
    #expect(read(now.addingTimeInterval(121)) == nil)
    phase = .success
    #expect(read(now)?.phase == .reported)
    #expect(read(now)?.needsUser == false)
    phase = .paused
    #expect(read(now)?.needsUser == false)
    let blocked = AgentActivity(
      client: "Claude", session: "a", folder: "/demo", phase: .blocked, time: now, detail: "等待远端")
    #expect(ProjectProgress.agent(blocked, line: "p", now: now, dayStart: now)?.needsUser == false)
  }

  @Test func restoreConfirmedMemoryOnly() throws {
    let db = try AppDatabase.inMemory()
    try db.writer.write { db throws -> Void in
      try Sphere(id: "p", name: "Group", status: .active, slot: 0).insert(db)
      let yesterday = now.addingTimeInterval(-86400)
      try ProjectMemory.add(
        db, sphere: "p", kind: .progress, text: "核验样本", now: yesterday, id: "fact")
      try ProjectMemory.add(db, sphere: "p", kind: .proposedProgress, text: "未确认", now: now)
      try ProjectMemory.add(
        db, sphere: "p", kind: .decision, text: "未来", now: now.addingTimeInterval(100))
      let s = try TodayReader.snapshot(db, now: now)
      #expect(s.projectMemory.count == 1)
      #expect(s.projectMemory.first?.text.contains("12-14") == true)
      #expect(s.projectMemory.first?.detail == "核验样本")
      try ProjectMemory.retire(db, note: "fact", now: now)
      #expect(try TodayReader.snapshot(db, now: now).projectMemory.isEmpty)
    }
  }

  @Test func linkingIsReversibleAndPreservesProject() throws {
    let store = try AppDatabase.inMemory()
    let a = fact(.running, "测试", id: "sky:1")
    let b = fact(.reported, "生成", id: "agent:1")
    try store.writer.write { db throws -> Void in
      try Sphere(id: "p", name: "Group", status: .active, slot: 0).insert(db)
      try ProjectMatter.join(db, a, b)
      let links = try #require(try ProjectMatter.links(db)["p"])
      #expect(links[a.id] != nil && links[a.id] == links[b.id])
      #expect(throws: SphereStore.Failure.self) {
        try ProjectMatter.join(db, a, fact(.running, "Other", id: "other", line: "q"))
      }
      try ProjectMatter.separate(db, b)
      #expect(try ProjectMatter.links(db)["p"]?[b.id] == nil)
    }
  }

  @Test func digestGroundingAndRevision() async throws {
    let a = fact(.running, "测试互动效果，记录错误")
    let b = fact(.reported, "生成模型", id: "b")
    let other = fact(.reported, "隐藏", id: "private", line: "q")
    func make(_ x: ProjectProgress) -> ProjectDigest.Request {
      .init(project: "测试", selected: x, others: [b, other])
    }
    let req = make(a)
    #expect(req.revision == make(fact(.running, a.detail, ago: 20)).revision)
    #expect(req.revision != make(fact(.paused, a.detail)).revision)
    #expect(req.input.facts.count == 2)
    let runner = LLMRunner(
      db: try AppDatabase.inMemory(),
      backend: FakeBackend { _ in
        #"{"subject":"测试互动效果","evidence":"测试互动效果，记录错误","related":[1]}"#
      }, archiveRoot: nil)
    let negative = make(fact(.running, "不要提交模型"))
    #expect(throws: LLMError.self) {
      try ProjectDigest().validate(
        .init(subject: "提交模型", evidence: "不要提交模型", related: []), for: negative.input)
    }
    let result = try await runner.run(ProjectDigest(), req.input)
    #expect(result.output.subject == "测试互动效果")
    #expect(throws: LLMError.self) {
      try ProjectDigest().validate(
        .init(subject: "已经通过", evidence: a.detail, related: []), for: req.input)
    }
    #expect(throws: LLMError.self) {
      try ProjectDigest().validate(
        .init(subject: a.detail, evidence: a.detail, related: [2]), for: req.input)
    }
    #expect(
      SchemaCheck.strictProblems(
        try JSONSerialization.jsonObject(with: Data(ProjectDigest.outputSchema.utf8))
      ).isEmpty)
  }
}
