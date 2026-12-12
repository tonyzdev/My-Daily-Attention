import Foundation
import GRDB
import Testing
@testable import MDACore

/// A made-up Lark-style morning: one group chat (增长组) where 投放复盘 is discussed in between lunch orders and
/// team-building polls, a family chat, a Kaggle stretch, a doc, a leisure video about 投放. Then the user writes
/// "我要做 Lark 投放复盘…" and confirms the line at 14:00.
enum ClaimFixture {
    /// One window stretch; each screenshot (hour, text, truth) closes a piece. truth nil = debatable (not scored).
    struct Seg { var a: Double; var b: Double; var app: String; var bundle: String; var title: String; var url: String?; var filed: String?; var shots: [(Double, String, Bool?)] }
    static let lark = "com.electron.lark"
    nonisolated(unsafe) static var segs: [Seg] = easy
    /// Same morning, but the unrelated talk reuses the line's words (another 复盘, a different 投放 project).
    static let hard: [Seg] = [
        .init(a: 10.00, b: 10.83, app: "飞书", bundle: lark, title: "会话：增长组", url: nil, filed: "chores", shots: [
            (10.25, "王磊：上周信息流投放 ROI 掉到 1.3 了\n李想：渠道 A 的 CPA 涨了 40%", true),
            (10.40, "赵晴：上周团建也复盘一下吧\n李想：烧烤太远了下次近点\n赵晴：报销单周五前交", false),
            (10.52, "陈默：新品发布会的投放物料谁在跟？\n陈默：海报明天要定稿\n赵晴：我来对一下排期", false),
            (10.82, "王磊：渠道 A 先停投，素材 B 加预算，这周复盘里写清楚\n李想：好", true)]),
        .init(a: 10.83, b: 11.08, app: "ego lite", bundle: "com.citrolabs.ego.lite", title: "投放后台 · 数据报表",
              url: "https://ad.example.com/report", filed: nil, shots: [(11.05, "数据报表 近 7 天\n渠道 A 消耗 12,400 ROI 1.21\n渠道 B 消耗 8,900 ROI 1.86", true)]),
        .init(a: 11.08, b: 11.33, app: "飞书", bundle: lark, title: "会话：陈默", url: nil, filed: "chores", shots: [
            (11.30, "陈默：发布会那边的投放预算你帮我看一下\n我：好，下午看", false)]),
        .init(a: 11.33, b: 11.83, app: "Cursor", bundle: "com.todesktop.cursor", title: "lgbm_blend.py", url: nil, filed: "kaggle", shots: []),
        .init(a: 11.83, b: 12.00, app: "飞书", bundle: lark, title: "会话：增长组", url: nil, filed: nil, shots: [
            (11.98, "李想：复盘会改到周四下午\n王磊：OK", true)]),
        .init(a: 12.00, b: 13.00, app: "", bundle: "", title: "", url: nil, filed: "away", shots: []),
        .init(a: 13.00, b: 13.58, app: "飞书", bundle: lark, title: "会话：增长组", url: nil, filed: "chores", shots: [
            (13.30, "陈默：发布会投放的 KOL 名单发群里了\n赵晴：收到", false),
            (13.56, "李想：渠道 C 的数据也加进复盘文档了\n王磊：ROI 低于 1.5 的全部暂停", true)]),
        .init(a: 13.58, b: 14.00, app: "飞书", bundle: lark, title: "云文档 · 2026W49 投放复盘", url: nil, filed: "chores", shots: [
            (13.99, "2026W49 投放复盘\n结论：渠道 A 停投\n待补：素材 B 的点击率", true)]),
    ]
    static let easy: [Seg] = [
        .init(a: 10.00, b: 10.83, app: "飞书", bundle: lark, title: "会话：增长组", url: nil, filed: "chores", shots: [
            (10.40, "王磊：上周信息流投放 ROI 掉到 1.3 了\n李想：渠道 A 的 CPA 涨了 40%\n王磊：素材也该复盘一下", true),
            (10.52, "赵晴：中午吃什么\n李想：楼下新开的面馆\n赵晴：拼单吗 3 人起送", false),
            (10.82, "王磊：结论先定：渠道 A 停投，素材 B 加预算\n李想：周五前出一版复盘文档\n王磊：数据我晚点贴", true)]),
        .init(a: 10.83, b: 11.08, app: "ego lite", bundle: "com.citrolabs.ego.lite", title: "2026W49 投放复盘 - 飞书云文档",
              url: "https://example.feishu.cn/docx/demo", filed: nil, shots: [(11.05, "2026W49 投放复盘\n一、各渠道 ROI\n二、素材表现\n三、下周调整", true)]),
        .init(a: 11.08, b: 11.33, app: "飞书", bundle: lark, title: "会话：家人群", url: nil, filed: "chores", shots: [(11.30, "妈妈：周末回家吗\n爸爸：做了红烧肉", false)]),
        .init(a: 11.33, b: 11.83, app: "Cursor", bundle: "com.todesktop.cursor", title: "lgbm_blend.py", url: nil, filed: "kaggle", shots: []),
        .init(a: 11.83, b: 12.00, app: "Mail", bundle: "com.apple.mail", title: "收件箱", url: nil, filed: "chores",
              shots: [(11.98, "[广告平台] 11 月账单已出\n投放账户余额不足提醒\n[学校] 图书馆闭馆通知", nil)]),
        .init(a: 12.00, b: 13.00, app: "", bundle: "", title: "", url: nil, filed: "away", shots: []),
        .init(a: 13.00, b: 13.58, app: "飞书", bundle: lark, title: "会话：增长组", url: nil, filed: "chores", shots: [
            (13.30, "赵晴：下周团建去哪\n投票：密室 / 烧烤\n李想：烧烤 +1", false),
            (13.56, "李想：投放复盘文档我加了渠道 C 的数据\n王磊：ROI 低于 1.5 的渠道全部暂停\n李想：好，我改结论那段", true)]),
        .init(a: 13.58, b: 13.75, app: "哔哩哔哩", bundle: "tv.danmaku.bili", title: "番剧", url: nil, filed: "fun", shots: []),
        .init(a: 13.75, b: 13.92, app: "ego lite", bundle: "com.citrolabs.ego.lite", title: "YouTube · 信息流投放素材怎么做", url: "https://www.youtube.com/watch?v=demo",
              filed: "fun", shots: [(13.90, "信息流投放素材怎么做\n3 个提升点击率的方法", nil)]),
        .init(a: 13.92, b: 14.00, app: "飞书", bundle: lark, title: "会话：增长组", url: nil, filed: "chores", shots: [(13.99, "王磊：@所有人 下午三点全员会\n会议室 3F", false)]),
    ]
    /// Truth of the piece that starts at hour h.
    static func truth(at h: Double) -> Bool?? {
        for s in segs {
            var start = s.a
            for (t, _, truth) in s.shots { if abs(start - h) < 0.01 { return .some(truth) }; start = t }
            if s.shots.isEmpty, abs(s.a - h) < 0.01 { return .some(nil) }
        }
        return nil
    }

