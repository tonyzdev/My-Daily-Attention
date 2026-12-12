import Foundation
import GRDB
import Testing
@testable import MDACore

final class FakeBackend: LLMBackend, @unchecked Sendable {
    let name = "fake"
    var requests: [LLMRequest] = []
    var respond: (LLMRequest) throws -> String
    init(_ respond: @escaping (LLMRequest) throws -> String) { self.respond = respond }
    func run(_ request: LLMRequest) async throws -> LLMResponse {
        requests.append(request)
        return LLMResponse(rawOutput: try respond(request), stderrTail: "", backendName: name)
    }
}

/// Echo backend for QuickTidy: assigns every entry to a proposed sphere "研究A".
func tidyEcho(_ r: LLMRequest) throws -> String {
    let ids = try NSRegularExpression(pattern: #""entryId":"([0-9a-f-]+)""#)
        .matches(in: r.prompt, range: NSRange(r.prompt.startIndex..., in: r.prompt))
        .map { String(r.prompt[Range($0.range(at: 1), in: r.prompt)!]) }
    let items = ids.map { """
        {"entry_id":"\($0)","sphere_id":null,"proposed_sphere_name":"研究A",
         "title":"t","summary":"s","next_step":null,"tags":["x"],"content_read":true}
        """ }
    return #"{"items":[\#(items.joined(separator: ","))]}"#
}

@Suite struct SchemaTests {
    @Test func appendOnlyTablesRejectUpdateAndDelete() async throws {
        let db = try AppDatabase.inMemory()
        let e = Entry(kind: .text, text: "hello")
        try await db.writer.write { try e.insert($0) }
        await #expect(throws: (any Error).self) {
            try await db.writer.write { try $0.execute(sql: "UPDATE entries SET text = 'x'") }
        }
        await #expect(throws: (any Error).self) {
            try await db.writer.write { try $0.execute(sql: "DELETE FROM entries") }
        }
        let n = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM entries") }
        #expect(n == 1)
    }

    @Test func allAppendOnlyTablesHaveTriggers() async throws {
        let db = try AppDatabase.inMemory()
        let names = try await db.writer.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type='trigger'") }
        for t in Schema.appendOnlyTables {
            #expect(names.contains("\(t)_no_update")); #expect(names.contains("\(t)_no_delete"))
        }
    }

    @Test func derivedTablesRequireDerivationID() async throws {
        let db = try AppDatabase.inMemory()
        for t in ["entry_tidies", "attributed_runs", "plan_blocks", "daily_stats"] {
            let cols = try await db.writer.read { db in try db.columns(in: t) }
            let c = try #require(cols.first { $0.name == "derivation_id" })
            #expect(c.isNotNull, "\(t).derivation_id must be NOT NULL")
        }
    }
}

@Suite struct CodexArgsTests {
    @Test func requiredIsolationFlagsPresent() {
        let a = CodexCLIBackend.arguments(model: .defaultFast, webSearch: false, images: [],
                                          schemaPath: "/t/s.json", outputPath: "/t/o.json", workDir: "/t")
        for f in ["--ephemeral", "--ignore-user-config", "--skip-git-repo-check", "--output-schema", "-o"] { #expect(a.contains(f)) }
        #expect(a[a.firstIndex(of: "-s")! + 1] == "read-only")
        #expect(a[a.firstIndex(of: "-m")! + 1] == "gpt-6.2-sol")
        #expect(a.contains("model_reasoning_effort=low"))
        #expect(a.first == "exec")
        #expect(!a.contains("--search"))
        #expect(!a.contains { $0.contains("danger") || $0 == "--trust" })
    }

    @Test func searchIsTopLevelAndImagesUseDashI() {
        let a = CodexCLIBackend.arguments(model: .defaultDeep, webSearch: true, images: [URL(fileURLWithPath: "/a.png")],
                                          schemaPath: "s", outputPath: "o", workDir: "/t")
        #expect(a.first == "--search")
        #expect(a[a.firstIndex(of: "-i")! + 1] == "/a.png")
        #expect(a.contains("model_reasoning_effort=high"))
        #expect(a[a.firstIndex(of: "-m")! + 1] == "gpt-6.2-astra")
    }

    @Test func quickTidySchemaIsStrict() throws {
        let obj = try JSONSerialization.jsonObject(with: Data(QuickTidy.outputSchema.utf8))
        #expect(SchemaCheck.strictProblems(obj).isEmpty)
    }
}

@Suite struct QueueTests {
    @Test func priorityThenFIFO() async throws {
        let db = try AppDatabase.inMemory()
        let q = JobQueue(db: db)
        let log = LockedLog()
        for k in ["a", "b", "c"] { await q.register(k, ClosureJobHandler { j in log.add(j.kind + j.payload); return nil }) }
        try await q.enqueue(kind: "c", priority: .daydream, payload: "1")
        try await q.enqueue(kind: "b", priority: .subtitle, payload: "1")
        try await q.enqueue(kind: "a", priority: .paste, payload: "1")
        try await q.enqueue(kind: "a", priority: .paste, payload: "2")
        while try await q.runOnce() != nil {}
        #expect(log.items == ["a1", "a2", "b1", "c1"])
    }

