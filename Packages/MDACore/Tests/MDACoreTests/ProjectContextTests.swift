import Foundation
import GRDB
import Testing

@testable import MDACore

@Suite struct ProjectContextTests {
  let now = bj("2026-12-15 16:08")
  @Test func finalTextOnly() throws {
    let samples = [
      #"{"type":"event_msg","timestamp":"2026-12-15T08:00:01Z","payload":{"type":"task_complete","last_agent_message":"已完成方案比较。"}} "#,
      #"{"type":"event_msg","timestamp":"2026-12-15T08:01:01Z","payload":{"type":"task_complete","last_agent_message":"已完成密钥配置。"}} "#,
      #"{"type":"event_msg","timestamp":"2026-12-15T08:01:11Z","payload":{"type":"task_complete","last_agent_message":"查看 /Users/local/test"}} "#,
      #"{"type":"event_msg","timestamp":"2026-12-15T08:02:01Z","payload":{"type":"tool_result","last_agent_message":"全部提交完成。"}} "#,
      #"{"type":"event_msg","timestamp":"2026-12-15T08:03:01Z","payload":{"type":"task_complete","last_agent_message":"已开始试用原型。"}} "#,
      #"{"type":"event_msg","timestamp":"2026-12-15T08:30:01Z","payload":{"type":"task_complete","last_agent_message":"这是未来的结论。"}} "#,
    ]
    let result = AgentMonitor.turns(
      Data(samples.joined(separator: "\n").utf8), client: "Codex", folder: "x",
      from: now.addingTimeInterval(-600), to: now)
    #expect(result.map(\.text) == ["已完成方案比较。", "已开始试用原型。"])
    #expect(ProjectContext.excerpt("```\n不要发送这个工具结果\n```\n这是可以分享的结论。") == "这是可以分享的结论。")
  }
  @Test func linkedThreadAndConfirmedMemory() async throws {
    let db = try AppDatabase.inMemory()
    let context = try await db.writer.write { d -> ProjectContext in
      try Sphere(id: "p", name: "源项目", status: .active, slot: 0).insert(d)
      try Sphere(id: "q", name: "旁支", status: .active, slot: 1).insert(d)
      let t = now.addingTimeInterval(-100)
      try ProjectMemory.add(d, sphere: "p", kind: .progress, text: "等待验收原型", now: t)
      try ProjectMemory.add(d, sphere: "p", kind: .decision, text: "确认使用圆形图标", now: t)
      try ProjectMemory.add(d, sphere: "p", kind: .proposedDecision, text: "未经确认", now: t)
      try ProjectMemory.add(d, sphere: "p", kind: .blocker, text: "已撤回", now: t, id: "old")
      try ProjectMemory.retire(d, note: "old", now: now)
      var a = AgentActivity(
        client: "Codex", session: "alpha", folder: "/a", phase: .ended, time: t, detail: "")
      a.contextTurns = [.init(at: t, text: "讨论原型的布局间距"), .init(at: now, text: "未来的原型发布")]
      var b = AgentActivity(
        client: "Codex", session: "beta", folder: "/b", phase: .ended, time: t, detail: "")
      b.contextTurns = [.init(at: t, text: "无关的原型会话")]
      return ProjectContext(
        day: try TodayReader.snapshot(d, now: now), events: [a, b],
        bindings: ["/a": "p", "/b": "q"], memory: try ProjectContext.Memory.read(d, at: now))
    }
    let item = ProjectProgress(
      line: "p", id: "t", source: "测试", phase: .paused, actor: .agent,
      time: now.addingTimeInterval(-5), detail: "看原型", destination: .delegation)
    let req = ProjectDigest.Request(project: "源项目", selected: item, others: [], context: context)
    let input = try #require(req.input.context).joined()
    let aliasOnly = ProjectDigest.Request(
      project: "One Two Three App", selected: item, others: [], context: context)
    #expect(aliasOnly.sources("OTT").isEmpty)
    #expect(aliasOnly.sources("OTT 与 Other 原型").isEmpty)
    #expect(!aliasOnly.sources("原型").isEmpty)
    for good in ["等待验收", "圆形图标", "布局间距"] { #expect(input.contains(good)) }
    for bad in ["未来", "已撤回", "未经确认", "无关", "/a", "alpha"] { #expect(!input.contains(bad)) }
    let output = ProjectDigest.Output(subject: "原型的布局间距", evidence: "讨论原型的布局间距", related: [])
    try ProjectDigest().validate(output, for: req.input)

    #expect(throws: LLMError.self) {
      try ProjectDigest().validate(
        .init(subject: "已经发布", evidence: "讨论原型的布局间距", related: []), for: req.input)
    }
    for approved in [true, false] {
      let backend = FakeBackend { r in
        if r.prompt.contains("sameTurn") {
          return approved
            ? #"{"faithful":true,"sameTurn":true,"object":"原型的布局间距"}"#
            : #"{"faithful":true,"sameTurn":false,"object":""}"#
        }
        if r.prompt.contains("verb") { return #"{"kind":"action","verb":"看","object":"原型"}"# }
        return #"{"subject":"原型的布局间距","evidence":"讨论原型的布局间距","related":[]}"#
      }
      let runner = LLMRunner(db: db, backend: backend, archiveRoot: nil)
      let summary = try await req.refine(using: runner)
      #expect(req.title(summary, child: nil) == (approved ? "AI 暂停前在看原型的布局间距" : "AI 暂停前在看原型"))
      #expect(backend.requests.count == 3)
    }
    let hidden = try await db.writer.read {
      try Int.fetchOne(
        $0,
        sql:
          "SELECT COUNT(*) FROM llm_calls WHERE input_json='{}' AND prompt_text='' AND output_json IS NULL AND archive_dir IS NULL"
      )
    }
    #expect(hidden == 6)
  }
  @Test func attributionRequiresSpecificEvidence() throws {
    let task = DelegationMatch.Review()
    let inputs = [
      DelegationMatch.Review.Item(
        index: 2, title: "看原型", prior: [], candidates: ["甲": ["「甲」已确认：测试打印原型"]])
    ]
    let ok = DelegationMatch.Review.Match(index: 2, line: "甲", quote: "测试打印原型")
    try task.validate(.init(matches: [ok]), for: inputs)
    #expect(throws: LLMError.self) { try task.validate(.init(matches: [ok, ok]), for: inputs) }
    #expect(throws: LLMError.self) {
      try task.validate(.init(matches: [.init(index: 2, line: "乙", quote: "测试打印原型")]), for: inputs)
    }
    #expect(throws: LLMError.self) {
      try task.validate(.init(matches: [.init(index: 2, line: "甲", quote: "已经通过")]), for: inputs)
    }
    #expect(
      try SchemaCheck.strictProblems(
        JSONSerialization.jsonObject(with: Data(DelegationMatch.Review.outputSchema.utf8))
      ).isEmpty)
  }

  @Test func retainCitedObjectsAcrossRewordingAndPhaseChanges() async throws {
    let db = try AppDatabase.inMemory()
    try await db.writer.write { d in
      try Sphere(id: "p", name: "项目", status: .active, slot: 0).insert(d)
    }
    let day = try await db.todaySnapshot(now: now)
    let t = now.addingTimeInterval(-120)
    func context(_ text: String) -> ProjectContext {
      var event = AgentActivity(
        client: "Codex", session: "session", folder: "local", phase: .ended, time: t, detail: "")
      event.contextTurns = [.init(at: t, text: text)]
      return ProjectContext(day: day, events: [event], bindings: ["local": "p"])
    }
    func request(_ title: String, _ phase: ProjectProgress.Phase, _ quote: String, id: String = "x")
      -> ProjectDigest.Request
    {
      let item = ProjectProgress(
        line: "p", id: id, source: "Skydive", phase: phase, actor: .agent, time: now, detail: title,
        destination: .delegation)
      return .init(project: "项目", selected: item, others: [], context: context(quote))
    }
    let quote = "已打开 PR #91 的本地预览版"
    let original = request("等本地 PR 版本", .reported, quote)
    let backend = FakeBackend { r in
      if r.prompt.contains("sameTurn") {
        return #"{"faithful":true,"sameTurn":true,"object":"本地 PR 版本 PR #91"}"#
      }
      if r.prompt.contains("verb") { return #"{"kind":"wait","verb":"等","object":"本地 PR 版本"}"# }
      return #"{"subject":"PR #91","evidence":"已打开 PR #91 的本地预览版","related":[]}"#
    }
    let runner = LLMRunner(db: db, backend: backend, archiveRoot: nil)
    let first = try await original.refine(using: runner)
    let detail = try #require(first.detail)
    #expect(original.title(first, child: nil) == "Skydive 跟进了 PR #91 的本地版本")
    let paused = request("等本地 PR 版本", .paused, quote)
    let second = try await paused.refine(using: runner, retaining: detail)
    #expect(paused.title(second, child: nil) == "AI 暂停前在等 PR #91 的本地版本")
    #expect(backend.requests.count == 3)
    #expect(paused.title(paused.pending(detail), child: nil).contains("PR #91"))
    #expect(request("等本地 PR 版本", .paused, "其他记录").pending(detail) == nil)
    #expect(request("等本地 PR 版本", .paused, quote, id: "another").pending(detail) == nil)
    #expect(request("另一项工作", .paused, quote).pending(detail) == nil)
  }

  @Test func fallbackDoesNotDropEitherObject() {
    let result = ProjectDigest.Detail.combine("卡片空间", focus: "卡片的信息层级", proposed: "重新设计了卡片的信息层级")
    #expect(result.contains("卡片空间") && result.contains("卡片的信息层级"))
    #expect(!result.contains("重新设计"))
    let duplicate = ProjectDigest.Detail.combine("评审文档", focus: "评审文档", proposed: "评审文档评审文档")
    #expect(duplicate == "评审文档")
  }

  @Test func conflictingNumbersNeedIndependentEvidence() {
    let sources = ["已打开任务 BUG #31。", "另一个项目还在等 BUG #72。"]
    #expect(ProjectDigest.Request.reference(in: sources, for: "BUG 修复") == nil)
    #expect(ProjectDigest.Request.reference(in: sources, for: "PR 版本") == nil)
    #expect(ProjectDigest.Request.reference(in: [sources[0]], for: "BUG #44 修复") == nil)
    #expect(ProjectDigest.Request.reference(in: [sources[0]], for: "BUG 修复")?.subject == "BUG #31")
  }
}
