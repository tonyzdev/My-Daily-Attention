import CoreGraphics
import Foundation
import GRDB
import Testing
@testable import MDACore

func solidImage(_ w: Int, _ h: Int, gray: CGFloat, box: CGRect? = nil) -> CGImage {
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(gray: gray, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    if let box { ctx.setFillColor(CGColor(gray: 1 - gray, alpha: 1)); ctx.fill(box) }
    return ctx.makeImage()!
}

@Suite struct ScreenshotRuleTests {
    typealias R = ScreenshotRules
    @Test func decisions() {
        #expect(R.decide(frontBundle: "com.apple.dt.Xcode", visibleBundles: [], url: nil, incognito: false, userExcluded: [], paused: false) == .capture)
        #expect(R.decide(frontBundle: "com.1password.1password", visibleBundles: [], url: nil, incognito: false, userExcluded: [], paused: false)
                == .skip("excluded_app:com.1password.1password"))
        // Background password-manager window visible on the display also blocks.
        #expect(R.decide(frontBundle: "com.apple.dt.Xcode", visibleBundles: ["com.apple.Passwords"], url: nil, incognito: false, userExcluded: [], paused: false)
                == .skip("excluded_visible:com.apple.Passwords"))
        #expect(R.decide(frontBundle: "x", visibleBundles: [], url: "https://perbank.abchina.com/x", incognito: false, userExcluded: [], paused: false)
                == .skip("excluded_site:perbank.abchina.com"))
        #expect(R.decide(frontBundle: "x", visibleBundles: [], url: nil, incognito: true, userExcluded: [], paused: false) == .skip("incognito"))
        #expect(R.decide(frontBundle: "com.tencent.xinWeChat", visibleBundles: [], url: nil, incognito: false, userExcluded: ["com.tencent.xinWeChat"], paused: false)
                == .skip("excluded_app:com.tencent.xinWeChat"))
        #expect(R.decide(frontBundle: "x", visibleBundles: [], url: nil, incognito: false, userExcluded: [], paused: true) == .skip("paused"))
    }

    @Test func nearDuplicateDetection() {
        let a = Fingerprint.of(solidImage(1280, 720, gray: 0.2))
        let same = Fingerprint.of(solidImage(1280, 720, gray: 0.2))
        let cursorMove = Fingerprint.of(solidImage(1280, 720, gray: 0.2, box: CGRect(x: 100, y: 100, width: 8, height: 8)))
        let newParagraph = Fingerprint.of(solidImage(1280, 720, gray: 0.2, box: CGRect(x: 100, y: 100, width: 600, height: 60)))
        #expect(same.isNearDuplicate(of: a))
        #expect(cursorMove.isNearDuplicate(of: a))
        #expect(!newParagraph.isNearDuplicate(of: a))
        #expect(a.dHash.count == 16)
    }
}

