import Foundation
import GRDB
import Testing
@testable import MDACore

@Suite struct TriggerReadTests {
    @Test func presenceMatchesFullStateAtTheCutoff() throws {
        let store = try AppDatabase.inMemory()
        let now = bj("2026-12-09 10:00")
        try store.writer.write { db in
            for (i, event) in ["idle", "locked", "start", "start", "start", "start"].enumerated() {
                let bounds = [(-60, 0), (-60, 0), (0, 100), (-1, -1), (-200, -151), (-200, -150)][i]
                try db.execute(sql: """
                    INSERT INTO activity_segments(id,start_at,end_at,app_bundle_id,event) VALUES (?,?,?,'test',?)
                    """, arguments: [String(i), now.unix + Double(bounds.0), now.unix + Double(bounds.1), event])
                let full = try SecretaryState.compute(db, now: now)
                let quick = try SecretaryState.atComputer(db, now: now)
                #expect(quick == (full.presence == .atComputer))
                #expect(quick == (i == 5))
            }
        }
    }

    @Test func expiredReplacementDoesNotReviveSleepOrReadThePlan() throws {
        let store = try AppDatabase.inMemory()
        let now = bj("2026-12-09 10:00")
        try store.writer.write { db in
            let period = DayPeriod.calendar(for: now)
            try db.execute(sql: """
                INSERT INTO stated_status(id,kind,text,said_at,expires_at)
                VALUES ('old','sleep','sleep',?,?), ('new','sleep','sleep',?,?)
                """, arguments: [now.unix - 600, now.unix + 3600, now.unix - 300, now.unix])
            var readsPlan = false
            db.trace { if $0.description.contains("plan_blocks") { readsPlan = true } }
            defer { db.trace(nil) }
            #expect(try !SecretaryState.standingSleep(db, period: period, now: now))
            #expect(try Replan.reason(db, now: now) == nil)
            #expect(!readsPlan)
        }
    }
}
