import Foundation
import GRDB
import Testing
@testable import MDACore

/// Real codex call on an in-memory DB: does the model tag intents and leave unrelated material unassigned?
/// Run with MDA_LIVE=1 swift test --filter LiveIntentTests (skipped otherwise).
@Suite struct LiveIntentTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MDA_LIVE"] == "1"))
    func liveQuickTidyIntents() async throws {
        let db = try AppDatabase.inMemory()
        let spheres = ["Kaggle 竞赛", "杂务", "量化策略研究", "Agent 研究"].enumerated()
            .map { Sphere(name: $0.element, status: .active, slot: $0.offset) }
        let texts = [
            "编程提示词：You are a senior engineer. Always write tests first, keep functions small, explain trade-offs briefly.",
            "明天下午 3 点前回完 Kaggle 主办方的邮件",
            "晚上 10 点后别给我排工作",
            "今天我在 Kaggle 上花了多少时间？",
            "20 分钟后提醒我喝水",
            "一个想法：attention 可视化能不能做成按周的热力图",
        ]
        let entries = texts.map { Entry(kind: .text, text: $0) }
        try await db.writer.write { db in for s in spheres { try s.insert(db) }; for e in entries { try e.insert(db) } }
        let runner = LLMRunner(db: db, backend: CodexCLIBackend(), archiveRoot: nil)
        let input = QuickTidy.Input(
            now: BeijingTime.iso(Date()),
            items: entries.map { .init(entryId: $0.id, kind: "text", text: $0.text, url: nil, imageIndex: nil) },
            spheres: spheres.map { .init(id: $0.id, name: $0.name, status: "active") },
            profile: [], imagePaths: [],
            recentTime: ["\(DayKey.string(for: Date()))（今天，到现在）：在电脑前 6.4h；杂务 2.0h · 量化策略研究 0.5h · Kaggle 竞赛 0.6h"])
        let out = try await runner.run(QuickTidy(), input).output
        let name = Dictionary(uniqueKeysWithValues: spheres.map { ($0.id, $0.name) })
        for (e, i) in zip(entries, out.items) {
            print("LIVE \(e.text!.prefix(16)) | intents=\(i.intents ?? []) line=\(i.sphere_id.flatMap { name[$0] } ?? "-") proposed=\(i.proposed_sphere_name ?? "-") next=\(i.next_step ?? "-") remind=\(i.remind_at ?? "-") due=\(i.due_at ?? "-") pref=\(i.preference ?? "-") answer=\(i.answer ?? "-")")
        }
        let note = try #require(out.items.first { $0.entry_id == entries[0].id })
        #expect(note.sphere_id == nil && (note.intents ?? []).contains("note"))
    }
}