@Suite struct ScreenshotPipelineTests {
    @Test func dedupeStoreAndPurge() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mda-shots-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try AppDatabase.inMemory()
        let p = ScreenshotPipeline(db: db, dir: dir, ocr: { _ in "第 3 节 方法\nresidue" })
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let o1 = try await p.process(solidImage(800, 450, gray: 0.3), at: t0, bundleID: "a")
        let o2 = try await p.process(solidImage(800, 450, gray: 0.3), at: t0.addingTimeInterval(30), bundleID: "a")
        let o3 = try await p.process(solidImage(800, 450, gray: 0.3, box: CGRect(x: 0, y: 0, width: 400, height: 200)), at: t0.addingTimeInterval(60), bundleID: "a")
        #expect(!o1.duplicate && o2.duplicate && !o3.duplicate && o1.ocrChars > 0)
        let rows = try await db.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT path, duplicate_of FROM screenshots ORDER BY captured_at").map { [$0["path"] as String?, $0["duplicate_of"] as String?] }
        }
        let firstPath = try #require(rows[0][0])
        #expect(firstPath.hasSuffix(".heic"))
        #expect(rows[1][0] == nil && rows[1][1] == o1.id)
        #expect(FileManager.default.fileExists(atPath: firstPath))
        // 8 days later: originals deleted, purge appended, row and OCR kept.
        let n = try ScreenshotPipeline.purge(db: db, now: t0.addingTimeInterval(8 * 86_400))
        #expect(n == 2)
        #expect(!FileManager.default.fileExists(atPath: firstPath))
        #expect(try ScreenshotPipeline.purge(db: db, now: t0.addingTimeInterval(9 * 86_400)) == 0)
        let ocr = try await db.writer.read { try String.fetchOne($0, sql: "SELECT ocr_text FROM screenshots WHERE id = ?", arguments: [o1.id]) }
        #expect(ocr?.contains("residue") == true)
    }

    @Test func subtitlesCarryOCRAndRecomputeIdentically() throws {
        let db = try AppDatabase.inMemory()
        try db.writer.write { db in
            try SegmentDraft(start: Date(timeIntervalSince1970: 1000), end: Date(timeIntervalSince1970: 1300), bundleID: "claude", appName: "Claude",
                             windowTitle: "Claude", url: nil, tabTitle: nil, event: "start", idleSeconds: nil, extra: [:]).insert(db)
            try db.execute(sql: "INSERT INTO screenshots (id, captured_at, path, ocr_text) VALUES ('s1', 1100, '/x.heic', '注意力残留\n实验二 预注册')")
        }
        let b = try #require(try db.writer.write { try SubtitleBatcher.cut($0, until: Date(timeIntervalSince1970: 2000)) })
        #expect(b.lines[0].text.contains("屏幕文字：注意力残留 / 实验二 预注册"))
        let again = try db.writer.read { try SubtitleBatcher.lines(ofBatch: b.id, $0) }
        #expect(again == b.lines)
    }
}

@Suite struct KeyframeTests {
    @Test func pickAndDescribeReattributesUnclear() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mda-kf-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try AppDatabase.inMemory()
        let paper = Sphere(name: "论文", status: .active, slot: 0), app = Sphere(name: "App", status: .active, slot: 1)
        try await db.writer.write { db in try paper.insert(db); try app.insert(db) }
        let pipe = ScreenshotPipeline(db: db, dir: dir, ocr: { _ in "" })
        let base = 2_000_000.0
        var shots: [String] = []
        for (i, t) in [base + 10, base + 400, base + 700].enumerated() {
            shots.append(try await pipe.process(solidImage(2000, 1000, gray: 0.1 + 0.3 * CGFloat(i)), at: Date(timeIntervalSince1970: t), bundleID: "x").id)
        }
        let did = try await db.writer.write { db -> String in
            let d = Derivation(kind: "attribution", producer: .aiQuick, scopeStart: base, scopeEnd: base + 900); try d.insert(db)
            for (a, b, sid, sw, label) in [(base, base + 300, paper.id as String?, false, "写论文"),
                                           (base + 300, base + 600, nil, false, "看图"),       // unclear 5 min
                                           (base + 600, base + 900, app.id, true, "写代码")] { // switch 5 min
                try db.execute(sql: "INSERT INTO attributed_runs (id, derivation_id, start_at, end_at, sphere_id, is_switch, label) VALUES (?,?,?,?,?,?,?)",
                               arguments: [IDs.new(), d.id, a, b, sid, sw, label])
            }
            return d.id
        }
        let picks = try await db.writer.read { try KeyframePicker.pick($0, derivationID: did) }
        #expect(picks.map(\.reason) == ["unclear", "switch"])
        #expect(picks.map(\.screenshotID) == [shots[1], shots[2]])

