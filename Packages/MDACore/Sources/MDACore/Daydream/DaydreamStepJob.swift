import Foundation
import GRDB

// MARK: - The step job

public struct DaydreamStepJob: JobHandler {
    public static let kind = "daydream_step"
    let db: AppDatabase
    let runner: LLMRunner
    let queue: JobQueue
    public init(db: AppDatabase, runner: LLMRunner, queue: JobQueue) { self.db = db; self.runner = runner; self.queue = queue }

    public struct Payload: Codable, Sendable, Equatable {
        public var runID: String; public var step: DaydreamStep; public var chunk: Int
        public init(runID: String, step: DaydreamStep, chunk: Int = 0) { self.runID = runID; self.step = step; self.chunk = chunk }
        var key: String { step == .attribution ? "attribution#\(chunk)" : step.rawValue }
    }

    static func enqueue(_ db: Database, _ queue: JobQueue, _ p: Payload) throws {
        try queue.insert(db, kind: kind, priority: .daydream, payload: JSON.string(p),
                         dedupeKey: "daydream:\(p.runID):\(p.key)", needsLLM: p.step.needsLLM, maxAttempts: 2)
    }

    struct Run: Sendable {
        let payload: Payload
        let stepStart = Date()
        var id: String; var day: String; var trigger: String; var d0: Double; var end: Double; var startedAt: Double; var status: String
        /// The day this run covers, as recorded when it started (later boundary moves don't change a run).
        var period: DayPeriod { DayPeriod(day: day, start: Date(timeIntervalSince1970: d0), end: Date(timeIntervalSince1970: end)) }
        /// Midnight of the calendar date after the run's day: plans are still written in that date's HH:MM (P6 moves
        /// them to the next waking period). Equals d0 + 24 h in calendar mode.
        var nextDate: (day: String, t0: Double) {
            let d = WakingPeriods.nextDay(day)
            return (d, TodayReader.dayStart(for: WakingPeriods.noon(of: d) ?? Date(timeIntervalSince1970: d0 + 86_400 + 3600)).unix)
        }
    }

    public func handle(_ job: Job) async throws -> String? {
        let p = try JSON.decode(Payload.self, job.payload)
        guard let run = try await db.writer.read({ db in
            try Row.fetchOne(db, sql: "SELECT * FROM daydream_runs WHERE id = ?", arguments: [p.runID]).map {
                Run(payload: p, id: $0["id"], day: $0["day"], trigger: $0["trigger"], d0: $0["scope_start"], end: $0["scope_end"],
                    startedAt: $0["started_at"], status: $0["status"])
            }
        }) else { return "no run \(p.runID)" }
        guard run.status == "running" else { return "run \(run.status)" }
        do {
            let already = try await db.writer.write { db in
                if try Self.completed(db, p) {
                    // Old versions could exit between a checkpoint and its successor.
                    try self.scheduleNext(db, run)
                    return true
                }
                try db.execute(sql: "UPDATE daydream_runs SET current_step = ? WHERE id = ?", arguments: [p.key, run.id])
                return false
            }
            if already {
                await queue.kick()
                return "step \(p.key) already done"
            }
            return try await perform(p, run: run, jobID: job.id)
        } catch let e as LLMError where e.isDeferral {
            throw e   // paused / waiting for quota: the run stays open and the step runs later
        } catch {
            let maxAttempts = try await db.writer.read { db in
                try Int.fetchOne(db, sql: "SELECT max_attempts FROM jobs WHERE id = ?", arguments: [job.id]) ?? 2
            }
            if job.attempts + 1 >= maxAttempts {
                try await db.writer.write { db in
                    try db.execute(sql: "UPDATE daydream_runs SET status = 'failed', finished_at = ?, error = ? WHERE id = ? AND status = 'running'",
                                   arguments: [Date().unix, "\(p.key): \(error)", run.id])
                }
            }
            throw error
        }
    }

    private static func completed(_ db: Database, _ p: Payload) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM daydream_steps WHERE run_id = ? AND step = ?)",
                          arguments: [p.runID, p.key]) == true
    }

    private func scheduleNext(_ db: Database, _ run: Run) throws {
        let p = run.payload
        let next: Payload
        switch p.step {
        case .attribution:
            // New activity can arrive during inference. Recheck grouping without
            // rebuilding the whole day of OCR, subtitle text and model inputs.
            let n = try SubtitleBatcher.groups(Daydream.daySegments(db, from: run.d0, to: run.end)).count
            next = (p.chunk + 1) * Daydream.chunkLines < n
                ? Payload(runID: run.id, step: .attribution, chunk: p.chunk + 1)
                : Payload(runID: run.id, step: .reconcile)
        case .reconcile: next = Payload(runID: run.id, step: .review)
        case .review: next = Payload(runID: run.id, step: .plan)
        case .plan: next = Payload(runID: run.id, step: .report)
        case .report: return
        }
        if try !Self.completed(db, next) { try Self.enqueue(db, queue, next) }
    }

    /// Keep model calls outside the write lock. Persist effects, checkpoint and
    /// queued successor together, including the report's final status change.
    func commit(_ run: Run, effects: @escaping @Sendable (Database) throws -> (String, [String], String)) async throws -> String {
        let summary = try await db.writer.write { db in
            let (json, calls, message) = try effects(db)
            let ms = Int(Date().timeIntervalSince(run.stepStart) * 1000)
            try db.execute(sql: """
                INSERT INTO daydream_steps (id, run_id, step, created_at, duration_ms, llm_call_ids, output_json) VALUES (?,?,?,?,?,?,?)
                """, arguments: [IDs.new(), run.id, run.payload.key, Date().unix, ms, try JSON.string(calls), json])
            try self.scheduleNext(db, run)
            return "\(run.payload.key): \(message) (\(ms / 1000)s)"
        }
        await queue.kick()
        return summary
    }

    func stepOutput<T: Decodable>(_ type: T.Type, run: Run, step: String) async throws -> T {
        guard let s = try await db.writer.read({ db in
            try String.fetchOne(db, sql: "SELECT output_json FROM daydream_steps WHERE run_id = ? AND step = ?", arguments: [run.id, step])
        }) else { throw DaydreamError.missingStep(step) }
        return try JSON.decode(T.self, s)
    }

    func perform(_ p: Payload, run: Run, jobID: Int64) async throws -> String {
        switch p.step {
        case .attribution: return try await attribution(p, run: run, jobID: jobID)
        case .reconcile: return try await reconcile(run: run)
        case .review: return try await review(run: run, jobID: jobID)
        case .plan: return try await plan(run: run, jobID: jobID)
        case .report: return try await report(run: run)
        }
    }
}

extension DaydreamStep {
    var needsLLM: Bool { self == .attribution || self == .review || self == .plan }
}
