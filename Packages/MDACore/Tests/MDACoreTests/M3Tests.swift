import Foundation
import GRDB
import Testing
@testable import MDACore

@Suite struct SegmenterTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    func s(_ dt: Double, _ b: String?, _ title: String? = nil, url: String? = nil, idle: Double = 0, locked: Bool = false) -> ActivitySample {
        ActivitySample(at: t0.addingTimeInterval(dt), bundleID: b, appName: b, windowTitle: title, url: url, idleSeconds: idle, locked: locked)
    }

    @Test func appAndTitleSwitchesCloseSegments() {
        var g = ActivitySegmenter()
        var out: [SegmentDraft] = []
        out += g.ingest(s(0, "xcode", "A.swift"))
        out += g.ingest(s(2, "xcode", "A.swift"))
        out += g.ingest(s(10, "xcode", "B.swift"))
        g.mark("space_switch")
        out += g.ingest(s(20, "ego", "tab", url: "https://arxiv.org/abs/1"))
        out += g.stop(at: t0.addingTimeInterval(30))
        #expect(out.map(\.event) == ["start", "title_change", "space_switch"])
        #expect(out.map { Int($0.end.timeIntervalSince($0.start)) } == [10, 10, 10])
        #expect(out[2].url == "https://arxiv.org/abs/1")
    }

    @Test func idleBackdatesAndReturn() {
        var g = ActivitySegmenter()
        var out = g.ingest(s(0, "xcode", "A"))
        out += g.ingest(s(200, "xcode", "A", idle: 150))     // idle since t=50
        out += g.ingest(s(300, "xcode", "A", idle: 1))       // back at t=299
        out += g.stop(at: t0.addingTimeInterval(310))
        #expect(out.map(\.event) == ["start", "idle", "return"])
        #expect(out.map { Int($0.start.timeIntervalSince(t0)) } == [0, 50, 299])
        #expect(out[1].isAway && out[1].bundleID == nil)
    }

    @Test func flushEverySixtySecondsAsContinue() {
        var g = ActivitySegmenter()
        var out: [SegmentDraft] = []
        for i in stride(from: 0, through: 130, by: 2) { out += g.ingest(s(Double(i), "xcode", "A")) }
        #expect(out.map(\.event) == ["start", "continue"])
        #expect(out[0].end == out[1].start)
    }

    @Test func passwordManagerTitlesDropped() {
        var g = ActivitySegmenter()
        _ = g.ingest(s(0, "com.1password.1password", "Bank login"))
        let out = g.stop(at: t0.addingTimeInterval(5))
        #expect(out[0].windowTitle == nil && out[0].bundleID == "com.1password.1password")
    }

    @Test func lockedIsAway() {
        var g = ActivitySegmenter()
        var out = g.ingest(s(0, "xcode", "A"))
        out += g.ingest(s(10, nil, locked: true))
        out += g.stop(at: t0.addingTimeInterval(20))
        #expect(out.map(\.event) == ["start", "locked"])
    }
}

@Suite struct SubtitleTests {
    func seg(_ db: Database, _ a: Double, _ b: Double, _ bundle: String?, _ title: String?, event: String = "app_switch") throws {
        try SegmentDraft(start: Date(timeIntervalSince1970: a), end: Date(timeIntervalSince1970: b), bundleID: bundle, appName: bundle,
                         windowTitle: title, url: nil, tabTitle: nil, event: event, idleSeconds: nil, extra: [:]).insert(db)
    }

    @Test func continueChunksMergeAndBatchesDoNotOverlap() throws {
        let db = try AppDatabase.inMemory()
        try db.writer.write { db in
            try seg(db, 1000, 1060, "xcode", "A")
            try seg(db, 1060, 1120, "xcode", "A", event: "continue")
            try seg(db, 1120, 1200, nil, nil, event: "idle")
            try seg(db, 1200, 1300, "ego", "paper")
        }
        let b1 = try db.writer.write { try SubtitleBatcher.cut($0, until: Date(timeIntervalSince1970: 1250)) }
        #expect(b1?.lines.count == 2)       // xcode (merged) + away; ego not closed by 1250
        #expect(b1?.lines[1].text.contains("离开") == true)
        let b2 = try db.writer.write { try SubtitleBatcher.cut($0, until: Date(timeIntervalSince1970: 2000)) }
        #expect(b2?.lines.count == 1 && b2?.lines[0].text.hasPrefix("ego") == true)
        let b3 = try db.writer.write { try SubtitleBatcher.cut($0, until: Date(timeIntervalSince1970: 3000)) }
        #expect(b3 == nil)
    }

    @Test func normalizeCoversAllLines() {
        typealias R = SubtitleAttribution.Run
        func r(_ a: Int, _ b: Int) -> R { R(first_line: a, last_line: b, kind: "work", sphere_id: nil, proposed_sphere_name: nil, is_switch: false, label: "") }
        let n = SubtitleAttributionJob.normalize([r(2, 4), r(0, 0), r(3, 9)], lineCount: 8)
        #expect(n.map { "\($0.first_line)-\($0.last_line)\($0.kind == "unclear" ? "u" : "")" } == ["0-0", "1-1u", "2-4", "5-7"])
    }

