import Foundation
import GRDB
import Testing
@testable import MDACore

@Suite struct TodayReaderTests {
    @Test func timelineAndPlanDoNotReadWidgetData() throws {
        let store = try AppDatabase.inMemory()
        let now = bj("2026-12-09 11:00")
        let period = DayPeriod.calendar(for: now)
        try store.writer.write { db in
            let line = Sphere(name: "Test", status: .active, slot: 0)
            try line.insert(db)
            try AttentionRules.correct(db, start: now.addingTimeInterval(-1200), end: now,
                                       sphereID: line.id, now: now)
            let plan = Derivation(kind: "plan", producer: .user, scopeStart: now.unix, scopeEnd: now.unix + 900)
            try plan.insert(db)
            try db.execute(sql: """
                INSERT INTO plan_blocks(id,derivation_id,day,start_at,end_at,sphere_id,source,title,is_focus)
                VALUES ('b',?,?,?,?,?,'user','Work',1)
                """, arguments: [plan.id, period.day, now.unix, now.unix + 900, line.id])
            let full = try TodayReader.snapshot(db, now: now, period: period)
            var queries: [String] = []
            db.trace { queries.append($0.description) }
            defer { db.trace(nil) }
            let blocks = try TodayReader.plan(db, period: period, now: now).blocks
            #expect(blocks.map(\.id) == ["b"])
            #expect(!queries.contains { $0.contains("attributed_runs") })
            let timeline = try TodayReader.timeline(db, now: now, period: period)
            #expect(timeline.plan == full.plan)
            #expect(timeline.actual == full.actual)
            #expect(timeline.currentFocus?.id == full.focus?.blockID)
            #expect(timeline.stats == full.stats)
            #expect(timeline.perSphere == full.perSphere)
            #expect(timeline.perSphere[line.id]?.actualSeconds == 1200)
            #expect(full.active.first?.actualSeconds == 1200)
            #expect(!queries.contains { $0.contains("entry_tidies") || $0.contains("FROM jobs") || $0.contains("FROM reminders") })
        }
    }
}

@Test func snapshotAndStateReuseOnlyMatchingWakingHorizons() throws {
    let store = try AppDatabase.inMemory()
    let now = bj("2026-12-09 12:00")
    try store.writer.write { db in
        try db.execute(sql: """
            INSERT INTO activity_segments(id,start_at,end_at,event) VALUES ('a',?,?,'start');
            INSERT INTO jobs(kind,priority,payload,status,not_before,created_at) VALUES
                ('quick_tidy',1,'{}','running',0,0),('other',1,'{}','queued',0,0),('other',1,'{}','done',0,0);
            """, arguments: [now.unix - 1200, now.unix])
        var reads = 0
        db.trace { if $0.description.contains("FROM waking_periods w") { reads += 1 } }
        defer { db.trace(nil) }
        let snap = try TodayReader.snapshot(db, now: now)
        #expect(snap.pendingJobs == 2 && snap.tidyRunning)
        #expect(reads == 1)
        reads = 0
        let state = try SecretaryState.compute(db, now: now)
        #expect(state.period.start == snap.dayStart && reads == 1)
        try db.execute(sql: "INSERT INTO activity_segments(id,start_at,end_at,event) VALUES ('future',?,?,'start')",
                       arguments: [now.unix + 86400, now.unix + 86500])
        reads = 0
        _ = try SecretaryState.compute(db, now: now)
        #expect(reads == 2)
    }
}
