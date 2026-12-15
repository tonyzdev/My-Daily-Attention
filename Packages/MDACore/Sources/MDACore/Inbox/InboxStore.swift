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

    // MARK: To-dos

    /// 不做: off the list (kept in the record; undo restores it).
    public func dropTodo(_ id: String, now: Date = Date()) throws {
        try db.writer.write { try $0.execute(sql: "UPDATE next_steps SET dropped_at = ? WHERE id = ? AND dropped_at IS NULL", arguments: [now.unix, id]) }
    }
    public func restoreTodo(_ id: String) throws {
        try db.writer.write { try $0.execute(sql: "UPDATE next_steps SET dropped_at = NULL WHERE id = ?", arguments: [id]) }
    }
    /// 改时间: what the user said about when ("明天下午", "等 X 回复后"). The next re-plan follows it.
    public func retimeTodo(_ id: String, when: String, now: Date = Date()) throws {
        let w = when.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !w.isEmpty else { return }
        try db.writer.write {
            try TodoTiming.request($0, id: id, text: w, now: now)
        }
    }

    public struct Due: Sendable, Equatable { public var id: String; public var text: String; public var missed: Bool }

    /// Reminders that should reach the user now (ReminderPolicy). Records why the others are held; none is dropped
    /// for being old. Nothing is marked sent here: the caller does that once the user has seen it.
    public func dueReminders(now: Date) throws -> [Due] {
        try db.writer.write { db in
            var out: [Due] = []
            for (r, d) in try ReminderPolicy.evaluate(db, now: now, cache: self.db.attributionCache) {
                var held: String? = nil
                switch d {
                case .wait: break
                case .hold(let why): held = why
                case .fire(let missed): out.append(Due(id: r.id, text: r.text, missed: missed))
                }
                try db.execute(sql: "UPDATE reminders SET held_reason = ? WHERE id = ? AND held_reason IS NOT ?", arguments: [held, r.id, held])
            }
            return out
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

    // Reserve delivery before crossing the macOS boundary. A crash cannot
    // re-alert the same event. The outstanding card remains independently visible.
    public func reserveDelivery(_ id:String,at date:Date)throws -> Bool {
        try db.writer.write { db in
            try db.execute(sql:"UPDATE reminders SET notified_at=? WHERE id=? AND notified_at IS NULL AND cancelled_at IS NULL AND due_at<=?",arguments:[date.unix,id,date.unix])
            return db.changesCount==1
        }
    }
    public func releaseDelivery(_ id:String,at date:Date)throws {
        try db.writer.write {db in
            try db.execute(sql:"UPDATE reminders SET notified_at=NULL WHERE id=? AND notified_at=? AND cancelled_at IS NULL",arguments:[id,date.unix])
        }
    }
}
