import Foundation
import GRDB
import Testing

@testable import MDACore

@Suite struct ConversationReviewTests {
  let now = bj("2026-12-16 13:00")
  func rows(_ raw: String, _ client: String, includeUser: Bool = true) -> [String] {
    let a = AgentActivity(
      client: client, session: "a", folder: "/p", phase: .ended, time: now, detail: "")
    return AgentMonitor.conversationRows(
      Data(raw.utf8), activity: a, from: now.addingTimeInterval(-172800), to: now,
      includeUser: includeUser
    ).map(\.text)
  }
  @Test func codexProjection() {
    let input = """
      {"timestamp":"2026-12-16T04:00:00Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"等结果到了帮我再看"}]}}
      {"timestamp":"2026-12-16T04:00:01Z","type":"event_msg","payload":{"type":"user_message","message":"等结果到了帮我再看"}}
      {"timestamp":"2026-12-16T04:00:01Z","type":"event_msg","payload":{"type":"user_message","message":"参考 /Users/secret/a"}}
      {"timestamp":"2026-12-16T04:00:01Z","type":"event_msg","payload":{"type":"user_message","message":"密码 abcdef"}}
      {"timestamp":"2026-12-16T04:00:01Z","type":"response_item","payload":{"type":"function_call_output","output":"不要发工具结果"}}
      {"timestamp":"2026-12-13T04:00:00Z","type":"event_msg","payload":{"type":"task_complete","last_agent_message":"已过期的日志内容"}}
      {"timestamp":"2026-12-16T04:01:00Z","type":"event_msg","payload":{"type":"task_complete","last_agent_message":"本轮已结束，等你验收。"}}
      """
    #expect(rows(input, "Codex") == ["等结果到了帮我再看", "本轮已结束，等你验收。"])
    #expect(rows(input, "Codex", includeUser: false) == ["本轮已结束，等你验收。"])
  }
  @Test func claudeProjection() {
    let input = """
      {"timestamp":"2026-12-16T04:00:00Z","type":"user","cwd":"/p","message":{"role":"user","content":"等项目结束再看"}}
      {"timestamp":"2026-12-16T04:00:00Z","type":"user","cwd":"/p","message":{"content":[{"type":"tool_result","content":"不要发工具结果"}]}}
      {"timestamp":"2026-12-16T04:00:00Z","type":"user","cwd":"/q","message":{"content":"不要发其他项目"}}
      {"timestamp":"2026-12-16T04:00:00Z","type":"assistant","cwd":"/p","message":{"stop_reason":"end_turn","content":[{"type":"thinking","text":"排除推理内容"},{"type":"text","text":"好，等项目验收。"}]}}
      """
    #expect(rows(input, "Claude") == ["等项目结束再看", "好，等项目验收。"])
  }
  @Test(arguments: [true, false]) func confirmationAndDismissal(add: Bool) throws {
    let (store, line) = try ReplanTests().fixture()
    let text = "等作者交付后检查实验结果"
    let batch = ConversationBatch(
      line: line.id, project: line.name, existing: [],
      rows: [.init(client: "Claude", thread: "a", text: text, at: now, user: true)])
    let choice = ConversationReview.Choice(index: 0, title: "复查实验", condition: "等作者交付", quote: text)
    try store.writer.write { db in
      try ProjectMemory.link(db, sphere: line.id, path: "/p", now: now)
      let result = try batch.save(
        db,
        .init(items: [
          .init(index: 0, title: "错误内容", condition: "无法验证", quote: "根本不存在的引文"), choice, choice,
        ]), now: now)
      #expect(result.count == 1)
      #expect(try batch.cached(db) == result)
      #expect(try FollowUp.active(db).isEmpty)
      let item = try #require(result.first)
      try item.decide(db, add: add, now: now)
      #expect(try batch.cached(db)?.isEmpty == true)
      #expect(throws: FollowUp.Failure.self) { try item.decide(db, add: true, now: now) }
      #expect(try FollowUp.active(db).map(\.state) == (add ? [.proposed] : []))
      #expect(try ReminderPolicy.pending(db).isEmpty)
      try ProjectMemory.unlink(db, sphere: line.id, path: "/p")
      #expect(try batch.cached(db) == nil)
    }
  }
  @Test func cursorSurvivesToolFloodAndPartialLine() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let a = AgentActivity(
      client: "Codex", session: "a", folder: "/p", phase: .ended, time: now, detail: "")
    let first =
      #"{"timestamp":"2026-12-16T04:00:00Z","type":"event_msg","payload":{"type":"user_message","message":"等对比结果出来再复查"}}"#
    let last = first.replacingOccurrences(of: "等对比结果出来再复查", with: "结束后交给我验收")
    try Data((first + "\n" + String(repeating: "x", count: 7 * 1024 * 1024) + "\n" + last).utf8)
      .write(to: url)
    func read(_ c: AgentMonitor.Cursor) throws -> AgentMonitor.Cursor {
      let h = try FileHandle(forReadingFrom: url)
      defer { try? h.close() }
      return try AgentMonitor.advance(
        h, prior: c, activity: a, from: now.addingTimeInterval(-172800), now: now, includeUser: true
      )
    }
    let c = try read(.init())
    #expect(c.rows.map(\.text) == ["等对比结果出来再复查"])
    let out = try FileHandle(forWritingTo: url)
    try out.seekToEnd()
    try out.write(contentsOf: Data([10]))
    try out.close()
    let updated = try read(JSON.decode(AgentMonitor.Cursor.self, JSON.string(c)))
    #expect(try read(updated).rows.count == 2)
    try Data((last + "\n").utf8).write(to: url)
    #expect(try read(updated).rows.map(\.text) == ["结束后交给我验收"])
  }

  @Test func retainedUntilLaterEvidence() {
    let text = "等作者交付后检查实验结果"
    let prior = ConversationReview.Choice(index: 0, title: "复查实验", condition: "等作者交付", quote: text)
    let rows = (0...180).map { i in
      ConversationBatch.Evidence(
        client: "Codex", thread: "t", text: i == 0 ? text : "复核已经完成",
        at: now.addingTimeInterval(Double(i)), user: i == 0)
    }
    let b = ConversationBatch(line: "s", project: "实验", existing: [], rows: rows, prior: [prior])
    #expect(b.rows.first?.text == text)
    #expect(ConversationCheck.Output(keep: []).retain(prior, previous: true, rows: b.rows))
    #expect(
      ConversationCheck.Output(keep: [], resolved: [.init(index: 0, later: 1, quote: "错误的引文示例")])
        .retain(prior, previous: true, rows: b.rows))
    #expect(
      !ConversationCheck.Output(keep: [], resolved: [.init(index: 0, later: 1, quote: "复核已经完成")])
        .retain(prior, previous: true, rows: b.rows))
  }
}
