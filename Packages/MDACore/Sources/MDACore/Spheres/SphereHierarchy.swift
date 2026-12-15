import GRDB

/// A group always includes its root and siblings, even when queried from a child.
/// A child card uses .direct. Folding only changes presentation.
public enum SphereScope: Equatable, Sendable {
    case direct(String)
    case group(String)
}

/// Built from all lines in the same transaction as the timeline, never from visible cards.
public struct SphereHierarchy: Sendable, Equatable {
    public struct Choice: Sendable, Equatable, Identifiable {
        public let id: String
        public let path: String
        public let status: Sphere.Status
        public let parentID: String?
    }

    private let lines: [String: Sphere]
    private let children: [String: [String]]
    public let parents: [String: String]
    public let choices: [Choice]

    public static func read(_ db: Database) throws -> Self {
        Self(try Sphere.fetchAll(db, sql: "SELECT * FROM spheres ORDER BY slot, created_at"))
    }

    public init(_ spheres: [Sphere]) {
        let index = Dictionary(uniqueKeysWithValues: spheres.map { ($0.id, $0) })
        var members: [String: [String]] = [:]
        var links: [String: String] = [:]
        for line in spheres {
            guard let parent = line.parentID, index[parent] != nil, index[parent]?.parentID == nil else { continue }
            members[parent, default: []].append(line.id)
            links[line.id] = parent
        }
        lines = index
        children = members
        parents = links
        choices = spheres.compactMap { line in
            guard line.status == .active || line.status == .shelved else { return nil }
            let prefix = links[line.id].flatMap { index[$0] }.map { $0.name + " › " } ?? ""
            return Choice(id: line.id, path: prefix + line.name, status: line.status, parentID: links[line.id])
        }
    }

    public func rootID(_ id: String) -> String { parents[id] ?? id }

    public func directChildren(_ id: String) -> [Sphere] {
        (children[id] ?? []).compactMap { lines[$0] }
    }

    public func memberIDs(_ scope: SphereScope) -> Set<String> {
        switch scope {
        case .direct(let id): return [id]
        case .group(let id):
            let root = rootID(id)
            return Set(children[root] ?? []).union([root])
        }
    }

    /// Subset the original records without rewriting ids, producer tags or interval boundaries.
    public func select<T>(_ records: [T], in scope: SphereScope, by id: KeyPath<T, String?>) -> [T] {
        let members = memberIDs(scope)
        return records.filter { $0[keyPath: id].map(members.contains) == true }
    }
}
