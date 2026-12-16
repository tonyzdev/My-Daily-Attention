import CoreGraphics
import CoreText
import Foundation
import ImageIO
import GRDB
import Testing
@testable import MDACore

/// Codex-shaped fake: out of quota (like the real CLI's failure) until `back` is set.
final class QuotaFake: LLMBackend, @unchecked Sendable {
    let name: String
    var back = false
    var calls = 0
    let enforces: Bool
    let images: Bool
    var respond: (LLMRequest, Int) throws -> String
    var reset: Date
    init(name: String = "codex-cli", reset: Date, enforces: Bool = true, images: Bool = true,
         respond: @escaping (LLMRequest, Int) throws -> String) {
        self.name = name; self.reset = reset; self.enforces = enforces; self.images = images; self.respond = respond
    }
    var enforcesSchema: Bool { enforces }
    func supportsImages(model: String) -> Bool { images }
    var supportsWebSearch: Bool { images }
    func run(_ r: LLMRequest) async throws -> LLMResponse {
        calls += 1
        guard back else { throw LLMError.quotaExhausted(backend: name, resetAt: reset) }
        return LLMResponse(rawOutput: try respond(r, calls), stderrTail: "", backendName: name, model: name == "deepseek" ? "deepseek-flash" : nil)
    }
}

@Suite(.serialized) struct QuotaTests {
    /// What codex printed on 2026-12-09 (from the real DB; stderr after the echoed input).
    static let realStderr = """
        粘贴内容：
        [{"entryId":"e23048a7","kind":"link","url":"https://substack.com/@someone"}]
        ERROR: You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage to purchase more credits or try again at Dec 12th, 2026 4:52 PM.
        """
    static let bj = TimeZone(identifier: "Asia/Shanghai")!