    struct Seeded { var line: String; var chores: String; var kaggle: String; var now: Date; var d0: Date }

    static func seed(_ db: AppDatabase, lineName: String = "投放复盘") throws -> Seeded {
        let d0 = TodayReader.dayStart(for: Date()).addingTimeInterval(-86_400)
        func t(_ h: Double) -> Double { d0.unix + h * 3600 }
        return try db.writer.write { db in
            let chores = Sphere(name: "杂务 / 消息", status: .active, slot: 0, color: "s3"); try chores.insert(db)
            let kaggle = Sphere(name: "Kaggle 竞赛", status: .active, slot: 1, color: "s2"); try kaggle.insert(db)
            let line = Sphere(name: lineName, status: .proposed); try line.insert(db)
            let ids = ["chores": chores.id, "kaggle": kaggle.id, "fun": Leisure.id]
            let attr = Derivation(kind: "attribution", producer: .aiQuick, promptVersion: "test", scopeStart: t(10), scopeEnd: t(14))
            try attr.insert(db)
            for s in segs {
                let isAway = s.filed == "away"
                let seg = SegmentDraft(start: Date(timeIntervalSince1970: t(s.a)), end: Date(timeIntervalSince1970: t(s.b)),
                                       bundleID: isAway ? nil : s.bundle, appName: isAway ? nil : s.app, windowTitle: isAway ? nil : s.title,
                                       url: s.url, tabTitle: nil, event: isAway ? "locked" : "app_switch", idleSeconds: nil, extra: [:])
                try seg.insert(db)
                for (h, o, _) in s.shots {
                    try db.execute(sql: """
                        INSERT INTO screenshots (id, captured_at, path, ocr_text, app_bundle_id, app_name, window_title) VALUES (?,?,?,?,?,?,?)
                        """, arguments: [IDs.new(), t(h), nil, "【正文】\n" + o, s.bundle, s.app, s.title])
                }
                try db.execute(sql: """
                    INSERT INTO attributed_runs (id, derivation_id, start_at, end_at, sphere_id, is_switch, label, segment_ids)
                    VALUES (?,?,?,?,?,?,?,?)
                    """, arguments: [IDs.new(), attr.id, t(s.a), t(s.b), s.filed.flatMap { ids[$0] }, false,
                                     isAway ? "away" : s.app, try JSON.string([seg.id])])
            }
            let e = Entry(createdAt: Date(timeIntervalSince1970: t(14)), kind: .text, text: "我要做 Lark 投放复盘：把增长组这周讨论的结论整理成文档", source: "test")
            try e.insert(db)
            let tidy = Derivation(kind: "entry_tidy", producer: .aiQuick, promptVersion: "test"); try tidy.insert(db)
            try db.execute(sql: "INSERT INTO entry_tidies (id, derivation_id, entry_id, sphere_id, title, tags) VALUES (?,?,?,?,?,'[]')",
                           arguments: [IDs.new(), tidy.id, e.id, line.id, "投放复盘"])
            return Seeded(line: line.id, chores: chores.id, kaggle: kaggle.id, now: Date(timeIntervalSince1970: t(14)), d0: d0)
        }
    }

