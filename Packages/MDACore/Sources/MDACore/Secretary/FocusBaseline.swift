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
        try compute(db, now: now, periods: WakingPeriods.baselinePeriods(db, now: now))
    }

    static func compute(_ db: Database, now: Date, periods: [DayPeriod]) throws -> Int {
        let ps = periods.filter { $0.start < now }
        let recent = Array(ps.suffix(8).filter { $0.upper <= now || $0.end != nil }.suffix(7))
        guard !recent.isEmpty else { return defaultMinutes }
        let (shared, tail) = try sharedInputs(db)
        var longest: [Double] = []
        var outcomes: [(Double, Double)] = []
        for p in recent {
            let cutoff = min(p.upper, now)
            let key = Key(period: p, cutoff: cutoff, shared: shared)
            let hit = cache.get(db, key)
            // An unchanged append-only stream needs no per-day lookups. If a
            // segment arrived, recheck overlap even for backdated imports.
            let last: String?
            if let hit, hit.tail == tail { last = hit.lastSegment }
            else { last = try lastSegment(db, period: p, cutoff: cutoff) }
            let sample: Sample
            if let hit, hit.lastSegment == last {
                sample = hit.sample
                if hit.tail != tail { cache.set(db, key, Value(tail: tail, lastSegment: last, sample: sample)) }
            } else {
                let rules = RuleAttribution.Cache()
                let snap = try TodayReader.timeline(db, now: cutoff.addingTimeInterval(-1), period: p, cache: rules)
                sample = Sample(snapshot: snap)
                // A referenced segment may arrive outside this period and change the learned map.
                if !rules.missingSegments.withLock({ $0 }) { cache.set(db, key, Value(tail: tail, lastSegment: last, sample: sample)) }
            }
            longest.append(sample.longest)
            outcomes += sample.outcomes.filter { $0.0 <= now.unix }
        }
        return baseline(longestPerDay: longest, outcomes: outcomes.sorted { $0.0 < $1.0 }.map(\.1))
    }

    private struct Sample {
        let longest: Double
        let outcomes: [(Double, Double)]

        init(snapshot: TodayReader.Timeline) {
            longest = snapshot.stats.longestRunSeconds / 60
            outcomes = snapshot.plan.compactMap { b in
                guard b.isFocus, !b.suggested, b.sphereId != nil else { return nil }
                let did = snapshot.runs.filter { $0.sphereId == b.sphereId }
                    .reduce(0) { $0 + max(0, min($1.end, b.end.unix) - max($1.start, b.start.unix)) }
                return (b.end.unix, did / max(1, b.end.timeIntervalSince(b.start)))
            }
        }
    }

    // RuleAttribution learns across periods. Keep changes to those assignments,
    // plan visibility, explicit corrections and privacy rules global.
    private static func sharedInputs(_ db: Database) throws -> ([DatabaseValue], String?) {
        let row = try Row.fetchOne(db, sql: """
            SELECT (SELECT id FROM activity_segments ORDER BY rowid DESC LIMIT 1),
                   (SELECT id FROM derivations WHERE kind IN ('plan','attribution') ORDER BY rowid DESC LIMIT 1),
                   (SELECT id FROM attributed_runs ORDER BY rowid DESC LIMIT 1),
                   (SELECT id FROM plan_blocks ORDER BY rowid DESC LIMIT 1),
                   (SELECT json_group_array(json_array(block_id,accepted,at)) FROM plan_choices),
                   (SELECT json_group_array(batch) FROM undone_corrections),
                   (SELECT json_group_array(derivation_id) FROM line_claims WHERE status='claimed'),
                   (SELECT json_group_array(json_array(name,excluded)) FROM private_apps),
                   (SELECT json_group_array(statement) FROM profile_facts WHERE source='stated' AND superseded_by IS NULL),
                   (SELECT json_group_array(json_array(id,name,status,completed_at,slot)) FROM spheres),
                   (SELECT json_group_array(json_array(sphere_id,waiting,updated_at)) FROM project_briefs),
                   (SELECT json_group_array(json_array(id,sphere_id,dropped_at)) FROM next_steps
                    WHERE id IN (SELECT next_step_id FROM plan_blocks WHERE next_step_id IS NOT NULL))
            """)
        return (row.map { Array($0.databaseValues.dropFirst()) } ?? [], row?[0])
    }

    private struct Key: Equatable {
        let period: DayPeriod
        let cutoff: Date
        let shared: [DatabaseValue]
    }

    private struct Value {
        let tail: String?
        let lastSegment: String?
        let sample: Sample
    }

    private static func lastSegment(_ db: Database, period: DayPeriod, cutoff: Date) throws -> String? {
        // Raw segments are append-only. Insertion order catches late arrivals
        // even when they end before the previous latest event.
        try String.fetchOne(db, sql: """
            SELECT id FROM activity_segments WHERE start_at < ? AND end_at > ? ORDER BY rowid DESC LIMIT 1
            """, arguments: [cutoff.unix, period.start.unix])
    }

    private final class Cache: @unchecked Sendable {
        private struct Entry {
            weak var owner: Database?
            let key: Key
            let value: Value
        }
        private let lock = NSLock()
        private var items: [Entry] = []

        func get(_ db: Database, _ key: Key) -> Value? {
            lock.lock(); defer { lock.unlock() }
            return items.first { $0.owner === db && $0.key == key }?.value
        }

        func set(_ db: Database, _ key: Key, _ value: Value) {
            lock.lock(); defer { lock.unlock() }
            items.removeAll { $0.owner == nil || ($0.owner === db && $0.key.period.start == key.period.start) }
            items.insert(Entry(owner: db, key: key, value: value), at: 0)
            if items.count > 64 { items.removeLast() }
        }
    }
    private static let cache = Cache()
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
