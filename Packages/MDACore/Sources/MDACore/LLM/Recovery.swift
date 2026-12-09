import Foundation
import GRDB

/// After codex runs out of quota (or any outage that left work undone): what to do when it is back.
/// Everything here is idempotent: it looks at what has no result yet and queues that, deduped.
public enum LLMRecovery {
    /// How far back undone work is picked up.
    public static let lookback: TimeInterval = 7 * 86_400

    /// The backend is back: clear its pause, wake the jobs waiting for it, queue what never got done.
    public static func resume(db: AppDatabase, queue: JobQueue, backend: String, now: Date = Date()) async throws -> String {
        try BackendGate(SettingsStore(db)).clearPause(backend)
        let woke = try await queue.resumeWaiting(backend)
        let b = try await backfill(db: db, queue: queue, now: now)
        return "\(backend) resumed: \(woke) waiting jobs, \(b)"
    }

    /// Subtitle batches with no attribution and entries with no tidy (their jobs failed, or were split off while
    /// codex was out). Daydreams are picked up by `daydreamBackfill` (one run at a time).
    @discardableResult
    public static func backfill(db: AppDatabase, queue: JobQueue, now: Date = Date()) async throws -> String {
        let since = now.unix - lookback
        let (batches, untidied, old) = try await db.writer.read { db -> ([String], Int, [String]) in
            let b = try String.fetchAll(db, sql: """
                SELECT b.id FROM subtitle_batches b
                WHERE b.created_at >= ?
                  AND NOT EXISTS (SELECT 1 FROM derivations d WHERE d.kind = 'attribution' AND d.note = 'batch:' || b.id)
                  AND NOT EXISTS (SELECT 1 FROM jobs j WHERE j.kind = ? AND j.status IN ('queued','running')
                                  AND j.payload LIKE '%' || b.id || '%')
                ORDER BY b.range_start
                """, arguments: [since, SubtitleAttributionJob.kind])
            let u = try Int.fetchOne(db, sql: "SELECT count(*) FROM entries WHERE created_at >= ? AND id NOT IN (SELECT entry_id FROM entry_tidies)",
                                     arguments: [since]) ?? 0
            return (b, u, try DeadlineBackfill.candidates(db, now: now))
        }
        for id in batches {
            try await queue.enqueue(kind: SubtitleAttributionJob.kind, priority: .subtitle, payload: try JSON.string(["batchID": id]),
                                    dedupeKey: "\(SubtitleAttributionJob.kind):\(id)")
        }
        if untidied > 0 { try await queue.enqueue(kind: QuickTidyJob.kind, priority: .paste, dedupeKey: QuickTidyJob.kind) }
        // Old pastes tidied before deadlines were understood: read once more for what is still ahead.
        try await DeadlineBackfill.enqueue(queue, ids: old)
        return "\(batches.count) batches to attribute, \(untidied) entries to tidy, \(old.count) old pastes to check for deadlines"
    }

    /// A day whose last daydream failed for quota and that has had no good run since: its scope start. Oldest
    /// first, within `lookback`; nil while a run is going.
    public static func daydreamBackfill(_ db: Database, now: Date) throws -> Date? {
        if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM daydream_runs WHERE status = 'running')") == true { return nil }
        let t = try Double.fetchOne(db, sql: """
            SELECT r.scope_start FROM daydream_runs r
            WHERE r.status = 'failed' AND r.started_at >= ?
              AND (r.error LIKE '%usage limit%' OR r.error LIKE '%quota:%')
              AND NOT EXISTS (SELECT 1 FROM daydream_runs o WHERE o.day = r.day AND o.started_at > r.started_at)
              AND NOT EXISTS (SELECT 1 FROM daydream_runs o WHERE o.day = r.day AND o.status = 'done')
            ORDER BY r.scope_start LIMIT 1
            """, arguments: [now.unix - lookback])
        return t.map(Date.init(timeIntervalSince1970:))
    }
}

/// The "现在重试" probe: the smallest call that tells whether codex answers again.
public struct ProbeTask: LLMTask {
    public static let name = "Probe"
    public static let promptVersion = "probe.v1"
    public static let tier = LLMTier.fast
    public static let outputSchema = #"{"type":"object","properties":{"ok":{"type":"boolean"}},"required":["ok"],"additionalProperties":false}"#
    public struct Input: Codable, Sendable { public init() {} }
    public struct Output: Codable, Sendable { public var ok: Bool }
    public init() {}
    public func prompt(for input: Input) -> String { #"Reply with the JSON {"ok": true}."# }
}