    /// `tidyEcho` with every field the strict schema requires (a non-enforcing backend is validated).
    static func fullTidy(_ r: LLMRequest) throws -> String {
        let obj = try JSONSerialization.jsonObject(with: Data(try tidyEcho(r).utf8)) as! [String: Any]
        let items = (obj["items"] as! [[String: Any]]).map { i -> [String: Any] in
            var i = i
            for k in ["proposed_parent_id", "completes_sphere_id", "remind_at", "remind_text", "due_at", "preference", "answer", "status", "remind_trigger", "remind_delay_min", "todo_estimate_min", "todo_slot", "todo_when_hint", "correction", "retime_step_id"] { i[k] = NSNull() }
            i["conditional_timing"] = false; i["intents"] = ["note"]; i["completed_step_ids"] = [String]()
            return i
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: ["items": items]), as: UTF8.self)
    }

    @Test func parsesTheRealUsageLimitMessage() throws {
        let now = Date(timeIntervalSince1970: 1_796_752_000)   // 2026-12-09
        let t = try #require(CodexCLIBackend.quotaReset(in: Self.realStderr, now: now, timeZone: Self.bj))
        var cal = Calendar(identifier: .gregorian); cal.timeZone = Self.bj
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute], from: t)
        #expect([c.year, c.month, c.day, c.hour, c.minute] == [2026, 12, 12, 16, 52])
        // Other ordinals and a message without a time (+1 h); not a quota failure → nil.
        let first = try #require(CodexCLIBackend.quotaReset(in: "You've hit your usage limit. try again at Jan 1st, 2027 9:05 AM.", now: now, timeZone: Self.bj))
        #expect(cal.component(.hour, from: first) == 9 && cal.component(.day, from: first) == 1)
        #expect(CodexCLIBackend.quotaReset(in: "ERROR: You've hit your usage limit. Try later.", now: now) == now.addingTimeInterval(3600))
        #expect(CodexCLIBackend.quotaReset(in: "ERROR: stream disconnected", now: now) == nil)
    }

    @Test func errorsShowTheCauseNeverTheEchoedInput() {
        let e = LLMError.processFailed(code: 1, stderr: Self.realStderr)
        #expect(e.description.hasPrefix("codex exited 1: ERROR: You’ve hit your usage limit"))
        #expect(!e.description.contains("substack") && !e.description.contains("entryId"))
        #expect(e.detail.contains("substack"), "the archive keeps everything")
        // An error stored before this fix (daydream_runs.error) is cut down for display.
        let stored = "attribution#0: codex exited 1: " + Self.realStderr
        #expect(LLMError.displayCause(stored) == "attribution#0: codex exited 1: ERROR: You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage to purchase more credits or try again at Dec 12th, 2026 4:52 PM.")
        let plain = LLMError.processFailed(code: 2, stderr: "{\n  \"bundle_id\": \"com.x\",\n}\nWARNING: x\nsandbox denied")
        #expect(plain.description == "codex exited 2: sandbox denied")
    }

    /// Out of quota: the job waits (not failed, attempts unchanged), the pause is persisted, nothing calls codex
    /// again while paused, and at the reset the scheduler resumes it.
    @Test func quotaPausesThenResumesWithoutLosingJobs() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("mda-quota-\(UUID())")
        defer { try? FileManager.default.removeItem(at: support) }
        let db = try AppDatabase.inMemory()
        let reset = Date().addingTimeInterval(3 * 86_400)
        let codex = QuotaFake(reset: reset) { r, _ in try tidyEcho(r) }
        let core = await AppCore(db: db, backend: codex, archiveRoot: nil)
        let t0 = Date()
        try await core.ingest([.text("想法 A")], now: t0)
        await core.scheduler.tick(now: t0.addingTimeInterval(30))
        try await core.queue.runOnce()
        #expect(codex.calls == 1)
        #expect(abs((core.gate.pausedUntil("codex-cli")?.unix ?? 0) - reset.unix) < 0.001, "pause persisted in settings")
        let row = try #require(try await db.writer.read {
            try String.fetchOne($0, sql: "SELECT status || '|' || attempts || '|' || error FROM jobs WHERE kind = 'quick_tidy'") })
        #expect(row == "queued|0|waiting: codex-cli")
        let nb = try await db.writer.read { try Double.fetchOne($0, sql: "SELECT not_before FROM jobs WHERE kind = 'quick_tidy'") } ?? 0
        #expect(abs(nb - reset.unix) < 1)
        // More pastes while paused: absorbed by the waiting job, not new jobs; nothing runs, codex isn't called.
        try await core.ingest([.text("想法 B")], now: t0.addingTimeInterval(40))
        await core.scheduler.tick(now: t0.addingTimeInterval(70))
        while try await core.queue.runOnce() != nil {}   // only non-LLM jobs (screenshot cleanup) can run
        #expect(codex.calls == 1)
        #expect(try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM jobs WHERE kind = 'quick_tidy'") } == 1)
        // A new process (restart) still sees the pause.
        #expect(BackendGate(SettingsStore(db)).pausedUntil("codex-cli") != nil)

        // Reset time comes: the resume trigger fires, the job runs and tidies both entries.
        codex.back = true
        let fired = await core.scheduler.tick(now: reset.addingTimeInterval(1))
        #expect(fired.contains(TriggerID.llmResume))
        #expect(core.gate.pausedUntil("codex-cli", now: reset.addingTimeInterval(1)) == nil)
        while try await core.queue.runOnce() != nil {}
        let s = try await db.writer.read { db in
            (try Int.fetchOne(db, sql: "SELECT count(*) FROM entry_tidies") ?? 0,
             try Int.fetchOne(db, sql: "SELECT count(*) FROM jobs WHERE status = 'failed'") ?? 0)
        }
        #expect(s.0 == 2 && s.1 == 0)
        #expect(await core.scheduler.tick(now: reset.addingTimeInterval(10)).contains(TriggerID.llmResume) == false, "fires once")
    }

    /// A screenshot with readable text (for the OCR path).
    static func textPNG(_ text: String) -> Data {
        let w = 900, h = 220
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 72, nil)
        let str = NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font,
                                                                 NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1)])
        ctx.textPosition = CGPoint(x: 40, y: 80)
        CTLineDraw(CTLineCreateWithAttributedString(str), ctx)
        let out = NSMutableData()
        let dst = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, ctx.makeImage()!, nil); CGImageDestinationFinalize(dst)
        return out as Data
    }

    /// Both DeepSeek modes keep local OCR and page text. Only a vision model gets JPEGs.
    @Test(arguments: [false, true]) func deepseekGetsOCRAndPageTextNeverCodex(vision: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mda-quota-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try AppDatabase.inMemory()
        let codex = QuotaFake(reset: Date()) { r, _ in try tidyEcho(r) }
        codex.back = true
        let ds = QuotaFake(name: "deepseek", reset: Date(), enforces: false, images: vision) { r, _ in try Self.fullTidy(r) }
        ds.back = true
        let core = await AppCore(db: db, backend: codex, secondary: ds, archiveRoot: nil)
        try await core.setBackend(.deepseek)
        await core.queue.register(QuickTidyJob.kind, QuickTidyJob(db: db, runner: core.runner, pageText: { u in
            u.host == "example.com" ? LocalText.Page(title: "投放复盘模板", text: "一、各渠道 ROI") : nil }))
        let t0 = Date()
        for e in try Inbox.entries(for: [.text("想法 A"), .text("https://example.com/x"), .text("https://unreachable.test/y"),
                                         .imageData(Self.textPNG("INVOICE 4821"))], imageDir: dir, source: "paste", now: t0) {
            try await core.addEntry(e)
        }
        await core.scheduler.tick(now: t0.addingTimeInterval(30))
        while try await core.queue.runOnce() != nil {}
        #expect(codex.calls == 0 && ds.calls == 1)
        #expect(try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM entry_tidies") } == 4)
        let call = try #require(try await db.writer.read { try String.fetchOne($0, sql: "SELECT backend || '|' || image_count || '|' || web_search || '|' || input_json FROM llm_calls") })
        #expect(call.hasPrefix(vision ? "deepseek|1|0|" : "deepseek|0|0|"))
        let input = try JSON.decode(QuickTidy.Input.self, String(call.split(separator: "|", maxSplits: 3)[3]))
        #expect(input.localInputs == true && input.imagePaths.count == (vision ? 1 : 0))
        let img = try #require(input.items.first { $0.kind == "image" })
        #expect(img.source == "ocr" && (img.localText ?? "").contains("4821"), "OCR read the screenshot: \(img.localText ?? "nil")")
        #expect(input.items.first { $0.url == "https://example.com/x" }.map { $0.source == "page_text" && ($0.localText ?? "").contains("投放复盘模板") } == true)
        #expect(input.items.first { $0.url == "https://unreachable.test/y" }?.source == "url_only")
        #expect(input.items.first { $0.text == "想法 A" }?.source == nil)
        #expect(img.imageIndex == (vision ? 1 : nil))
        if vision { return }
        // A queued keyframe job also checks the current model before running.
        let k = try await KeyframeJob(db: db, runner: core.runner).handle(Job(id: 1, kind: KeyframeJob.kind, priority: 15, payload: #"{"picks":[]}"#, attempts: 0))
        #expect(k?.hasPrefix("skipped") == true && codex.calls == 0)
    }

    /// Codex selected and out of quota: nothing goes to DeepSeek (no fallback), the job waits. Switching to
    /// DeepSeek wakes it and it runs there at once; switching back while still paused puts new work to waiting.
    @Test func switchingWhilePaused() async throws {
        let db = try AppDatabase.inMemory()
        let reset = Date().addingTimeInterval(86_400)
        let codex = QuotaFake(reset: reset) { r, _ in try tidyEcho(r) }
        let ds = QuotaFake(name: "deepseek", reset: reset, enforces: false, images: false) { r, _ in try Self.fullTidy(r) }
        ds.back = true
        let core = await AppCore(db: db, backend: codex, secondary: ds, archiveRoot: nil)
        let t0 = Date()
        try await core.addEntry(Entry(createdAt: t0, kind: .text, text: "想法 A", source: "paste"))
        await core.scheduler.tick(now: t0.addingTimeInterval(30))
        while try await core.queue.runOnce() != nil {}
        #expect(codex.calls == 1 && ds.calls == 0, "quota hit on codex; DeepSeek untouched")
        #expect(try await db.writer.read { try String.fetchOne($0, sql: "SELECT status || '|' || error FROM jobs WHERE kind = 'quick_tidy'") } == "queued|waiting: codex-cli")

        try await core.setBackend(.deepseek)
        while try await core.queue.runOnce() != nil {}
        #expect(codex.calls == 1 && ds.calls == 1)
        #expect(try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM entry_tidies") } == 1)

        try await core.setBackend(.codex)
        try await core.addEntry(Entry(createdAt: t0.addingTimeInterval(60), kind: .text, text: "想法 B", source: "paste"))
        await core.scheduler.tick(now: t0.addingTimeInterval(100))
        while try await core.queue.runOnce() != nil {}
        #expect(codex.calls == 1 && ds.calls == 1, "paused codex isn't called; DeepSeek isn't selected")
        #expect(try await db.writer.read { try String.fetchOne($0, sql: "SELECT status FROM jobs WHERE kind = 'quick_tidy' ORDER BY id DESC") } == "queued")
    }

    @Test func pageTextParsing() async throws {
        let html = "<html><head><title>投放 &amp; 复盘</title><style>p{}</style></head><body><nav>菜单</nav><script>x()</script><h1>标题</h1><p>第一段&nbsp;内容</p><p>第二段</p></body></html>"
        let p = try #require(LocalText.parse(html))
        #expect(p.title == "投放 & 复盘")
        #expect(p.text == "标题\n第一段 内容\n第二段")
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("mda-page-\(UUID()).html")
        try html.write(to: f, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: f) }
        #expect(await LocalText.page(f)?.title == "投放 & 复盘")
        #expect(await LocalText.page(URL(string: "ftp://x/y")!) == nil)
    }

    /// A backend that doesn't enforce the schema: invalid JSON shape → one retry with the problems; both
    /// attempts archived. Deep tier gets thinking, fast doesn't.
    @Test func schemaMismatchRetriesOnceAndArchivesBoth() async throws {
        let db = try AppDatabase.inMemory()
        let ds = QuotaFake(name: "deepseek", reset: Date(), enforces: false, images: false) { r, n in
            n == 1 ? #"{"ok": 23}"# : (r.prompt.contains("$.ok: expected boolean") ? #"{"ok": true}"# : "{}")
        }
        ds.back = true
        let runner = LLMRunner(db: db, backend: FakeBackend { _ in "" }, secondary: ds, archiveRoot: nil)
        try runner.gate.setChoice(.deepseek)
        let r = try await runner.run(ProbeTask(), .init())
        #expect(r.output.ok)
        let rows = try await db.writer.read { try String.fetchAll($0, sql: """
            SELECT status || '|' || backend || '|' || reasoning_effort || '|' || COALESCE(error, '') FROM llm_calls ORDER BY started_at, rowid
            """) }
        #expect(rows.count == 2)
        #expect(rows[0].hasPrefix("error|deepseek|none|schema: $.ok: expected boolean"))
        #expect(rows[1] == "ok|deepseek|none|")
        // Two bad answers → it fails (no endless retries).
        let bad = QuotaFake(name: "deepseek", reset: Date(), enforces: false, images: false) { _, _ in #"{"ok": "yes"}"# }
        bad.back = true
        let r2 = LLMRunner(db: db, backend: FakeBackend { _ in "" }, secondary: bad, archiveRoot: nil)
        await #expect(throws: LLMError.self) { try await r2.run(ProbeTask(), .init()) }
        #expect(bad.calls == 2)
    }

    @Test func validatorCatchesShapeProblems() {
        let schema = SubtitleAttribution.outputSchema
        #expect(!JSONSchemaValidator.problems(json: #"{"ok":true}"#, schema: schema).isEmpty)
        #expect(JSONSchemaValidator.problems(json: "   ", schema: schema) == ["$: empty output"])
        let tiny = #"{"type":"object","properties":{"a":{"type":["string","null"]},"b":{"type":"array","items":{"type":"integer"},"minItems":1},"c":{"type":"string","enum":["x","y"]}},"required":["a","b","c"],"additionalProperties":false}"#
        #expect(JSONSchemaValidator.problems(json: #"{"a":null,"b":[1,2],"c":"x"}"#, schema: tiny).isEmpty)
        #expect(Set(JSONSchemaValidator.problems(json: #"{"a":3,"b":[],"c":"z","d":1}"#, schema: tiny)) ==
                ["$: unexpected \"d\"", "$.a: expected string or null, got integer", "$.b: fewer than 1 items", "$.c: z not in x/y"])
    }

    @Test func deepseekRequestBody() throws {
        let req = LLMRequest(callID: "c", prompt: "p", schemaJSON: Data(ProbeTask.outputSchema.utf8),
                             model: ModelConfig(model: "deepseek-chat", reasoningEffort: "none"), webSearch: false, images: [], timeout: 60)
        let b = try JSONSerialization.jsonObject(with: try DeepSeekBackend.body(req)) as! [String: Any]
        #expect(b["model"] as? String == "deepseek-chat" && b["reasoning_effort"] as? String == "none" && b["max_tokens"] as? Int == 16_384)
        #expect((b["response_format"] as? [String: String])?["type"] == "json_object")
        let sys = ((b["messages"] as! [[String: String]])[0])["content"]!
        #expect(sys.contains("JSON Schema") && sys.contains(#""required":["ok"]"#))
    }

    /// Routing: only the selected backend, whatever the tier; codex paused → wait (no fallback); DeepSeek
    /// without a key → wait (never codex).
    @Test func routing() throws {
        let db = try AppDatabase.inMemory()
        let ds = QuotaFake(name: "deepseek", reset: Date(), enforces: false, images: false) { _, _ in "" }
        let runner = LLMRunner(db: db, backend: FakeBackend { _ in "" }, secondary: ds, archiveRoot: nil)
        func name(_ tier: LLMTier) -> String {
            switch runner.route(tier: tier) { case .run(let b, _): b.name; case .wait(let b, _): "wait:\(b)" }
        }
        #expect(name(.fast) == "fake" && name(.deep) == "fake" && runner.supportsImages(for: .fast))
        try runner.gate.pause("fake", until: Date().addingTimeInterval(60))
        #expect(name(.fast) == "wait:fake" && name(.deep) == "wait:fake")
        try runner.gate.setChoice(.deepseek)
        #expect(name(.fast) == "deepseek" && name(.deep) == "deepseek" && !runner.supportsImages(for: .fast))
        if case .run(_, let m) = runner.route(tier: .fast) { #expect(m.reasoningEffort == "none" && m.model == "deepseek-flash") }
        if case .run(_, let m) = runner.route(tier: .deep) { #expect(m.reasoningEffort == "high") }
        let nokey = LLMRunner(db: db, backend: FakeBackend { _ in "" }, secondary: DeepSeekBackend(apiKey: { nil }), archiveRoot: nil)
        if case .wait(let b, _) = nokey.route(tier: .fast) { #expect(b == "deepseek") } else { Issue.record("no key must wait") }
    }

    /// A daydream that failed for quota (the old error text) gets one new run when calls can run again; while
    /// codex is paused (no fallback) it doesn't start.
    @Test func daydreamBackfillPicksUpQuotaFailures() async throws {
        let db = try AppDatabase.inMemory()
        let codex = QuotaFake(reset: Date().addingTimeInterval(3600)) { _, _ in "{}" }
        let core = await AppCore(db: db, backend: codex, archiveRoot: nil)
        // Isolate quota recovery from the independent late-evening auto trigger.
        let now = try Date("2026-12-16T09:00:00+08:00", strategy: .iso8601)
        let d0 = TodayReader.dayStart(for: now).addingTimeInterval(-86_400)
        try await db.writer.write { db in
            try SegmentDraft(start: d0.addingTimeInterval(36_000), end: d0.addingTimeInterval(39_600), bundleID: "a", appName: "A", windowTitle: "w",
                             url: nil, tabTitle: nil, event: "app_switch", idleSeconds: nil, extra: [:]).insert(db)
            try db.execute(sql: """
                INSERT INTO daydream_runs (id, day, trigger, scope_start, scope_end, started_at, finished_at, status, current_step, error)
                VALUES ('old', ?, 'auto', ?, ?, ?, ?, 'failed', 'attribution#0', ?)
                """, arguments: [DayKey.string(for: d0), d0.unix, d0.unix + 86_400, d0.unix + 82_000, d0.unix + 82_100,
                                 "attribution#0: codex exited 1: " + Self.realStderr])
        }
        #expect(try await db.writer.read { try LLMRecovery.daydreamBackfill($0, now: now) } == d0)
        try core.gate.pause("codex-cli", until: now.addingTimeInterval(3600))
        #expect(await core.scheduler.tick(now: now).contains(TriggerID.daydreamBackfill) == false)
        try core.gate.clearPause("codex-cli")
        #expect(await core.scheduler.tick(now: now).contains(TriggerID.daydreamBackfill))
        let runs = try await db.writer.read { try String.fetchAll($0, sql: "SELECT status FROM daydream_runs WHERE day = ? ORDER BY started_at", arguments: [DayKey.string(for: d0)]) }
        #expect(runs == ["failed", "running"])
        #expect(try await db.writer.read { try LLMRecovery.daydreamBackfill($0, now: now) } == nil, "one new run only")
    }

    /// Batches whose attribution failed are queued again once, however often backfill runs.
    @Test func backfillQueuesUnattributedBatchesOnce() async throws {
        let db = try AppDatabase.inMemory()
        let core = await AppCore(db: db, backend: FakeBackend { _ in "{}" }, archiveRoot: nil)
        let t0 = Date().addingTimeInterval(-3600)
        try await core.record([SegmentDraft(start: t0, end: t0.addingTimeInterval(600), bundleID: "a", appName: "A", windowTitle: "w",
                                            url: nil, tabTitle: nil, event: "app_switch", idleSeconds: nil, extra: [:])])
        let b = try #require(try await db.writer.write { try SubtitleBatcher.cut($0, until: t0.addingTimeInterval(700)) })
        try await db.writer.write { try $0.execute(sql: "INSERT INTO jobs (kind, priority, payload, status, not_before, created_at) VALUES (?, 20, ?, 'failed', 0, 0)",
                                                    arguments: [SubtitleAttributionJob.kind, try JSON.string(["batchID": b.id])]) }
        try await LLMRecovery.backfill(db: db, queue: core.queue)
        try await LLMRecovery.backfill(db: db, queue: core.queue)
        let n = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM jobs WHERE kind = ? AND status = 'queued'", arguments: [SubtitleAttributionJob.kind]) }
        #expect(n == 1)
    }
}
