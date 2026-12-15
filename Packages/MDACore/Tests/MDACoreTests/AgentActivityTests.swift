import Foundation
import Testing
import GRDB
@testable import MDACore

@Suite struct AgentActivityTests {
    let now = bj("2026-12-09 08:30")
    let folder = "/tmp/Research"
    func parse(_ data: String, _ client: String = "Codex") throws -> AgentActivity {
        try #require(AgentLog.parse(Data(data.utf8), client: client, session: "s", folder: folder))
    }
    @Test func codexLifecycle() throws {
        let start = #"{"type":"event_msg","timestamp":"2026-12-09T00:28:00.000Z","payload":{"type":"task_started"}}"#
        let tool = #"{"type":"event_msg","timestamp":"2026-12-09T00:29:00.000Z","payload":{"type":"item_completed","item":{"type":"CommandExecution","status":"completed","aggregated_output":"请你确认"}}}"#
        let run = try parse(start + "\n" + tool)
        #expect(run.phase(at: now) == .running)
        #expect(run.detail.isEmpty)
        #expect(run.phase(at: now.addingTimeInterval(620)) == .stale)
        let end = #"{"type":"event_msg","timestamp":"2026-12-09T00:29:59Z","payload":{"type":"task_complete","last_agent_message":"校验通过。请确认是否提交。"}} "#
        #expect(try parse(end).phase == .decision)
        #expect(try parse(end.replacingOccurrences(of: "请确认是否提交。", with: "")).phase == .ended)
        #expect(try parse(end.replacingOccurrences(of: "请确认是否提交。", with: "无法继续")).phase == .blocked)
        #expect(try parse(end + "\n" + start).phase == .running)
        #expect(try parse(start.replacingOccurrences(of: "task_started", with: "turn_aborted")).phase == .interrupted)
    }

    @Test func reportedCompletionNeedsAnExplicitClaim() {
        #expect(AgentPhase.conclusion("任务已完成。已核对全部输出。") == .completed)
        #expect(AgentPhase.conclusion("任务已完成一部分，尚未验收。") == .ended)
        #expect(AgentPhase.conclusion("全部完成。请你确认是否发布。") == .decision)
        #expect(AgentPhase.conclusion("测试通过。") == .ended)
    }

    @Test func claudeLifecycle() throws {
        let ask = #"{"type":"assistant","cwd":"/tmp/Research","timestamp":"2026-12-09T00:23:45Z","message":{"stop_reason":"tool_use","content":[{"type":"tool_use","name":"AskUserQuestion","input":{"questions":[]}}]}}"#
        let answer = #"{"type":"user","cwd":"/tmp/Research","timestamp":"2026-12-09T00:24:45Z","message":{"content":[{"type":"tool_result","content":"sensitive"}]}}"#
        let final = #"{"type":"assistant","cwd":"/tmp/Research","timestamp":"2026-12-09T00:26:45Z","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"测试通过。"}]}}"#
        #expect(try parse(ask, "Claude").phase == .decision)
        let running = try parse(ask + "\n" + answer, "Claude")
        #expect(running.phase == .running && running.detail.isEmpty)
        let finished = try parse(final + "\n" + ask.replacingOccurrences(of: "/tmp/Research", with: "/other"), "Claude")
        let cancelled = #"{"type":"user","rowSource":"harness","cwd":"/tmp/Research","timestamp":"2026-12-09T00:27:45Z","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}"#
        #expect(try parse(final + "\n" + cancelled, "Claude").phase == .interrupted)
        let titled = try parse(final + "\n" + #"{"type":"custom-title","customTitle":"Sample"}"#, "Claude")
        #expect(titled.title == "Sample")
        #expect(finished.phase == .ended && finished.detail == "测试通过。")
        #expect(AgentLog.excerpt("password=unsafe\n/Users/other/file\n已结束") == "已结束")
    }

    @Test func scopedLocalScan() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(IDs.new())
        let codex = home.appendingPathComponent(".codex/sessions/2026/12/09")
        let claude = home.appendingPathComponent(".claude/projects/-tmp-Research")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: home) }
        for dir in [codex, claude] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let header = #"{"type":"session_meta","payload":{"cwd":"/tmp/Research"}}"#
        let start = #"{"type":"event_msg","timestamp":"2026-12-09T00:28:00Z","payload":{"type":"task_started"}}"#
        let end = #"{"type":"event_msg","timestamp":"2026-12-09T00:29:59Z","payload":{"type":"task_complete","last_agent_message":"ok"}}"#
        let file = codex.appendingPathComponent("run.jsonl")
        try Data((header + "\n" + start).utf8).write(to: file)
        try Data((header.replacingOccurrences(of: "/tmp/", with: "/other/") + "\n" + end).utf8).write(to: codex.appendingPathComponent("other.jsonl"))
        try Data(#"{"type":"assistant","cwd":"/tmp/Research","timestamp":"2026-12-09T00:26:45Z","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"done"}]}}"#.utf8).write(to: claude.appendingPathComponent("s.jsonl"))
        let index = home.appendingPathComponent(".codex/session_index.jsonl")
        try Data(#"{"id":"run","thread_name":"Check baseline"}"#.utf8).write(to: index)
        let scan = AgentMonitor(home: home)
        let t = Date()
        let first = await scan.scan(folders: [folder], now: t)
        #expect(first.first { $0.client == "Codex" }?.title == "Check baseline")
        #expect(first.count == 2 && first.contains { $0.phase == .running })
        try Data((header + "\n" + start + "\n" + end + "\n{").utf8).write(to: file)
        let second = await scan.scan(folders: [folder], now: t.addingTimeInterval(20))
        #expect(second.count == 2 && second.allSatisfy { $0.phase == .ended })
        #expect(await scan.scan(folders: [], now: t).isEmpty)
    }

    @Test func questionsRefreshBeforeFullScan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let dir = root.appendingPathComponent(".codex/sessions")
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        let file=dir.appendingPathComponent("test.jsonl")
        let t=Date()
        let time=ISO8601DateFormatter().string(from:t)
        var data = """
        {"type":"session_meta","payload":{"cwd":"/tmp/Research"}}
        {"type":"event_msg","timestamp":"\(time)","payload":{"type":"task_started"}}
        """
        try Data(data.utf8).write(to:file)
        let m=AgentMonitor(home:root)
        let first=await m.scan(folders:[folder],now:t)
        #expect(first.first?.phase == .running)
        data += "\n" + #"{"type":"response_item","timestamp":"\#(time)","payload":{"type":"function_call","name":"request_user_input_async","call_id":"id1"}}"#
        try Data(data.utf8).write(to:file)
        let pending=await m.scan(folders:[folder],now:t.addingTimeInterval(2))
        #expect(pending.first?.pendingQuestion != nil)
        data += "\n" + #"{"type":"event_msg","timestamp":"\#(time)","payload":{"type":"turn_aborted"}}"#
        try Data(data.utf8).write(to:file)
        let ended=await m.scan(folders:[folder],now:t.addingTimeInterval(4))
        #expect(ended.first?.phase == .interrupted && ended.first?.pendingQuestion == nil)
    }
}
