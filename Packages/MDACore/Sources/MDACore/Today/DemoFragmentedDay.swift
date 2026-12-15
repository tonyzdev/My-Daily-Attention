import Foundation
import GRDB

/// A realistic, *fragmented* synthetic day (the default `--demo`): six active lines, constant switching,
/// messages in between, leisure stints, lunch/dinner away, a daydream plan that reality ignores, and a
/// morning report. Entirely made up and deterministic (fixed seed) — no real data.
public enum DemoFragmentedDay {
    struct Rng {
        var s: UInt64
        mutating func next() -> Double {
            s = s &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(s >> 11) / Double(1 << 53)
        }
        mutating func pick<T>(_ a: [T]) -> T { a[min(Int(next() * Double(a.count)), a.count - 1)] }
    }

    typealias Src = (app: String, bundle: String, title: String)
    static let sources: [String: [Src]] = [
        "s1": [("Claude", "com.anthropic.claudefordesktop", "复现 ARC baseline - Claude Code"),
               ("Preview", "com.apple.Preview", "arc-prize-2026-paper.pdf"),
               ("ego lite", "com.citrolabs.ego.lite", "arXiv · Test-time training for ARC"),
               ("Cursor", "com.todesktop.cursor", "arc_solver/eval.py")],
        "s2": [("ego lite", "com.citrolabs.ego.lite", "Kaggle · Leaderboard"),
               ("Jupyter", "org.jupyter", "lgbm_blend.ipynb"),
               ("Claude", "com.anthropic.claudefordesktop", "特征工程思路 - Claude")],
        "s3": [("微信", "com.tencent.xinWeChat", "微信"), ("Mail", "com.apple.mail", "收件箱"),
               ("飞书", "com.electron.lark", "消息"), ("日历", "com.apple.iCal", "日历")],
        "s6": [("ego lite", "com.citrolabs.ego.lite", "研报 · 均线策略"),
               ("Cursor", "com.todesktop.cursor", "backtest/ma_cross.py"),
               ("Numbers", "com.apple.Numbers", "回测结果.numbers")],
        "s7": [("Xcode", "com.apple.dt.Xcode", "MyDailyAttention — DayTimeline.swift"),
               ("Claude", "com.anthropic.claudefordesktop", "实现 My Daily Attention - Claude Code")],
        "s8": [("Blender", "org.blenderfoundation.blender", "living_room.blend"),
               ("ego lite", "com.citrolabs.ego.lite", "小红书 · 北欧风客厅")],
        "fun": [("哔哩哔哩", "tv.danmaku.bili", "番剧"), ("ego lite", "com.citrolabs.ego.lite", "YouTube"),
                ("ego lite", "com.citrolabs.ego.lite", "小红书 · 推荐")],
    ]
    static let labels: [String: [String]] = [
        "s1": ["读论文", "改评测脚本", "跑 baseline", "和 Claude 讨论方法"],
        "s2": ["看排行榜", "调 LightGBM", "做特征"], "s3": ["回消息", "看邮件", "排日程"],
        "s6": ["写回测", "看行情笔记", "整理回测结果"], "s7": ["写时间轴", "调 UI"],
        "s8": ["调灯光", "找参考图"], "fun": ["看 B 站", "刷视频", "刷信息流"],
    ]

