import Foundation
import GRDB

/// Work lines ("spheres"). AI only proposes; a line exists once the user confirms (optionally renamed).
/// Active area holds at most 10 top-level lines; the rest are shelved. Every status change appends a `sphere_events` row.
public struct SphereStore: Sendable {
    public static let maxActive = 10
    /// Colour tokens for active lines (s4 = proposed/shelved, s5 = 休息/娱乐 are taken).
    public static let activeColors = ["s1", "s2", "s3", "s6", "s7", "s8", "s9", "s10", "s11", "s12"]
    let db: AppDatabase
    public init(_ db: AppDatabase) { self.db = db }

    public enum Failure: Error, Equatable { case notFound, invalidState(String), emptyName }

    /// Confirm a proposal (optionally renamed). Goes active if a slot is free, otherwise shelved.
    @discardableResult
    public func confirm(_ id: String, name: String? = nil, parentID: String? = nil, now: Date = Date()) throws -> Sphere.Status {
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
            if let parentID {
                try Self.validateParent(db, childID: id, parentID: parentID)
                s.parentID = parentID
                try Self.event(db, id, "parent_changed", ["to": parentID], now)
            }
            if try Self.hasRoom(db, for: s) {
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
    /// `forever` (别再提): a similar name is never proposed again; otherwise it may come back with enough new activity.
    public func reject(_ id: String, forever: Bool = false, now: Date = Date()) throws {
        try db.writer.write { db in
            var s = try Self.fetch(db, id)
            guard s.status == .proposed else { throw Failure.invalidState("not proposed") }
            s.status = .archived; s.updatedAt = now.unix
            try s.update(db)
            try Self.event(db, id, "rejected", forever ? ["forever": "1"] : [:], now)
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

    /// Only the grouping changes. Historical assignments, notes and steps retain their original ids.
    public func setParent(_ childID: String, parentID: String?, now: Date = Date()) throws {
        try db.writer.write { db in
            var child = try Self.fetch(db, childID)
            guard child.status == .active || child.status == .shelved || child.completedAt != nil else {
                throw Failure.invalidState("请先确认工作线")
            }
            guard child.parentID != parentID else { return }
            var changes: [String: String] = [:]
            changes["from"] = child.parentID
            changes["to"] = parentID
            child.parentID = parentID
            if let parentID {
                try Self.validateParent(db, childID: childID, parentID: parentID)
                child.slot = nil
            } else if child.status == .active {
                guard try Self.activeCount(db) < Self.maxActive else {
                    throw Failure.invalidState("顶层工作线已满，请先搁置一条工作线再移出")
                }
                try Self.assignSlot(db, &child)
            }
            child.updatedAt = now.unix
            try child.update(db)
            try Self.event(db, childID, "parent_changed", changes, now)
        }
    }

    private static func validateParent(_ db: Database, childID: String, parentID: String) throws {
        let parent = try fetch(db, parentID)
        guard childID != parentID, parent.status == .active, parent.parentID == nil else {
            throw Failure.invalidState("请选择其他活跃的顶层工作线")
        }
        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM spheres WHERE parent_id = ?)", arguments: [childID]) == true {
            throw Failure.invalidState("只支持一层关系，请先移出所有子项目（包括已完成和搁置的）")
        }
    }

    private static func requireNoActiveChildren(_ db: Database, _ id: String) throws {
        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM spheres WHERE parent_id = ? AND status = 'active')", arguments: [id]) == true {
            throw Failure.invalidState("请先完成、搁置或移出活跃子项目")
        }
    }