    static func hour(_ x: Double, _ d0: Date) -> Double { (x - d0.unix) / 3600 }
}

/// Fake model: a stretch belongs when its text says 投放 and not 团建/吃/广告 (stands in for the real judgment).
func claimEcho(_ r: LLMRequest) throws -> String {
    let start = r.prompt.range(of: "\"segments\"")!.lowerBound
    let json = "{" + r.prompt[start...].trimmingCharacters(in: .whitespacesAndNewlines)
    let obj = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
    let segs = obj["segments"] as! [[String: Any]]
    let verdicts = segs.map { s -> [String: Any] in
        let text = String(data: try! JSONSerialization.data(withJSONObject: s), encoding: .utf8)!.replacingOccurrences(of: "\\/", with: "/")
        let yes = text.contains("复盘") || (text.contains("投放") && !text.contains("YouTube") && !text.contains("账单"))
        return ["line": s["line"]!, "belongs": yes, "place": "飞书「增长组」", "reason": yes ? "在讨论投放复盘" : "无关"]
    }
    return String(data: try JSONSerialization.data(withJSONObject: ["verdicts": verdicts]), encoding: .utf8)!
}

@Suite(.serialized) struct ClaimTests {
    @Test func keywordsSplitNames() {
        #expect(Set(LineClaims.keywords("Lark 投放复盘")) == ["投放复盘", "投放", "复盘"])
        #expect(LineClaims.keywords("ARC 论文复现").contains("ARC"))
    }