    @Test func dedupeKeyCoalesces() async throws {
        let db = try AppDatabase.inMemory()
        let q = JobQueue(db: db)
        let id1 = try await q.enqueue(kind: "x", priority: .paste, dedupeKey: "k")
        let id2 = try await q.enqueue(kind: "x", priority: .paste, dedupeKey: "k")
        #expect(id1 == id2)
    }

    @Test func recoverRequeuesRunningJobs() async throws {
        let db = try AppDatabase.inMemory()
        let q = JobQueue(db: db)
        let id = try #require(try await q.enqueue(kind: "x", priority: .paste))
        try await db.writer.write { try $0.execute(sql: "UPDATE jobs SET status='running' WHERE id = ?", arguments: [id]) }
        try await q.recover()
        #expect(try await q.nextRunnable()?.id == id)
    }

    @Test func failureRetriesWithBackoffThenFails() async throws {
        let db = try AppDatabase.inMemory()
        let clock = LockedClock()
        let q = JobQueue(db: db, clock: { clock.now })
        await q.register("x", ClosureJobHandler { _ in throw LLMError.emptyOutput })
        try await q.enqueue(kind: "x", priority: .paste, maxAttempts: 2)
        try await q.runOnce()
        #expect(try await q.nextRunnable() == nil) // backing off
        clock.advance(61)
        try await q.runOnce()
        let status = try await db.writer.read { try String.fetchOne($0, sql: "SELECT status FROM jobs") }
        #expect(status == "failed")
    }

    @Test func pausedAIHoldsLLMJobsOnly() async throws {
        let db = try AppDatabase.inMemory()
        try SettingsStore(db).set(SettingKey.aiPaused, true)
        let q = JobQueue(db: db)
        try await q.enqueue(kind: "llm", priority: .paste)
        try await q.enqueue(kind: "cleanup", priority: .maintenance, needsLLM: false)
        #expect(try await q.nextRunnable()?.kind == "cleanup")
    }
}

@Suite struct SchedulerTests {
    @Test func intervalCatchUpFiresOnce() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let st = Scheduler.State(lastFiredAt: t0)
        #expect(!Scheduler.isDue(.interval(every: 1200), state: st, now: t0.addingTimeInterval(600)))
        // Mac slept 3 hours: due now (once; firing resets lastFiredAt).
        #expect(Scheduler.isDue(.interval(every: 1200), state: st, now: t0.addingTimeInterval(3 * 3600)))
    }

    @Test func debounceWaitsForQuietPeriod() async throws {
        let db = try AppDatabase.inMemory()
        let s = Scheduler(db: db)
        let count = LockedLog()
        await s.register(.init(id: "p", rule: .debounce(quiet: 20)) { _ in count.add("fire") })
        let t0 = Date(timeIntervalSince1970: 2_000_000)
        for i in 0..<5 { try await s.notify("p", at: t0.addingTimeInterval(Double(i) * 5)) } // 5 pastes over 20s
        #expect(await s.tick(now: t0.addingTimeInterval(30)).isEmpty)   // last event at +20
        #expect(await s.tick(now: t0.addingTimeInterval(41)) == ["p"])
        #expect(await s.tick(now: t0.addingTimeInterval(80)).isEmpty)   // nothing pending
        #expect(count.items.count == 1)
    }

    @Test func conditionTrigger() async throws {
        let db = try AppDatabase.inMemory()
        let s = Scheduler(db: db)
        await s.register(.init(id: "c", rule: .condition({ now, last in last == nil && now.timeIntervalSince1970 > 10 })) { _ in })
        #expect(await s.tick(now: Date(timeIntervalSince1970: 5)).isEmpty)
        #expect(await s.tick(now: Date(timeIntervalSince1970: 11)) == ["c"])
        #expect(await s.tick(now: Date(timeIntervalSince1970: 12)).isEmpty)
    }
}

