import Foundation
import GRDB
import Testing
@testable import MDACore

@Suite struct DaydreamRecoveryTests {
    @Test func failedEnqueueDoesNotLeaveAnOpenRun() async throws {
        let store = try AppDatabase.inMemory()
        let queue = JobQueue(db: store)
        let now = bj("2026-12-09 12:00")
        try await store.writer.write { db in
            try db.execute(sql: """
                INSERT INTO activity_segments(id,start_at,end_at,event) VALUES ('a',?,?,'start');
                CREATE TEMP TRIGGER fail_job BEFORE INSERT ON jobs BEGIN SELECT RAISE(ABORT,'test'); END;
                """, arguments: [now.unix - 60, now.unix])
        }
        await #expect(throws: DatabaseError.self) {
            try await Daydream.start(db: store, queue: queue, period: .calendar(for: now), trigger: "manual", now: now)
        }
        let run = try await store.writer.read { try Daydream.latestRun($0) }
        #expect(run == nil)
    }

    @Test func reconcileAndCheckpointRollbackTogether() async throws {
        let store = try AppDatabase.inMemory()
        let queue = JobQueue(db: store)
        let runner = LLMRunner(db: store, backend: FakeBackend(tidyEcho), archiveRoot: nil)
        let handler = DaydreamStepJob(db: store, runner: runner, queue: queue)
        let now = bj("2026-12-09 12:00")
        try await store.writer.write { db in
            try db.execute(sql: """
                INSERT INTO daydream_runs(id, day, trigger, scope_start, scope_end, started_at, status)
                VALUES ('r','2026-12-09','manual',?,?,?,'running');
                CREATE TEMP TRIGGER fail_step BEFORE INSERT ON daydream_steps BEGIN SELECT RAISE(ABORT,'test'); END;
                """, arguments: [now.unix - 3600, now.unix, now.unix])
        }
        let payload = DaydreamStepJob.Payload(runID: "r", step: .reconcile)
        let job = Job(id: 1, kind: DaydreamStepJob.kind, priority: 10, payload: try JSON.string(payload), attempts: 0)
        await #expect(throws: DatabaseError.self) { try await handler.handle(job) }
        try await store.writer.write { db in
            let stats = try Int.fetchOne(db, sql: "SELECT count(*) FROM daily_stats")
            #expect(stats == 0)
            try db.execute(sql: "DROP TRIGGER fail_step")
        }
        _ = try await handler.handle(job)
        _ = try await handler.handle(job)
        try await store.writer.read { db in
            let steps = try Int.fetchOne(db, sql: "SELECT count(*) FROM daydream_steps")
            #expect(steps == 1)
            let jobs = try Int.fetchOne(db, sql: "SELECT count(*) FROM jobs")
            #expect(jobs == 1)
            let writes = try Int.fetchOne(db, sql: "SELECT count(DISTINCT derivation_id) FROM daily_stats")
            #expect(writes == 1)
        }
    }

    @Test func historyTakesNewestMatchingVersionPerDay() throws {
        let store = try AppDatabase.inMemory()
        try store.writer.write { db in
            for i in 1...17 {
                let day = String(format: "2026-11-%02d", min(15, i))
                try db.execute(sql: "INSERT INTO derivations(id,kind,producer,prompt_version,created_at) VALUES (?,'daily_stats','rule',?,?)",
                               arguments: [String(i), i == 17 ? "daily_stats.v1" : DayRecompute.statsVersion, i])
                try db.execute(sql: "INSERT INTO daily_stats(id,derivation_id,day,metric,value) VALUES (?,?,?,'at_computer_seconds',?)",
                               arguments: [String(i), String(i), day, i * 60])
            }
            var reads = 0
            db.trace { _ in reads += 1 }
            defer { db.trace(nil) }
            let history = try DaydreamStepJob.history(db, before: "2026-12-01", waking: true, names: [:])
            #expect(history.count == 14 && history.first?.hasPrefix("2026-11-02") == true)
            #expect(history.last?.contains("16m") == true)
            #expect(reads == 1)
        }
    }
}

@Test func queueDoesNotDispatchWhileHandlerIsSuspended() async throws {
    let queue = JobQueue(db: try AppDatabase.inMemory())
    let log = LockedLog()
    let (release, gate) = AsyncStream<Void>.makeStream()
    await queue.register("hold", ClosureJobHandler { job in
        log.add(job.payload)
        if job.payload == "first" { for await _ in release { break } }
        return nil
    })
    for value in ["first", "second"] {
        try await queue.enqueue(kind: "hold", priority: .maintenance, payload: value, needsLLM: false)
    }
    let first = Task { try await queue.runOnce() }
    while log.items.isEmpty { await Task.yield() }
    let concurrent = try await queue.runOnce()
    gate.finish()
    _ = try await first.value
    #expect(concurrent == nil)
    #expect(log.items == ["first"])
    try await queue.runOnce()
    #expect(log.items == ["first", "second"])
}
