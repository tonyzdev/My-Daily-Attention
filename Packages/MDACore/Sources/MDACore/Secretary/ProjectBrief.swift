import Foundation
import GRDB

public struct ProjectBrief: Equatable, Sendable {
    public var goal: String
    public var waiting: String

    public init(goal: String = "", waiting: String = "") {
        self.goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        self.waiting = waiting.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func save(_ db: Database, sphere: String, now: Date) throws {
        let previous = try Row.fetchOne(db, sql: "SELECT goal,waiting FROM project_briefs WHERE sphere_id=?", arguments: [sphere])
        for (kind, value) in [(ProjectMemory.Kind.goal, goal), (.waiting, waiting)] {
            if (previous?[kind.rawValue] as String? ?? "") != value {
                try ProjectMemory.add(db, sphere: sphere, kind: kind, text: value.isEmpty ? "已清空" : value, now: now)
            }
        }
        try db.execute(sql: """
            INSERT INTO project_briefs(sphere_id,goal,waiting,updated_at) VALUES (?,?,?,?)
            ON CONFLICT(sphere_id) DO UPDATE SET goal=excluded.goal, waiting=excluded.waiting, updated_at=excluded.updated_at
            """, arguments: [sphere, goal, waiting, now.unix])
    }

    static func active(_ db: Database) throws -> [String: ProjectBrief] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT sphere_id, goal, waiting FROM project_briefs JOIN spheres ON spheres.id=sphere_id
            WHERE status='active' AND (goal<>'' OR waiting<>'')
            """)
        return Dictionary(uniqueKeysWithValues: rows.map { ($0["sphere_id"], ProjectBrief(goal: $0["goal"], waiting: $0["waiting"])) })
    }

    static func context(_ db: Database) throws -> [String] {
        let briefs = try active(db)
        let current = try Sphere.fetchAll(db, sql: "SELECT * FROM spheres WHERE status='active' ORDER BY slot").compactMap { s -> String? in
            guard let brief = briefs[s.id] else { return nil }
            return "用户填写的「\(s.name.prefix(40))」目标：\(brief.goal.prefix(120))" + (brief.waiting.isEmpty ? "" : "。正在等待：\(brief.waiting.prefix(120))，暂停自动排程")
        }
        // Bound prompt growth even if a note contains pasted logs. Keep current
        // instructions ahead of older facts, and include only whole history rows.
        var remaining = 3600
        var lines: [String] = []
        for line in current + (try ProjectMemory.context(db)) {
            let size = line.unicodeScalars.count + 1
            if size <= remaining { lines.append(line); remaining -= size }
        }
        return lines
    }
}

/// A local lookup, not a filing decision. Require a distinctive word, or a shared
/// three-character phrase for unsegmented text. Only search unfiled notes.
public enum RelatedNotes {
    static func terms(_ text: String) -> Set<String> {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }
        var tokens = Set<String>()
        for word in words {
            let letters = Array(word)
            guard letters.count >= 3 else { continue }
            if letters.allSatisfy(\.isASCII) {
                if !["app","the","and","for","www","https","com"].contains(String(word)) { tokens.insert(String(word)) }
            } else {
                for i in 0...(letters.count - 3) { tokens.insert(String(letters[i..<(i+3)])) }
            }
        }
        return tokens
    }

    public static func matches(_ snap: TodaySnapshot, card: SphereCard) -> [InboxRow] {
        let context = [card.name, card.nextStep, snap.briefs[card.id]?.goal].compactMap { $0 }.joined(separator: " ")
        let keys = terms(context)
        guard !keys.isEmpty else { return [] }
        return Array(snap.inbox.lazy.filter { item in
            item.intents.contains("note") && !keys.isDisjoint(with: terms(item.title))
        }.prefix(3))
    }
}
