import Foundation
import GRDB
import Testing
@testable import MDACore

@Suite struct ParentProposalTests {
    @Test func proposedRelationshipRequiresUserConfirmation() async throws {
        let db = try AppDatabase.inMemory()
        let parent = Sphere(name: "新 app demo 探索", status: .active)
        let now = Date()
        try await db.writer.write { try parent.insert($0) }
        let lines = [SubtitleBatcher.Line(i: 0, start: now.unix - 900, end: now.unix, text: "", segmentIDs: [], record: .init(type: "activity"))]
        let run = SubtitleAttribution.Run(first_line: 0, last_line: 0, kind: "work", sphere_id: nil,
                                           proposed_sphere_name: "宠物互动 Demo", proposed_parent_id: parent.id, is_switch: false, label: "编辑")
        try await SubtitleAttributionJob.apply(.init(runs: [run]), callID: nil, batchID: "pets", lines: lines,
            range: (now.unix - 900, now.unix), spheres: [parent], producer: .aiQuick, promptVersion: "test", db: db)
        let snap = try await db.writer.read { try TodayReader.snapshot($0, now: now) }
        let child = try #require(snap.proposed.first)
        #expect(child.suggestedParentID == parent.id)
        let before = try await db.writer.read { try Sphere.fetchOne($0, key: child.id) }
        #expect(before?.parentID == nil)
        _ = try SphereStore(db).confirm(child.id, parentID: parent.id)
        let after = try await db.writer.read { try Sphere.fetchOne($0, key: child.id) }
        #expect(after?.parentID == parent.id)
    }

    @Test func hintsCannotReparentExistingProjectsOrSuggestGrandchildren() async throws {
        let db = try AppDatabase.inMemory()
        let root = Sphere(name: "探索", status: .active)
        let active = Sphere(name: "宠物", status: .active)
        let proposal = Sphere(name: "喂食", status: .proposed)
        try await db.writer.write { db in
            for s in [root, active, proposal] { try s.insert(db) }
            try ParentProposal.record(db, child: active.id, candidate: root.id, spheres: [root], now: Date())
            #expect(try ParentProposal.suggestion(db, child: active.id) == nil)
            try ParentProposal.record(db, child: proposal.id, candidate: active.id, spheres: [active], now: Date())
        }
        try SphereStore(db).setParent(active.id, parentID: root.id)
        let stale = try await db.writer.read { try ParentProposal.suggestion($0, child: proposal.id) }
        #expect(stale == nil)
    }
}