    @Test func candidatesOnlyFromUnattributedChoresOrNamedLeisure() throws {
        let db = try AppDatabase.inMemory()
        let s = try ClaimFixture.seed(db)
        try SphereStore(db).confirm(s.line, now: s.now)
        let c = try #require(try db.writer.read { try LineClaims.candidates($0, sphereID: s.line, now: s.now) })
        let texts = c.items.map(\.line.text)
        #expect(!texts.contains { $0.contains("lgbm") }, "another real line's time is never a candidate")
        #expect(!texts.contains { $0.contains("番剧") }, "leisure without the line's name is left alone")
        #expect(texts.contains { $0.contains("YouTube") }, "leisure that names the line is a candidate")
        #expect(texts.filter { $0.contains("增长组") }.count == 6, "the long group stretches are split at each screenshot")
        #expect(c.context.first?.contains("投放复盘") == true)
        #expect(c.from == s.now.unix - LineClaims.lookback)
    }

    @Test func claimUndoAndDismiss() async throws {
        let db = try AppDatabase.inMemory()
        let s = try ClaimFixture.seed(db)
        try SphereStore(db).confirm(s.line, now: s.now)
        let runner = LLMRunner(db: db, backend: FakeBackend(claimEcho), archiveRoot: nil)
        let res = try await LineClaimJob.check(db: db, runner: runner, sphereID: s.line, now: s.now)
        #expect(res.contains("4 may belong"))
        #expect(try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM llm_calls WHERE task_name = 'LineClaim'") } == 1)

        var snap = try await db.writer.read { try TodayReader.snapshot($0, now: s.now) }
        let sug = try #require(snap.claims.first)
        #expect(sug.sphereId == s.line)
        // 10:00–10:24, 10:31–10:50, doc 10:50–11:05, 13:18–13:35
        #expect(abs(sug.totalSeconds - (0.40 + 0.31 + 0.25 + 0.28) * 3600) < 2)
        let beforeChores = snap.active.first { $0.id == s.chores }!.actualSeconds
        #expect(snap.active.first { $0.id == s.line }!.actualSeconds == 0)

        let got = try LineClaims.claim(db, sug.id, now: s.now)
        snap = try await db.writer.read { try TodayReader.snapshot($0, now: s.now) }
        let card = snap.active.first { $0.id == s.line }!
        #expect(abs(card.actualSeconds - got) < 1 && abs(card.claimedSeconds - got) < 1)
        #expect(abs(snap.active.first { $0.id == s.chores }!.actualSeconds - (beforeChores - (0.40 + 0.31 + 0.28) * 3600)) < 2)
        #expect(snap.active.first { $0.id == s.kaggle }!.actualSeconds > 0, "Kaggle untouched")
        #expect(card.longestRunSeconds > 0 && snap.claims.isEmpty)
        // The rest of the claim's span keeps its attribution (the lunch chat at 10:25 is still 杂务).
        let lunch = s.d0.unix + 10.46 * 3600
        #expect(snap.runs.first { $0.start <= lunch && lunch < $0.end }?.sphereId == s.chores)

        try LineClaims.undo(db, sug.id, now: s.now)
        snap = try await db.writer.read { try TodayReader.snapshot($0, now: s.now) }
        #expect(snap.active.first { $0.id == s.line }!.actualSeconds == 0)
        #expect(snap.claims.first?.id == sug.id, "undo reopens the suggestion")

        try LineClaims.dismiss(db, sug.id, now: s.now)
        snap = try await db.writer.read { try TodayReader.snapshot($0, now: s.now) }
        #expect(snap.claims.isEmpty)
        // Checking again doesn't ask about the same stretches.
        let again = try #require(try await db.writer.read { try LineClaims.candidates($0, sphereID: s.line, now: s.now) })
        #expect(again.items.isEmpty)
    }

