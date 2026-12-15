import GRDB
import Testing
@testable import MDACore

@Suite struct HierarchyStoreTests {
    private func propose(_ db: AppDatabase, _ id: String) throws {
        try db.writer.write { try Sphere(id: id, name: id, status: .proposed).insert($0) }
    }

    private func line(_ db: AppDatabase, _ id: String) throws -> Sphere {
        try db.writer.read { try SphereStore.fetch($0, id) }
    }

    @Test func migrationAndRoundTrip() throws {
        let q = try DatabaseQueue()
        try Schema.migrator().migrate(q, upTo: "v21_verify_manual_timing")
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO spheres(id,name,status,slot,created_at,updated_at)
                VALUES ('p','探索','active',0,0,0),('c','宠物','active',1,0,0)
                """)
        }
        let db = try AppDatabase(q)
        let store = SphereStore(db)
        #expect(try line(db, "c").parentID == nil)
        try store.setParent("c", parentID: "p")
        #expect(try line(db, "c").parentID == "p")
        #expect(try line(db, "c").slot == nil)
        try store.setParent("c", parentID: nil)
        #expect(try line(db, "c").slot == 1)
        #expect(try line(db, "c").parentID == nil)
    }

    @Test func singleLevelAndIndependentLifecycle() throws {
        let db = try AppDatabase.inMemory()
        let store = SphereStore(db)
        for id in ["a", "b", "c"] {
            try propose(db, id)
            try store.confirm(id)
        }
        try store.setParent("c", parentID: "a")
        #expect(throws: SphereStore.Failure.self) { try store.setParent("a", parentID: "b") }
        #expect(throws: SphereStore.Failure.self) { try store.setParent("b", parentID: "c") }
        #expect(throws: SphereStore.Failure.self) { try store.setParent("b", parentID: "b") }
        #expect(throws: SphereStore.Failure.self) { try store.complete("a") }
        #expect(throws: SphereStore.Failure.self) { try store.shelve("a") }
        try store.setParent("c", parentID: "b")
        try store.complete("c")
        #expect(try line(db, "b").status == .active)
        try store.complete("b")
        try store.reopen("c")
        #expect(try line(db, "c").status == .shelved)
        #expect(throws: SphereStore.Failure.self) { try store.activate("c") }
        try store.reopen("b")
        try store.activate("c")
        #expect(try line(db, "c").parentID == "b")
    }

    @Test func onlyRootsConsumeSlots() throws {
        let db = try AppDatabase.inMemory()
        let store = SphereStore(db)
        for n in 0..<SphereStore.maxActive {
            try propose(db, String(n))
            try store.confirm(String(n))
        }
        try propose(db, "child")
        #expect(try store.confirm("child", parentID: "0") == .active)
        try store.shelve("child")
        try store.activate("child")
        try store.complete("child")
        try store.reopen("child")
        #expect(try line(db, "child").status == .active)
        #expect(throws: SphereStore.Failure.self) { try store.setParent("child", parentID: nil) }
        #expect(try line(db, "child").parentID == "0")
        try propose(db, "extra")
        #expect(try store.confirm("extra") == .shelved)
        #expect(throws: SphereStore.Failure.self) { try store.activate("extra", replacing: "0") }
        #expect(throws: SphereStore.Failure.self) { try store.activate("extra", replacing: "child") }
        try store.setParent("1", parentID: "0")
        try store.setParent("child", parentID: nil)
        #expect(try line(db, "child").slot == 1)
    }
}
