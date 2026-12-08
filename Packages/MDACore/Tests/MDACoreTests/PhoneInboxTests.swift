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
        #expect(try await core.ingestPhone(itemID: "abc12345", .text("https://example.com/a"), imageDir: dir, now: t0))
        #expect(try await core.ingestPhone(itemID: "img12345", .imageData(InboxTests.pngData(width: 40, height: 20)), imageDir: dir, now: t0))
        // Re-delivered (ack lost): recognised, not added again.
        #expect(try await !core.ingestPhone(itemID: "abc12345", .text("https://example.com/a"), imageDir: dir, now: t0))
        #expect(try await !core.ingestPhone(itemID: "img12345", .imageData(InboxTests.pngData(width: 40, height: 20)), imageDir: dir, now: t0))
        // Blank text: nothing kept, but it counts as handled (so it gets acked).
        #expect(try await core.ingestPhone(itemID: "blank0001", .text("  "), imageDir: dir, now: t0))
        let rows = try await db.writer.read { try Entry.order(Column("id")).fetchAll($0) }
        #expect(rows.map(\.id) == ["phone_abc12345", "phone_img12345"])
        #expect(rows.allSatisfy { $0.source == "phone" })
        #expect(rows[0].kind == .link && rows[1].kind == .image)
        #expect(FileManager.default.fileExists(atPath: rows[1].imagePath ?? ""))
    }
}