    public static func seed(_ db: AppDatabase, now: Date) throws {
        let d0 = TodayReader.dayStart(for: now)
        let nowH = now.timeIntervalSince(d0) / 3600
        func t(_ h: Double) -> Double { d0.unix + h * 3600 }
        let day = DayKey.string(for: now)
        let yesterday = DayKey.string(for: d0.addingTimeInterval(-3600))
        var rng = Rng(s: 20_261_207)

        try db.writer.write { db in
            let defs: [(String, String)] = [("s1", "ARC 论文复现"), ("s2", "Kaggle 竞赛"), ("s3", "杂务 / 消息"),
                                            ("s6", "量化策略研究"), ("s7", "App 开发"), ("s8", "房间渲染")]
            var ids: [String: String] = [:]
            for (i, (tok, name)) in defs.enumerated() {
                let s = Sphere(name: name, status: .active, slot: i, color: tok)
                try s.insert(db); ids[tok] = s.id
            }
            ids["fun"] = Leisure.id
            var shelved = Sphere(name: "读书笔记", status: .shelved); shelved.shelvedUnseen = 3
            try shelved.insert(db)
            // Two finished lines (history; reopenable from the "已完成" row).
            for (name, daysAgo) in [("毕业论文答辩", 3.0), ("签证材料", 12.0)] {
                var done = Sphere(name: name, status: .archived)
                done.completedAt = d0.unix - daysAgo * 86_400
                try done.insert(db)
            }
            let proposed = Sphere(name: "播客剪辑", status: .proposed)
            try proposed.insert(db)

            for (tok, text) in [("s1", "复现 Table 2 的 baseline"), ("s2", "提交一版 LightGBM 融合"), ("s7", "调时间轴滑动阈值")] {
                try db.execute(sql: "INSERT INTO next_steps (id, sphere_id, text, created_at) VALUES (?,?,?,?)",
                               arguments: [IDs.new(), ids[tok], text, d0.unix])
            }

            // Last night's daydream plan for today.
            let plan = Derivation(kind: "plan", producer: .daydream, promptVersion: "demo", scopeStart: d0.unix, scopeEnd: d0.unix + 86_400,
                                  createdAt: d0.addingTimeInterval(1.2 * 3600))
            try plan.insert(db)
            let earlyStep = IDs.new()   // done at 15:24, before its 16:00 block
            let blocks: [(Double, Double, String, String, Bool)] = [
                (9, 10.5, "s1", "复现 baseline", true), (10.5, 11, "s3", "集中回消息", false), (11, 12, "s2", "特征工程", false),
                (14, 15.5, "s1", "写方法对比", true), (15.5, 16, "s3", "消息", false), (16, 17.5, "s6", "整理回测样本", false),
                (20, 21, "s7", "时间轴", false),
            ]
            var blockIDs: [String: String] = [:]
            for (a, b, k, title, focus) in blocks {
                let id = IDs.new(); blockIDs[title] = id
                try db.execute(sql: """
                    INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, sphere_id, source, title, is_focus, next_step_id)
                    VALUES (?,?,?,?,?,?,'daydream',?,?,?)
                    """, arguments: [id, plan.id, day, t(a), t(b), ids[k], title, focus, title == "整理回测样本" ? earlyStep : nil])
            }
            try PlanAcks.ackPlan(db, derivationID: plan.id, at: d0)   // the user saw and accepted this plan


            // Times on the timeline: a clock reminder (20:00), one that waits for the 20:00 block to end (estimated), and a
            // to-do without a line that the secretary suggested a slot for (建议).
            try db.execute(sql: "INSERT INTO reminders (id, entry_id, kind, text, due_at, created_at, trigger) VALUES (?, NULL, 'remind', '看资料', ?, ?, 'at')",
                           arguments: [IDs.new(), t(20), t(8.7)])
            try db.execute(sql: """
                INSERT INTO reminders (id, entry_id, kind, text, due_at, created_at, trigger, block_id) VALUES (?, NULL, 'remind', '起来走走', ?, ?, 'after_block', ?)
                """, arguments: [IDs.new(), t(21), t(8.7), blockIDs["时间轴"]])
            let todo = IDs.new()
            try db.execute(sql: "INSERT INTO next_steps (id, sphere_id, text, created_at, estimate_min) VALUES (?, NULL, '买回家的火车票', ?, 30)",
                           arguments: [todo, t(8.7)])
            let suggest = Derivation(kind: "plan", producer: .aiQuick, promptVersion: "demo", scopeStart: t(18.5), scopeEnd: t(19), createdAt: Date(timeIntervalSince1970: t(8.7)),
                                     note: "suggest:\(todo)")
            try suggest.insert(db)
            try db.execute(sql: """
                INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, sphere_id, source, title, is_focus, next_step_id, suggested, reason)
                VALUES (?,?,?,?,?,NULL,'ai_quick','买回家的火车票',0,?,1,'晚饭前的空档，30 分钟够')
                """, arguments: [IDs.new(), suggest.id, day, t(18.5), t(19), todo])

            // What actually happened: phases with weighted lines, short runs, message glances, idle blips.
            let phases: [(Double, Double, [(String, Double)])] = [
                // The previous waking period runs past midnight (yesterday 14:00 → today 01:30), then sleep until 08:36.
                (-10, -6, [("s2", 0.4), ("s1", 0.3), ("s3", 0.3)]),
                (-6, -5.2, [("away", 1)]),
                (-5.2, 1.5, [("s7", 0.4), ("s1", 0.3), ("fun", 0.15), ("s3", 0.15)]),
                (8.6, 9.4, [("s3", 0.5), ("fun", 0.3), ("s1", 0.2)]),
                (9.4, 12.3, [("s1", 0.42), ("s2", 0.2), ("s3", 0.2), ("s7", 0.18)]),
                (12.3, 13.3, [("away", 1)]),
                (13.3, 13.6, [("fun", 1)]),
                (13.6, 16.2, [("s2", 0.35), ("s1", 0.22), ("s3", 0.23), ("s6", 0.2)]),
                (16.2, 17.8, [("s6", 0.4), ("s3", 0.25), ("fun", 0.15), ("s8", 0.2)]),
                (17.8, 18.5, [("s8", 0.5), ("s3", 0.3), ("fun", 0.2)]),
                (18.5, 19.3, [("away", 1)]),
                (19.3, 24, [("s7", 0.45), ("fun", 0.25), ("s3", 0.15), ("s8", 0.15)]),
            ]
            var runs: [(Double, Double, String)] = []
            for (a, b0, weights) in phases {
                let b = min(b0, nowH)
                var h = a
                while h < b {
                    var tok: String
                    var r = rng.next(), acc = 0.0
                    tok = weights.last!.0
                    for (k, w) in weights { acc += w; if r < acc { tok = k; break } }
                    var mins: Double
                    if tok == "away" { mins = (b - h) * 60 }
                    else if tok == "s3" { mins = 1 + rng.next() * 5 }
                    else {
                        r = rng.next()
                        mins = r < 0.6 ? 2 + rng.next() * 7 : r < 0.9 ? 8 + rng.next() * 10 : 15 + rng.next() * 14
                    }
                    if tok != "away", rng.next() < 0.06 { tok = "idle"; mins = 3 + rng.next() * 5 }
                    let e = min(b, h + mins / 60)
                    if e - h > 0.4 / 60 { runs.append((h, e, tok)) }
                    h = e
                }
            }

            let attr = Derivation(kind: "attribution", producer: .aiQuick, promptVersion: "demo", scopeStart: t(runs.first!.0), scopeEnd: t(runs.last!.1))
            try attr.insert(db)
            var prev: String?
            for (a, b, tok) in runs {
                let away = tok == "away" || tok == "idle"
                let src = away ? nil : rng.pick(sources[tok]!)
                let seg = SegmentDraft(start: Date(timeIntervalSince1970: t(a)), end: Date(timeIntervalSince1970: t(b)),
                                       bundleID: src?.bundle, appName: src?.app, windowTitle: src?.title, url: nil, tabTitle: nil,
                                       event: away ? (tok == "away" ? "locked" : "idle") : "app_switch",
                                       idleSeconds: nil, extra: away || rng.next() < 0.5 ? [:] : ["keys": "\(Int(20 + rng.next() * 300))"])
                try seg.insert(db)
                let sid = away ? nil : ids[tok]
                let isSwitch = TodayReader.isWork(sid) && prev != nil && sid != prev && (b - a) * 60 >= 1
                try db.execute(sql: """
                    INSERT INTO attributed_runs (id, derivation_id, start_at, end_at, sphere_id, is_switch, label, segment_ids)
                    VALUES (?,?,?,?,?,?,?,?)
                    """, arguments: [IDs.new(), attr.id, t(a), t(b), sid, isSwitch, away ? "away" : rng.pick(labels[tok]!),
                                     try JSON.string([seg.id])])
                if TodayReader.isWork(sid) { prev = sid }
            }

            // Pasted material: tidied with intents (one note without a line waits in the inbox), one untidied.
            let tidy = Derivation(kind: "entry_tidy", producer: .aiQuick, promptVersion: "demo")
            try tidy.insert(db)
            let pasted: [(Double, Entry.Kind, String?, String?, String?, String, String, [String], [String], String?)] = [
                (10.2, .link, nil, "https://arxiv.org/abs/2612.01234", "s1", "paper", "Test-time training 在 ARC 上的消融", ["论文"], ["note"], nil),
                (13.4, .text, "编程提示词示例", nil, nil, "other", "编程提示词示例", [], ["note"], nil),
                (15.1, .text, "放量突破后的样本单独回测", nil, "s6", "idea", "放量突破样本单独回测", ["想法"], ["draft"], nil),
                (15.5, .text, "今天 Kaggle 花了多少时间", nil, nil, "other", "今天 Kaggle 用时", [], ["question"],
                 "今天到现在 Kaggle 竞赛记录了 1.2 小时，最长一段 18 分钟。"),
                (15.6, .text, "17:30 提醒我给房东打电话", nil, nil, "task", "给房东打电话", [], ["todo", "remind"], nil),
                (19.6, .link, nil, "https://www.xiaohongshu.com/explore/demo", "s8", "reference", "北欧风客厅布光参考", ["参考", "未读到内容"], ["note"], nil),
            ]
            for (h, kind, text, url, tok, type, title, tags, intents, answer) in pasted where h < nowH {
                let e = Entry(createdAt: Date(timeIntervalSince1970: t(h)), kind: kind, text: text, url: url, source: "demo")
                try e.insert(db)
                try db.execute(sql: """
                    INSERT INTO entry_tidies (id, derivation_id, entry_id, sphere_id, material_type, title, summary, tags, intents, answer)
                    VALUES (?,?,?,?,?,?,?,?,?,?)
                    """, arguments: [IDs.new(), tidy.id, e.id, tok.flatMap { ids[$0] }, type, title, title, try JSON.string(tags), try JSON.string(intents), answer])
                if tok != nil || intents == ["question"] {
                    try db.execute(sql: "INSERT INTO entry_filings (entry_id, filed_at) VALUES (?, ?)", arguments: [e.id, t(h)])
                }
                if intents.contains("remind") {
                    try db.execute(sql: "INSERT INTO reminders (id, entry_id, kind, text, due_at, created_at) VALUES (?, ?, 'remind', ?, ?, ?)",
                                   arguments: [IDs.new(), e.id, title, t(17.5), t(h)])
                }
            }
            try Inbox.entry(forText: "播客第 3 期的剪辑时间线草稿", source: "demo", now: now.addingTimeInterval(-8))!.insert(db)

            // Completions: one ticked by clicking ○, one ticked because the user typed that it was done.
            func doneStep(_ tok: String, _ text: String, created: Double, done: Double, entry: String?, id: String = IDs.new()) throws {
                guard done < nowH else { return }
                try db.execute(sql: "INSERT INTO next_steps (id, sphere_id, text, created_at, done_at, done_entry_id) VALUES (?,?,?,?,?,?)",
                               arguments: [id, ids[tok], text, t(created), t(done), entry])
            }
            try doneStep("s6", "整理回测样本", created: 9, done: 15.4, entry: nil, id: earlyStep)
            if 11.3 < nowH {
                let said = Entry(createdAt: Date(timeIntervalSince1970: t(11.3)), kind: .text, text: "导师的邮件回了", source: "demo")
                try said.insert(db)
                try db.execute(sql: """
                    INSERT INTO entry_tidies (id, derivation_id, entry_id, sphere_id, material_type, title, summary, tags)
                    VALUES (?,?,?,?,'task','导师邮件已回复','导师邮件已回复','[]')
                    """, arguments: [IDs.new(), tidy.id, said.id, ids["s3"]])
                try db.execute(sql: "INSERT INTO entry_filings (entry_id, filed_at) VALUES (?, ?)", arguments: [said.id, t(11.3)])
                try doneStep("s3", "回复导师邮件", created: 8.7, done: 11.3, entry: said.id)
            }
            // Last night's review thinks the Kaggle competition may be over: a question, nothing archived.
            try SphereStore.addCheck(db, sphere: ids["s2"]!, kind: "maybe_done", evidence: "排行榜页显示「Competition ended」，之后没有新提交（R54）",
                                     source: "daydream:demo", now: d0)

            // Last night's morning report.
            let rows: [MorningReport.Row] = [
                .init(name: "ARC 论文复现", status: "active", colorToken: "s1", planned_min: 180, actual_min: 104, longest_min: 21, switch_aways: 14),
                .init(name: "杂务 / 消息", status: "active", colorToken: "s3", planned_min: 60, actual_min: 97, longest_min: 6, switch_aways: 31),
                .init(name: "Kaggle 竞赛", status: "active", colorToken: "s2", planned_min: 60, actual_min: 71, longest_min: 18, switch_aways: 9),
                .init(name: "App 开发", status: "active", colorToken: "s7", planned_min: 60, actual_min: 66, longest_min: 27, switch_aways: 6),
                .init(name: "量化策略研究", status: "active", colorToken: "s6", planned_min: 90, actual_min: 43, longest_min: 12, switch_aways: 7),
                .init(name: Leisure.name, status: "leisure", colorToken: Leisure.colorToken, planned_min: 0, actual_min: 52, longest_min: 0, switch_aways: 0),
                .init(name: "房间渲染", status: "active", colorToken: "s8", planned_min: 0, actual_min: 31, longest_min: 9, switch_aways: 4),
            ]
            let report = MorningReport(
                runID: "demo", day: yesterday, tomorrow: day, trigger: "auto", generatedAt: d0.unix + 1.2 * 3600,
                rows: rows, atComputerMin: 486, longestMin: 27, switches: 71, unattributedMin: 22,
                mismatch: "计划把 3 小时给 ARC 论文复现，实际 104 分钟，而且被切成 14 段；杂务 / 消息计划 1 小时，实际 97 分钟，平均每段不到 3 分钟。",
                patterns: [
                    .init(statement: "跑 baseline 等结果时转去看消息，回来后要 4–6 分钟才回到原来的文件。", occurrences: 4, evidence: ["R12", "R31", "S2"]),
                    .init(statement: "晚上 20 点后在 App 开发上的连续段明显更长（最长 27 分钟）。", occurrences: 3, evidence: ["R88", "R95"]),
                ],
                adjustments: ["09:00–10:30 复现块期间把消息静音，10:30 集中回", "跑实验前先写下\"回来要看的三件事\"", "App 开发挪到晚上 20:00 的长块"],
                plan: blocks.map { b in
                    MorningReport.PlanBlock(start: String(format: "%02d:%02d", Int(b.0), Int((b.0 - Double(Int(b.0))) * 60)),
                                            end: String(format: "%02d:%02d", Int(b.1), Int((b.1 - Double(Int(b.1))) * 60)),
                                            sphere: defs.first { $0.0 == b.2 }!.1, title: b.3, is_focus: b.4)
                },
                suggestions: ["「读书笔记」搁置中，但昨天有 18 分钟在看相关书摘，可以考虑换上来", "试试把 Kaggle 的长实验放在午饭前启动"],
                question: "18:30–19:20 没有记录，是在吃饭，还是在纸上画渲染草图？",
                trace: [
                    "activity_log \(yesterday.suffix(5).replacingOccurrences(of: "-", with: "/"))：1,284 个窗口片段，962 张截图（771 张保留原图）→ 本地 OCR",
                    "归线（日梦整天重算，3 段）：ARC 21%、杂务 20%、Kaggle 15%、App 14%、休息/娱乐 11%、量化 9%、渲染 6%、未归属 4%",
                    "偏好档案：「晚上 20 点后专注更好」置信度 0.58 → 0.66",
                    "偏好档案：新增「等实验结果时转去消息」(4 条证据, 置信度 0.52)",
                    "复盘看了 6 张代表性截图（长边 ≤1280）",
                    "生成明日计划 v1 → 自检：16:00–17:30「回测」和 15:30–16:30「消息」重叠 → v2 自检通过",
                    "调用 codex 6 次（gpt-6.2-astra/high），合计 4 分 12 秒；输入输出完整存档",
                ],
                calls: [
                    .init(id: "demo-a1", task: "DaydreamAttribution", model: "gpt-6.2-astra/high", seconds: 71, status: "ok"),
                    .init(id: "demo-a2", task: "DaydreamAttribution", model: "gpt-6.2-astra/high", seconds: 66, status: "ok"),
                    .init(id: "demo-a3", task: "DaydreamAttribution", model: "gpt-6.2-astra/high", seconds: 48, status: "ok"),
                    .init(id: "demo-rv", task: "DaydreamReview", model: "gpt-6.2-astra/high", seconds: 39, status: "ok"),
                    .init(id: "demo-p1", task: "DaydreamPlan", model: "gpt-6.2-astra/high", seconds: 15, status: "ok"),
                    .init(id: "demo-p2", task: "DaydreamPlan", model: "gpt-6.2-astra/high", seconds: 13, status: "ok"),
                ],
                wallSeconds: 263, archiveDir: nil,
                lineChecks: ["「Kaggle 竞赛」看起来已经完成了？（排行榜页显示「Competition ended」，之后没有新提交（R54））"])
            try db.execute(sql: "INSERT INTO daydream_reports (id, day, created_at, report_json, shown_at) VALUES (?,?,?,?,?)",
                           arguments: [IDs.new(), yesterday, d0.unix + 1.2 * 3600, try JSON.string(report), d0.unix + 8 * 3600])
        }
    }
}

