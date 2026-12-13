import CoreGraphics
import Foundation
import GRDB
import Testing
@testable import MDACore

/// Beijing wall-clock time "yyyy-MM-dd HH:mm".
func bj(_ s: String) -> Date {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = DayKey.timeZone; f.dateFormat = "yyyy-MM-dd HH:mm"
    return f.date(from: s)!
}

func addSegment(_ db: AppDatabase, _ a: String, _ b: String, app: String = "Xcode", title: String = "MDA", event: String = "start") throws {
    try db.writer.write { db in
        try SegmentDraft(start: bj(a), end: bj(b), bundleID: "b.\(app)", appName: app, windowTitle: title, url: nil, tabTitle: nil,
                         event: event, idleSeconds: nil, extra: [:]).insert(db)
    }
}

@Suite struct DaydreamTriggerTests {
    /// Same expectations under both day boundaries (calendar = the rollback; waking = the period holding the night).
    /// Calendar mode (the rollback) keeps the clock rule; waking mode is in SleepTriggerTests.
    @Test(arguments: [DayBoundaryMode.calendar]) func whenToFire(_ mode: DayBoundaryMode) throws {
        let db = try AppDatabase.inMemory()
        try SettingsStore(db).set(DayKeys.boundary, mode)
        let s = DaydreamSettings()
        func fire(_ now: String, _ st: DaydreamSettings = DaydreamSettings()) throws -> String? {
            try db.writer.read { try Daydream.shouldFire($0, now: bj(now), settings: st) }.map { DayKey.string(for: $0) }
        }
        try addSegment(db, "2026-12-07 20:00", "2026-12-07 21:30")
        #expect(try fire("2026-12-07 21:50") == nil)                 // before 22:00 (and 12-06 had nothing)
        #expect(try fire("2026-12-07 22:10") == nil)                 // away since 21:30 only 40 min
        #expect(try fire("2026-12-07 22:16") == "2026-12-07")        // away since 21:30 ≥ 45 min
        try addSegment(db, "2026-12-07 21:30", "2026-12-07 22:00")
        #expect(try fire("2026-12-07 22:30") == nil)                 // away only 30 min
        try addSegment(db, "2026-12-07 22:00", "2026-12-07 22:40", event: "idle")   // idle is not presence
        #expect(try fire("2026-12-07 22:46") == "2026-12-07")
        #expect(try fire("2026-12-07 22:46", DaydreamSettings(enabled: false)) == nil)
        #expect(try fire("2026-12-08 01:30") == "2026-12-07")        // still the night → yesterday
        #expect(try fire("2026-12-08 08:00") == "2026-12-07")        // missed → catch-up in the morning
        try db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO daydream_runs (id, day, trigger, scope_start, scope_end, started_at, status) VALUES ('r', '2026-12-07', 'auto', 0, 0, 0, 'done')
                """)
        }
        #expect(try fire("2026-12-08 08:00") == nil)                 // one auto run per day
        _ = s
        // A day with < 30 min of presence never fires.
        try addSegment(db, "2026-12-08 22:00", "2026-12-08 22:10")
        #expect(try fire("2026-12-08 23:30") == nil)
    }

    @Test func manualDayAndShowRule() {
        #expect(DayKey.string(for: Daydream.manualDayStart(now: bj("2026-12-08 02:00"))) == "2026-12-07")
        #expect(DayKey.string(for: Daydream.manualDayStart(now: bj("2026-12-08 12:00"))) == "2026-12-08")
        #expect(Daydream.shouldShow(reportDay: "2026-12-07", shownAt: nil, now: bj("2026-12-08 07:00")))
        #expect(!Daydream.shouldShow(reportDay: "2026-12-07", shownAt: Date(), now: bj("2026-12-08 07:00")))
        #expect(!Daydream.shouldShow(reportDay: "2026-12-08", shownAt: nil, now: bj("2026-12-08 13:00")))   // manual today: opened by the App directly
        #expect(!Daydream.shouldShow(reportDay: "2026-12-07", shownAt: nil, now: bj("2026-12-08 03:00")))
    }
}

@Suite struct PlanCheckTests {
    typealias B = DaydreamPlan.Block
    /// Window from now / expected wake to expected sleep; focus blocks within the personal limit; ≤ 4 h deep focus.
    @Test func validateAndSanitize() {
        let active: Set<String> = ["a", "b"]
        let t0 = bj("2026-12-09 00:00").unix
        // Planning at 06:50 for a day the user is expected to be up 06:55–26:00 (02:00 next date); 50-min focus limit.
        let r = PlanCheck.Rules(t0: t0, windowStart: bj("2026-12-09 06:55").unix, windowEnd: t0 + 26 * 3600, maxFocusBlock: 50 * 60)
        #expect(r.windowText == "06:55–26:00")
        let ok = [B(start: "09:00", end: "09:50", sphere_id: "a", title: "x", is_focus: true),
                  B(start: "14:30", end: "16:00", sphere_id: "b", title: "y", is_focus: false),
                  B(start: "24:30", end: "25:15", sphere_id: "a", title: "night", is_focus: true)]
        #expect(PlanCheck.validate(ok, active: active, fixed: [], rules: r).isEmpty)
        let bad = ok + [B(start: "10:30", end: "10:40", sphere_id: "c", title: "z", is_focus: false),
                        B(start: "06:00", end: "06:50", sphere_id: "a", title: "past", is_focus: false),   // before now
                        B(start: "11:00", end: "12:30", sphere_id: "a", title: "long", is_focus: true),   // over 50 min
                        B(start: "26:30", end: "27:00", sphere_id: "a", title: "late", is_focus: false),  // after expected sleep
                        B(start: "48:00", end: "49:00", sphere_id: "a", title: "v", is_focus: true)]
        let p = PlanCheck.validate(bad, active: active, fixed: [.init(15 * 3600, 15.5 * 3600)], rules: r)
        #expect(p.contains { $0.contains("不足 15 分钟") })
        #expect(p.contains { $0.contains("不是活跃工作线") })
        #expect(p.contains { $0.contains("重叠") })
        #expect(p.contains { $0.contains("早于可排的起点 06:55") })
        #expect(p.contains { $0.contains("晚于预计入睡 26:00") })
        #expect(p.contains { $0.contains("超过用户的单块上限 50 分钟") })
        #expect(p.contains { $0.contains("格式") })
        #expect(p.contains { $0.contains("已固定") })
        let s = PlanCheck.sanitize(bad, active: active, fixed: [.init(15 * 3600, 15.5 * 3600)], rules: r)
        #expect(s.map(\.title) == ["x", "night", "long"])
        #expect(s.last?.is_focus == false)   // too long for focus: kept as shallow work
        #expect(PlanCheck.seconds("24:00") == 86_400 && PlanCheck.seconds("25:30") == 91_800 && PlanCheck.seconds("48:00") == nil)
        // No 3-block or 9-hour caps any more; deep focus is capped at 4 h.
        let many = (0..<6).map { i in B(start: PlanCheck.hhmm(Double(8 + i) * 3600), end: PlanCheck.hhmm(Double(8 + i) * 3600 + 50 * 60), sphere_id: "a", title: "f\(i)", is_focus: true) }
        #expect(PlanCheck.validate(many, active: active, fixed: [], rules: r) == ["深度专注合计 5.0 小时，超过 4 小时"])
        #expect(PlanCheck.sanitize(many, active: active, fixed: [], rules: r).filter(\.is_focus).count == 4)
    }

    @Test func schemasStrict() throws {
        for s in [DaydreamReview.outputSchema, DaydreamPlan.outputSchema, DaydreamAttribution.outputSchema] {
            #expect(SchemaCheck.strictProblems(try JSONSerialization.jsonObject(with: Data(s.utf8))).isEmpty)
        }
    }
}

@Suite struct DaydreamPipelineTests {
    @Test(arguments: ["legacy","adaptive","automatic"]) func fullRunWritesReportPlanAndProfile(mode: String) async throws {
        let adaptive = mode != "legacy"
        let automatic = mode == "automatic"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mda-dd-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try AppDatabase.inMemory()
        if adaptive { try await db.writer.write { try WakingPeriods.installDefault($0) } }
        let paper = Sphere(name: "论文", status: .active, slot: 0), app = Sphere(name: "App", status: .active, slot: 1)
        let oldFact = ProfileFact(id: "f-old", statement: "下午专注更好", confidence: 0.62, evidence: "[]", derivationId: nil, createdAt: 0, supersededBy: nil)
        try await db.writer.write { db in
            try paper.insert(db); try app.insert(db); try oldFact.insert(db)
            try ProjectMemory.add(db, sphere: paper.id, kind: .decision, text: "保留原始采样率", now: bj("2026-12-07 08:20"))
            // A to-do without a line: the plan may place it too.
            try db.execute(sql: "INSERT INTO next_steps (id, sphere_id, text, created_at) VALUES ('tx', NULL, '买火车票', 0)")
        }
        // A day: paper 09:00–10:00, app 10:00–11:30, away, paper 14:00–15:00.
        try addSegment(db, "2026-12-07 09:00", "2026-12-07 10:00", app: "Word", title: "论文 第3节")
        try addSegment(db, "2026-12-07 10:00", "2026-12-07 11:30", app: "Xcode", title: "MDA")
        try addSegment(db, "2026-12-07 11:30", "2026-12-07 13:50", app: "loginwindow", title: "", event: "idle")
        try addSegment(db, "2026-12-07 14:00", "2026-12-07 15:00", app: "Word", title: "论文 第4节")
        let pipe = ScreenshotPipeline(db: db, dir: dir, ocr: { _ in "第 3 节 方法" })
        _ = try await pipe.process(solidImage(1600, 1000, gray: 0.2), at: bj("2026-12-07 09:30"), bundleID: "b.Word")
        _ = try await pipe.process(solidImage(1600, 1000, gray: 0.7), at: bj("2026-12-07 10:40"), bundleID: "b.Xcode")

        let planCalls = LockedLog()
        let backend = FakeBackend { r in
            let schema = String(decoding: r.schemaJSON, as: UTF8.self)
            #expect(r.model.model == "gpt-6.2-astra" && r.model.reasoningEffort == "high")
            if schema.contains("profile_updates") {
                #expect(r.images.count == 2)
                #expect(r.prompt.contains("R1"))
                #expect(r.prompt.contains("保留原始采样率"))
                return #"""
                {"mismatch":"计划给论文，实际给了 App","patterns":[{"statement":"上午先做 App","occurrences":1,"evidence":["R2"]}],
                 "profile_updates":[{"fact_id":"f-old","statement":"下午专注更好","confidence":0.71,"evidence":["R4","S1"]},
                                    {"fact_id":null,"statement":"卡住时转向 App","confidence":0.55,"evidence":["R2"]}],
                 "line_checks":[],"project_updates":[
                     {"sphere_id":"\#(paper.id)","kind":"progress","text":"已完成方法草稿","ref":"R1"},
                     {"sphere_id":"\#(paper.id)","kind":"decision","text":"错误引用","ref":"R2"},
                     {"sphere_id":"\#(paper.id)","kind":"blocker","text":"不存在的证据","ref":"R9999"}],
                 "suggestions":[{"sphere_id":null,"text":"论文块放到下午"}],"question":"11:30 后是离开了还是在纸上工作？","notes_for_planner":"下午留给论文"}
                """#
            }
            if schema.contains("\"blocks\"") {
                planCalls.add(r.prompt)
                let overlap = planCalls.items.count == 1
                return """
                {"blocks":[{"start":"14:30","end":"14:50","sphere_id":"\(paper.id)","title":"写第4节","is_focus":true},
                           {"start":"\(overlap ? "14:40" : "16:45")","end":"17:30","sphere_id":"\(app.id)","title":"App","is_focus":false},
                           {"start":"18:00","end":"18:30","sphere_id":"","title":"买火车票","is_focus":false,"next_step_id":"tx"}],
                 "adjustments":["论文块挪到 14:30"],"rationale":"下午最长连续段在论文上"}
                """
            }
            // attribution: Word → paper, Xcode → app, idle → away
            let runs = subtitleSegments(r.prompt).enumerated().map { i, seg -> String in
                let away = seg["type"] as? String == "away"
                let sid = (seg["activity"] as? [String: Any])?["app"] as? String == "Word" ? paper.id : app.id
                return #"{"first_line":\#(i),"last_line":\#(i),"kind":"\#(away ? "away" : "work")","sphere_id":\#(away ? "null" : "\"\(sid)\""),"proposed_sphere_name":null,"is_switch":\#(i > 0 && !away),"label":"x"}"#
            }
            return #"{"runs":[\#(runs.joined(separator: ","))]}"#
        }
        let queue = JobQueue(db: db)
        let runner = LLMRunner(db: db, backend: backend, archiveRoot: nil)
        await queue.register(DaydreamStepJob.kind, DaydreamStepJob(db: db, runner: runner, queue: queue))
        let runID = try await Daydream.start(db: db, queue: queue, dayStart: bj("2026-12-07 00:00"), trigger: automatic ? "auto" : "manual", now: automatic ? bj("2026-12-08 01:00") : bj("2026-12-07 23:00"))
        await #expect(throws: DaydreamError.self) {
            try await Daydream.start(db: db, queue: queue, dayStart: bj("2026-12-07 00:00"), trigger: "manual", now: bj("2026-12-07 23:00"))
        }
        while try await queue.runOnce() != nil {}

        let status = try await db.writer.read { try Daydream.latestRun($0) }
        #expect(status?.id == runID && status?.status == "done" && status?.error == nil)
        let rep = try #require(try await db.writer.read { try Daydream.latestReport($0) })
        #expect(rep.day == "2026-12-07" && rep.report.tomorrow == "2026-12-08")
        #expect(rep.report.rows.map(\.name) == ["论文", "App"])
        #expect(rep.report.rows.compactMap(\.colorToken) == ["s1", "s2"])
        let legacy = try JSONDecoder().decode(MorningReport.Row.self, from: Data(
            #"{"name":"论文","status":"active","planned_min":60,"actual_min":120,"longest_min":60,"switch_aways":1}"#.utf8))
        #expect(legacy.colorToken == nil)
        #expect(rep.report.rows.first?.actual_min == 120)
        #expect(rep.report.plan.count == 3 && rep.report.question != nil)
        #expect(rep.report.plan.last?.sphere == "未归线")
        let notes = try await db.writer.read { try ProjectMemory.history($0, sphere: paper.id) }
        #expect(notes.filter { $0.proposal != nil }.map(\.text) == ["已完成方法草稿"])
        #expect(planCalls.items[0].contains("保留原始采样率"))
        #expect(!planCalls.items[0].contains("已完成方法草稿"))
        #expect(planCalls.items[0].contains("买火车票"))           // lineless to-dos are in the plan's input
        #expect(rep.report.trace.contains { $0.contains("置信度 0.62 → 0.71") })
        #expect(rep.report.trace.contains { $0.contains("v1 → 自检") && $0.contains("v2 自检通过") })
        #expect(rep.report.calls.count == 4)    // attribution, review, plan v1, plan v2
        #expect(planCalls.items.count == 2 && planCalls.items[1].contains("重叠"))

        if automatic {
            let before = try await db.writer.read { try Int.fetchOne($0,sql:"SELECT count(*) FROM plan_blocks") }
            #expect(before == 0)
            try Daydream.markShown(db,reportID:rep.id,at:bj("2026-12-08 07:00"))
        }
        let (blocks, steps, superseded, evidence, sources) = try await db.writer.read { db in
            (try Row.fetchAll(db, sql: "SELECT source, day, sphere_id, next_step_id FROM plan_blocks ORDER BY start_at").map {
                "\($0["source"] as String)@\($0["day"] as String)" + (($0["sphere_id"] as String?) == nil ? ":\($0["next_step_id"] as String? ?? "")" : "")
            },
             try String.fetchAll(db, sql: "SELECT step FROM daydream_steps ORDER BY created_at"),
             try String.fetchOne(db, sql: "SELECT superseded_by FROM profile_facts WHERE id = 'f-old'"),
             try String.fetchOne(db, sql: "SELECT evidence FROM profile_facts WHERE superseded_by IS NULL AND statement = '下午专注更好'"),
             Set(try TodayReader.snapshot(db, now: bj("2026-12-07 23:00")).actual.map(\.source)))
        }
        #expect(blocks == ["daydream@2026-12-08", "daydream@2026-12-08", "daydream@2026-12-08:tx"])
        #expect(steps == ["attribution#0", "reconcile", "review", "plan", "report"])
        #expect(superseded != nil)
        #expect(evidence?.contains("activity_segments") == true && evidence?.contains("screenshots") == true)
        #expect(sources == ["daydream"])

        // Answer is stored raw and fed to the next review.
        try Daydream.answer(db, reportID: rep.id, question: rep.report.question!, answer: "在纸上推公式")
        try Daydream.markShown(db, reportID: rep.id)
        let accepted = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM plan_choices") }
        #expect(accepted == 0)
        let again = try #require(try await db.writer.read { try Daydream.latestReport($0) })
        #expect(again.answers == ["在纸上推公式"] && again.shownAt != nil)
    }
}

@Suite struct LeisureAndVideoTests {
    @Test func watchingVideoIsNotAway() {
        var seg = ActivitySegmenter()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        func s(_ dt: Double, idle: Double, media: Bool) -> ActivitySample {
            ActivitySample(at: t0.addingTimeInterval(dt), bundleID: "tv.danmaku.bili", appName: "哔哩哔哩", windowTitle: "番剧",
                           idleSeconds: idle, mediaPlaying: media)
        }
        var out: [SegmentDraft] = []
        out += seg.ingest(s(0, idle: 0, media: true))
        for i in 1...10 { out += seg.ingest(s(Double(i) * 30, idle: Double(i) * 30, media: true)) }   // 5 min no input, video on
        #expect(out.allSatisfy { !$0.isAway })
        #expect(out.contains { $0.extra["watching"] == "1" })
        // Video stops (no display assertion) while still idle → away.
        out += seg.ingest(s(330, idle: 330, media: false))
        out += seg.stop(at: t0.addingTimeInterval(400))
        #expect(out.last?.isAway == true)
        // Music only (no display assertion): idle is away as before.
        var m = ActivitySegmenter()
        _ = m.ingest(s(0, idle: 0, media: false))
        let d = m.ingest(s(200, idle: 150, media: false)) + m.stop(at: t0.addingTimeInterval(260))
        #expect(d.last?.isAway == true)
    }

    @Test func leisureIsPresentButNotWork() throws {
        let db = try AppDatabase.inMemory()
        let paper = Sphere(name: "论文", status: .active, slot: 0)
        try db.writer.write { db in
            try paper.insert(db)
            let d = Derivation(kind: "attribution", producer: .aiQuick, scopeStart: bj("2026-12-07 09:00").unix, scopeEnd: bj("2026-12-07 11:00").unix)
            try d.insert(db)
            for (a, b, sid, label) in [("09:00", "10:00", paper.id, "写论文"), ("10:00", "10:30", Leisure.id, "看B站"), ("10:30", "11:00", paper.id, "写论文")] {
                try db.execute(sql: "INSERT INTO attributed_runs (id, derivation_id, start_at, end_at, sphere_id, is_switch, label) VALUES (?,?,?,?,?,0,?)",
                               arguments: [IDs.new(), d.id, bj("2026-12-07 \(a)").unix, bj("2026-12-07 \(b)").unix, sid, label])
            }
        }
        let snap = try db.writer.read { try TodayReader.snapshot($0, now: bj("2026-12-07 11:00")) }
        #expect(snap.stats.atComputerSeconds == 7200)
        #expect(snap.stats.longestRunSeconds == 3600)          // leisure ≥ 2 min breaks the streak
        #expect(snap.perSphere[Leisure.id]?.actualSeconds == 1800)
        #expect(snap.perSphere[paper.id]?.actualSeconds == 5400)
        #expect(snap.active.first?.actualSeconds == 5400)
        #expect(snap.actual.first { $0.sphereId == Leisure.id }?.colorToken == "s5")
    }

    @Test func applyMapsLeisureKind() async throws {
        let db = try AppDatabase.inMemory()
        let lines = [SubtitleBatcher.Line(i: 0, start: 0, end: 600, text: "哔哩哔哩", segmentIDs: [])]
        let out = SubtitleAttribution.Output(runs: [.init(first_line: 0, last_line: 0, kind: "leisure", sphere_id: nil,
                                                          proposed_sphere_name: "B站", is_switch: true, label: "看番剧")])
        try await SubtitleAttributionJob.apply(out, callID: nil, batchID: "b", lines: lines, range: (0, 600), spheres: [],
                                               producer: .aiQuick, promptVersion: "t", db: db)
        let row = try await db.writer.read { db -> String? in
            try Row.fetchOne(db, sql: "SELECT sphere_id, is_switch FROM attributed_runs").map { "\($0["sphere_id"] as String? ?? "-")|\($0["is_switch"] as Int)" }
        }
        #expect(row == "\(Leisure.id)|0")
        #expect(try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM spheres") } == 0)
    }
}

@Suite struct KeystrokeTests {
    @Test func keysAccumulateIntoSegmentAndSubtitle() throws {
        var seg = ActivitySegmenter()
        let t0 = Date(timeIntervalSince1970: 2_000_000)
        func s(_ dt: Double, _ title: String, keys: Int) -> ActivitySample {
            var x = ActivitySample(at: t0.addingTimeInterval(dt), bundleID: "com.anthropic.claudefordesktop", appName: "Claude", windowTitle: title)
            x.keys = keys; return x
        }
        var out = seg.ingest(s(0, "A - Claude Code", keys: 0))
        out += seg.ingest(s(2, "A - Claude Code", keys: 10))
        out += seg.ingest(s(4, "A - Claude Code", keys: 20))
        out += seg.ingest(s(6, "B - Claude Code", keys: 5))   // typed in A before the switch was seen
        out += seg.stop(at: t0.addingTimeInterval(66))
        #expect(out.map { $0.extra["keys"] } == ["35", nil])
        let db = try AppDatabase.inMemory()
        try db.writer.write { db in for d in out { try d.insert(db) } }
        let b = try #require(try db.writer.write { try SubtitleBatcher.cut($0, until: t0.addingTimeInterval(100)) })
        #expect(b.lines[0].text.contains("A - Claude Code") && b.lines[0].text.contains("打字 35 键"))
        #expect(!b.lines[1].text.contains("打字"))
    }
}