    @Test func schemaStrict() throws {
        #expect(SchemaCheck.strictProblems(try JSONSerialization.jsonObject(with: Data(SubtitleAttribution.outputSchema.utf8))).isEmpty)
    }

    /// Segments → scheduler trigger → batch → queued job → one LLM call → derivation → snapshot shows it;
    /// afterwards a new segment of the same window shows up in the rule tail, still unattributed: one AI run isn't
    /// enough for the rule to learn a window (see keyMapNeedsRepeatedConsistentRuns).
    @Test func endToEnd() async throws {
        let db = try AppDatabase.inMemory()
        let paper = Sphere(name: "论文", status: .active, slot: 0)
        try await db.writer.write { try paper.insert($0) }
        let now = Date()
        let base = TodayReader.dayStart(for: now).unix + 9 * 3600
        try await db.writer.write { db in
            try seg(db, base, base + 600, "xcode", "paper.tex")
            try seg(db, base + 600, base + 900, nil, nil, event: "idle")
        }
        let backend = FakeBackend { r in
            #expect(subtitleSegments(r.prompt).map { $0["line"] as? Int } == [0, 1])
            return #"{"runs":[{"first_line":0,"last_line":0,"kind":"work","sphere_id":"\#(paper.id)","proposed_sphere_name":null,"is_switch":false,"label":"写论文"},{"first_line":1,"last_line":1,"kind":"away","sphere_id":null,"proposed_sphere_name":null,"is_switch":false,"label":"离开"}]}"#
        }
        let core = await AppCore(db: db, backend: backend, archiveRoot: nil)
        let fireAt = Date(timeIntervalSince1970: base + 1000)
        #expect(await core.scheduler.tick(now: fireAt).contains(TriggerID.subtitleBatch))
        while try await core.queue.runOnce() != nil {}
        #expect(backend.requests.count == 1)
        try await db.writer.write { db in try seg(db, base + 1000, base + 1300, "xcode", "paper.tex") }
        let snap = try await db.writer.read { try TodayReader.snapshot($0, now: Date(timeIntervalSince1970: base + 1300)) }
        #expect(snap.actual.map(\.source) == ["ai_quick", "ai_quick", "rule_live"])
        #expect(snap.actual[1].isAway)
        #expect(snap.actual[2].sphereId == nil)   // one run doesn't teach the rule xcode|paper.tex → 论文
        #expect(Int(snap.stats.atComputerSeconds) == 900)
        // Next interval: the second batch starts where the first ended.
        #expect(await core.scheduler.tick(now: fireAt.addingTimeInterval(1201)).contains(TriggerID.subtitleBatch))
        let ranges = try await db.writer.read { try Row.fetchAll($0, sql: "SELECT range_start, range_end FROM subtitle_batches ORDER BY range_start").map { ($0[0] as Double, $0[1] as Double) } }
        #expect(ranges.count == 2 && ranges[1].0 == base + 1000)
    }

    /// The rule learns "App | window" → line only from ≥ 2 AI runs that all agree; a window seen on two lines
    /// (a chat app's main window) is never learned, so its live tail waits for the AI.
    @Test func keyMapNeedsRepeatedConsistentRuns() throws {
        let db = try AppDatabase.inMemory()
        let a = Sphere(name: "论文", status: .active, slot: 0), b = Sphere(name: "比赛", status: .active, slot: 1)
        try db.writer.write { db in
            try a.insert(db); try b.insert(db)
            var t = 1000.0
            func run(_ bundle: String, _ title: String, _ sid: String) throws {
                try seg(db, t, t + 60, bundle, title)
                let segID = try String.fetchOne(db, sql: "SELECT id FROM activity_segments WHERE start_at = ?", arguments: [t])!
                let d = IDs.new()
                try db.execute(sql: "INSERT INTO derivations (id, kind, producer, scope_start, scope_end, created_at) VALUES (?, 'attribution', 'ai_quick', ?, ?, ?)",
                               arguments: [d, t, t + 60, t])
                try db.execute(sql: "INSERT INTO attributed_runs (id, derivation_id, start_at, end_at, sphere_id, segment_ids) VALUES (?, ?, ?, ?, ?, ?)",
                               arguments: [IDs.new(), d, t, t + 60, sid, "[\"\(segID)\"]"])
                t += 100
            }
            try run("xcode", "paper.tex", a.id)
            try run("chat", "Chat", a.id)
            try run("xcode", "paper.tex", a.id)
            try run("chat", "Chat", b.id)
            try run("ide", "solo.py", b.id)
        }
        let map = try db.writer.read { try RuleAttribution.keyMap($0, since: 0) }
        #expect(map["xcode|paper.tex"] == a.id)   // two agreeing runs
        #expect(map["chat|Chat"] == nil)          // seen on two lines
        #expect(map["ide|solo.py"] == nil)        // only one run
    }
}
