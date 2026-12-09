import Foundation
import GRDB

/// How long one focus block should be for this user, from their own record, and how much deep focus a day holds.
/// - Start: the 75th percentile of each recent day's longest continuous stretch × 1.15 (a little above what they
///   already do), clamped to 15–90 min; 25 min when there is no record yet.
/// - Adjust: when at least 70 % of the last 5 focus blocks were done to 80 %, lengthen by 10 %; after 3 misses in a
///   row, shorten by 10 %. Still clamped to 15–90.
/// - Deep focus per day ≤ 4 h (Ericsson, Krampe & Tesch-Römer 1993: returns flatten past ~4 h of deliberate practice);
///   everything else is shallow work.
public enum FocusBaseline {
    public static let minMinutes = 15, maxMinutes = 90, defaultMinutes = 25
    public static let maxDeepPerDay: TimeInterval = 4 * 3600
    public static let doneRatio = 0.8

    public static func clamp(_ m: Double) -> Int { Int(min(max(m.rounded(), Double(minMinutes)), Double(maxMinutes))) }

    static func percentile(_ xs: [Double], _ p: Double) -> Double? {
        guard !xs.isEmpty else { return nil }
        let s = xs.sorted()
        let i = p * Double(s.count - 1)
        let lo = Int(i.rounded(.down)), hi = Int(i.rounded(.up))
        return s[lo] + (s[hi] - s[lo]) * (i - Double(lo))
    }

    /// Pure: longest stretch per recent day (minutes) and completion ratios of past focus blocks (oldest first).
    public static func baseline(longestPerDay: [Double], outcomes: [Double]) -> Int {
        var m = percentile(longestPerDay.filter { $0 > 0 }, 0.75).map { $0 * 1.15 } ?? Double(defaultMinutes)
        m = Double(clamp(m))
        let last5 = outcomes.suffix(5)
        if last5.count >= 5, Double(last5.filter { $0 >= doneRatio }.count) / Double(last5.count) >= 0.7 { m *= 1.1 }
        else if outcomes.count >= 3, outcomes.suffix(3).allSatisfy({ $0 < doneRatio }) { m *= 0.9 }
        return clamp(m)
    }

    /// From the record: the last 7 closed days and the focus blocks that ended in them.
    public static func compute(_ db: Database, now: Date) throws -> Int {
        let ps = try WakingPeriods.all(db, now: now.unix).filter { $0.start < now }
        let recent = ps.suffix(8).filter { $0.upper <= now || $0.end != nil }.suffix(7)
        var longest: [Double] = []
        var outcomes: [(Double, Double)] = []
        for p in recent {
            let s = try TodayReader.snapshot(db, now: min(p.upper, now).addingTimeInterval(-1), period: p)
            longest.append(s.stats.longestRunSeconds / 60)
            for b in s.plan where b.isFocus && b.end <= now {
                let did = s.runs.filter { $0.sphereId == b.sphereId }
                    .reduce(0) { $0 + max(0, min($1.end, b.end.unix) - max($1.start, b.start.unix)) }
                outcomes.append((b.end.unix, did / max(1, b.end.timeIntervalSince(b.start))))
            }
        }
        return baseline(longestPerDay: longest, outcomes: outcomes.sorted { $0.0 < $1.0 }.map(\.1))
    }
}

/// The user said yes to an AI focus block: clicked 开始专注, or saw the morning report that carried the plan. Only
/// then does an AI block collapse the widget (the user's own blocks always do).
public enum PlanAcks {
    public static func ackBlock(_ db: Database, blockID: String, kind: String = "start", at: Date = Date()) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO plan_block_acks (id, block_id, derivation_id, kind, at) VALUES (?,?,NULL,?,?)",
                       arguments: [IDs.new(), blockID, kind, at.unix])
    }
    public static func ackPlan(_ db: Database, derivationID: String, kind: String = "report_seen", at: Date = Date()) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO plan_block_acks (id, block_id, derivation_id, kind, at) VALUES (?,NULL,?,?,?)",
                       arguments: [IDs.new(), derivationID, kind, at.unix])
    }
    public static func isAcked(_ db: Database, blockID: String) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM plan_block_acks a WHERE a.block_id = ?
                           OR a.derivation_id = (SELECT derivation_id FROM plan_blocks WHERE id = ?))
            """, arguments: [blockID, blockID]) ?? false
    }
}
