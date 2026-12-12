import Foundation
import GRDB
import Testing
@testable import MDACore

@Suite struct RefreshPerformanceTests {
    @Test func mapTracksClaimsExpiryAndLateSegments() throws {
        let store = try AppDatabase.inMemory()
        let cache = RuleAttribution.Cache()
        try store.writer.write { db in
            let line = Sphere(name: "A", status: .active, slot: 0)
            try line.insert(db)
            try db.execute(sql: """
                INSERT INTO activity_segments(id,start_at,end_at,app_bundle_id,url,event)
                VALUES ('a',10,20,'browser','https://example.org/a','start');
                INSERT INTO derivations(id,kind,producer,created_at,note)
                VALUES ('d','attribution','ai_quick',1,NULL), ('override','attribution','ai_quick',2,'claim:B');
                INSERT INTO attributed_runs(id,derivation_id,start_at,end_at,sphere_id,segment_ids)
                VALUES ('r1','d',10,20,'A','["a"]'), ('r2','d',30,40,'A','["b"]'),
                       ('r3','override',30,40,'B','["b"]');
                """)
            func lookup(_ since: Double = 0) throws -> String? {
                try RuleAttribution.keyMap(db, since: since, cache: cache)["browser|example.org"]
            }
            #expect(try lookup() == nil)
            try db.execute(sql: """
                INSERT INTO activity_segments(id,start_at,end_at,app_bundle_id,url,event)
                VALUES ('b',30,40,'browser','https://example.org/b','app_switch')
                """)
            #expect(try lookup() == "A")
            #expect(try lookup() == "A")
            #expect(try lookup(20) == nil)
            #expect(try lookup() == "A")
            try db.execute(sql: """
                INSERT INTO line_claims(id,sphere_id,created_at,window_start,window_end,items,status,derivation_id)
                VALUES ('c',?,3,30,40,'[]','claimed','override')
                """, arguments: [line.id])
            #expect(try lookup() == nil)
            try db.execute(sql: "UPDATE line_claims SET status='dismissed' WHERE id='c'")
            #expect(try lookup() == "A")
        }
    }

    @Test func delayedWorkerWakesOnEnqueueAndAfterRestart() async throws {
        let store = try AppDatabase.inMemory()
        let queue = JobQueue(db: store)
        let log = LockedLog()
        await queue.register("local", ClosureJobHandler { job in log.add(job.payload); return nil })
        for tag in ["one", "two"] {
            try await queue.start(idlePoll: 60)
            try await Task.sleep(for: .milliseconds(100))
            try await queue.enqueue(kind: "local", priority: .maintenance, payload: tag, needsLLM: false)
            for _ in 0..<100 {
                if log.items.last == tag, await queue.currentJobID == nil { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            await queue.stop()
            #expect(log.items.last == tag)
        }
        #expect(log.items == ["one", "two"])
    }

    @Test func menuIncludesDuplicatesAndIgnoresPreviousDay() async throws {
        let store = try AppDatabase.inMemory()
        let now = bj("2026-12-12 12:00")
        let empty = try await store.menuCounts(now: now)
        #expect(empty.count == 7 && empty.values.allSatisfy { $0 == 0 })
        try await store.writer.write { db in
            try db.execute(sql: """
                INSERT INTO screenshots(id,captured_at,duplicate_of)
                VALUES ('a',?,NULL),('b',?,'a'),('c',?,NULL)
                """, arguments: [now.unix - 10, now.unix - 5, now.unix - 86_400])
        }
        let counts = try await store.menuCounts(now: now)
        #expect(counts["shots_kept"] == 1)
        #expect(counts["shots_dup"] == 1)
    }
}
