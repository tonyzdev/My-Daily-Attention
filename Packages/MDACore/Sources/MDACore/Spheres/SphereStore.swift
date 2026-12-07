import Foundation
import GRDB

/// Work lines ("spheres"). AI only proposes; a line exists once the user confirms (optionally renamed).
/// Active area holds at most 10; the rest are shelved. Every status change appends a `sphere_events` row.
public struct SphereStore: Sendable {
    public static let maxActive = 10
    /// Colour tokens for active lines (s4 = proposed/shelved, s5 = 休息/娱乐 are taken).
    public static let activeColors = ["s1", "s2", "s3", "s6", "s7", "s8", "s9", "s10", "s11", "s12"]
    let db: AppDatabase
    public init(_ db: AppDatabase) { self.db = db }

    public enum Failure: Error, Equatable { case notFound, invalidState(String), emptyName }

    /// Confirm a proposal (optionally renamed). Goes active if a slot is free, otherwise shelved.
    @discardableResult
    public func confirm(_ id: String, name: String? = nil, now: Date = Date()) throws -> Sphere.Status {
        try db.writer.write { db in
            var s = try Self.fetch(db, id)
            guard s.status == .proposed else { throw Failure.invalidState("not proposed") }
            if let name {
                let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !n.isEmpty else { throw Failure.emptyName }
                if n != s.name { try Self.event(db, id, "renamed", ["from": s.name, "to": n], now); s.name = n }
            }
            s.confirmedAt = now.unix
            try Self.event(db, id, "confirmed", [:], now)
            if try Self.activeCount(db) < Self.maxActive {
                try Self.makeActive(db, &s, now: now)
            } else {
                s.status = .shelved; s.slot = nil
                try Self.event(db, id, "shelved", ["reason": "active_full"], now)
            }
            s.updatedAt = now.unix
            try s.update(db)
            return s.status
        }
    }

    /// Reject a proposal. Entries already filed under it keep pointing at it (archived, not deleted).
    public func reject(_ id: String, now: Date = Date()) throws {
        try db.writer.write { db in
            var s = try Self.fetch(db, id)
            guard s.status == .proposed else { throw Failure.invalidState("not proposed") }
            s.status = .archived; s.updatedAt = now.unix
            try s.update(db)
            try Self.event(db, id, "rejected", [:], now)
        }
    }

    public func rename(_ id: String, to name: String, now: Date = Date()) throws {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { throw Failure.emptyName }
        try db.writer.write { db in
            var s = try Self.fetch(db, id)
            guard n != s.name else { return }
            try Self.event(db, id, "renamed", ["from": s.name, "to": n], now)
            s.name = n; s.updatedAt = now.unix
            try s.update(db)
        }
    }

    /// Move a shelved line into the active area. When full, `replacing` (or the last slot) is shelved.
    public func activate(_ id: String, replacing: String? = nil, now: Date = Date()) throws {
        try db.writer.write { db in
            var s = try Self.fetch(db, id)
            guard s.status == .shelved else { throw Failure.invalidState("not shelved") }
            if try Self.activeCount(db) >= Self.maxActive {
                let victimID = try replacing ?? String.fetchOne(db, sql: "SELECT id FROM spheres WHERE status = 'active' ORDER BY slot DESC LIMIT 1")
                guard let victimID else { throw Failure.notFound }
                var v = try Self.fetch(db, victimID)
                guard v.status == .active else { throw Failure.invalidState("replacement not active") }
                v.status = .shelved; v.slot = nil; v.updatedAt = now.unix
                try v.update(db)
                try Self.event(db, v.id, "shelved", ["reason": "swapped_out", "by": id], now)
            }
            try Self.makeActive(db, &s, now: now)
            s.shelvedUnseen = 0; s.updatedAt = now.unix
            try s.update(db)
        }
    }

    public func shelve(_ id: String, now: Date = Date()) throws {
        try db.writer.write { db in
            var s = try Self.fetch(db, id)
            guard s.status == .active else { throw Failure.invalidState("not active") }
            s.status = .shelved; s.slot = nil; s.updatedAt = now.unix
            try s.update(db)
            try Self.event(db, id, "shelved", ["reason": "user"], now)
        }
    }

    /// The user looked at the shelved list: clear the "new items" counters.
    public func markShelvedSeen() throws {
        try db.writer.write { db in try db.execute(sql: "UPDATE spheres SET shelved_unseen = 0 WHERE status = 'shelved'") }
    }

    public func completeNextStep(_ stepID: String, now: Date = Date()) throws {
        try db.writer.write { db in
            try db.execute(sql: "UPDATE next_steps SET done_at = ? WHERE id = ? AND done_at IS NULL", arguments: [now.unix, stepID])
        }
    }

    // MARK: helpers

    static func fetch(_ db: Database, _ id: String) throws -> Sphere {
        guard let s = try Sphere.fetchOne(db, key: id) else { throw Failure.notFound }
        return s
    }

    static func activeCount(_ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT count(*) FROM spheres WHERE status = 'active'") ?? 0
    }

    /// Lowest free slot; keeps the line's previous colour when no other active line uses it.
    static func makeActive(_ db: Database, _ s: inout Sphere, now: Date) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT slot, color FROM spheres WHERE status = 'active' AND id != ?", arguments: [s.id])
        let usedSlots = Set(rows.compactMap { $0["slot"] as Int? })
        let usedColors = Set(rows.compactMap { $0["color"] as String? })
        s.slot = (0..<maxActive).first { !usedSlots.contains($0) } ?? 0
        if s.color == nil || usedColors.contains(s.color!) || !activeColors.contains(s.color!) {
            s.color = activeColors.first { !usedColors.contains($0) } ?? activeColors[s.slot!]
        }
        s.status = .active
        try event(db, s.id, "activated", ["slot": "\(s.slot!)", "color": s.color!], now)
    }

    static func event(_ db: Database, _ id: String, _ kind: String, _ payload: [String: String], _ now: Date) throws {
        try db.execute(sql: "INSERT INTO sphere_events (id, sphere_id, at, event, payload) VALUES (?,?,?,?,?)",
                       arguments: [IDs.new(), id, now.unix, kind, try JSON.string(payload)])
    }
}
