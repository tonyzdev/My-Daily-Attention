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

    static func enqueue(_ queue: JobQueue, _ p: Payload) async throws {
        try await queue.enqueue(kind: kind, priority: .daydream, payload: try JSON.string(p), needsLLM: p.step.needsLLM, maxAttempts: 2)
    }

    struct Run: Sendable {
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
                Run(id: $0["id"], day: $0["day"], trigger: $0["trigger"], d0: $0["scope_start"], end: $0["scope_end"],
                    startedAt: $0["started_at"], status: $0["status"])
            }
        }) else { return "no run \(p.runID)" }
        guard run.status == "running" else { return "run \(run.status)" }
        let already = try await db.writer.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM daydream_steps WHERE run_id = ? AND step = ?)", arguments: [run.id, p.key]) ?? false
        }
        if already {
            if let next = try await nextPayload(after: p, run: run) { try await Self.enqueue(queue, next) }
            return "step \(p.key) already done"
        }
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE daydream_runs SET current_step = ? WHERE id = ?", arguments: [p.key, run.id])
        }
        let t0 = Date()
        do {
            let (json, calls, summary) = try await perform(p, run: run, jobID: job.id)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            try await db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO daydream_steps (id, run_id, step, created_at, duration_ms, llm_call_ids, output_json) VALUES (?,?,?,?,?,?,?)
                    """, arguments: [IDs.new(), run.id, p.key, Date().unix, ms, try JSON.string(calls), json])
            }
            if let next = try await nextPayload(after: p, run: run) { try await Self.enqueue(queue, next) }
            return "\(p.key): \(summary) (\(ms / 1000)s)"
        } catch let e as LLMError where e.isDeferral {
            throw e   // paused / waiting for quota: the run stays open and the step runs later
        } catch {
            let maxAttempts = try await db.writer.read { db in
                try Int.fetchOne(db, sql: "SELECT max_attempts FROM jobs WHERE id = ?", arguments: [job.id]) ?? 2
            }
            if job.attempts + 1 >= maxAttempts {
                try await db.writer.write { db in
                    try db.execute(sql: "UPDATE daydream_runs SET status = 'failed', finished_at = ?, error = ? WHERE id = ?",
                                   arguments: [Date().unix, "\(p.key): \(error)", run.id])
                }
            }
            throw error
        }
    }

    func nextPayload(after p: Payload, run: Run) async throws -> Payload? {
        switch p.step {
        case .attribution:
            let parts = try await db.writer.read { db in try Self.attributionParts(db, run: run) }
            return p.chunk + 1 < parts ? Payload(runID: run.id, step: .attribution, chunk: p.chunk + 1) : Payload(runID: run.id, step: .reconcile)
        case .reconcile: return Payload(runID: run.id, step: .review)
        case .review: return Payload(runID: run.id, step: .plan)
        case .plan: return Payload(runID: run.id, step: .report)
        case .report: return nil
        }
    }

    static func attributionParts(_ db: Database, run: Run) throws -> Int {
        let n = try Daydream.dayLines(db, from: run.d0, to: run.end).count
        return max(1, (n + Daydream.chunkLines - 1) / Daydream.chunkLines)
    }

    func stepOutput<T: Decodable>(_ type: T.Type, run: Run, step: String) async throws -> T {
        guard let s = try await db.writer.read({ db in
            try String.fetchOne(db, sql: "SELECT output_json FROM daydream_steps WHERE run_id = ? AND step = ?", arguments: [run.id, step])
        }) else { throw DaydreamError.missingStep(step) }
        return try JSON.decode(T.self, s)
    }

    func perform(_ p: Payload, run: Run, jobID: Int64) async throws -> (String, [String], String) {
        switch p.step {
        case .attribution: return try await attribution(p, run: run, jobID: jobID)
        case .reconcile:
            let r = try await reconcile(run: run)
            return (try JSON.string(r), [], "\(r.rows.count) spheres, \(r.at_computer_min) min")
        case .review: return try await review(run: run, jobID: jobID)
        case .plan: return try await plan(run: run, jobID: jobID)
        case .report: return try await report(run: run)
        }
    }
}

extension DaydreamStep {
    var needsLLM: Bool { self == .attribution || self == .review || self == .plan }
}