extension DemoFragmentedDay {
    /// A small in-memory example with a continuous project spanning three original runs.
    public static func seedHierarchy(_ store: AppDatabase, now: Date) throws {
        let names = ["量化策略研究", "App 开发", "新 app demo 探索", "宠物互动 Demo 开发", "杂务"]
        try store.writer.write { db in
            for (i, name) in names.enumerated() {
                try Sphere(id: "demo-\(i)", name: name, status: .active, slot: i,
                           color: ["s6", "s7", "s8", "s1", "s3"][i]).insert(db)
            }
            let start = now.unix - 240 * 60
            let attr = Derivation(kind: "attribution", producer: .aiQuick, promptVersion: "demo",
                                  scopeStart: start, scopeEnd: now.unix)
            try attr.insert(db)
            var t = start
            for (i, minutes) in [(0, 42), (1, 62), (4, 30), (2, 30), (3, 36), (2, 40)] {
                let end = t + Double(minutes * 60)
                try db.execute(sql: """
                    INSERT INTO attributed_runs (id, derivation_id, start_at, end_at, sphere_id, is_switch, label, segment_ids)
                    VALUES (?,?,?,?,?,?,?,'[]')
                    """, arguments: [IDs.new(), attr.id, t, end, "demo-\(i)", t != start, names[i]])
                t = end
            }
        }
        try SphereStore(store).setParent("demo-3", parentID: "demo-2", now: now)
    }
}