    @Test func userEditsAndConfirmedClaimsWin() async throws {
        let db = try AppDatabase.inMemory()
        let s = try ClaimFixture.seed(db)
        try SphereStore(db).confirm(s.line, now: s.now)
        @Sendable func t(_ h: Double) -> Double { s.d0.unix + h * 3600 }
        // The user filed 13:00–13:35 themselves: not a candidate.
        try await db.writer.write { db in
            let u = Derivation(kind: "attribution", producer: .user, promptVersion: nil, scopeStart: t(13.0), scopeEnd: t(13.58)); try u.insert(db)
            try db.execute(sql: "INSERT INTO attributed_runs (id, derivation_id, start_at, end_at, sphere_id, is_switch, label, segment_ids) VALUES (?,?,?,?,?,0,'用户','[]')",
                           arguments: [IDs.new(), u.id, t(13.0), t(13.58), s.chores])
        }
        let runner = LLMRunner(db: db, backend: FakeBackend(claimEcho), archiveRoot: nil)
        try await LineClaimJob.check(db: db, runner: runner, sphereID: s.line, now: s.now)
        let sug = try #require(try await db.writer.read { try TodayReader.snapshot($0, now: s.now) }.claims.first)
        #expect(!sug.items.contains { $0.start >= t(12.9) })
        try LineClaims.claim(db, sug.id, now: s.now)
        // Even a newer daydream must retain exactly the explicitly claimed interval.
        let before = try await db.writer.read { try TodayReader.snapshot($0, now: s.now) }
        let claimed = try #require(before.active.first { $0.id == s.line }?.actualSeconds)
        #expect(claimed > 0)
        try await db.writer.write { db in
            let d = Derivation(kind: "attribution", producer: .daydream, promptVersion: "t", scopeStart: t(10), scopeEnd: t(12)); try d.insert(db)
            try db.execute(sql: "INSERT INTO attributed_runs (id, derivation_id, start_at, end_at, sphere_id, is_switch, label, segment_ids) VALUES (?,?,?,?,?,0,'日梦','[]')",
                           arguments: [IDs.new(), d.id, t(10), t(12), s.chores])
        }
        let snap = try await db.writer.read { try TodayReader.snapshot($0, now: s.now) }
        #expect(snap.active.first { $0.id == s.line }!.actualSeconds == claimed)
    }

    /// One more stretch on `sphere` (nil = 未归线) by `producer`, with a screenshot at its end.
    static func addStretch(_ db: AppDatabase, _ a: Double, _ b: Double, sphere: String?, text: String?, producer: Derivation.Producer = .aiQuick,
                           note: String? = nil) throws {
        try db.writer.write { db in
            let seg = SegmentDraft(start: Date(timeIntervalSince1970: a), end: Date(timeIntervalSince1970: b), bundleID: ClaimFixture.lark, appName: "飞书",
                                   windowTitle: "会话：增长组", url: nil, tabTitle: nil, event: "app_switch", idleSeconds: nil, extra: [:])
            try seg.insert(db)
            if let text {
                try db.execute(sql: "INSERT INTO screenshots (id, captured_at, path, ocr_text, app_bundle_id, app_name, window_title) VALUES (?,?,?,?,?,?,?)",
                               arguments: [IDs.new(), b - 1, nil, "【正文】\n" + text, ClaimFixture.lark, "飞书", "会话：增长组"])
            }
            let d = Derivation(kind: "attribution", producer: producer, promptVersion: "t", scopeStart: a, scopeEnd: b, note: note); try d.insert(db)
            try db.execute(sql: "INSERT INTO attributed_runs (id, derivation_id, start_at, end_at, sphere_id, is_switch, label, segment_ids) VALUES (?,?,?,?,?,0,'飞书',?)",
                           arguments: [IDs.new(), d.id, a, b, sphere, try JSON.string([seg.id])])
        }
    }
    static func lineSeconds(_ db: AppDatabase, _ id: String, _ now: Date) async throws -> Double {
        try await db.writer.read { try TodayReader.snapshot($0, now: now) }.active.first { $0.id == id }!.actualSeconds
    }

