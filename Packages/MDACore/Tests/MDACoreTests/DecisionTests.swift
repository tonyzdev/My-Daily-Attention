import Foundation
import GRDB
import Testing
@testable import MDACore

@Suite struct DecisionTests {
    let now = bj("2026-12-09 08:30")

    func fixture() throws -> (AppDatabase, Sphere) {
        let (store, line) = try ReplanTests().fixture()
        try store.writer.write { db in
            let d = Derivation(kind: "plan", producer: .daydream, scopeStart: now.unix, scopeEnd: now.unix + 7200, createdAt: now)
            try d.insert(db)
            try ReplanTests().block(db, d, "2026-12-09 09:00", "2026-12-09 09:30", sphere: line.id, source: "daydream", focus: true, id: "plan")
        }
        return (store, line)
    }

    @Test func suggestionIsNotACommitmentAndRejectingCanBeUndone() throws {
        let (store, line) = try fixture()
        try store.writer.write { db in
            func read() throws -> TodaySnapshot { try TodayReader.snapshot(db, now: now) }
            let before = try read()
            #expect(before.plan.first?.suggested == true)
            #expect(before.active.first?.plannedSeconds == 0)
            try PlanAcks.choose(db, blockID: "plan", accept: false, at: now)
            #expect(try read().plan.isEmpty)
            try PlanAcks.restore(db, blockID: "plan", wasSuggestion: true, at: now)
            #expect(try read().plan.first?.suggested == true)
            try PlanAcks.ackBlock(db, blockID: "plan", at: now)
            #expect(try read().perSphere[line.id]?.plannedSeconds == 1800)
        }
    }

    @Test func waitingPausesSuggestionsAndArchivedTitleCannotReturnUnlinked() throws {
        let (store, line) = try fixture()
        try store.writer.write { db in
            try ProjectBrief(goal: "整理访谈", waiting: "等回复").save(db, sphere: line.id, now: now)
            #expect(try TodayReader.snapshot(db, now: now).plan.isEmpty)
            let prepared = try Replan.prepare(db, now: now, reason: "测试")
            #expect(!prepared.active.contains(line.id))
            #expect(prepared.input.secretary?.contains("等回复") == true)
            try ProjectBrief(goal: "整理访谈").save(db, sphere: line.id, now: now)
            #expect(try TodayReader.snapshot(db, now: now).plan.count == 1)
        }
        try SphereStore(store).complete(line.id, now: now)
        try store.writer.write { db in
            #expect(try TodayReader.snapshot(db, now: now).plan.isEmpty)
            let d = Derivation(kind: "plan", producer: .aiQuick, scopeStart: now.unix, scopeEnd: now.unix + 7200, createdAt: now.addingTimeInterval(30))
            try d.insert(db)
            try ReplanTests().block(db, d, "2026-12-09 09:00", "2026-12-09 09:30", sphere: nil, source: "ai_quick")
            #expect(try TodayReader.snapshot(db, now: now).plan.isEmpty)
        }
    }

    @Test func exclusionSplitsAnInferredRunButManualCorrectionSurvives() throws {
        let db = try AppDatabase.inMemory()
        let a = Sphere(name: "写作", status: .active, slot: 0)
        let b = Sphere(name: "杂务", status: .active, slot: 1)
        try db.writer.write { db in
            try a.insert(db); try b.insert(db)
            let start = now.addingTimeInterval(-600)
            let left = start.addingTimeInterval(200), right = start.addingTimeInterval(400)
            try SegmentDraft(start: left, end: right, bundleID: "chat", appName: "聊天", windowTitle: nil, url: nil, tabTitle: nil, event: "continue", idleSeconds: nil, extra: [:]).insert(db)
            try AttentionRules.setPrivate(db, app: "聊天", excluded: true)
            try AttentionRules.correct(db, start: left, end: left.addingTimeInterval(20), sphereID: a.id, now: now)
            let d = Derivation(kind: "attribution", producer: .daydream, scopeStart: start.unix, scopeEnd: now.unix, createdAt: now.addingTimeInterval(1))
            try d.insert(db)
            try db.execute(sql: "INSERT INTO attributed_runs(id,derivation_id,start_at,end_at,sphere_id) VALUES ('r',?,?,?,?)", arguments: [d.id,start.unix,now.unix,a.id])
            let day = DayPeriod(day: "2026-12-09", start: start, end: now)
            let snap = try TodayReader.snapshot(db, now: now, period: day)
            #expect(snap.perSphere[a.id]?.actualSeconds == 420)
            #expect(snap.perSphere[b.id]?.actualSeconds == 180)
            #expect(snap.stats.atComputerSeconds == 600)
            #expect(snap.perSphere[a.id]?.longestRunSeconds == 220)
            try AttentionRules.setPrivate(db, app: "聊天", excluded: false)
            #expect(try TodayReader.snapshot(db, now: now, period: day).perSphere[a.id]?.actualSeconds == 600)
        }
    }