extension DemoFragmentedDay {
  public static func delegationSample(now: Date) -> SkydiveFrame {
    let entries: [(String, String?, Delegation.Phase)] = [
      ("核对接口变更", "demo-1", .success),
      ("测试互动效果", "demo-3", .active),
      ("配置模型工具", nil, .queued)
    ]
    let tasks = entries.enumerated().map { i, entry in
      Delegation(id: "demo-run-\(i)", number: Int64(i), title: entry.0,
                 created: now.timeIntervalSince1970 - 4500, changed: now.timeIntervalSince1970 - 8,
                 phase: entry.2, line: entry.1)
    }
    let events = stride(from: 0, through: 480, by: 10).map {
      SkydiveFrame.Event(at: now.unix - 4200 + Double($0), task: tasks[1].id)
    }
    return SkydiveFrame(source:"offline", tasks:tasks, events:events)
  }
  public static func seedDelegations(_ store: AppDatabase, sample: SkydiveFrame, time:Date) throws {
    try store.writer.write { db in
      try SegmentDraft(start: time.addingTimeInterval(-14400),end: time,
        bundleID: "demo",appName:"示例",windowTitle:nil,url:nil,tabTitle:nil,event:"start",idleSeconds:nil,extra:[:]).insert(db)
      try ProjectMemory.add(db, sphere: "demo-0", kind: .progress, text: "上次核对了样本外收益", now: time.addingTimeInterval(-86400))
      try SkydiveStore.ingest(db,sample)
      for item in sample.tasks {
        if let line=item.line {try SkydiveStore.assign(db,id:item.id,line:line)}
      }
    }
  }
}