    /// A claim holds when a later quick pass (a 20-minute subtitle batch, a keyframe description) re-files the
    /// same time: the user confirmed it. Only direct user edits override it (`userEditsAndConfirmedClaimsWin`).
    @Test func claimSurvivesLaterQuickPasses() async throws {
        let db = try AppDatabase.inMemory()
        let s = try ClaimFixture.seed(db)
        try SphereStore(db).confirm(s.line, now: s.now)
        @Sendable func t(_ h: Double) -> Double { s.d0.unix + h * 3600 }
        let runner = LLMRunner(db: db, backend: FakeBackend(claimEcho), archiveRoot: nil)
        try await LineClaimJob.check(db: db, runner: runner, sphereID: s.line, now: s.now)
        let sug = try #require(try await db.writer.read { try TodayReader.snapshot($0, now: s.now) }.claims.first)
        let got = try LineClaims.claim(db, sug.id, now: s.now)
        // A batch arriving after the claim files 10:00–10:20 back to 杂务; a keyframe pass does the same for 10:50–11:05.
        try await db.writer.write { db in
            for (a, b, note) in [(t(10.0), t(10.33), nil as String?), (t(10.83), t(11.08), "keyframe:x")] {
                let d = Derivation(kind: "attribution", producer: .aiQuick, promptVersion: "t", scopeStart: a, scopeEnd: b, note: note); try d.insert(db)
                try db.execute(sql: "INSERT INTO attributed_runs (id, derivation_id, start_at, end_at, sphere_id, is_switch, label, segment_ids) VALUES (?,?,?,?,?,0,'批',?)",
                               arguments: [IDs.new(), d.id, a, b, s.chores, "[]"])
            }
        }
        #expect(abs(try await Self.lineSeconds(db, s.line, s.now) - got) < 1)
        // Claimed runs only list segments that really overlap them (not the neighbours that just touch).
        let bad = try await db.writer.read { db in
            try Int.fetchOne(db, sql: """
                SELECT count(*) FROM attributed_runs r JOIN line_claims c ON c.derivation_id = r.derivation_id, json_each(r.segment_ids) j
                JOIN activity_segments g ON g.id = j.value WHERE MIN(g.end_at, r.end_at) - MAX(g.start_at, r.start_at) < 1
                """)
        }
        #expect(bad == 0)
    }

    /// Two claims on one line, then 撤销追溯 on the card: both go.
    @Test func undoOnCardUndoesEveryClaim() async throws {
        let db = try AppDatabase.inMemory()
        let s = try ClaimFixture.seed(db)
        try SphereStore(db).confirm(s.line, now: s.now)
        @Sendable func t(_ h: Double) -> Double { s.d0.unix + h * 3600 }
        let runner = LLMRunner(db: db, backend: FakeBackend(claimEcho), archiveRoot: nil)
        try await LineClaimJob.check(db: db, runner: runner, sphereID: s.line, now: s.now)
        let first = try #require(try await db.writer.read { try TodayReader.snapshot($0, now: s.now) }.claims.first)
        let a = try LineClaims.claim(db, first.id, now: s.now)
        // Twenty more minutes in the group chat, then the line is checked again.
        try Self.addStretch(db, t(14.0), t(14.33), sphere: s.chores, text: "李想：投放复盘的结论段改好了")
        let later = Date(timeIntervalSince1970: t(14.34))
        try await LineClaimJob.check(db: db, runner: runner, sphereID: s.line, now: later)
        let second = try #require(try await db.writer.read { try TodayReader.snapshot($0, now: later) }.claims.first)
        #expect(second.id != first.id)
        let b = try LineClaims.claim(db, second.id, now: later)
        let card = try await db.writer.read { try TodayReader.snapshot($0, now: later) }.active.first { $0.id == s.line }!
        #expect(abs(card.claimedSeconds - (a + b)) < 1)
        let ids = try await db.writer.read { try LineClaims.activeClaims($0, sphereID: s.line) }
        #expect(Set(ids) == [first.id, second.id])
        for id in ids { try LineClaims.undo(db, id, now: later) }
        #expect(try await Self.lineSeconds(db, s.line, later) == 0)
    }

