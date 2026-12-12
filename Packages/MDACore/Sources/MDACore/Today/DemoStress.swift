import Foundation
import GRDB

/// Demo only (`--demo-stress`): the fragmented demo day with the awkward content a real day eventually has — a very
/// long line name, a long next step, many reminders due at once with long text. For layout checks. Made-up data.
public enum DemoStress {
    public static func seed(_ db: AppDatabase, now: Date) throws {
        try db.writer.write { db in
            try db.execute(sql: "UPDATE spheres SET name = ? WHERE name = 'ARC 论文复现'",
                           arguments: ["ARC 论文复现：Table 2 baseline 与全部消融实验重跑一遍"])
            if let kaggle = try String.fetchOne(db, sql: "SELECT id FROM spheres WHERE name = 'Kaggle 竞赛'") {
                try db.execute(sql: "UPDATE next_steps SET done_at = ? WHERE sphere_id = ? AND done_at IS NULL", arguments: [now.unix - 60, kaggle])
                try db.execute(sql: "INSERT INTO next_steps (id, sphere_id, text, created_at) VALUES (?,?,?,?)",
                               arguments: [IDs.new(), kaggle, "把 LightGBM、CatBoost 和 NN 三个模型的 OOF 预测做加权融合后再提交一版", now.unix - 30])
            }
            let texts = ["给房东打电话确认下个月的房租和押金退还的具体时间", "交组会的周报", "把下周去上海出差的高铁票和酒店都订好",
                         "提醒导师看一下第三章的修改意见"]
            for (i, t) in texts.enumerated() {
                try db.execute(sql: "INSERT INTO reminders (id, entry_id, kind, text, due_at, created_at, trigger) VALUES (?, NULL, 'remind', ?, ?, ?, 'at')",
                               arguments: [IDs.new(), t, now.unix - Double(600 * (i + 1)), now.unix - 7200])
            }
        }
    }
}
