import Foundation
import GRDB

/// An AI hint is separate from the user-confirmed relationship. LineProposals may reuse an
/// existing id, and the hierarchy may have changed while the model was running.
enum ParentProposal {
    static let guidance = """
    parent_id 表示用户确认过的父项目。优先归入证据明确的已有子项目，只有宽泛线索时归入父项目。不要重复创建已有子项目。
    若新项目有独立、持续的目标，且明确属于某个活跃顶层项目，可提议为子项目：sphere_id=null，填写 proposed_sphere_name 和 proposed_parent_id（已有顶层项目的 id）。其余情况 proposed_parent_id=null。不能修改已有关系。
    """

    static func record(_ db: Database, child: String, candidate: String?, spheres: [Sphere], now: Date) throws {
        guard let candidate, spheres.contains(where: { $0.id == candidate && $0.status == .active && $0.parentID == nil }),
              try Sphere.fetchOne(db, key: child)?.status == .proposed,
              let parent = try Sphere.fetchOne(db, key: candidate), parent.status == .active, parent.parentID == nil,
              try suggestion(db, child: child) == nil else { return }
        try SphereStore.event(db, child, "suggested_parent", ["parent_id": candidate], now)
    }

    static func suggestion(_ db: Database, child: String) throws -> String? {
        guard let payload = try String.fetchOne(db, sql: """
            SELECT payload FROM sphere_events WHERE sphere_id = ? AND event = 'suggested_parent'
            ORDER BY at DESC, rowid DESC LIMIT 1
            """, arguments: [child]),
              let id = try JSON.decode([String: String].self, payload)["parent_id"],
              let parent = try Sphere.fetchOne(db, key: id), parent.status == .active, parent.parentID == nil else { return nil }
        return id
    }
}