    @Test func recallDoesNotFileOrMatchGenericAppNames() throws {
        let (store, line) = try fixture()
        try store.writer.write { db in
            try ProjectBrief(goal: "整理实验记录").save(db, sphere: line.id, now: now)
            var snap = try TodayReader.snapshot(db, now: now)
            let card = try #require(snap.active.first)
            snap.inbox = ["实验记录方法", "App 推荐"].map { InboxRow(id: $0, at: now, title: $0, intents: ["note"], text: nil) }
            #expect(RelatedNotes.matches(snap, card: card).map(\.title) == ["实验记录方法"])
            #expect(snap.inbox.count == 2)
        }
    }
}

extension DecisionTests {
    @Test func typedCorrectionPreservesGapsAndIsReversible() throws {
        let store = try AppDatabase.inMemory()
        try ReplanTests().present(store, "2026-12-09 08:15", "2026-12-09 08:22")
        try ReplanTests().present(store, "2026-12-09 08:28", "2026-12-09 08:30")
        try store.writer.write { db in
            let request = RecentCorrection(minutes: 10, target: "leisure")
            let receipt = try request.apply(db, now: now)
            #expect(receipt.seconds == 240)
            let period = DayPeriod(day: "2026-12-09", start: now.addingTimeInterval(-900), end: now)
            let snap = try TodayReader.snapshot(db, now: now, period: period)
            #expect(snap.perSphere[Leisure.id]?.actualSeconds == 240)
            #expect(snap.stats.atComputerSeconds == 540)
            try receipt.undo(db)
            let restored = try TodayReader.snapshot(db, now: now, period: period)
            #expect(restored.perSphere[Leisure.id] == nil)
            #expect(restored.stats.atComputerSeconds == 540)
            let ambiguous = RecentCorrection(minutes: 5, target: "不存在的项目")
            #expect(throws: RecentCorrection.Failure.self) { try ambiguous.apply(db, now: now) }
        }
    }
}

extension DecisionTests {
    @Test func skippedTodoIsNotProposedAgainUntilRetimed() throws {
        let (store, _) = try fixture()
        try store.writer.write { db in
            let placed = try Replan.suggest(db, stepID: "t1", sphereID: nil, title: "买票", start: bj("2026-12-09 11:00"),
                                            end: bj("2026-12-09 11:30"), reason: "空档", version: "test", callID: nil, now: now)
            #expect(placed)
            let id = try #require(try String.fetchOne(db, sql: "SELECT id FROM plan_blocks WHERE next_step_id='t1'"))
            try PlanAcks.choose(db, blockID: id, accept: false, at: now)
            #expect(try !Replan.prepare(db, now: now, reason: "测试").steps.contains("t1"))
        }
        try InboxStore(store).retimeTodo("t1", when: "下午", now: now.addingTimeInterval(1))
        try modelSchedules(store, id: "t1", now: now.addingTimeInterval(1))
        #expect(try store.writer.read { try Replan.prepare($0, now: now.addingTimeInterval(2), reason: "测试").steps.contains("t1") })
    }
}