    /// Move a shelved line into the active area. When full, `replacing` (or the last slot) is shelved.
    public func activate(_ id: String, replacing: String? = nil, now: Date = Date()) throws {
        try db.writer.write { db in
            var s = try Self.fetch(db, id)
            guard s.status == .shelved else { throw Failure.invalidState("not shelved") }
            if s.parentID == nil, try Self.activeCount(db) >= Self.maxActive {
                let victimID = try replacing ?? String.fetchOne(db, sql: """
                    SELECT id FROM spheres AS root WHERE status = 'active' AND parent_id IS NULL
                    AND NOT EXISTS (SELECT 1 FROM spheres WHERE parent_id = root.id AND status = 'active')
                    ORDER BY slot DESC LIMIT 1
                    """)
                guard let victimID else { throw Failure.invalidState("所有顶层工作线都有活跃子项目，请先腾出名额") }
                var v = try Self.fetch(db, victimID)
                guard v.status == .active, v.parentID == nil else { throw Failure.invalidState("只能替换活跃的顶层工作线") }
                try Self.requireNoActiveChildren(db, victimID)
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
            try Self.requireNoActiveChildren(db, id)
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

    /// Undo a completion (manual tick or one detected from what the user typed).
    public func reopenNextStep(_ stepID: String) throws {
        try db.writer.write { db in
            try db.execute(sql: "UPDATE next_steps SET done_at = NULL, done_entry_id = NULL WHERE id = ?", arguments: [stepID])
        }
    }

    /// The line is finished: archived with `completed_at`, its open checks are resolved. Not the same as shelving
    /// (paused, may come back). Undo with `reopen`.
    public func complete(_ id: String, now: Date = Date()) throws {
        try db.writer.write { db in
            var s = try Self.fetch(db, id)
            guard s.status == .active || s.status == .shelved else { throw Failure.invalidState("not active or shelved") }
            try Self.requireNoActiveChildren(db, id)
            s.status = .archived; s.slot = nil; s.completedAt = now.unix; s.updatedAt = now.unix
            try s.update(db)
            try Self.event(db, id, "completed", [:], now)
            try Self.resolveChecks(db, sphere: id, as: "completed", now: now)
        }
    }

    /// Undo `complete`: back to the active area if there is room, otherwise the shelf.
    public func reopen(_ id: String, now: Date = Date()) throws {
        try db.writer.write { db in
            var s = try Self.fetch(db, id)
            guard s.status == .archived, s.completedAt != nil else { throw Failure.invalidState("not completed") }
            s.completedAt = nil
            if try Self.hasRoom(db, for: s) { try Self.makeActive(db, &s, now: now) } else { s.status = .shelved }
            s.updatedAt = now.unix
            try s.update(db)
            try Self.event(db, id, "reopened", [:], now)
        }
    }

    public enum CheckAnswer: String, Sendable { case completed, shelved, ongoing, waiting }

    /// Answer an "is this line over?" check. Only `completed` / `shelved` change the line.
    public func answerCheck(_ checkID: String, _ answer: CheckAnswer, now: Date = Date()) throws {
        let sid = try db.writer.read { try String.fetchOne($0, sql: "SELECT sphere_id FROM sphere_checks WHERE id = ?", arguments: [checkID]) }
        guard let sid else { throw Failure.notFound }
        switch answer {
        case .completed: try complete(sid, now: now)
        case .shelved:
            if try db.writer.read({ try Self.fetch($0, sid).status }) == .active { try shelve(sid, now: now) }
            fallthrough
        default:
            try db.writer.write { db in try Self.resolveChecks(db, sphere: sid, as: answer.rawValue, now: now) }
        }
    }

    static func resolveChecks(_ db: Database, sphere: String, as resolution: String, now: Date) throws {
        try db.execute(sql: "UPDATE sphere_checks SET resolved_at = ?, resolution = ? WHERE sphere_id = ? AND resolved_at IS NULL",
                       arguments: [now.unix, resolution, sphere])
    }

    /// Adds an open check unless one is already open for the line (the user's own words replace an AI guess).
    /// Returns false when skipped.
    @discardableResult
    public static func addCheck(_ db: Database, sphere: String, kind: String, evidence: String, source: String, now: Date) throws -> Bool {
        if kind == "said_done" {
            try db.execute(sql: "UPDATE sphere_checks SET resolved_at = ?, resolution = 'superseded' WHERE sphere_id = ? AND resolved_at IS NULL AND kind != 'said_done'",
                           arguments: [now.unix, sphere])
        }
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM sphere_checks WHERE sphere_id = ? AND resolved_at IS NULL)", arguments: [sphere]) == false else { return false }
        try db.execute(sql: "INSERT INTO sphere_checks (id, sphere_id, kind, evidence, source, created_at) VALUES (?,?,?,?,?,?)",
                       arguments: [IDs.new(), sphere, kind, evidence, source, now.unix])
        return true
    }

    // MARK: helpers

    static func fetch(_ db: Database, _ id: String) throws -> Sphere {
        guard let s = try Sphere.fetchOne(db, key: id) else { throw Failure.notFound }
        return s
    }

    static func activeCount(_ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT count(*) FROM spheres WHERE status = 'active' AND parent_id IS NULL") ?? 0
    }

    private static func hasRoom(_ db: Database, for sphere: Sphere) throws -> Bool {
        if let parentID = sphere.parentID { return try fetch(db, parentID).status == .active }
        return try activeCount(db) < maxActive
    }

    /// Lowest free slot; keeps the line's previous colour when no other active line uses it.
    private static func assignSlot(_ db: Database, _ s: inout Sphere) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT slot, color FROM spheres WHERE status = 'active' AND parent_id IS NULL AND id != ?", arguments: [s.id])
        let usedSlots = Set(rows.compactMap { $0["slot"] as Int? })
        let usedColors = Set(rows.compactMap { $0["color"] as String? })
        s.slot = (0..<maxActive).first { !usedSlots.contains($0) } ?? 0
        if s.color == nil || usedColors.contains(s.color!) || !activeColors.contains(s.color!) {
            s.color = activeColors.first { !usedColors.contains($0) } ?? activeColors[s.slot!]
        }
    }

    static func makeActive(_ db: Database, _ s: inout Sphere, now: Date) throws {
        if let parentID = s.parentID {
            let parent = try fetch(db, parentID)
            guard parent.status == .active else { throw Failure.invalidState("请先恢复父项目「\(parent.name)」") }
            s.slot = nil
            if s.color == nil { s.color = parent.displayColorToken }
        } else {
            try assignSlot(db, &s)
        }
        s.status = .active
        var payload = ["color": s.displayColorToken]
        payload["slot"] = s.slot.map(String.init)
        try event(db, s.id, "activated", payload, now)
    }

    static func event(_ db: Database, _ id: String, _ kind: String, _ payload: [String: String], _ now: Date) throws {
        try db.execute(sql: "INSERT INTO sphere_events (id, sphere_id, at, event, payload) VALUES (?,?,?,?,?)",
                       arguments: [IDs.new(), id, now.unix, kind, try JSON.string(payload)])
    }
}

extension Sphere {
    var displayColorToken: String {
        if let color { return color }
        guard status == .active else { return "s4" }
        return SphereStore.activeColors[min(max(slot ?? 0, 0), SphereStore.maxActive - 1)]
    }
}
