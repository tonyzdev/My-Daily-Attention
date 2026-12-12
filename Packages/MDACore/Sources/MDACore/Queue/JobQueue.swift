import Foundation
import GRDB

/// Priorities: paste > subtitle > daydream (higher runs first).
public enum JobPriority: Int, Sendable {
    case maintenance = 0
    case daydream = 10
    case keyframe = 15
    case subtitle = 20
    case paste = 30
}

public struct Job: Sendable, Equatable {
    public var id: Int64
    public var kind: String
    public var priority: Int
    public var payload: String
    public var attempts: Int
}

public protocol JobHandler: Sendable {
    /// Returns a short result string stored on the job row.
    func handle(_ job: Job) async throws -> String?
}

public struct ClosureJobHandler: JobHandler {
    let body: @Sendable (Job) async throws -> String?
    public init(_ body: @escaping @Sendable (Job) async throws -> String?) { self.body = body }
    public func handle(_ job: Job) async throws -> String? { try await body(job) }
}

/// Persistent priority queue; exactly one job runs at a time. Survives restart/sleep:
/// rows left `running` by a crash are put back to `queued` on start.
public actor JobQueue {
    public let db: AppDatabase
    private var handlers: [String: any JobHandler] = [:]
    private var worker: Task<Void, Never>?
    private var kicked = false
    private var idleSleep: Task<Void, Error>?
    private let settings: SettingsStore
    private let clock: @Sendable () -> Date
    public private(set) var currentJobID: Int64?

    public init(db: AppDatabase, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.db = db
        self.settings = SettingsStore(db)
        self.clock = clock
    }

    public func register(_ kind: String, _ handler: any JobHandler) { handlers[kind] = handler }

    /// Enqueue. With `dedupeKey`, an existing *queued* job with the same key absorbs this one. A running
    /// job never absorbs new work (it has already read its inputs).
    @discardableResult
    public func enqueue(kind: String, priority: JobPriority, payload: String = "{}", dedupeKey: String? = nil,
                        needsLLM: Bool = true, notBefore: Date? = nil, maxAttempts: Int = 3) async throws -> Int64? {
        let id = try await db.writer.write { db in
            try self.insert(db, kind: kind, priority: priority, payload: payload, dedupeKey: dedupeKey,
                            needsLLM: needsLLM, notBefore: notBefore, maxAttempts: maxAttempts)
        }
        kick()
        return id
    }

    /// Compose a job with its producer's transaction. Kick the worker only after commit.
    @discardableResult
    nonisolated func insert(_ db: Database, kind: String, priority: JobPriority, payload: String, dedupeKey: String?,
                            needsLLM: Bool, notBefore: Date? = nil, maxAttempts: Int) throws -> Int64 {
        let now = clock()
        if let dedupeKey,
           let existing = try Int64.fetchOne(db, sql: "SELECT id FROM jobs WHERE dedupe_key = ? AND status = 'queued'",
                                             arguments: [dedupeKey]) {
            return existing
        }
        try db.execute(sql: """
            INSERT INTO jobs (kind, priority, payload, status, attempts, max_attempts, not_before, dedupe_key, needs_llm, created_at)
            VALUES (?, ?, ?, 'queued', 0, ?, ?, ?, ?, ?)
            """, arguments: [kind, priority.rawValue, payload, maxAttempts, (notBefore ?? now).unix, dedupeKey, needsLLM, now.unix])
        return db.lastInsertedRowID
    }

    /// Put back jobs that were `running` when the process died.
    public func recover() async throws {
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE jobs SET status = 'queued', started_at = NULL WHERE status = 'running'")
        }
    }

    /// Next runnable job, highest priority first, FIFO within priority. LLM jobs are held while AI is paused.
    public func nextRunnable() async throws -> Job? {
        let now = clock().unix
        let paused = settings.get(SettingKey.aiPaused, default: false)
        return try await db.writer.read { db in
            let sql = """
                SELECT id, kind, priority, payload, attempts FROM jobs
                WHERE status = 'queued' AND not_before <= ? \(paused ? "AND needs_llm = 0" : "")
                ORDER BY priority DESC, id ASC LIMIT 1
                """
            guard let row = try Row.fetchOne(db, sql: sql, arguments: [now]) else { return nil }
            return Job(id: row["id"], kind: row["kind"], priority: row["priority"], payload: row["payload"], attempts: row["attempts"])
        }
    }

    private var dispatching = false

    /// Run at most one job. Returns the job that ran, if any. Used by the worker loop and by tests.
    @discardableResult
    public func runOnce() async throws -> Job? {
        // The actor can reenter during both selection and execution.
        guard !dispatching else { return nil }
        dispatching = true
        defer { dispatching = false }
        guard let job = try await nextRunnable() else { return nil }
        let now = clock().unix
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE jobs SET status = 'running', started_at = ?, attempts = attempts + 1 WHERE id = ?",
                           arguments: [now, job.id])
        }
        currentJobID = job.id
        defer { currentJobID = nil }
        guard let handler = handlers[job.kind] else {
            try await finish(job, status: "failed", error: "no handler for \(job.kind)", result: nil)
            return job
        }
        do {
            let result = try await handler.handle(job)
            try await finish(job, status: "done", error: nil, result: result)
        } catch LLMError.paused {
            // Not a failure: put it back untouched.
            try await db.writer.write { db in
                try db.execute(sql: "UPDATE jobs SET status = 'queued', attempts = attempts - 1, started_at = NULL WHERE id = ?", arguments: [job.id])
            }
        } catch LLMError.waiting(let backend, let until) {
            // Its backend is out of quota: not a failure either. It sleeps until the reset (or `resumeWaiting`).
            try await db.writer.write { db in
                try db.execute(sql: """
                    UPDATE jobs SET status = 'queued', attempts = attempts - 1, started_at = NULL, not_before = ?, error = ? WHERE id = ?
                    """, arguments: [until.unix, Self.waitingMark(backend), job.id])
            }
        } catch {
            let attempts = job.attempts + 1
            let maxAttempts = try await db.writer.read { db in
                try Int.fetchOne(db, sql: "SELECT max_attempts FROM jobs WHERE id = ?", arguments: [job.id]) ?? 3
            }
            if attempts < maxAttempts {
                let backoff = 60.0 * pow(2.0, Double(attempts - 1))
                try await db.writer.write { db in
                    try db.execute(sql: "UPDATE jobs SET status = 'queued', not_before = ?, error = ? WHERE id = ?",
                                   arguments: [self.clock().unix + backoff, "\(error)", job.id])
                }
            } else {
                try await finish(job, status: "failed", error: "\(error)", result: nil)
            }
        }
        return job
    }

    static func waitingMark(_ backend: String) -> String { "waiting: \(backend)" }

    /// The backend is back (its reset time came, or a probe succeeded): jobs waiting for it run now.
    @discardableResult
    public func resumeWaiting(_ backend: String) async throws -> Int {
        let now = clock().unix
        let n = try await db.writer.write { db -> Int in
            try db.execute(sql: "UPDATE jobs SET not_before = ?, error = NULL WHERE status = 'queued' AND error = ?",
                           arguments: [now, Self.waitingMark(backend)])
            return db.changesCount
        }
        kick()
        return n
    }

    private func finish(_ job: Job, status: String, error: String?, result: String?) async throws {
        let now = clock().unix
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE jobs SET status = ?, finished_at = ?, error = ?, result = ? WHERE id = ?",
                           arguments: [status, now, error, result, job.id])
        }
    }

    /// Start the single serial worker. Polls every `idlePoll` seconds or when kicked.
    public func start(idlePoll: TimeInterval = 15) async throws {
        guard worker == nil else { return }
        try await recover()
        worker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let ran = (try? await self.runOnce()) ?? nil
                if ran != nil { continue }
                await self.waitForWork(seconds: idlePoll)
            }
        }
    }

    // A kick during the database read must also wake us. Arm the timer and
    // consume the flag on this actor, with no suspension between those steps.
    private func waitForWork(seconds: TimeInterval) async {
        guard !Task.isCancelled else { return }
        if kicked { kicked = false; return }
        let sleep = Task { try await Task.sleep(for: .seconds(seconds)) }
        idleSleep = sleep
        _ = await sleep.result
        guard !Task.isCancelled else { return }
        idleSleep = nil
        kicked = false
    }

    public func kick() {
        kicked = true
        idleSleep?.cancel()
    }

    public func stop() {
        worker?.cancel()
        worker = nil
        idleSleep?.cancel()
        idleSleep = nil
        kicked = false
    }
}
