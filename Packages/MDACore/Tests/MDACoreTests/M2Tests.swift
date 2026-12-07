import Foundation
import GRDB
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import MDACore

@Suite struct SphereStoreTests {
    func make(_ db: AppDatabase, _ name: String, _ status: Sphere.Status = .proposed) throws -> Sphere {
        let s = Sphere(name: name, status: status)
        try db.writer.write { try s.insert($0) }
        return s
    }
    func fetch(_ db: AppDatabase, _ id: String) throws -> Sphere { try db.writer.read { try Sphere.fetchOne($0, key: id)! } }

    @Test func confirmFillsActiveThenShelves() throws {
        let db = try AppDatabase.inMemory(); let store = SphereStore(db)
        let n = SphereStore.maxActive
        let ss = try (0...n).map { try make(db, "L\($0)") }
        let statuses = try ss.map { try store.confirm($0.id) }
        #expect(statuses == Array(repeating: .active, count: n) + [.shelved])
        #expect(try ss.prefix(n).map { try fetch(db, $0.id).color! } == SphereStore.activeColors)
    }

    @Test func confirmWithRenameRecordsEvent() throws {
        let db = try AppDatabase.inMemory(); let store = SphereStore(db)
        let s = try make(db, "AI 名")
        try store.confirm(s.id, name: "  我的名字 ")
        #expect(try fetch(db, s.id).name == "我的名字")
        let events = try db.writer.read { try String.fetchAll($0, sql: "SELECT event FROM sphere_events WHERE sphere_id = ? ORDER BY rowid", arguments: [s.id]) }
        #expect(events == ["renamed", "confirmed", "activated"])
        #expect(throws: SphereStore.Failure.emptyName) { try store.rename(s.id, to: "  ") }
    }

    @Test func rejectArchives() throws {
        let db = try AppDatabase.inMemory(); let store = SphereStore(db)
        let s = try make(db, "x")
        try store.reject(s.id)
        #expect(try fetch(db, s.id).status == .archived)
        #expect(throws: SphereStore.Failure.invalidState("not proposed")) { try store.confirm(s.id) }
    }

    @Test func activateSwapsOutTargetAndKeepsColour() throws {
        let db = try AppDatabase.inMemory(); let store = SphereStore(db)
        let n = SphereStore.maxActive
        let ss = try (0...n).map { try make(db, "L\($0)") }
        for s in ss { try store.confirm(s.id) }
        try db.writer.write { try $0.execute(sql: "UPDATE spheres SET shelved_unseen = 4 WHERE id = ?", arguments: [ss[n].id]) }
        try store.activate(ss[n].id, replacing: ss[1].id)
        let a = try fetch(db, ss[n].id), b = try fetch(db, ss[1].id)
        #expect(a.status == .active && a.slot == 1 && a.color == "s2" && a.shelvedUnseen == 0)
        #expect(b.status == .shelved && b.slot == nil)
        // Swap back: L1 gets its old colour back, since nobody else uses s2 after L3 leaves.
        try store.activate(ss[1].id, replacing: ss[n].id)
        #expect(try fetch(db, ss[1].id).color == "s2")
        let active = try db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM spheres WHERE status='active'") }
        #expect(active == n)
    }

    @Test func activateIntoFreeSlotNeedsNoVictim() throws {
        let db = try AppDatabase.inMemory(); let store = SphereStore(db)
        let a = try make(db, "a"); try store.confirm(a.id); try store.shelve(a.id)
        try store.activate(a.id)
        #expect(try fetch(db, a.id).status == .active)
    }
}

@Suite struct InboxTests {
    @Test func classifyText() {
        #expect(Inbox.entry(forText: "  https://arxiv.org/abs/2612.06184 \n", source: "p")?.kind == .link)
        let e = Inbox.entry(forText: "看下这个 https://example.com/a 明天读", source: "p")
        #expect(e?.kind == .text && e?.url == "https://example.com/a")
        #expect(Inbox.entry(forText: "纯文字想法", source: "p")?.url == nil)
        #expect(Inbox.entry(forText: "   ", source: "p") == nil)
    }

