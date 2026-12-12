import Foundation
import GRDB

/// Fake data (the example day from design/merged.html), written through the normal tables so the
/// widget exercises the real read path. Only ever used with an in-memory database (`--demo`).
public enum DemoSeed {
    public static func seed(_ db: AppDatabase, now: Date) throws {
        let d0 = TodayReader.dayStart(for: now)
        func t(_ h: Double) -> Double { d0.unix + h * 3600 }
        let day = DayKey.string(for: now)
        try db.writer.write { db in
            let paper = Sphere(name: "论文：注意力残留实验", status: .active, slot: 0)
            let app = Sphere(name: "My Daily Attention app", status: .active, slot: 1)
            let chores = Sphere(name: "杂务 / 邮件", status: .active, slot: 2)
            var notes = Sphere(name: "读书笔记", status: .shelved)
            notes.shelvedUnseen = 0
            var ideas = Sphere(name: "想法池", status: .shelved)
            ideas.shelvedUnseen = 6
            for s in [paper, app, chores, notes, ideas] { try s.insert(db) }
            let ids = ["s1": paper.id, "s2": app.id, "s3": chores.id]

            for (sid, text) in [(paper.id, "写第 3 节初稿"), (chores.id, "回邮件 ×2")] {
                try db.execute(sql: "INSERT INTO next_steps (id, sphere_id, text, created_at) VALUES (?,?,?,?)",
                               arguments: [IDs.new(), sid, text, d0.unix])
            }

            let plan = Derivation(kind: "plan", producer: .aiQuick, promptVersion: "demo", scopeStart: d0.unix, scopeEnd: d0.unix + 86_400)
            try plan.insert(db)
            let planBlocks: [(Double, Double, String, String, Bool)] = [
                (9, 10.5, "s1", "论文", false), (11, 12, "s3", "杂务", false), (14, 15, "s2", "App", false),
                (15, 17, "s1", "论文§3", true), (19.5, 20.5, "s2", "App", false),
            ]
            for (a, b, k, title, focus) in planBlocks {
                try db.execute(sql: """
                    INSERT INTO plan_blocks (id, derivation_id, day, start_at, end_at, sphere_id, source, title, is_focus)
                    VALUES (?,?,?,?,?,?,'ai_quick',?,?)
                    """, arguments: [IDs.new(), plan.id, day, t(a), t(b), ids[k], title, focus])
            }
            try PlanAcks.ackPlan(db, derivationID: plan.id, at: d0)   // the user saw and accepted this plan


            let act: [(Double, Double, String)] = [
                (8.9, 9.3, "s1"), (9.3, 9.45, "s3"), (9.45, 9.8, "s1"), (9.8, 10.6, "s2"), (10.6, 10.9, "off"),
                (10.9, 12.2, "s3"), (12.2, 13.5, "off"), (13.5, 14.1, "s3"), (14.1, 15.3, "s2"), (15.3, 15.6, "s1"),
                (15.6, 15.7, "s3"), (15.7, 16.0, "s1"),
            ]
            let attr = Derivation(kind: "attribution", producer: .rule, promptVersion: "demo", scopeStart: t(8.9), scopeEnd: t(16.0))
            try attr.insert(db)
            var prev: String?
            for (a, b, k) in act {
                let sid = ids[k]
                let isSwitch = sid != nil && prev != nil && sid != prev
                try db.execute(sql: """
                    INSERT INTO attributed_runs (id, derivation_id, start_at, end_at, sphere_id, is_switch, label)
                    VALUES (?,?,?,?,?,?,?)
                    """, arguments: [IDs.new(), attr.id, t(a), t(b), sid, isSwitch, sid == nil ? "away" : nil])
                if sid != nil { prev = sid }
            }
            try db.execute(sql: "INSERT INTO daydream_reports (id, day, created_at, report_json) VALUES (?,?,?,'{}')",
                           arguments: [IDs.new(), DayKey.string(for: d0.addingTimeInterval(-3600)), d0.unix])
            // Two pasted items still waiting for the quick tidy ("待处理 2").
            for text in ["https://arxiv.org/abs/2612.06184", "下周组会前把实验二的图重画"] {
                try Inbox.entry(forText: text, source: "demo", now: now.addingTimeInterval(-5))!.insert(db)
            }
        }
    }

    /// Synthetic M6 band (two peaks, like merged.html) for demo rendering only.
    public static func band() -> [Double] {
        (0..<72).map { i in
            let h = 6 + Double(i) / 4
            return exp(-pow(h - 15.5, 2) / 4) * 0.8 + exp(-pow(h - 10, 2) / 2) * 0.45
        }
    }
}
