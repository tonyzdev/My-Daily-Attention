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

    /// From the record: the last 7 closed days and the focus blocks that ended in them. Only blocks the user took on
    /// count as outcomes: their own, or AI blocks they agreed to (开始专注 / saw the report); an AI suggestion nobody
    /// agreed to says nothing about how long the user can focus.
    /// Cached: the result only changes with the record it reads (periods, attributions, plans, acks), so a menu refresh
    /// or every LLM call doesn't redo 7 snapshots.
    public static func compute(_ db: Database, now: Date) throws -> Int {
        let ps = try WakingPeriods.all(db, now: now.unix).filter { $0.start < now }
        let recent = Array(ps.suffix(8).filter { $0.upper <= now || $0.end != nil }.suffix(7))
        let key = try cacheKey(db, recent: recent, now: now)
        if let hit = cache.get(key) { return hit }
        var longest: [Double] = []
        var outcomes: [(Double, Double)] = []
        for p in recent {
            let s = try TodayReader.snapshot(db, now: min(p.upper, now).addingTimeInterval(-1), period: p)
            longest.append(s.stats.longestRunSeconds / 60)
            for b in s.plan where b.isFocus && b.end <= now {
                guard !b.suggested, b.sphereId != nil else { continue }
                let did = s.runs.filter { $0.sphereId == b.sphereId }
                    .reduce(0) { $0 + max(0, min($1.end, b.end.unix) - max($1.start, b.start.unix)) }
                outcomes.append((b.end.unix, did / max(1, b.end.timeIntervalSince(b.start))))
            }
        }
        let v = baseline(longestPerDay: longest, outcomes: outcomes.sorted { $0.0 < $1.0 }.map(\.1))
        cache.set(key, v)
        return v
    }

    /// What the result depends on: the periods read (and how far into an open one), and the latest change to the
    /// record those snapshots read.
    static func cacheKey(_ db: Database, recent: [DayPeriod], now: Date) throws -> String {
        let row = try Row.fetchOne(db, sql: """
            SELECT (SELECT max(created_at) FROM derivations) AS d, (SELECT count(*) FROM derivations) AS dn,
                   (SELECT group_concat(block_id || accepted) FROM plan_choices) AS a,
                   (SELECT group_concat(name || excluded) FROM private_apps) AS rules,
                   (SELECT group_concat(id) FROM profile_facts WHERE source='stated' AND superseded_by IS NULL) AS prefs, (SELECT count(*) FROM activity_segments) AS s,
                   (SELECT max(end_at) FROM activity_segments) AS se, (SELECT count(*) FROM spheres) AS sp,
                   (SELECT group_concat(status) FROM spheres) AS ss, (SELECT count(*) FROM next_steps WHERE done_at IS NOT NULL) AS nd
            """)
        let parts = recent.map { "\($0.start.unix)-\(min($0.upper, now).unix)" }
        return parts.joined(separator: ",") + "|" + (row.map { r in
            ["d", "dn", "a", "rules", "prefs", "s", "se", "sp", "ss", "nd"].map { "\(r[$0] as DatabaseValue)" }.joined(separator: ";")
        } ?? "")
    }

    final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(String, Int)] = []
        func get(_ k: String) -> Int? { lock.lock(); defer { lock.unlock() }; return items.first { $0.0 == k }?.1 }
        func set(_ k: String, _ v: Int) {
            lock.lock(); defer { lock.unlock() }
            items.removeAll { $0.0 == k }
            items.insert((k, v), at: 0)
            if items.count > 16 { items.removeLast() }
        }
    }
    static let cache = Cache()
}

/// Explicit choices only. A report impression has no scheduling effect.
public enum PlanAcks {
    public static func ackBlock(_ db: Database, blockID: String, at: Date = Date()) throws {
        try choose(db, blockID: blockID, accept: true, at: at)
    }

    public static func choose(_ db: Database, blockID: String, accept: Bool, at: Date = Date()) throws {
        try db.execute(sql: """
            INSERT INTO plan_choices(block_id, accepted, at) VALUES (?,?,?)
            ON CONFLICT(block_id) DO UPDATE SET accepted=excluded.accepted, at=excluded.at
            """, arguments: [blockID, accept, at.unix])
    }

    public static func restore(_ db: Database, blockID: String, wasSuggestion: Bool, at: Date) throws {
        if wasSuggestion {
            try db.execute(sql: "DELETE FROM plan_choices WHERE block_id=? AND accepted=0 AND at=?", arguments: [blockID, at.unix])
        } else {
            try db.execute(sql: "UPDATE plan_choices SET accepted=1 WHERE block_id=? AND accepted=0 AND at=?", arguments: [blockID, at.unix])
        }
    }

    /// Explicit bulk acceptance (also used by the demo fixtures).
    public static func ackPlan(_ db: Database, derivationID: String, at: Date = Date()) throws {
        try db.execute(sql: """
            INSERT OR IGNORE INTO plan_choices SELECT id,1,? FROM plan_blocks WHERE derivation_id=?
            """, arguments: [at.unix, derivationID])
    }

    public static func isAcked(_ db: Database, blockID: String) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT accepted FROM plan_choices WHERE block_id=?", arguments: [blockID]) ?? false
    }
}
