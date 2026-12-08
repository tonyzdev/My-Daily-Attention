import Foundation
import GRDB

/// Demo only (`--demo-claim`, `--demo-claimed`): on top of the fragmented demo day, the user has just confirmed a new
/// line "投放复盘" and the check found earlier 杂务 / 消息 stretches that may be its. Made-up data.
public enum DemoClaim {
    public static func seed(_ db: AppDatabase, now: Date, claim: Bool) throws {
        let id: String? = try db.writer.write { db in
            let line = Sphere(name: "投放复盘", status: .active, slot: -1, color: "s9")   // -1: listed first in the demo
            try line.insert(db)
            let e = Entry(createdAt: now.addingTimeInterval(-120), kind: .text, text: "我要做 Lark 投放复盘，把增长组这周讨论的结论整理出来", source: "demo")
            try e.insert(db)
            let tidy = Derivation(kind: "entry_tidy", producer: .aiQuick, promptVersion: "demo"); try tidy.insert(db)
            try db.execute(sql: "INSERT INTO entry_tidies (id, derivation_id, entry_id, sphere_id, material_type, title, summary, tags, intents) VALUES (?,?,?,?,'task',?,?,'[]','[\"todo\"]')",
                           arguments: [IDs.new(), tidy.id, e.id, line.id, "Lark 投放复盘", "Lark 投放复盘"])
            try db.execute(sql: "INSERT INTO entry_filings (entry_id, filed_at) VALUES (?, ?)", arguments: [e.id, now.unix])
            guard let chores = try String.fetchOne(db, sql: "SELECT id FROM spheres WHERE name LIKE '%杂务%'") else { return nil }
            let from = max(TodayReader.dayStart(for: now).unix, now.unix - LineClaims.lookback)
            let runs = try Row.fetchAll(db, sql: """
                SELECT start_at, end_at FROM attributed_runs WHERE sphere_id = ? AND start_at >= ? AND end_at <= ? ORDER BY end_at - start_at DESC LIMIT 4
                """, arguments: [chores, from, now.unix])
            let reasons = ["在讨论投放 ROI 下滑", "定下渠道 A 停投", "补充复盘文档的数据", "约复盘会时间"]
            let items = runs.enumerated().map { i, r in
                ClaimItem(start: r["start_at"], end: r["end_at"], place: "飞书「增长组」", currentlyIn: "杂务 / 消息", belongs: true, reason: reasons[i % reasons.count])
            }.sorted { $0.start < $1.start }
            guard !items.isEmpty else { return nil }
            let cid = IDs.new()
            try db.execute(sql: """
                INSERT INTO line_claims (id, sphere_id, created_at, window_start, window_end, items, status) VALUES (?,?,?,?,?,?, 'suggested')
                """, arguments: [cid, line.id, now.unix, from, now.unix, try JSON.string(items)])
            return cid
        }
        if claim, let id { try LineClaims.claim(db, id, now: now) }
    }
}
