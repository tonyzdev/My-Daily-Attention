import Foundation
import GRDB
import Testing
@testable import MDACore

/// Prompts state principles only: no persona ("研究者"), no examples that mirror the user's own lines or life,
/// no clock defaults that assume a daytime schedule. Positioning is "自我监测 + 反馈 + 计划", never "训练注意力".
@Suite struct PromptHygieneTests {
    /// Built from scalars so this file itself never contains the word it guards against.
    static let forbiddenEverywhere = String(String.UnicodeScalarView([0x9996, 0x677F].compactMap(Unicode.Scalar.init)))

    /// Words / examples that must not appear in any rendered prompt or output schema.
    static let banned: [String] = [
        "研究者", forbiddenEverywhere, "训练注意力",
        // examples removed in P0 (they mirrored the user's own lines and habits)
        "回完邮件", "编程提示词示例", "比赛结束", "论文投出去", "投稿系统", "比赛页", "论文块",
        "增长组", "订餐", "投放后台", "微信", "订机票", "回个邮件", "别排工作", "不排工作",
    ]

    /// Every prompt rendered with inputs that carry no clock times, so any "HH:MM" left in the text came from the template.
    static func rendered() -> [(name: String, text: String)] {
        let now = "<现在>"
        let tidy = QuickTidy.Input(now: now, items: [.init(entryId: "e1", kind: "text", text: "x", url: nil, imageIndex: nil)],
                                   spheres: [.init(id: "s1", name: "线A", status: "active")], profile: ["p"], imagePaths: [],
                                   recentTime: ["r"], recentSaid: ["s"])
        var tidyLocal = tidy; tidyLocal.localInputs = true
        let sub = SubtitleAttribution.Input(batchID: "b", subtitles: "{}", lineCount: 3, spheres: [.init(id: "s1", name: "线A", status: "active")],
                                            previous: nil, hints: [], profile: [])
        let recon = Reconciliation(day: "D", rows: [], at_computer_min: 0, longest_min: 0, switches: 0, unattributed_min: 0, away_min: 0,
                                   first_activity: nil, last_activity: nil, gaps: [], hourly: [], streaks: [], timeline: [],
                                   segments: 0, shots_total: 0, shots_kept: 0)
        let review = DaydreamReview.Input(day: "D", spheres: [], reconciliation: recon, keyframes: [], pasted: [], facts: [],
                                          history: [], answers: [], shots: [], imagePaths: [])
        let plan = DaydreamPlan.Input(today: "D", tomorrow: "D+1", spheres: [], reconciliation: [], hourly: [], notes: "", patterns: [],
                                      facts: [], fixedBlocks: [], deadlines: [], problems: ["p"], previousAttempt: [])
        let key = KeyframeDescribe.Input(frames: [], spheres: [], imagePaths: [])
        let claim = LineClaim.Input(lineName: "线A", context: [], otherLines: [], subtitles: "{}", currentlyIn: [], lineCount: 1)
        return [
            ("QuickTidy", QuickTidy().prompt(for: tidy)), ("QuickTidy.local", QuickTidy().prompt(for: tidyLocal)),
            ("QuickTidy.schema", QuickTidy.outputSchema),
            ("SubtitleAttribution", SubtitleAttribution().prompt(for: sub)), ("SubtitleAttribution.schema", SubtitleAttribution.outputSchema),
            ("DaydreamAttribution", DaydreamAttribution(part: 1, parts: 2).prompt(for: sub)),
            ("DaydreamReview", DaydreamReview().prompt(for: review)), ("DaydreamReview.schema", DaydreamReview.outputSchema),
            ("DaydreamPlan", DaydreamPlan().prompt(for: plan)), ("DaydreamPlan.schema", DaydreamPlan.outputSchema),
            ("KeyframeDescribe", KeyframeDescribe().prompt(for: key)), ("KeyframeDescribe.schema", KeyframeDescribe.outputSchema),
            ("LineClaim", LineClaim().prompt(for: claim)), ("LineClaim.schema", LineClaim.outputSchema),
        ]
    }

    @Test func promptsHaveNoPersonaOrPersonalExamples() {
        for (name, text) in Self.rendered() {
            for word in Self.banned {
                #expect(!text.contains(word), "\(name) contains 「\(word)」")
            }
        }
    }