    /// 「共 Xm」 is what 认领 would take now: time that moved to another line since the check isn't counted.
    @Test func suggestionTotalMatchesWhatClaimTakes() async throws {
        let db = try AppDatabase.inMemory()
        let s = try ClaimFixture.seed(db)
        try SphereStore(db).confirm(s.line, now: s.now)
        @Sendable func t(_ h: Double) -> Double { s.d0.unix + h * 3600 }
        let runner = LLMRunner(db: db, backend: FakeBackend(claimEcho), archiveRoot: nil)
        try await LineClaimJob.check(db: db, runner: runner, sphereID: s.line, now: s.now)
        let before = try #require(try await db.writer.read { try TodayReader.snapshot($0, now: s.now) }.claims.first).totalSeconds
        // Daydream re-files 10:00–10:24 to Kaggle after the check.
        try await db.writer.write { db in
            let d = Derivation(kind: "attribution", producer: .daydream, promptVersion: "t", scopeStart: t(10), scopeEnd: t(10.40)); try d.insert(db)
            try db.execute(sql: "INSERT INTO attributed_runs (id, derivation_id, start_at, end_at, sphere_id, is_switch, label, segment_ids) VALUES (?,?,?,?,?,0,'日梦','[]')",
                           arguments: [IDs.new(), d.id, t(10), t(10.40), s.kaggle])
        }
        let sug = try #require(try await db.writer.read { try TodayReader.snapshot($0, now: s.now) }.claims.first)
        #expect(abs(sug.totalSeconds - (before - 0.40 * 3600)) < 2)
        #expect(abs(try LineClaims.claim(db, sug.id, now: s.now) - sug.totalSeconds) < 1)
    }

    /// Just after Beijing midnight the lookback stops at the day's start: yesterday evening isn't today's to claim.
    @Test func lookbackStopsAtBeijingMidnight() async throws {
        let db = try AppDatabase.inMemory()
        try SettingsStore(db).set(DayKeys.boundary, DayBoundaryMode.calendar)
        let s = try ClaimFixture.seed(db)
        try SphereStore(db).confirm(s.line, now: s.now)
        let midnight = s.d0.unix + 86_400
        try Self.addStretch(db, midnight - 600, midnight + 480, sphere: nil, text: "王磊：投放复盘明早再看")
        let now = Date(timeIntervalSince1970: midnight + 600)
        #expect(TodayReader.dayStart(for: now).unix == midnight)
        let c = try #require(try await db.writer.read { try LineClaims.candidates($0, sphereID: s.line, now: now) })
        #expect(c.from == midnight)
        #expect(!c.items.isEmpty && c.items.allSatisfy { $0.line.start >= midnight })
        // Waking days: the evening before midnight is the same day, so the lookback reaches back past midnight.
        try SettingsStore(db).set(DayKeys.boundary, DayBoundaryMode.waking)
        let w = try #require(try await db.writer.read { try LineClaims.candidates($0, sphereID: s.line, now: now) })
        #expect(w.from < midnight)
    }