        let backend = FakeBackend { r in
            #expect(r.images.count == 2)
            #expect(ImageDownscale.pixelSize(r.images[0])! == (1280, 640))
            return #"{"frames":[{"index":1,"description":"在看实验结果图","content_kind":"chart","sphere_id":"\#(paper.id)","confidence":0.8},{"index":2,"description":"在写代码","content_kind":"code","sphere_id":"\#(app.id)","confidence":0.9}]}"#
        }
        let job = KeyframeJob(db: db, runner: LLMRunner(db: db, backend: backend, archiveRoot: nil))
        let r = try await job.handle(Job(id: 1, kind: KeyframeJob.kind, priority: 15,
                                         payload: try JSON.string(KeyframeJob.Payload(picks: picks)), attempts: 0))
        #expect(r?.hasPrefix("2 keyframes, 1 re-attributed") == true)
        let snap = try await db.writer.read { try TodayReader.snapshot($0, now: Date(timeIntervalSince1970: base + 900)) }
        _ = snap // day window may not include synthetic times; check resolution directly:
        let derivs = try await db.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT id, producer, created_at, scope_start, scope_end FROM derivations WHERE kind='attribution'").map {
                TodayReader.DerivRow(id: $0["id"], producer: $0["producer"], createdAt: $0["created_at"], scopeStart: $0["scope_start"], scopeEnd: $0["scope_end"])
            }
        }
        let runs = try await db.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM attributed_runs").map {
                TodayReader.RunRow(id: $0["id"], derivationId: $0["derivation_id"], start: $0["start_at"], end: $0["end_at"],
                                   sphereId: $0["sphere_id"], isSwitch: ($0["is_switch"] as Int? ?? 0) != 0, label: $0["label"])
            }
        }
        let resolved = TodayReader.resolveRuns(derivs, runs).map { $0.0.sphereId }
        #expect(resolved == [paper.id, paper.id, app.id])
        let notes = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM keyframe_notes") }
        #expect(notes == 2)
    }

    @Test func schemaStrict() throws {
        #expect(SchemaCheck.strictProblems(try JSONSerialization.jsonObject(with: Data(KeyframeDescribe.outputSchema.utf8))).isEmpty)
    }
}

@Suite struct OCRLayoutTests {
    @Test func sidebarAndMainPaneAreSeparatedAndMainComesFirst() {
        var boxes: [OCRLayout.Box] = [OCRLayout.Box("Claude Code 实现 My Daily Attention", x: 0.1, y: 0.01, w: 0.8, h: 0.02)]
        // Sidebar rows and main-pane rows at the same heights: the old top-to-bottom order interleaved them.
        for i in 0..<12 {
            let y = 0.1 + Double(i) * 0.06
            boxes.append(.init("会话 \(i)", x: 0.02, y: y, w: 0.15, h: 0.025))
            boxes.append(.init("正文第\(i)行的内容", x: 0.3, y: y, w: 0.4, h: 0.025))
        }
        boxes.append(.init("跨栏", x: 0.12, y: 0.9, w: 0.3, h: 0.02))   // one straddler doesn't merge the columns
        let r = OCRLayout.regions(boxes)
        #expect(r.map(\.title) == ["正文", "顶栏", "侧栏"])
        #expect(r[0].lines.first == "正文第0行的内容")
        #expect(r[2].lines.first == "会话 0" && !r[2].lines.contains { $0.contains("正文") })
        #expect(OCRLayout.decode(OCRLayout.encode(r)) == r)
        let flat = OCRLayout.flatten(OCRLayout.encode(r), budget: 120)!
        #expect(flat.hasPrefix("正文：正文第0行的内容 / 正文第1行的内容") && flat.contains(" ｜ 侧栏：会话 0"))
    }

    @Test func sameLineJoinedLeftToRightAndOldFlatTextStillReads() {
        let r = OCRLayout.regions([.init("右边", x: 0.5, y: 0.5, w: 0.1, h: 0.03), .init("左边", x: 0.3, y: 0.505, w: 0.1, h: 0.03)])
        #expect(r.first?.lines == ["左边 右边"])
        #expect(OCRLayout.flatten("注意力残留\n实验二 预注册", budget: 200) == "注意力残留 / 实验二 预注册")
        #expect(OCRLayout.flatten("【正文】\n【淘宝】\n限时低价", budget: 200) == "正文：【淘宝】 / 限时低价")
    }
}

@Suite struct SubtitleRecordTests {
    func seg(_ a: Double, _ b: Double, _ bundle: String, _ app: String, _ title: String?, extra: [String: String] = [:], event: String? = "start") -> SegmentRow {
        SegmentRow(id: IDs.new(), start_at: a, end_at: b, app_bundle_id: bundle, app_name: app, window_title: title, url: nil, tab_title: nil,
                   event: event, extra: extra.isEmpty ? nil : try! JSON.string(extra))
    }

