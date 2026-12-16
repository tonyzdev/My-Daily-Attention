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
}
