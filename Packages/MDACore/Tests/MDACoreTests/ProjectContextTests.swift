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
      a.contextTurns = [
        .init(at: t, text: "讨论原型的布局间距", explanation: "两个控件靠得太近，容易点错。"),
        .init(at: now, text: "未来的原型发布"),
      ]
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
            ? #"{"explains":true,"faithful":true,"sameTurn":true,"object":"原型的布局间距"}"#
            : #"{"explains":false,"faithful":true,"sameTurn":false,"object":""}"#
        }
        if r.prompt.contains("verb") { return #"{"kind":"action","verb":"看","object":"原型"}"# }
        return #"{"subject":"原型的布局间距","evidence":"讨论原型的布局间距","related":[]}"#
      }
      let runner = LLMRunner(db: db, backend: backend, archiveRoot: nil)
      let summary = try await req.refine(using: runner)
      #expect(req.title(summary, child: nil) == (approved ? "AI 暂停前在看原型的布局间距" : "AI 暂停前在看原型"))
      #expect(summary.detail?.explanation == (approved ? "两个控件靠得太近，容易点错。" : nil))
      #expect(backend.requests.last?.prompt.contains("两个控件靠得太近") == true)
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
      if r.prompt.contains("sameObject") { return #"{"sameObject":true}"# }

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

  @Test func explanationIsFromOneSafeReplyOnly() throws {
    let body = """
      我们在比较移动端的两版布局。
      ```
      **这段代码中的文字不应传出。**
      ```
      **路径是 /Users/demo/private**
      **包含密钥和不应发出的内容。**
      > **这是一段不相关的引用。**
      对照结果是**旧版按钮靠得太近，容易点错。**
      """
    let p = try #require(ProjectContext.passages(body))
    #expect(p.lead == "我们在比较移动端的两版布局。")
    #expect(p.explanation == "旧版按钮靠得太近，容易点错。")
    #expect(ProjectContext.passages("这是之前的一段文字。\n另外一项无关工作已提交。")?.explanation == nil)
  }

  @Test func explanationSurvivesReopenOnlyWithOriginalEvidence() async throws {
    let db = try AppDatabase.inMemory()
    try await db.writer.write {
      try Sphere(id: "p", name: "项目", status: .active, slot: 0).insert($0)
    }
    let day = try await db.todaySnapshot(now: now)
    let quote = "讨论原型的布局间距"
    let reason = "两个控件靠得太近，容易点错。"
    func request(_ why: String) -> ProjectDigest.Request {
      var a = AgentActivity(
        client: "Codex", session: "s", folder: "local", phase: .ended, time: now, detail: "")
      a.contextTurns = [.init(at: now, text: quote, explanation: why)]
      let context = ProjectContext(day: day, events: [a], bindings: ["local": "p"])
      let item = ProjectProgress(
        line: "p", id: "activity:record", source: "归纳", phase: .observed, actor: .unknown,
        time: now, detail: "看原型", destination: .project)
      return .init(project: "项目", selected: item, others: [], context: context)
    }
    let req = request(reason)
    let detail = ProjectDigest.Detail(
      key: req.detailKey, focus: "布局间距", quote: quote, object: "原型", merged: "原型的布局间距",
      explanation: reason)
    let out = ProjectDigest.Output(
      subject: "看了原型的布局间距", evidence: quote, related: [], detail: detail,
      frame: .init(kind: .action, verb: "看", object: "原型"))
    let saved = try #require(ProjectRecall(req, output: out))
    try await db.writer.write { d in
      #expect(try saved.save(d))
      let payload = try #require(try String.fetchOne(d, sql: "SELECT payload FROM project_recall"))
      #expect(!payload.contains(reason) && !payload.contains(quote))
    }
    let r = try await db.writer.read { try ProjectRecall.read($0).first }
    #expect(r?.restore(req)?.detail?.explanation == reason)
    let changed = request("新的补充内容不应沿用旧依据。")
    #expect(changed.revision != req.revision)
    #expect(r?.restore(changed)?.detail?.explanation == nil)
    #expect(r?.restore(changed)?.detail?.focus == "布局间距")
  }

  @Test func secondLookNeedsAnUnambiguousObjectAndQualifier() throws {
    func check(_ text: String, more: Bool = false) -> ReferenceCheck.Input? {
      var choices = ["示例项目": ["同一会话：" + text]]
      if more { choices["另一项目"] = ["同一会话：" + text] }
      return DelegationMatch.referenceCheck(
        for: .init(index: 1, title: "找移动版 BUG", prior: [], candidates: choices))?.input
    }
    #expect(check("刚定位了移动版的 BUG #183")?.reference == "BUG #183")
    #expect(check("已经关闭了 BUG #183") == nil)
    #expect(check("移动版的 BUG #183 和 BUG #204") == nil)
    #expect(check("刚定位了移动版的 BUG #183", more: true) == nil)
    #expect(
      try SchemaCheck.strictProblems(
        JSONSerialization.jsonObject(with: Data(ReferenceCheck.outputSchema.utf8))
      ).isEmpty)
  }

  @Test func partialStatsAndStrippedQualifiersAreNotExplanations() {
    let lead = "我们讨论了这个项目的分组。"
    #expect(ProjectContext.passages(lead + "\n汇总 **12 小时 50 分钟的在场活动**")?.explanation == nil)
    #expect(ProjectContext.passages(lead+"\n**v1.3 已经发布，正在安装中。**")?.explanation == nil)
    let quote = "介绍了两种不使用滑块的方案。"
    #expect(!ProjectDigest.Request.coversObservedObject("滑块方案", focus: "滑块", citation: quote))
    #expect(
      ProjectDigest.Request.coversObservedObject("滑块方案", focus: "两种不使用滑块的方案", citation: quote))
  }

  @Test func localReadingAidDoesNotAssertAnAnswer() async throws {
    let db = try AppDatabase.inMemory()
    try await db.writer.write {
      try Sphere(id: "p", name: "项目", status: .active, slot: 0).insert($0)
    }
    let day = try await db.todaySnapshot(now: now)
    func make(_ age: Double) -> ProjectDigest.Request {
      var a = AgentActivity(
        client: "Codex", session: "s", folder: "local", phase: .ended, time: now, detail: "")
      a.contextTurns = [
        .init(
          at: now.addingTimeInterval(-age), text: "检查原型中的字体，原型中的注释太小了。",
          explanation: "在小窗口打开时，字号就看不清了。")
      ]
      let context = ProjectContext(day: day, events: [a], bindings: ["local": "p"])
      let item = ProjectProgress(
        line: "p", id: "sky:one", source: "Skydive", phase: .reported, actor: .agent, time: now,
        detail: "看原型", destination: .delegation)
      return .init(project: "项目", selected: item, others: [], context: context)
    }
    let out = ProjectDigest.Output(
      subject: "看了原型", evidence: "看原型", related: [],
      frame: .init(kind: .action, verb: "看", object: "原型"))
    #expect(make(3).nearbyReply(for: out)?.explanation == "在小窗口打开时，字号就看不清了。")
    var topicOnly = out
    topicOnly.detail = .init(
      key: make(3).detailKey, focus: "字体", quote: "原型中的字体", object: "原型", merged: "原型中的字体")
    #expect(make(3).nearbyReply(for: topicOnly)?.explanation == "在小窗口打开时，字号就看不清了。")
    topicOnly.detail?.explanation = "在小窗口打开时，字号就看不清了。"
    #expect(make(3).nearbyReply(for: topicOnly) == nil)
    #expect(make(3).nearbyReply(for: nil) == nil)
    #expect(make(901).nearbyReply(for: out) == nil)
    #expect(make(-1).nearbyReply(for: out) == nil)
    #expect(make(3).title(out, child: nil) == "Skydive 看了原型")
  }
}