    /// "取 15:00" / "例如前一晚 20:00" style defaults assume a daytime schedule; times must come from the user and their state.
    @Test func promptsHaveNoClockDefaults() throws {
        let clock = try Regex(#"\d{1,2}:\d{2}"#)
        for (name, text) in Self.rendered() {
            // DaydreamPlan's window and "24:00" end mirror PlanCheck's rules (P5 replaces them); nothing else may name a clock time.
            var body = text
            if name == "DaydreamPlan" { body = body.replacingOccurrences(of: "06:00–24:00", with: "") }
            if name == "DaydreamPlan.schema" { body = body.replacingOccurrences(of: "可以是 24:00", with: "") }
            let hits = body.matches(of: clock).map { String(body[$0.range]) }
            #expect(hits.isEmpty, "\(name) names clock times \(hits)")
        }
    }

    @Test func promptVersionsBumped() {
        #expect(QuickTidy.promptVersion != "quick_tidy.v5")
        #expect(SubtitleAttribution.promptVersion != "subtitle_attribution.v7")
        #expect(DaydreamAttribution.promptVersion.contains(SubtitleAttribution.promptVersion))
        #expect(DaydreamAttribution.promptVersion != "daydream_attribution.v1(subtitle_attribution.v7)")
        #expect(DaydreamReview.promptVersion != "daydream_review.v2")
        #expect(DaydreamPlan.promptVersion != "daydream_plan.v3")
        #expect(KeyframeDescribe.promptVersion != "keyframe_describe.v1")
        #expect(LineClaim.promptVersion != "line_claim.v1")
    }

    /// The word must not appear anywhere in the repo: sources, app, demo seeds, docs, design.
    @Test func repoHasNoForbiddenWord() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()   // Tests/MDACoreTests
            .deletingLastPathComponent().deletingLastPathComponent()            // Packages/MDACore
            .deletingLastPathComponent().deletingLastPathComponent()            // repo root
        let skipDirs: Set<String> = [".git", ".build", "build", "DerivedData", "node_modules", ".claude", ".swiftpm"]
        let textExt: Set<String> = ["swift", "md", "html", "json", "yml", "yaml", "txt", "sql", "plist", "js", "css", "py", "sh", "kt", "xml"]
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { Issue.record("no repo root"); return }
        var scanned = 0
        var hits: [String] = []
        for case let url as URL in walker {
            if skipDirs.contains(url.lastPathComponent) { walker.skipDescendants(); continue }
            guard textExt.contains(url.pathExtension.lowercased()), let s = try? String(contentsOf: url, encoding: .utf8) else { continue }
            scanned += 1
            if s.contains(Self.forbiddenEverywhere) { hits.append(url.path.replacingOccurrences(of: root.path + "/", with: "")) }
        }
        #expect(scanned > 50, "scanned only \(scanned) files under \(root.path)")
        #expect(hits.isEmpty, "found in \(hits)")
    }

    /// Demo data is generated at runtime; check what it actually writes too.
    @Test func demoDataHasNoForbiddenWord() throws {
        let now = bj("2026-12-09 15:50")
        let seeds: [(String, (AppDatabase) throws -> Void)] = [
            ("DemoSeed", { try DemoSeed.seed($0, now: now) }),
            ("DemoFragmentedDay", { try DemoFragmentedDay.seed($0, now: now) }),
            ("DemoClaim", { try DemoClaim.seed($0, now: now, claim: false) }),
            ("DemoClaim.claimed", { try DemoClaim.seed($0, now: now, claim: true) }),
        ]
        for (name, seed) in seeds {
            let db = try AppDatabase.inMemory()
            try seed(db)
            let dump = try db.writer.read { db -> String in
                let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")
                var out = ""
                for t in tables {
                    for row in try Row.fetchAll(db, sql: "SELECT * FROM \"\(t)\"") {
                        for v in row.databaseValues { if case .string(let s) = v.storage { out += s + "\n" } }
                    }
                }
                return out
            }
            #expect(!dump.isEmpty, "\(name) wrote nothing")
            #expect(!dump.contains(Self.forbiddenEverywhere), "\(name) contains it")
        }
    }
}