    static func pngData(width: Int, height: Int) -> Data {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let out = NSMutableData()
        let dst = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, ctx.makeImage()!, nil); CGImageDestinationFinalize(dst)
        return out as Data
    }

    @Test func imageStoredAndUploadCopyIsDownscaled() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mda-inbox-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let e = try Inbox.entry(forImage: Self.pngData(width: 3000, height: 1500), dir: dir, source: "p")
        #expect(e.kind == .image)
        let orig = URL(fileURLWithPath: e.imagePath!)
        #expect(ImageDownscale.pixelSize(orig)! == (3000, 1500))
        let up = try ImageDownscale.uploadCopy(of: orig, to: dir.appendingPathComponent("u.jpg"))
        #expect(ImageDownscale.pixelSize(up)! == (1280, 640))
        let small = try Inbox.entry(forImage: Self.pngData(width: 400, height: 300), dir: dir, source: "p")
        let up2 = try ImageDownscale.uploadCopy(of: URL(fileURLWithPath: small.imagePath!), to: dir.appendingPathComponent("u2.jpg"))
        #expect(ImageDownscale.pixelSize(up2)! == (400, 300))   // never upscaled
    }
}

@Suite struct M2PipelineTests {
    @Test func mixedBurstOneCallWithSearchAndImages() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("mda-m2-\(UUID())")
        setenv("MDA_SUPPORT_DIR", support.path, 1)
        defer { unsetenv("MDA_SUPPORT_DIR"); try? FileManager.default.removeItem(at: support) }
        let db = try AppDatabase.inMemory()
        let backend = FakeBackend(tidyEcho)
        let core = await AppCore(db: db, backend: backend, archiveRoot: nil)
        let t0 = Date()
        try await core.ingest([.text("想法 A")], now: t0)
        try await core.ingest([.text("https://arxiv.org/abs/2612.06184")], now: t0.addingTimeInterval(3))
        try await core.ingest([.imageData(InboxTests.pngData(width: 2000, height: 1000))], now: t0.addingTimeInterval(6))
        try await core.ingest([.text("想法 B"), .text("想法 C")], now: t0.addingTimeInterval(9))
        await core.scheduler.tick(now: t0.addingTimeInterval(20))   // 11 s after last paste: still quiet period
        #expect(try await core.queue.nextRunnable()?.kind != QuickTidyJob.kind)
        await core.scheduler.tick(now: t0.addingTimeInterval(30))
        while try await core.queue.runOnce() != nil {}
        #expect(backend.requests.count == 1)
        let r = try #require(backend.requests.first)
        #expect(r.webSearch)
        #expect(r.images.count == 1 && r.images[0].pathExtension == "jpg")
        #expect(ImageDownscale.pixelSize(r.images[0])! == (1280, 640))
        #expect(r.prompt.contains("\"imageIndex\":1"))
        let tidies = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM entry_tidies") }
        #expect(tidies == 5)
        let snap = try await db.writer.read { try TodayReader.snapshot($0, now: t0.addingTimeInterval(40)) }
        #expect(snap.untidied == 0 && snap.proposed.count == 1 && snap.proposed[0].evidence.count == 3)
        #expect(snap.recent.count == 3)
    }

    @Test func pasteDuringRunningJobGetsItsOwnJob() async throws {
        let db = try AppDatabase.inMemory()
        let q = JobQueue(db: db)
        let id1 = try #require(try await q.enqueue(kind: "x", priority: .paste, dedupeKey: "k"))
        try await db.writer.write { try $0.execute(sql: "UPDATE jobs SET status='running' WHERE id = ?", arguments: [id1]) }
        let id2 = try await q.enqueue(kind: "x", priority: .paste, dedupeKey: "k")
        #expect(id2 != id1)
    }
}