    /// Toggling a line while its check runs doesn't start a second check (or a second model call).
    @Test func noSecondCheckWhileOneRuns() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("mda-claim-\(UUID())")
        setenv("MDA_SUPPORT_DIR", support.path, 1)
        defer { unsetenv("MDA_SUPPORT_DIR"); try? FileManager.default.removeItem(at: support) }
        let db = try AppDatabase.inMemory()
        let core = await AppCore(db: db, backend: FakeBackend(claimEcho), archiveRoot: nil)
        try await core.checkClaims(for: "L")
        try await core.checkClaims(for: "L")   // queued: absorbed
        try await db.writer.write { try $0.execute(sql: "UPDATE jobs SET status = 'running'") }
        try await core.checkClaims(for: "L")   // running: skipped
        #expect(try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM jobs WHERE kind = ?", arguments: [LineClaimJob.kind]) } == 1)
        try await db.writer.write { try $0.execute(sql: "UPDATE jobs SET status = 'done'") }
        try await core.checkClaims(for: "L")   // finished: a new check is fine
        #expect(try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM jobs WHERE kind = ?", arguments: [LineClaimJob.kind]) } == 2)
    }

    // MARK: Live (MDA_LIVE=1 swift test --filter ClaimTests)

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MDA_LIVE"] == "1"), arguments: ["easy", "hard", "hard"])
    func liveClaimJudgment(_ which: String) async throws {
        ClaimFixture.segs = which == "easy" ? ClaimFixture.easy : ClaimFixture.hard
        defer { ClaimFixture.segs = ClaimFixture.easy }
        print("LIVE fixture \(which)")
        let db = try AppDatabase.inMemory()
        let s = try ClaimFixture.seed(db)
        try SphereStore(db).confirm(s.line, now: s.now)
        let runner = LLMRunner(db: db, backend: CodexCLIBackend(), archiveRoot: nil)
        let r = try await LineClaimJob.check(db: db, runner: runner, sphereID: s.line, now: s.now)
        print("LIVE claim: \(r)")
        let items = try await db.writer.read { db in
            try JSON.decode([ClaimItem].self, try String.fetchOne(db, sql: "SELECT items FROM line_claims ORDER BY created_at DESC LIMIT 1")!)
        }
        var tp = 0, fp = 0, fn = 0, tn = 0
        for it in items {
            let h = ClaimFixture.hour(it.start, s.d0)
            let truth = ClaimFixture.truth(at: h) ?? nil
            print(String(format: "LIVE %05.2f–%05.2f %@ belongs=%@ truth=%@ | %@ | %@", h, ClaimFixture.hour(it.end, s.d0), it.currentlyIn,
                         "\(it.belongs)", truth.map { "\($0)" } ?? "-", it.place, it.reason))
            switch (truth, it.belongs) {
            case (true?, true): tp += 1
            case (true?, false): fn += 1
            case (false?, true): fp += 1
            case (false?, false): tn += 1
            default: break
            }
        }
        print("LIVE score tp=\(tp) fp=\(fp) fn=\(fn) tn=\(tn)")
        #expect(fp == 0)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MDA_LIVE"] == "1"))
    func liveTidyProposesLine() async throws {
        let db = try AppDatabase.inMemory()
        let spheres = [Sphere(name: "杂务 / 消息", status: .active, slot: 0), Sphere(name: "Kaggle 竞赛", status: .active, slot: 1)]
        let texts = ["我要做 Lark 投放复盘，把增长组这周讨论的结论整理出来", "我要回个邮件给房东", "接下来搞一下飞书机器人自动发日报"]
        let entries = texts.map { Entry(kind: .text, text: $0) }
        try await db.writer.write { db in for s in spheres { try s.insert(db) }; for e in entries { try e.insert(db) } }
        let runner = LLMRunner(db: db, backend: CodexCLIBackend(), archiveRoot: nil)
        let input = QuickTidy.Input(now: BeijingTime.iso(Date()),
                                    items: entries.map { .init(entryId: $0.id, kind: "text", text: $0.text, url: nil, imageIndex: nil) },
                                    spheres: spheres.map { .init(id: $0.id, name: $0.name, status: "active") }, profile: [], imagePaths: [])
        let out = try await runner.run(QuickTidy(), input).output
        for (e, i) in zip(entries, out.items) {
            print("LIVE tidy \(e.text!) → intents=\(i.intents ?? []) proposed=\(i.proposed_sphere_name ?? "-") line=\(i.sphere_id ?? "-") next=\(i.next_step ?? "-")")
        }
        #expect(out.items.first { $0.entry_id == entries[0].id }?.proposed_sphere_name != nil)
    }
}
