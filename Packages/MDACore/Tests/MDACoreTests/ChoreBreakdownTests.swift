import Foundation
import GRDB
import Testing

@testable import MDACore

@Suite struct ChoreBreakdownTests {
  let now = bj("2026-12-16 03:20")
  func block(
    _ seconds: Double, kind: ActivityKind = .communication, source: String = "private_app",
    title: String = "private title", line: String? = "c", ago: Double = 0
  ) -> TimelineBlock {
    .init(
      id: IDs.new(), lane: .actual, start: now.addingTimeInterval(-seconds - ago),
      end: now.addingTimeInterval(-ago),
      sphereId: line, colorToken: nil, title: title, isAway: kind == .away, activityKind: kind,
      source: source, isFocus: false)
  }
  @Test func privateTimeLocalOnlyAndNoDoubleCounting() throws {
    var plan = block(90)
    plan.lane = .plan
    let input = [
      plan, block(60, line: "other"), block(120, line: nil), block(20, kind: .away), block(0),
      block(882, ago: 180), block(60, kind: .upkeep, source: "ai_quick", title: "整理窗口", ago: 120),
      block(120, kind: .upkeep, source: "daydream", title: "整理窗口"),
    ]
    let summary = try #require(Chores.Breakdown(input, line: "c"))
    #expect(summary.hasPrivateActivity)
    #expect(summary.categories.map(\.seconds) == [882, 180])
    #expect(summary.activities.map(\.title) == ["整理窗口"])
    #expect(summary.activities.first?.seconds == 180)
    #expect(summary.last == now)
    #expect(Chores.Breakdown([block(882)], line: "c")?.summary == "日常沟通 15 分钟")
    #expect(Chores.Breakdown([block(10, kind: .upkeep)], line: "c")?.activities.isEmpty == true)
    #expect(Chores.Breakdown([block(22, kind: .leisure)], line: "c") == nil)
  }
  @Test func staleErrandIsNotCurrentProgress() throws {
    let store = try AppDatabase.inMemory()
    var day = try store.writer.read { try TodayReader.snapshot($0, now: now) }
    let names = ["c": "杂务", "p": "设计"]
    day.projectMemory = names.keys.map {
      .init(
        line: $0, id: "memory:" + $0, source: "项目记录", phase: .completed, actor: .user,
        time: now.addingTimeInterval(-8 * 86400), detail: "旧任务", destination: .project,
        recovery: true)
    }
    let empty = ProjectProgress.cardRecords(day: day, names: names, isToday: true)
    #expect(empty.map(\.line) == ["p"])
    day.actual = [block(882)]
    let items = ProjectProgress.cardRecords(day: day, names: names, isToday: true)
    func pick(_ extra: [ProjectProgress]) -> ProjectProgress? {
      ProjectProgress.select(
        items + extra, card: "c", expanded: true, hierarchy: day.hierarchy, now: now)
    }
    #expect(pick([])?.rendered(subject: nil, child: nil) == "日常沟通 15 分钟")
    let action = ProjectProgress(
      line: "c", id: "request", source: "Agent", phase: .decision, actor: .agent, next: .user,
      time: now.addingTimeInterval(-120), detail: "是否继续", destination: .project)
    #expect(pick([action]) == action)
    #expect(day.projectMemory.count == 2)
  }
}