@Suite struct PipelineTests {
    /// Paste ×5 → debounce → one queued job → one LLM call → archived call + derivation + tidies.
    @Test func pasteBurstMakesOneCallAndArchives() async throws {
        let db = try AppDatabase.inMemory()
        let backend = FakeBackend(tidyEcho)
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent("mda-test-\(UUID())")
        let core = await AppCore(db: db, backend: backend, archiveRoot: archive)
        let t0 = Date()
        for i in 0..<5 {
            try await core.addEntry(Entry(createdAt: t0.addingTimeInterval(Double(i)), kind: .text, text: "idea \(i)"))
        }
        await core.scheduler.tick(now: t0.addingTimeInterval(5))
        #expect(try await core.queue.nextRunnable()?.kind != QuickTidyJob.kind)
        await core.scheduler.tick(now: t0.addingTimeInterval(30))
        while try await core.queue.runOnce() != nil {}
        #expect(backend.requests.count == 1)

        struct Snap: Sendable {
            var calls: [[String: String]]; var derivLLM: [String?]; var tidies: Int; var spheres: [Sphere]; var jobs: [String]
        }
        let snap = try await db.writer.read { db in
            Snap(calls: try Row.fetchAll(db, sql: "SELECT id, status, model, prompt_version, archive_dir FROM llm_calls").map { r in
                     Dictionary(uniqueKeysWithValues: r.columnNames.map { ($0, r[$0] as String? ?? "") }) },
                 derivLLM: try String?.fetchAll(db, sql: "SELECT llm_call_id FROM derivations"),
                 tidies: try Int.fetchOne(db, sql: "SELECT count(*) FROM entry_tidies")!,
                 spheres: try Sphere.fetchAll(db),
                 jobs: try String.fetchAll(db, sql: "SELECT status FROM jobs WHERE kind = 'quick_tidy'"))
        }
        #expect(snap.calls.count == 1)
        let c = snap.calls[0]
        #expect(c["status"] == "ok" && c["model"] == "gpt-6.2-sol" && c["prompt_version"] == QuickTidy.promptVersion)
        #expect(snap.derivLLM == [c["id"]])
        #expect(snap.tidies == 5)
        #expect(snap.spheres.map(\.name) == ["研究A"] && snap.spheres[0].status == .proposed)
        #expect(snap.jobs == ["done"])
        #expect(FileManager.default.fileExists(atPath: c["archive_dir"]! + "/output.json"))
        try? FileManager.default.removeItem(at: archive)
    }

    @Test func failedCallIsArchivedToo() async throws {
        let db = try AppDatabase.inMemory()
        let runner = LLMRunner(db: db, backend: FakeBackend { _ in "not json" }, archiveRoot: nil)
        let input = QuickTidy.Input(now: "", items: [], spheres: [], profile: [], imagePaths: [])
        await #expect(throws: (any Error).self) { try await runner.run(QuickTidy(), input) }
        let status = try await db.writer.read { try String.fetchOne($0, sql: "SELECT status FROM llm_calls") }
        #expect(status == "error")
    }

    @Test func modelOverridableInSettings() async throws {
        let db = try AppDatabase.inMemory()
        try SettingsStore(db).set(SettingKey.deepModel, "gpt-6.2-sol")
        let runner = LLMRunner(db: db, backend: FakeBackend { _ in "" }, archiveRoot: nil)
        #expect(runner.modelConfig(for: .deep) == ModelConfig(model: "gpt-6.2-sol", reasoningEffort: "high"))
    }
}

final class LockedLog: @unchecked Sendable {
    private var _items: [String] = []; private let l = NSLock()
    func add(_ s: String) { l.lock(); _items.append(s); l.unlock() }
    var items: [String] { l.lock(); defer { l.unlock() }; return _items }
}

final class LockedClock: @unchecked Sendable {
    private var t = Date(timeIntervalSince1970: 3_000_000); private let l = NSLock()
    var now: Date { l.lock(); defer { l.unlock() }; return t }
    func advance(_ s: TimeInterval) { l.lock(); t += s; l.unlock() }
}

@Test func startupFailureStopsWorkerAndAllowsRetry() async throws {
    let store = try AppDatabase.inMemory()
    let core = await AppCore(db: store, backend: FakeBackend(tidyEcho), archiveRoot: nil)
    try await store.writer.write { db in
        try db.execute(sql: "ALTER TABLE subtitle_batches RENAME TO unavailable_batches")
    }
    await #expect(throws: DatabaseError.self) { try await core.start() }
    try await store.writer.write { db in
        try db.execute(sql: "ALTER TABLE unavailable_batches RENAME TO subtitle_batches")
    }
    let log = LockedLog()
    await core.queue.register("check", ClosureJobHandler { job in log.add(job.payload); return nil })
    try await core.queue.enqueue(kind: "check", priority: .maintenance, payload: "retry", needsLLM: false)
    try await Task.sleep(for: .milliseconds(100))
    #expect(log.items.isEmpty)
    try await core.start()
    for _ in 0..<100 {
        if !log.items.isEmpty { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    await core.scheduler.stop()
    await core.queue.stop()
    #expect(log.items == ["retry"])
}
