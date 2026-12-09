import Foundation
import GRDB
import Testing
@testable import MDACore

/// P5: plan window from the user's own rhythm, focus length from their own record, and only agreed AI blocks collapse.
@Suite struct FocusBaselineTests {
    func present(_ db: AppDatabase, _ a: String, _ b: String, sphere: String? = nil) throws {
        var t = bj(a)
        while t < bj(b) {
            let n = min(t.addingTimeInterval(60), bj(b))
            try db.writer.write { db in
                try SegmentDraft(start: t, end: n, bundleID: "b.X", appName: "X", windowTitle: "w", url: nil, tabTitle: nil,
                                 event: "continue", idleSeconds: nil, extra: [:]).insert(db)
            }
            t = n
        }
    }

    @Test func baselineFromLongestStretches() {
        // No record: 25 min.
        #expect(FocusBaseline.baseline(longestPerDay: [], outcomes: []) == 25)
        // p75 of [20, 30, 40, 60] = 45 → ×1.15 ≈ 52.
        #expect(FocusBaseline.baseline(longestPerDay: [20, 30, 40, 60], outcomes: []) == 52)
        // Clamped to 15–90.
        #expect(FocusBaseline.baseline(longestPerDay: [5, 6], outcomes: []) == 15)
        #expect(FocusBaseline.baseline(longestPerDay: [200, 300], outcomes: []) == 90)
    }

    @Test func baselineAdjustsToOutcomes() {
        let base = FocusBaseline.baseline(longestPerDay: [40], outcomes: [])      // 46
        #expect(base == 46)
        // 4 of the last 5 done to 80 %: +10 %.
        #expect(FocusBaseline.baseline(longestPerDay: [40], outcomes: [0.9, 1, 0.5, 0.85, 0.95]) == 51)
        // 3 misses in a row: −10 %.
        #expect(FocusBaseline.baseline(longestPerDay: [40], outcomes: [1, 0.3, 0.2, 0.1]) == 41)
        // Mixed: unchanged.
        #expect(FocusBaseline.baseline(longestPerDay: [40], outcomes: [1, 0.3, 0.9, 0.1]) == 46)
    }

    /// The window starts at max(now, expected wake) and lasts the usual waking length; never before now.
    @Test func windowFollowsTheUsersRhythm() throws {
        let db = try AppDatabase.inMemory()
        for d in ["2026-12-05", "2026-12-06", "2026-12-07", "2026-12-08"] { try present(db, "\(d) 08:00", "\(d) 23:59") }
        try present(db, "2026-12-09 08:00", "2026-12-09 10:00")
        let state = try db.writer.read { try SecretaryState.compute($0, now: bj("2026-12-09 10:00")) }
        let t0 = bj("2026-12-10 00:00").unix
        let r = PlanCheck.rules(t0: t0, now: bj("2026-12-09 23:00"), state: state, baselineMin: 40)
        #expect(r.windowText == "08:00–23:59")
        #expect(r.maxFocusBlock == 40 * 60)
        // Planning after the expected wake: from now.
        let late = PlanCheck.rules(t0: t0, now: bj("2026-12-10 08:30"), state: state, baselineMin: 40)
        #expect(late.windowStart == bj("2026-12-10 08:30").unix)
        // No rhythm yet: from max(now, 06:00).
        let none = PlanCheck.rules(t0: t0, now: bj("2026-12-10 06:50"), state: nil, baselineMin: 25)
        #expect(none.windowStart == bj("2026-12-10 06:50").unix)
        let b = DaydreamPlan.Block(start: "06:30", end: "07:30", sphere_id: "a", title: "early", is_focus: false)
        #expect(PlanCheck.sanitize([b], active: ["a"], fixed: [], rules: none).isEmpty)
    }

    /// A review that runs after the user already woke into a newer period (catch-up, late or backfill run) plans the
    /// rest of that period — state and plan built at the same `now` — not the period after the next sleep.
    @Test func lateRunPlansThePeriodJustWokenInto() throws {
        let db = try AppDatabase.inMemory()
        for d in ["2026-12-05", "2026-12-06", "2026-12-07", "2026-12-08"] { try present(db, "\(d) 08:00", "\(d) 23:59") }
        try present(db, "2026-12-09 08:00", "2026-12-09 09:05")
        let now = bj("2026-12-09 09:05")
        let (state, prev) = try db.writer.read { db in
            (try SecretaryState.compute(db, now: now), try TodayReader.period(db, for: bj("2026-12-08 20:00"), now: now))
        }
        #expect(state.presence == .atComputer && state.period.start == bj("2026-12-09 08:00"))
        let t = PlanCheck.target(now: now, state: state, runPeriodStart: prev.start, baselineMin: 40, waking: true,
                                 next: ("2026-12-09", bj("2026-12-09 00:00").unix))
        #expect(t.current && t.day == state.period.day)
        #expect(t.rules.windowStart == now.unix)
        #expect(t.rules.windowEnd == bj("2026-12-09 23:59").unix)
        #expect(t.rules.windowText == "09:05–23:59")
        // The run of the current period itself (the user about to sleep) still plans the next one.
        let own = PlanCheck.target(now: now, state: state, runPeriodStart: state.period.start, baselineMin: 40, waking: true,
                                   next: ("2026-12-10", bj("2026-12-10 00:00").unix))
        #expect(!own.current && own.rules.windowStart >= bj("2026-12-10 08:00").unix)
    }

