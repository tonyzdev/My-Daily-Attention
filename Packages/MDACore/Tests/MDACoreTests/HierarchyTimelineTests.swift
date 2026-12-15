import Foundation
import Testing
@testable import MDACore

@Suite struct HierarchyTimelineTests {
    @Test func historyAndSwitchesAreReversible() throws {
        let store = try AppDatabase.inMemory()
        let now = bj("2026-12-15 16:08")
        try DemoFragmentedDay.seedHierarchy(store, now: now)
        let lines = SphereStore(store)
        func read() throws -> TodaySnapshot {
            try store.writer.read { try TodayReader.snapshot($0, now: now) }
        }
        let grouped = try read()
        let parent = try #require(grouped.active.first { $0.id == "demo-2" })
        #expect(parent.actualSeconds == 6360)
        #expect(parent.longestRunSeconds == 6360)
        #expect(parent.directSeconds == 4200)
        #expect(parent.children.first?.actualSeconds == 2160)
        #expect(grouped.stats.switches == 2)
        #expect(grouped.active.count == 4)
        #expect(grouped.allActiveCards.count == 5)
        #expect(grouped.perSphere.values.map(\.actualSeconds).reduce(0, +) == 14400)
        try lines.setParent("demo-3", parentID: nil)
        let separate = try read()
        #expect(grouped.runs == separate.runs)
        #expect(separate.stats.switches == 4)
        #expect(separate.perSphere["demo-2"]?.longestRunSeconds == 2400)
        try lines.setParent("demo-3", parentID: "demo-2")
        try lines.complete("demo-3")
        let archived = try read()
        #expect(archived.perSphere == grouped.perSphere)
        #expect(archived.active.first { $0.id == "demo-2" }?.children.first?.status == "archived")
    }
}

extension HierarchyTimelineTests {
    @Test func siblingProjectionPreservesSourcesAndHiddenMembers() throws {
        let db = try AppDatabase.inMemory()
        let now = bj("2026-12-15 16:08")
        try DemoFragmentedDay.seedHierarchy(db, now: now)
        let store = SphereStore(db)
        let root = "demo-2", child = "demo-3", sibling = "demo-1"
        func read() throws -> TodaySnapshot {
            try db.writer.read { try TodayReader.snapshot($0, now: now) }
        }
        let before = try read()
        try store.setParent(sibling, parentID: root)
        try store.setParent("demo-4", parentID: root)
        try store.rename(sibling, to: "宠物互动 Demo 开发")
        try db.writer.write { conn in
            try Sphere(id: "hidden", name: "未开始", status: .proposed).insert(conn)
            try Sphere(id: "done", name: "已完成", status: .proposed).insert(conn)
        }
        for id in ["hidden", "done"] { try store.confirm(id, parentID: root) }
        try store.shelve("hidden")
        try store.complete("done")
        let snap = try read()
        let hierarchy = snap.hierarchy
        #expect(try db.writer.read { try SphereHierarchy.read($0) } == hierarchy)
        #expect(hierarchy.rootID(child) == root)
        #expect(hierarchy.memberIDs(.direct(child)) == [child])
        #expect(hierarchy.memberIDs(.group(child)) == [root, child, sibling, "demo-4", "hidden", "done"])
        #expect(hierarchy.directChildren(root).count == 5)
        #expect(!snap.allActiveCards.contains { $0.id == "hidden" })
        #expect(hierarchy.choices.first { $0.id == "hidden" }?.path == "新 app demo 探索 › 未开始")
        #expect(!hierarchy.choices.contains { $0.id == "done" })
        #expect(hierarchy.choices.filter { $0.path == "新 app demo 探索 › 宠物互动 Demo 开发" }.count == 2)
        #expect(snap.runs == before.runs)
        #expect(snap.intervals(in: .group(child)) == before.actual.filter { $0.sphereId != "demo-0" })
        #expect(snap.runs(in: .direct(child)) == before.runs.filter { $0.sphereId == child })
        #expect(snap.metrics(in: .group(root))?.longestRunSeconds == 11880.0)
        #expect(snap.metrics(in: .direct(root))?.actualSeconds == 4200.0)
        #expect(snap.stats.switches == 1)
    }
}

extension HierarchyTimelineTests {
    @Test func manualCorrectionsRemainDirectAndGroupOnlyOnce() throws {
        let store = try AppDatabase.inMemory()
        let now = bj("2026-12-15 16:08")
        let split = now.addingTimeInterval(-1200)
        try store.writer.write { db in
            try Sphere(id: "p", name: "探索", status: .active, slot: 0).insert(db)
            try Sphere(id: "c", name: "互动", status: .active, slot: 1).insert(db)
            try AttentionRules.correct(db, start: now.addingTimeInterval(-1800), end: split, sphereID: "p", now: now)
            try AttentionRules.correct(db, start: split, end: now, sphereID: "c", now: now)
        }
        let lines = SphereStore(store)
        try lines.setParent("c", parentID: "p")
        let snap = try store.writer.read { try TodayReader.snapshot($0, now: now) }
        #expect(snap.metrics(in: .direct("p"))?.actualSeconds == 600)
        #expect(snap.metrics(in: .direct("c"))?.actualSeconds == 1200)
        #expect(snap.metrics(in: .group("p"))?.actualSeconds == 1800)
        #expect(snap.active.first?.children.first?.actualSeconds == 1200)
        #expect(snap.active.first?.actualSeconds == 1800)
        #expect(snap.intervals(in: .group("p")).map(\.sphereId) == ["p", "c"])
        #expect(snap.intervals(in: .direct("c")).map(\.source) == ["user"])
        try lines.setParent("c", parentID: nil)
        let detached = try store.writer.read { try TodayReader.snapshot($0, now: now) }
        #expect(detached.actual == snap.actual)
        #expect(detached.active.count == 2)
        #expect(detached.metrics(in: .group("p"))?.actualSeconds == 600)
    }
}
