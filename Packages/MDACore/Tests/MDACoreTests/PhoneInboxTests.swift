import Foundation
import GRDB
import Testing
@testable import MDACore

@Suite struct PhoneInboxTests {
    @Test func phoneItemsIngestOnceLikeAPaste() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mda-phone-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try AppDatabase.inMemory()
        let core = await AppCore(db: db, backend: FakeBackend(tidyEcho), archiveRoot: nil)
        let t0 = Date()
        #expect(try await core.ingestPhone(itemID: "abc12345", .text("https://example.com/a"), imageDir: dir, now: t0) == .added)
        #expect(try await core.ingestPhone(itemID: "img12345", .imageData(InboxTests.pngData(width: 40, height: 20)), imageDir: dir, now: t0) == .added)
        // Re-delivered (ack lost): recognised, not added again.
        #expect(try await core.ingestPhone(itemID: "abc12345", .text("https://example.com/a"), imageDir: dir, now: t0) == .duplicate)
        #expect(try await core.ingestPhone(itemID: "img12345", .imageData(InboxTests.pngData(width: 40, height: 20)), imageDir: dir, now: t0) == .duplicate)
        // Blank text: nothing kept, but it counts as handled (so it gets acked).
        #expect(try await core.ingestPhone(itemID: "blank0001", .text("  "), imageDir: dir, now: t0) == .blank)
        let rows = try await db.writer.read { try Entry.order(Column("id")).fetchAll($0) }
        #expect(rows.map(\.id) == ["phone_abc12345", "phone_img12345"])
        #expect(rows.allSatisfy { $0.source == "phone" })
        #expect(rows[0].kind == .link && rows[1].kind == .image)
        #expect(FileManager.default.fileExists(atPath: rows[1].imagePath ?? ""))
    }

    /// One bad item never blocks the queue: an image that doesn't decode is kept aside and handled; an id that
    /// doesn't look like the relay's (it would become a file name) is dropped.
    @Test func badItemsAreHandledNotRetried() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mda-phone-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try AppDatabase.inMemory()
        let core = await AppCore(db: db, backend: FakeBackend(tidyEcho), archiveRoot: nil)
        let q = dir.appendingPathComponent("q")
        let junk = Data("not an image".utf8)
        let r = try await core.ingestPhone(itemID: "junk0001", .imageData(junk), imageDir: dir, quarantineDir: q)
        #expect(r == .quarantined(q.appendingPathComponent("junk0001.bin").path))
        #expect(FileManager.default.contents(atPath: q.appendingPathComponent("junk0001.bin").path) == junk)
        for bad in ["../../etc", "short", "a/b/c/d/e/f", String(repeating: "a", count: 41), "名字名字名字名字"] {
            #expect(try await core.ingestPhone(itemID: bad, .text("x"), imageDir: dir, quarantineDir: q) == .badID)
        }
        #expect(AppCore.validPhoneID("Ab3_-xyz9") && AppCore.validPhoneID(String(repeating: "z", count: 40)))
        #expect(try await db.writer.read { try Entry.fetchCount($0) } == 0)
    }
}
