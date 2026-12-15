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
            ? #"{"faithful":true,"sameTurn":true}"# : #"{"faithful":true,"sameTurn":false}"#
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
}
