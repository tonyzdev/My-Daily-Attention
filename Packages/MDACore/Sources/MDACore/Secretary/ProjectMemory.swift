import Foundation
import GRDB

public enum ProjectMemory {
    public enum Kind: String, Sendable, CaseIterable {
        case progress, decision, blocker, goal, waiting, step, agent, review, proposedProgress, proposedDecision, proposedBlocker
        public var label: String {
            switch self {
            case .progress: "进展"
            case .decision: "决定"
            case .blocker: "阻塞"
            case .goal: "目标"
            case .waiting: "等待"
            case .step: "已完成待办"
            case .agent: "Agent 动态"
            case .review: "日梦建议"
            case .proposedProgress: "待核实 · 进展"
            case .proposedDecision: "待核实 · 决定"
            case .proposedBlocker: "待核实 · 阻塞"
            }
        }
    }

    public struct Note: Identifiable, Equatable, Sendable {
        public var id: String
        public var kind: Kind
        public var text: String
        public var at: Date
        public var retired: Bool
        public var origin: String?
        /// Set only on child rows in the parent’s local history view.
        public var childID: String?
        public var childName: String?
        public var proposal: Kind? {
            switch kind {
            case .proposedProgress: .progress
            case .proposedDecision: .decision
            case .proposedBlocker: .blocker
            default: nil
            }
        }
        public var editable: Bool { [.decision, .blocker, .progress].contains(kind) }
    }

    public static func add(_ db: Database, sphere: String, kind: Kind, text: String, now: Date,
                           origin: String? = nil, id: String = IDs.new()) throws {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        try db.execute(sql: """
            INSERT INTO project_history(id,sphere_id,kind,body,at,origin) VALUES (?,?,?,?,?,?)
            ON CONFLICT(id) DO NOTHING
            """, arguments: [id, sphere, kind.rawValue, value, now.unix, origin])
    }

    public static func retire(_ db: Database, note: String, now: Date) throws {
        try db.execute(sql: """
            UPDATE project_history SET retired_at=? WHERE id=? AND retired_at IS NULL AND kind IN ('progress','decision','blocker','proposedProgress','proposedDecision','proposedBlocker')
            """, arguments: [now.unix,note])
    }

    public static func history(_ db: Database, sphere: String, includeChildren: Bool = false, limit: Int = 100) throws -> [Note] {
        try Row.fetchAll(db, sql: """
            WITH scope AS (
                SELECT id, NULL AS child_id, NULL AS child_name FROM spheres WHERE id=?
                UNION ALL SELECT id,id,name FROM spheres WHERE ? AND parent_id=?
            )
            SELECT h.id,h.kind,h.body,h.at,h.origin,h.retired_at,s.child_id,s.child_name
              FROM project_history h JOIN scope s ON s.id=h.sphere_id
            UNION ALL
            SELECT t.id,'step',t.text,t.done_at,NULL,NULL,s.child_id,s.child_name
              FROM next_steps t JOIN scope s ON s.id=t.sphere_id WHERE t.done_at IS NOT NULL
            ORDER BY at DESC LIMIT ?
            """, arguments: [sphere,includeChildren,sphere,limit]).compactMap { r in
            guard let kind = Kind(rawValue: r["kind"]) else { return nil }
            return Note(id: r["id"], kind: kind, text: r["body"], at: Date(timeIntervalSince1970: r["at"]),
                        retired: (r["retired_at"] as Double?) != nil, origin: r["origin"],
                        childID: r["child_id"], childName: r["child_name"])
        }
    }

    /// Only user-confirmed facts and completed steps enter model context. Never transmit
    /// folder names, activity excerpts, local session identifiers or inferred states.
    static func context(_ db: Database) throws -> [String] {
        let rows = try Row.fetchAll(db, sql: """
            WITH facts AS (
                SELECT sphere_id,kind,body,at FROM project_history
                 WHERE kind IN ('progress','decision','blocker') AND retired_at IS NULL
                UNION ALL SELECT sphere_id,'step',text,done_at FROM next_steps WHERE done_at IS NOT NULL
            ), ranked AS (
                SELECT CASE WHEN p.id IS NULL THEN s.name ELSE p.name || ' › ' || s.name END AS name,
                       kind,body,at,row_number() OVER(PARTITION BY sphere_id,kind ORDER BY at DESC) AS n
                FROM facts JOIN spheres s ON s.id=facts.sphere_id
                LEFT JOIN spheres p ON p.id=s.parent_id WHERE s.status='active'
            )
            SELECT * FROM ranked WHERE n <= 2 ORDER BY n,kind='blocker' DESC,kind='decision' DESC,at DESC LIMIT 20
            """)
        guard !rows.isEmpty else { return [] }
        return ["项目历史仅作背景。尊重已记录的决定，未解除的阻塞先考虑解除条件，不重复安排已完成事项。"] + rows.compactMap { row in
            guard let kind = Kind(rawValue: row["kind"]) else { return nil }
            let at = BeijingTime.mdhm(Date(timeIntervalSince1970: row["at"]))
            let body: String = row["body"]
            return "「\(row["name"] as String)」\(at) \(kind.label) · \(body.prefix(120))"
        }
    }

    public static func folders(_ db: Database) throws -> [String:String] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT path,sphere_id FROM project_folders JOIN spheres ON spheres.id=sphere_id WHERE status='active'
            """)
        return Dictionary(uniqueKeysWithValues: rows.map { ($0["path"], $0["sphere_id"]) })
    }

    public static func link(_ db: Database, sphere: String, path: String, now: Date) throws {
        // An archived line has no folder controls. Explicit selection can reclaim its path.
        try db.execute(sql: """
            DELETE FROM project_folders WHERE path=? AND sphere_id IN (SELECT id FROM spheres WHERE status <> 'active')
            """, arguments: [path])
        if try String.fetchOne(db, sql: "SELECT sphere_id FROM project_folders WHERE path=?", arguments: [path]) == sphere { return }
        try db.execute(sql: "INSERT INTO project_folders(path,sphere_id,linked_at) VALUES (?,?,?)", arguments: [path,sphere,now.unix])
    }

    public static func unlink(_ db: Database, sphere: String, path: String) throws {
        try db.execute(sql: "DELETE FROM project_folders WHERE path=? AND sphere_id=?", arguments: [path,sphere])
    }
}
