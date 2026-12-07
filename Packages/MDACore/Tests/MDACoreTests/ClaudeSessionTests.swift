import Foundation
import GRDB
import Testing
@testable import MDACore

@Suite struct ClaudeSessionTests {
    @Test func titleToWorkspace() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mda-cs-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("acct/profile")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func write(_ name: String, _ d: [String: Any]) throws {
            try JSONSerialization.data(withJSONObject: d).write(to: dir.appendingPathComponent("local_\(name).json"))
        }
        // Worktree session: the repo (originCwd), not the worktree folder.
        try write("a", ["title": "Wiki最新进展概览", "cwd": "/u/a-share-quant/.claude/worktrees/x-1", "originCwd": "/u/a-share-quant", "lastActivityAt": 10])
        try write("b", ["title": "实现 MDA", "cwd": "/u/My-Daily-Attention", "lastActivityAt": 5])
        // Same title elsewhere: the most recently active wins.
        try write("c", ["title": "实现 MDA", "cwd": "/u/old", "lastActivityAt": 1])
        try write("d", ["title": "实现 MDA2", "folderPlace": ["cwd": "/u/w/x", "origin": ["cwd": "/u/repo"]]])
        // What the desktop app actually writes for worktree sessions: originCwd is the worktree too.
        try write("e", ["title": "研究 wiki", "cwd": "/u/quant/.claude/worktrees/vigilant-1", "originCwd": "/u/quant/.claude/worktrees/vigilant-1",
                        "folderPlace": ["cwd": "/u/quant/.claude/worktrees/vigilant-1", "origin": ["cwd": "/u/quant"]]])
        try write("f", ["title": "只有路径", "originCwd": "/u/proj/.claude/worktrees/w-2"])
        let idx = ClaudeSessionIndex(roots: [root])
        #expect(idx.workspace(forWindowTitle: "研究 wiki - Claude Code") == "quant")
        #expect(idx.workspace(forWindowTitle: "只有路径 - Claude Code") == "proj")
        #expect(idx.workspace(forWindowTitle: "Wiki最新进展概览 - Claude Code") == "a-share-quant")
        #expect(idx.workspace(forWindowTitle: "实现 MDA - Claude Code") == "My-Daily-Attention")
        #expect(idx.workspace(forWindowTitle: "实现 MDA2 - Claude Code") == "repo")
        #expect(idx.workspace(forWindowTitle: "Claude") == nil)
        #expect(idx.workspace(forWindowTitle: "没有这个会话 - Claude Code") == nil)
    }

    @Test func workspaceReachesSubtitle() throws {
        var seg = ActivitySegmenter()
        let t0 = Date(timeIntervalSince1970: 3_000_000)
        var s = ActivitySample(at: t0, bundleID: "com.anthropic.claudefordesktop", appName: "Claude", windowTitle: "Wiki最新进展概览 - Claude Code")
        s.workspace = "a-share-quant"
        var out = seg.ingest(s)
        s.at = t0.addingTimeInterval(30); out += seg.ingest(s)
        out += seg.stop(at: t0.addingTimeInterval(90))
        #expect(out.first?.extra["workspace"] == "a-share-quant")
        let db = try AppDatabase.inMemory()
        try db.writer.write { db in for d in out { try d.insert(db) } }
        let b = try #require(try db.writer.write { try SubtitleBatcher.cut($0, until: t0.addingTimeInterval(100)) })
        #expect(b.lines[0].text.contains("工作区 a-share-quant"))
    }
}