    /// An AI focus block collapses the widget only after the user agreed to it; the user's own blocks always do.
    @Test func onlyAgreedFocusBlocksCollapse() throws {
        let db = try AppDatabase.inMemory()
        try present(db, "2026-12-09 08:00", "2026-12-09 10:10")
        let a = Sphere(name: "线A", status: .active, slot: 0)
        let blockID = IDs.new()
        try db.writer.write { db in
            try a.insert(db)
            let d = Derivation(kind: "plan", producer: .daydream, scopeStart: bj("2026-12-09 00:00").unix, scopeEnd: bj("2026-12-10 00:00").unix)
            try d.insert(db)
            try db.execute(sql: "INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, sphere_id, source, title, is_focus) VALUES (?,?,?,?,?,?,'daydream','写',1)",
                           arguments: [blockID, d.id, "2026-12-09", bj("2026-12-09 10:00").unix, bj("2026-12-09 10:40").unix, a.id])
        }
        func snap() throws -> TodaySnapshot { try db.writer.read { try TodayReader.snapshot($0, now: bj("2026-12-09 10:10")) } }
        var s = try snap()
        #expect(s.focus == nil)
        #expect(s.pendingFocus?.blockID == blockID)
        // Clicked 开始专注.
        try db.writer.write { try PlanAcks.ackBlock($0, blockID: blockID, at: bj("2026-12-09 10:05")) }
        s = try snap()
        #expect(s.focus?.blockID == blockID && s.pendingFocus == nil)

        // Saw the morning report carrying the plan: the whole plan counts as agreed.
        let db2 = try AppDatabase.inMemory()
        try present(db2, "2026-12-09 08:00", "2026-12-09 10:10")
        try db2.writer.write { db in
            try a.insert(db)
            let d = Derivation(kind: "plan", producer: .daydream, scopeStart: bj("2026-12-09 00:00").unix, scopeEnd: bj("2026-12-10 00:00").unix)
            try d.insert(db)
            try db.execute(sql: "INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, sphere_id, source, title, is_focus) VALUES (?,?,?,?,?,?,'daydream','写',1)",
                           arguments: [IDs.new(), d.id, "2026-12-09", bj("2026-12-09 10:00").unix, bj("2026-12-09 10:40").unix, a.id])
            try PlanAcks.ackPlan(db, derivationID: d.id)
        }
        #expect(try db2.writer.read { try TodayReader.snapshot($0, now: bj("2026-12-09 10:10")) }.focus != nil)
    }

    /// Missed AI focus blocks the user never agreed to don't shorten the baseline; agreed (or their own) ones do.
    @Test func onlyAgreedBlocksAreOutcomes() throws {
        let db = try AppDatabase.inMemory()
        for d in ["2026-12-05", "2026-12-06", "2026-12-07", "2026-12-08"] { try present(db, "\(d) 08:00", "\(d) 23:59") }
        try present(db, "2026-12-09 08:00", "2026-12-09 09:00")
        let a = Sphere(name: "线A", status: .active, slot: 0)
        var ids: [String] = []
        try db.writer.write { db in
            try a.insert(db)
            let d = Derivation(kind: "plan", producer: .daydream, scopeStart: bj("2026-12-06 00:00").unix, scopeEnd: bj("2026-12-09 00:00").unix)
            try d.insert(db)
            for day in ["2026-12-06", "2026-12-07", "2026-12-08"] {
                let id = IDs.new(); ids.append(id)
                try db.execute(sql: "INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, sphere_id, source, title, is_focus) VALUES (?,?,?,?,?,?,'daydream','写',1)",
                               arguments: [id, d.id, day, bj("\(day) 10:00").unix, bj("\(day) 10:40").unix, a.id])
            }
        }
        let now = bj("2026-12-09 09:00")
        #expect(try db.writer.read { try FocusBaseline.compute($0, now: now) } == 25)
        // Agreed to all three and missed them all: −10 %.
        try db.writer.write { db in for id in ids { try PlanAcks.ackBlock(db, blockID: id, at: bj("2026-12-05 09:00")) } }
        #expect(try db.writer.read { try FocusBaseline.compute($0, now: now) } == 23)
    }

    @Test func computeReadsTheRecord() throws {
        let db = try AppDatabase.inMemory()
        // No lines → no runs → default.
        #expect(try db.writer.read { try FocusBaseline.compute($0, now: bj("2026-12-09 10:00")) } == FocusBaseline.defaultMinutes)
    }
}