    @Test func llmJSONNamesEveryFact() throws {
        let segs = [
            seg(1000, 1300, "com.anthropic.claudefordesktop", "Claude", "实现 App - Claude Code", extra: ["workspace": "My-Daily-Attention", "keys": "300"]),
            seg(1300, 1303, "com.larksuite.larkApp", "Lark", "会话：项目群"),
            seg(1303, 1305, "com.tencent.xinWeChat", "微信", "微信"),
            seg(1305, 1600, "x", nil ?? "x", nil, event: "idle"),
        ]
        let shot = ShotRow(id: "s", captured_at: 1200, path: nil, ocr_text: "【正文】\n第一行\n【侧栏】\n会话列表", app_bundle_id: nil, purged: false)
        let lines = SubtitleBatcher.lines(segs, shots: [shot])
        let doc = try JSONSerialization.jsonObject(with: Data(SubtitleBatcher.llmJSON(lines).utf8)) as! [String: Any]
        let s = doc["segments"] as! [[String: Any]]
        let a = s[0]["activity"] as! [String: Any]
        #expect(s[0]["type"] as? String == "activity" && s[0]["line"] as? Int == 0)
        #expect((a["claude_code"] as! [String: String]) == ["session_title": "实现 App", "workspace": "My-Daily-Attention"])
        #expect((a["typing"] as! [String: Int])["keys_per_minute"] == 60)
        #expect((s[0]["screen"] as! [String: Any])["main"] as? [String] == ["第一行"])
        #expect((s[0]["screen"] as! [String: Any])["side_panels"] as? [[String]] == [["会话列表"]])
        let sw = s[1]["switching_between"] as? [[String: Any]] ?? [(s[1]["activity"] as? [String: Any]) ?? [:]]
        #expect(sw.contains { ($0["lark"] as? [String: String])?["chat"] == "项目群" })
        #expect(s.last?["type"] as? String == "away" && s.last?["away_reason"] as? String == "no_input")
    }
}

/// The segments of the subtitle JSON inside an attribution prompt (for fake backends).
func subtitleSegments(_ prompt: String) -> [[String: Any]] {
    guard let r = prompt.range(of: "字幕（JSON）：\n"),
          let doc = try? JSONSerialization.jsonObject(with: Data(prompt[r.upperBound...].utf8)) as? [String: Any] else { return [] }
    return doc["segments"] as? [[String: Any]] ?? []
}

@Suite struct ShotAssignmentTests {
    func seg(_ a: Double, _ b: Double, _ title: String) -> SegmentRow {
        SegmentRow(id: IDs.new(), start_at: a, end_at: b, app_bundle_id: "com.anthropic.claudefordesktop", app_name: "Claude",
                   window_title: title, url: nil, tab_title: nil, event: "start", extra: nil)
    }
    func shot(_ t: Double, _ text: String, title: String? = nil) -> ShotRow {
        ShotRow(id: IDs.new(), captured_at: t, path: nil, ocr_text: "【正文】\n" + text,
                app_bundle_id: title == nil ? nil : "com.anthropic.claudefordesktop", purged: false, window_title: title)
    }

    /// The real 05:35:06 case: a screenshot exactly on the boundary between two sessions' segments.
    @Test func boundaryShotGoesToOneSegmentOnly() {
        let a = "实现 My Daily Attention - Claude Code", b = "研究 wiki 渲染服务 - Claude Code"
        let lines = SubtitleBatcher.lines([seg(100, 106, a), seg(106, 107, b)], shots: [shot(106, "wiki 渲染")])
        #expect(lines.map { $0.record?.screen != nil } == [false, true])
    }

    /// Segment boundaries lag the real switch by up to a sample: the title says which segment a shot belongs to.
    @Test func titleMatchOverridesTime() {
        let a = "实现 My Daily Attention - Claude Code", b = "研究 wiki 渲染服务 - Claude Code"
        // Taken at 105 (inside A by time) but the window already showed B, whose segment only starts at 106.
        let lines = SubtitleBatcher.lines([seg(90, 106, a), seg(106, 120, b)], shots: [shot(105, "wiki 渲染", title: b)])
        #expect(lines[0].record?.screen == nil)
        #expect(lines[1].record?.screen?.main == ["wiki 渲染"])
        // No title (rows from before v7): time decides.
        let old = SubtitleBatcher.lines([seg(90, 106, a), seg(106, 120, b)], shots: [shot(105, "旧截图")])
        #expect(old[0].record?.screen?.main == ["旧截图"] && old[1].record?.screen == nil)
    }
}
