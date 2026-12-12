import Foundation
import GRDB
import Testing
@testable import MDACore

@Suite struct LineProposalTests {
    @Test func similarNames() {
        #expect(LineProposals.similar("ARC Prize 赛事调研", "ARC Prize 竞赛调研"))
        #expect(LineProposals.similar("Kaggle ple比赛", "kaggle PLE 比赛"))
        #expect(!LineProposals.similar("Todaybox 邮件回流", "Todaybox 产品与GTM"))
        #expect(!LineProposals.similar("论文写作", "房间渲染"))
    }

    func rejected(_ db: AppDatabase, _ name: String, at: Date, forever: Bool = false) async throws {
        let s = Sphere(name: name, status: .proposed)
        try await db.writer.write { try s.insert($0) }
        try SphereStore(db).reject(s.id, forever: forever, now: at)
    }

    func propose(_ db: AppDatabase, _ name: String, _ a: Date, minutes: Double, source: String = "activity") async throws -> String? {
        try await db.writer.write { db in
            let d = Derivation(kind: "attribution", producer: .aiQuick); try d.insert(db)
            return try LineProposals.propose(db, name: name, start: a.unix, end: a.unix + minutes * 60, source: source,
                                             derivationID: d.id, now: a.addingTimeInterval(minutes * 60))
        }
    }

    @Test func rejectedComesBackOnlyWithNewActivityOverTwoPeriods() async throws {
        let db = try AppDatabase.inMemory()
        let t0 = Date(timeIntervalSince1970: 1_796_600_000)
        try await rejected(db, "ARC Prize 赛事调研", at: t0)
        // 20 min, then the nightly recompute of the same stretch: still 20 min, one period → held.
        #expect(try await propose(db, "ARC Prize 竞赛调研", t0.addingTimeInterval(3600), minutes: 20) == nil)
        #expect(try await propose(db, "ARC Prize 竞赛调研", t0.addingTimeInterval(3600), minutes: 20) == nil)
        // 40 min more on the same day: enough time, but one period only → held.
        #expect(try await propose(db, "ARC Prize 竞赛调研", t0.addingTimeInterval(7200), minutes: 40) == nil)
        // 15 min on another day → two periods → proposed again, with a note.
        let id = try await propose(db, "ARC Prize 竞赛调研", t0.addingTimeInterval(2 * 86_400), minutes: 15)
        #expect(id != nil)
        let snap = try await db.writer.read { try TodayReader.snapshot($0, now: t0.addingTimeInterval(2 * 86_400 + 1000)) }
        #expect(snap.proposed.count == 1 && snap.proposed[0].reproposal?.contains("拒绝过 · 之后又有 75m，跨 2 个清醒期") == true)
        // Rejected again: the count starts over.
        try SphereStore(db).reject(id!, now: t0.addingTimeInterval(3 * 86_400))
        #expect(try await propose(db, "ARC Prize 赛事调研", t0.addingTimeInterval(3 * 86_400 + 60), minutes: 25) == nil)
    }

    @Test func neverAgainAndUnrelated() async throws {
        let db = try AppDatabase.inMemory()
        let t0 = Date(timeIntervalSince1970: 1_796_600_000)
        try await rejected(db, "注意力论文", at: t0, forever: true)
        for k in 1...4 { #expect(try await propose(db, "注意力论文", t0.addingTimeInterval(Double(k) * 86_400), minutes: 60) == nil) }
        #expect(try await propose(db, "房间渲染", t0.addingTimeInterval(60), minutes: 5) != nil)
    }

    @Test func pasteNamingARejectedLineStaysInTheInbox() async throws {
        let db = try AppDatabase.inMemory()
        let t0 = Date().addingTimeInterval(-3600)
        try await rejected(db, "Todaybox 邮件回流", at: t0)
        let e = Entry(kind: .text, text: "开始搞 todaybox 邮件回流")
        try await db.writer.write { db in
            try e.insert(db)
            try db.execute(sql: """
                INSERT INTO llm_calls (id, task_name, prompt_version, tier, backend, model, reasoning_effort, web_search, image_count,
                                       started_at, finished_at, duration_ms, status, input_json, prompt_text)
                VALUES ('c','QuickTidy','t','fast','fake','m','low',0,0,0,0,0,'ok','{}','')
                """)
        }
        let item = QuickTidy.OutItem(entry_id: e.id, sphere_id: nil, proposed_sphere_name: "Todaybox邮件回流", title: "t", summary: "",
                                     next_step: nil, tags: [], content_read: true, intents: ["log"])
        try await QuickTidyJob.apply(.init(items: [item]), callID: "c", entries: [e], spheres: [], db: db)
        #expect(try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM spheres WHERE status = 'proposed'") } == 0)
        #expect(try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM sphere_events WHERE event = 'held'") } == 1)
    }
}
