import Foundation
import GRDB
import Testing
@testable import MDACore

@Suite struct BaselineCacheTests {
    @Test func onlyOverlappingActivityInvalidatesClosedPeriods() throws {
        let store = try AppDatabase.inMemory()
        let now = bj("2026-12-09 12:00")
        try store.writer.write { db in
            func segment(_ id: String, _ start: Date, duration: Double) throws {
                try db.execute(sql: """
                    INSERT INTO activity_segments(id,start_at,end_at,app_bundle_id,event)
                    VALUES (?,?,?,'editor','start')
                    """, arguments: [id, start.unix, start.unix + duration])
            }
            for day in 1...9 {
                try segment(String(day), bj("2026-12-0\(day) 10:00"), duration: 1200)
            }
            var resolutions = 0
            var overlapReads = 0
            db.trace { event in
                if event.description.contains("SELECT id FROM activity_segments WHERE start_at") { overlapReads += 1 }
                if event.description.contains("FROM derivations d JOIN plan_blocks p") { resolutions += 1 }
            }
            defer { db.trace(nil) }
            func recomputed() throws -> Int {
                resolutions = 0
                overlapReads = 0
                _ = try FocusBaseline.compute(db, now: now)
                return resolutions
            }
            #expect(try recomputed() == 7)
            #expect(try recomputed() == 0)
            #expect(overlapReads == 0)
            try segment("today", now.addingTimeInterval(-20), duration: 20)
            #expect(try recomputed() == 0)
            #expect(overlapReads == 7)
            #expect(try recomputed() == 0)
            #expect(overlapReads == 0)
            // A late segment within an existing stretch leaves all boundaries unchanged.
            try segment("late", bj("2026-12-06 10:05"), duration: 10)
            #expect(try recomputed() == 1)
            try AttentionRules.setPrivate(db, app: "editor", excluded: true)
            #expect(try recomputed() == 7)
            #expect(try recomputed() == 0)
            try db.execute(sql: "INSERT INTO undone_corrections(batch) VALUES ('manual')")
            #expect(try recomputed() == 7)
        }
    }
}
