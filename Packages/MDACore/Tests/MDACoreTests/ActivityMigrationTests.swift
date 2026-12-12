import Foundation
import GRDB
import Testing
@testable import MDACore

struct ActivityMigrationTests {
    @Test func activityEndIndexPreservesRawData() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try DatabaseQueue(path: url.path)
        try Schema.migrator().migrate(writer, upTo: "v18_project_history")
        try writer.write { db in
            try db.execute(sql: """
                INSERT INTO activity_segments(id,start_at,end_at,event)
                VALUES ('early',1,9,'start'), ('late',3,5,'idle')
                """)
        }
        _ = try AppDatabase(writer)
        _ = try AppDatabase(writer)
        try writer.read { db in
            #expect(try String.fetchOne(db, sql: "PRAGMA integrity_check") == "ok")
            #expect(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM activity_segments") == 2)
            #expect(try Double.fetchOne(db, sql: "SELECT max(end_at) FROM activity_segments") == 9)
            let spans = WakingPeriods.merge(try WakingPeriods.presence(db, from: 2))
            #expect(spans.count == 1 && spans.first?.0 == 1 && spans.first?.1 == 9)
            let plan = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT max(end_at) FROM activity_segments")
            #expect(plan.contains { ($0["detail"] as String).contains("activity_segments_end") })
        }
        for sql in ["UPDATE activity_segments SET end_at=10", "DELETE FROM activity_segments"] {
            #expect(throws: DatabaseError.self) {
                try writer.write { try $0.execute(sql: sql) }
            }
        }
    }
}
