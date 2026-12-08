import Foundation
import GRDB

/// The user's side of the inbox and reminders: file a paste to a line (or just clear it), cancel a reminder,
/// and the notifier's bookkeeping (which reminders are due, which have fired).
public struct InboxStore: Sendable {
    let db: AppDatabase
    public init(_ db: AppDatabase) { self.db = db }

    /// File an inbox paste. With a line: a user tidy supersedes the AI's (same content, this line), and its
    /// todo / reminder follow it to the line. Without: it just leaves the inbox.
    public func file(_ entryID: String, to sphereID: String?, now: Date = Date()) throws {
        try db.writer.write { db in
            if let sphereID {
                guard var t = try EntryTidy.fetchOne(db, sql: """
                    SELECT t.* FROM entry_tidies t JOIN derivations d ON d.id = t.derivation_id
                    WHERE t.entry_id = ? ORDER BY d.created_at DESC LIMIT 1
                    """, arguments: [entryID]) else { return }
                let d = Derivation(kind: "entry_tidy", producer: .user, promptVersion: nil, llmCallId: nil,
                                   createdAt: now)
                try d.insert(db)
                t.id = IDs.new(); t.derivationId = d.id; t.sphereId = sphereID; t.proposedSphereName = nil
                try t.insert(db)
                try db.execute(sql: "UPDATE next_steps SET sphere_id = ? WHERE source_entry_id = ? AND sphere_id IS NULL", arguments: [sphereID, entryID])
                try db.execute(sql: "UPDATE reminders SET sphere_id = ? WHERE entry_id = ?", arguments: [sphereID, entryID])
            }
            try db.execute(sql: "INSERT OR REPLACE INTO entry_filings (entry_id, filed_at) VALUES (?, ?)", arguments: [entryID, now.unix])
        }
    }

    public func cancelReminder(_ id: String, now: Date = Date()) throws {
        try db.writer.write { try $0.execute(sql: "UPDATE reminders SET cancelled_at = ? WHERE id = ?", arguments: [now.unix, id]) }
    }

    public struct Pending: Sendable, Equatable { public var id: String; public var text: String; public var due: Date }

    /// Reminders still to notify (not fired, not cancelled).
    public func pendingReminders() throws -> [Pending] {
        try db.writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, text, due_at FROM reminders WHERE kind = 'remind' AND notified_at IS NULL AND cancelled_at IS NULL ORDER BY due_at
                """).map { Pending(id: $0["id"], text: $0["text"], due: Date(timeIntervalSince1970: $0["due_at"])) }
        }
    }

    public func cancelledReminderIDs(since: Date) throws -> [String] {
        try db.writer.read { try String.fetchAll($0, sql: "SELECT id FROM reminders WHERE cancelled_at >= ?", arguments: [since.unix]) }
    }

    public func markNotified(_ ids: [String], at: Date) throws {
        guard !ids.isEmpty else { return }
        try db.writer.write { db in
            for id in ids { try db.execute(sql: "UPDATE reminders SET notified_at = ? WHERE id = ? AND notified_at IS NULL", arguments: [at.unix, id]) }
        }
    }
}
