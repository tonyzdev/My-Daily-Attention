import Foundation
import GRDB
import Testing
@testable import MDACore

@Suite struct TodayTests {
    typealias R = TodayReader

    @Test func dayStartIsBeijingMidnight() {
        // 2026-12-06 17:30 UTC = 2026-12-07 01:30 Beijing
        let now = Date(timeIntervalSince1970: 1_796_578_200)
        let d0 = R.dayStart(for: now)
        #expect(DayKey.string(for: now) == "2026-12-07")
        #expect(now.timeIntervalSince(d0) == 1.5 * 3600)
    }

    @Test func subtractIntervals() {
        let parts = R.subtract(.init(0, 100), [.init(10, 20), .init(50, 200)])
        #expect(parts == [.init(0, 10), .init(20, 50)])
    }

    @Test func daydreamOverridesQuickWithinScopeOnly() {
        let derivs = [
            R.DerivRow(id: "q", producer: "ai_quick", createdAt: 10, scopeStart: 0, scopeEnd: 100),
            R.DerivRow(id: "d", producer: "daydream", createdAt: 5, scopeStart: 0, scopeEnd: 60),
        ]
        let runs = [
            R.RunRow(id: "q1", derivationId: "q", start: 0, end: 100, sphereId: "A", isSwitch: false, label: nil),
            R.RunRow(id: "d1", derivationId: "d", start: 0, end: 60, sphereId: "B", isSwitch: false, label: nil),
        ]
        let out = R.resolveRuns(derivs, runs).map { "\($0.0.id):\(Int($0.0.start))-\(Int($0.0.end))" }
        #expect(out == ["d1:0-60", "q1:60-100"])
    }

    @Test func newerSameProducerWins() {
        let derivs = [
            R.DerivRow(id: "old", producer: "ai_quick", createdAt: 1, scopeStart: 0, scopeEnd: 50),
            R.DerivRow(id: "new", producer: "ai_quick", createdAt: 2, scopeStart: 0, scopeEnd: 50),
        ]
        let runs = [
            R.RunRow(id: "o", derivationId: "old", start: 0, end: 50, sphereId: "A", isSwitch: false, label: nil),
            R.RunRow(id: "n", derivationId: "new", start: 0, end: 50, sphereId: "B", isSwitch: false, label: nil),
        ]
        #expect(R.resolveRuns(derivs, runs).map(\.0.id) == ["n"])
    }

    @Test func streaksIgnoreShortAwayAndBreakOnLongAway() {
        func r(_ a: Double, _ b: Double, _ s: String?) -> R.RunRow {
            .init(id: UUID().uuidString, derivationId: "x", start: a, end: b, sphereId: s, isSwitch: false, label: nil)
        }
        let st = R.streaks([r(0, 600, "A"), r(600, 660, nil), r(660, 1200, "A"), r(1200, 1500, nil), r(1500, 1800, "A"), r(1800, 2000, "B")])
        #expect(st.map { Int($0.end.timeIntervalSince($0.start)) } == [1200, 300, 200])
    }

    @Test func demoSnapshotMatchesDesign() throws {
        let db = try AppDatabase.inMemory()
        let probe = Date()
        let now = R.dayStart(for: probe).addingTimeInterval(15 * 3600 + 50 * 60) // 15:50 Beijing
        try DemoSeed.seed(db, now: now)
        let s = try db.writer.read { try R.snapshot($0, now: now) }
        #expect(s.plan.count == 5)
        #expect(s.active.map(\.name) == ["论文：注意力残留实验", "My Daily Attention app", "杂务 / 邮件"])
        #expect(s.active.map(\.colorToken) == ["s1", "s2", "s3"])
        #expect(s.active[0].isCurrent)
        #expect(s.active[0].nextStep == "写第 3 节初稿")
        #expect(s.active[1].nextStep == nil)
        #expect(s.active[0].plannedSeconds == 3.5 * 3600)
        #expect(s.shelved.map(\.name) == ["读书笔记", "想法池"] && s.shelved[1].unseen == 6)
        #expect(s.untidied == 2)
        #expect(s.focus?.title == "论文§3")
        // Actual clipped at 15:50: last s1 run is 15:42–15:50.
        #expect(s.actual.last!.end == now)
        #expect(s.actual.filter(\.isAway).count == 2)
        // App: 9:48–10:36 (48m) and 14:06–15:18 (72m) → longest 72m.
        #expect(Int(s.active[1].longestRunSeconds) == 72 * 60)
        #expect(s.stats.switches == 2)   // between project lines only; hops to 杂务 / 消息 and back don't count
        #expect(Int(s.stats.longestRunSeconds) == 78 * 60) // 杂务 10:54–12:12
    }

    @Test func userPlanBlockOverridesOverlappingAIBlock() throws {
        let db = try AppDatabase.inMemory()
        let now = Date()
        let day = DayKey.string(for: now)
        let d0 = R.dayStart(for: now).unix
        try db.writer.write { db in
            let ai = Derivation(kind: "plan", producer: .daydream); try ai.insert(db)
            let user = Derivation(kind: "plan", producer: .user); try user.insert(db)
            for (did, src, a, b, title) in [(ai.id, "daydream", 9.0, 10.0, "AI-1"), (ai.id, "daydream", 11.0, 12.0, "AI-2"),
                                            (user.id, "user", 9.5, 10.5, "Mine")] {
                try db.execute(sql: "INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, source, title) VALUES (?,?,?,?,?,?,?)",
                               arguments: [IDs.new(), did, day, d0 + a * 3600, d0 + b * 3600, src, title])
            }
        }
        let s = try db.writer.read { try R.snapshot($0, now: now) }
        #expect(s.plan.map { $0.title ?? "" } == ["Mine", "AI-2"])
    }
}

@Suite struct DemoFragmentedDayTests {
    @Test func fragmentedDemoLooksFragmented() throws {
        let db = try AppDatabase.inMemory()
        let now = TodayReader.dayStart(for: Date()).addingTimeInterval(21.5 * 3600)
        try DemoFragmentedDay.seed(db, now: now)
        let s = try db.writer.read { try TodayReader.snapshot($0, now: now) }
        #expect(s.active.count == 6 && s.plan.count == 8)   // 7 nightly blocks + one 建议 slot for a to-do
        #expect(s.stats.switches > 30)
        #expect(s.stats.longestRunSeconds < 45 * 60)
        #expect(s.actual.contains { $0.sphereId == Leisure.id } && s.actual.contains(where: \.isAway))
        #expect(s.recent.count == 3 && s.untidied == 1 && s.proposed.count == 1)
        let rep = try db.writer.read { try Daydream.latestReport($0) }
        #expect(rep?.report.rows.count == 7)
        let lines = try db.writer.read { try SubtitleLog.day($0, dayStart: s.dayStart, now: now) }
        #expect(lines.count > 50)
    }
}
