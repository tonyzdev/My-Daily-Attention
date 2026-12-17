import Foundation
import GRDB

/// Pastes tidied before the tidy understood intents (quick_tidy < v4) never got their deadlines or reminders.
/// Each such recent text entry is read once more by QuickTidy, as of the moment it was pasted ("还有 28 天" counts
/// from then). Only what is still ahead is written: a deadline, or a clock reminder. Nothing else of the old tidy
/// changes (its line, next step and inbox state stay as they are). One derivation per entry marks it done.
public enum DeadlineBackfill {
    public static let derivationKind = "deadline_backfill"
    /// How far back entries are looked at.
    public static let lookback: TimeInterval = 30 * 86_400

    /// Text entries in `lookback` whose every tidy predates intents, with no reminder and no backfill yet.
    public static func candidates(_ db: Database, now: Date) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT e.id FROM entries e
            WHERE e.created_at >= ? AND e.text IS NOT NULL AND e.text != ''
              AND EXISTS (SELECT 1 FROM entry_tidies t WHERE t.entry_id = e.id)
              AND NOT EXISTS (SELECT 1 FROM entry_tidies t WHERE t.entry_id = e.id AND t.intents IS NOT NULL)
              AND NOT EXISTS (SELECT 1 FROM reminders r WHERE r.entry_id = e.id)
              AND NOT EXISTS (SELECT 1 FROM derivations d WHERE d.kind = ? AND d.note = 'entry:' || e.id)
            ORDER BY e.created_at
            """, arguments: [now.unix - lookback, derivationKind])
    }

    static func enqueue(_ queue: JobQueue, ids: [String]) async throws {
        for id in ids {
            try await queue.enqueue(kind: DeadlineBackfillJob.kind, priority: .maintenance,
                                    payload: try JSON.string(DeadlineBackfillJob.Payload(entryID: id)),
                                    dedupeKey: "\(DeadlineBackfillJob.kind):\(id)")
        }
    }

    /// Writes what is still ahead and the marker. Returns what was written ("deadline", "remind").
    @discardableResult
    static func apply(_ item: QuickTidy.OutItem?, entry: Entry, callID: String?, sphereID: String?, db: AppDatabase,
                      now: Date = Date()) async throws -> [String] {
        try await db.writer.write { db in
            let d = Derivation(kind: derivationKind, producer: .aiQuick, promptVersion: QuickTidy.promptVersion + "+backfill",
                               llmCallId: callID, scopeStart: entry.createdAt, scopeEnd: entry.createdAt, note: "entry:\(entry.id)")
            try d.insert(db)
            guard let item else { return [] }
            var wrote: [String] = []
            let intents = (item.intents ?? []).compactMap(QuickTidy.Intent.init(rawValue:))
            guard intents.contains(.deadline) || intents.contains(.remind) || intents.contains(.todo) else { return [] }
            if intents.contains(.deadline), let due = QuickTidyJob.parseTime(item.due_at), due > now {
                try db.execute(sql: """
                    INSERT OR IGNORE INTO reminders (id, entry_id, kind, text, due_at, sphere_id, created_at) VALUES (?, ?, 'deadline', ?, ?, ?, ?)
                    """, arguments: [IDs.new(), entry.id, item.next_step?.nilIfEmpty ?? item.title, due.unix, sphereID, now.unix])
                if db.changesCount > 0 { wrote.append("deadline") }
            }
            let trigger = item.remind_trigger.flatMap(ReminderTrigger.init(rawValue:)) ?? .at
            if trigger == .at, let at = QuickTidyJob.parseTime(item.remind_at), at > now {
                let text = item.remind_text?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? item.title
                try db.execute(sql: """
                    INSERT OR IGNORE INTO reminders (id, entry_id, kind, text, due_at, sphere_id, created_at, trigger, delay_min)
                    VALUES (?, ?, 'remind', ?, ?, ?, ?, 'at', NULL)
                    """, arguments: [IDs.new(), entry.id, text, at.unix, sphereID, now.unix])
                if db.changesCount > 0 { wrote.append("remind") }
            }
            return wrote
        }
    }
}

/// Job: one old entry (payload entryID) read again as of its paste time.
public struct DeadlineBackfillJob: JobHandler {
    public static let kind = "deadline_backfill"
    let db: AppDatabase
    let runner: LLMRunner
    public init(db: AppDatabase, runner: LLMRunner) { self.db = db; self.runner = runner }
    public struct Payload: Codable, Sendable { public var entryID: String }

    public func handle(_ job: Job) async throws -> String? {
        let id = try JSON.decode(Payload.self, job.payload).entryID
        guard let (entry, spheres, sphereID) = try await db.writer.read({ db -> (Entry, [Sphere], String?)? in
            guard try DeadlineBackfill.candidates(db, now: Date()).contains(id),
                  let e = try Entry.fetchOne(db, key: id) else { return nil }
            let spheres = try Sphere.fetchAll(db, sql: "SELECT * FROM spheres WHERE status IN ('active','shelved','proposed') ORDER BY created_at")
            let sid = try String.fetchOne(db, sql: "SELECT sphere_id FROM entry_tidies WHERE entry_id = ? ORDER BY rowid DESC LIMIT 1", arguments: [id])
            return (e, spheres, sid)
        }) else { return "entry \(id): nothing to backfill" }
        let input = QuickTidy.Input(
            now: BeijingTime.iso(Date(timeIntervalSince1970: entry.createdAt)),
            items: [.init(entryId: entry.id, kind: entry.kind.rawValue, text: entry.text, url: nil, imageIndex: nil)],
            spheres: spheres.map { .init(id: $0.id, name: $0.name, status: $0.status.rawValue) },
            profile: [], imagePaths: [], localInputs: true,
            secretary: "秘书的当前认知：（这是对一条旧粘贴的补读，\"现在\"是它被粘贴的时刻；只需判断截止时间和提醒时刻）")
        let result = try await runner.run(QuickTidy(), input, jobID: job.id)
        let wrote = try await DeadlineBackfill.apply(result.output.items.first { $0.entry_id == entry.id }, entry: entry,
                                                     callID: result.callID, sphereID: sphereID, db: db)
        return "entry \(id): \(wrote.isEmpty ? "nothing ahead" : wrote.joined(separator: " + ")) via \(result.callID)"
    }
}
