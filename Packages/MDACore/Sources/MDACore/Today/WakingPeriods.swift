import Foundation
import GRDB

/// Regular launches install adaptive (Beijing calendar + learned computer-use hours).
/// Calendar uses a fixed review schedule. Waking preserves the legacy sleep-based view.
public enum DayBoundaryMode: String, Codable, Sendable { case waking, calendar, adaptive }

public enum DayKeys {
    public static let boundary = "day.boundary"
    /// Absence (idle / locked / no record) at least this long can be a night's sleep.
    public static let minSleepMinutes = "day.min_sleep_minutes"
}

/// One "day". Periods partition time: `[start, end)` runs from one wake to the next, so the sleep that closes
/// a period belongs to it and every recorded second falls in exactly one period.
public struct DayPeriod: Sendable, Equatable, Codable {
    /// Label (yyyy-MM-dd): the wake's date, unique and increasing.
    public var day: String
    public var start: Date
    /// The next wake; nil while the period is still open (awake now, or asleep and not up yet).
    public var end: Date?
    /// When the closing sleep began; nil while awake. Set with `end == nil` means asleep right now.
    public var sleepStart: Date?
    /// Cut by the 30 h fallback (no sleep found), not at a real sleep.
    public var fallback: Bool
    public var isCalendar: Bool

    public init(day: String, start: Date, end: Date?, sleepStart: Date? = nil, fallback: Bool = false, isCalendar: Bool = false) {
        self.day = day; self.start = start; self.end = end; self.sleepStart = sleepStart; self.fallback = fallback; self.isCalendar = isCalendar
    }

    /// Exclusive upper bound for queries: the end, or far enough for an open period (it is cut at 30 h).
    public var upper: Date { end ?? start.addingTimeInterval(WakingPeriods.openSpan) }
    public func contains(_ t: Date) -> Bool { t >= start && t < upper }
    /// When activity ended (sleep start), else the end.
    public var activeEnd: Date? { sleepStart ?? end }

    public static func calendar(for t: Date) -> DayPeriod {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = DayKey.timeZone
        let d0 = cal.startOfDay(for: t)
        return DayPeriod(day: DayKey.string(for: d0), start: d0, end: d0.addingTimeInterval(86_400), isCalendar: true)
    }
}

/// Deterministic sleep detector. Absences (idle, locked, App not running = no record) are merged; an absence of at
/// least `minSleep` is a sleep candidate. Two sleeps must start at least `minAwake` apart (sleep onset to sleep onset,
/// the circadian spacing), so a nap or a long errand stays inside the day while a short day (up at 08:00, asleep at
/// 19:30 after a night that began at midnight) is still cut at its real sleep. Among compatible candidates the set with the most total sleep wins (weighted
/// interval scheduling), so one long night beats an earlier short nap. A period longer than `maxPeriod` with no
/// sleep is cut at its longest absence (fallback). A boundary is frozen once the period after it has run
/// `freezeAfter`: later data can no longer move it.
public enum WakingPeriods {
    public struct Config: Sendable, Equatable {
        public var minSleep: TimeInterval = 3 * 3600
        public var minAwake: TimeInterval = 12 * 3600
        public var maxPeriod: TimeInterval = 30 * 3600
        public var freezeAfter: TimeInterval = 12 * 3600
        /// The fallback cut looks for an absence this long after the wake at the earliest.
        public var fallbackEarliest: TimeInterval = 4 * 3600
        public init(minSleep: TimeInterval = 3 * 3600) { self.minSleep = minSleep }
    }
    public static let openSpan: TimeInterval = 36 * 3600
    public static let version = "waking_periods.v1"

    public struct Gap: Sendable, Equatable {
        public var start: Double; public var end: Double
        /// Still going at `now` (no activity since `start`).
        public var open: Bool
        public var length: Double { end - start }
    }
    /// A chosen sleep. `wake == nil`: asleep now.
    public struct Boundary: Sendable, Equatable {
        public var sleepStart: Double; public var wake: Double?; public var fallback: Bool
    }

    /// Merged presence stretches (sorted, overlaps and touching ones joined).
    public static func merge(_ presence: [(Double, Double)]) -> [(Double, Double)] {
        var out: [(Double, Double)] = []
        for p in presence.filter({ $0.1 > $0.0 }).sorted(by: { $0.0 < $1.0 }) {
            if let last = out.last, p.0 <= last.1 + 1 { out[out.count - 1].1 = max(last.1, p.1) } else { out.append(p) }
        }
        return out
    }

    /// Absences between presence stretches after `origin`, plus the open one up to `now`.
    public static func gaps(_ merged: [(Double, Double)], now: Double) -> [Gap] {
        var out: [Gap] = []
        for (a, b) in zip(merged, merged.dropFirst()) where b.0 > a.1 { out.append(Gap(start: a.1, end: b.0, open: false)) }
        if let last = merged.last, now > last.1 { out.append(Gap(start: last.1, end: now, open: true)) }
        return out
    }

    /// Sleeps after `origin` (a known wake, or the first record when `originIsWake` is false).
    /// `previousSleepStart`: when the sleep that ended at `origin` began (known for a frozen boundary).
    public static func detect(presence: [(Double, Double)], origin: Double, originIsWake: Bool, now: Double,
                              previousSleepStart: Double? = nil, config c: Config = Config()) -> [Boundary] {
        let merged = merge(presence.compactMap { p in p.1 > origin ? (max(p.0, origin), p.1) : nil })
        let all = gaps(merged, now: now)
        // Sleeps start at least minAwake apart. After a known wake the previous sleep's onset is the reference (when
        // it isn't stored: minAwake after the wake). From the first record (the real wake was earlier, unknown) a
        // sleep comes sooner only when it is clearly a night (at least twice minSleep), so a long afternoon gap stays
        // in the day.
        let earliest = originIsWake ? (previousSleepStart ?? origin) + c.minAwake : origin + c.minAwake
        let cands = all.filter { g in
            g.length >= c.minSleep && g.start > origin && (g.start >= earliest || (!originIsWake && g.length >= 2 * c.minSleep))
        }.sorted { $0.start < $1.start }
        // Weighted interval scheduling: best[i] = most sleep using candidates[0...i] with i chosen last; two chosen
        // sleeps start at least minAwake apart.
        var best: [Double] = [], prev: [Int?] = []
        for (i, g) in cands.enumerated() {
            var bestHere = g.length, from: Int? = nil
            for j in stride(from: i - 1, through: 0, by: -1) where g.start - cands[j].start >= c.minAwake && cands[j].end <= g.start {
                if best[j] + g.length > bestHere { bestHere = best[j] + g.length; from = j }
            }
            best.append(bestHere); prev.append(from)
        }
        var chosen: [Gap] = []
        if let top = best.indices.max(by: { (best[$0], -cands[$0].start) < (best[$1], -cands[$1].start) }) {
            var k: Int? = top
            while let i = k { chosen.append(cands[i]); k = prev[i] }
        }
        chosen.reverse()
        // Fallback: any stretch longer than maxPeriod without a sleep is cut at its longest absence.
        var out: [Boundary] = []
        var wake = origin
        var i = 0
        while true {
            let limit = wake + c.maxPeriod
            if i < chosen.count, chosen[i].start < limit {
                let n = chosen[i]
                out.append(Boundary(sleepStart: n.start, wake: n.open ? nil : n.end, fallback: false))
                if n.open { break }
                wake = n.end; i += 1; continue
            }
            guard now >= limit else { break }   // the open period is still shorter than maxPeriod
            let pool = all.filter { !$0.open && $0.start >= wake + c.fallbackEarliest && $0.start < limit }
            let cut: Double
            if let g = pool.max(by: { $0.length < $1.length }) {
                out.append(Boundary(sleepStart: g.start, wake: g.end, fallback: true)); wake = g.end; cut = g.start
            } else {
                let t = wake + 24 * 3600
                out.append(Boundary(sleepStart: t, wake: t, fallback: true)); wake = t; cut = t
            }
            // Chosen sleeps the cut has passed, or starting too soon after it, no longer count.
            while i < chosen.count, chosen[i].start < wake || chosen[i].start < cut + c.minAwake { i += 1 }
        }
        return out
    }

    /// Periods from `origin` given the sleeps after it. `previousDay` is the label of the period before `origin`.
    public static func periods(origin: Double, boundaries: [Boundary], previousDay: String?) -> [DayPeriod] {
        var out: [DayPeriod] = []
        var start = origin
        var last = previousDay
        func label(_ s: Double) -> String {
            // The wake's date; a second wake on the same date takes the next one.
            var d = DayKey.string(for: Date(timeIntervalSince1970: s))
            if let l = last, d <= l { d = nextDay(l) }
            last = d
            return d
        }
        for b in boundaries {
            let p = DayPeriod(day: label(start), start: Date(timeIntervalSince1970: start), end: b.wake.map(Date.init(timeIntervalSince1970:)),
                              sleepStart: Date(timeIntervalSince1970: b.sleepStart), fallback: b.fallback)
            out.append(p)
            guard let w = b.wake else { return out }
            start = w
        }
        out.append(DayPeriod(day: label(start), start: Date(timeIntervalSince1970: start), end: nil))
        return out
    }

    /// Noon (Beijing) of a yyyy-MM-dd label.
    public static func noon(of day: String) -> Date? {
        DayKey.date(from: day)?.addingTimeInterval(12 * 3600)
    }

    public static func nextDay(_ day: String) -> String {
        guard let d = DayKey.date(from: day) else { return day }
        return DayKey.string(for: d.addingTimeInterval(86_400 + 3600))
    }

    // MARK: Database

    public static func mode(_ db: Database) throws -> DayBoundaryMode {
        guard let s = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key = ?", arguments: [DayKeys.boundary]),
              let m = try? JSON.decode(DayBoundaryMode.self, s) else { return .waking }
        return m
    }
    public static func config(_ db: Database) throws -> Config {
        let m = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key = ?", arguments: [DayKeys.minSleepMinutes])
            .flatMap { try? JSON.decode(Int.self, $0) } ?? 180
        return Config(minSleep: TimeInterval(min(max(m, 60), 12 * 60)) * 60)
    }

    /// Enable date-based reporting on the first regular launch. Existing explicit
    /// calendar or legacy waking preferences and all old derivations stay intact.
    public static func installDefault(_ db: Database) throws {
        try db.execute(sql:"INSERT OR IGNORE INTO settings(key,value) VALUES (?,?)",
                       arguments:[DayKeys.boundary,try JSON.string(DayBoundaryMode.adaptive)])
    }

    static func baselinePeriods(_ db: Database, now: Date) throws -> [DayPeriod] {
        guard try mode(db) == .adaptive else { return try all(db,now:now.unix) }
        // Seven closed dates only. Don't treat the current partial date as a full sample.
        return (1...7).reversed().map { DayPeriod.calendar(for:now.addingTimeInterval(-Double($0)*86400)) }
    }

    /// Frozen periods (stored, oldest first). A later derivation repeating a start wins.
    public static func frozen(_ db: Database) throws -> [DayPeriod] {
        var byStart: [Double: DayPeriod] = [:]
        for r in try Row.fetchAll(db, sql: """
            SELECT w.* FROM waking_periods w JOIN derivations d ON d.id = w.derivation_id ORDER BY d.created_at, w.start_at
            """) {
            let s: Double = r["start_at"]
            byStart[s] = DayPeriod(day: r["day"], start: Date(timeIntervalSince1970: s), end: Date(timeIntervalSince1970: r["end_at"]),
                                   sleepStart: Date(timeIntervalSince1970: r["sleep_start"]), fallback: (r["fallback"] as Int? ?? 0) != 0)
        }
        return byStart.values.sorted { $0.start < $1.start }
    }

    /// Presence stretches (non-away segments) from `from` on, unordered. merge sorts by start after filtering.
    static func presence(_ db: Database, from: Double) throws -> [(Double, Double)] {
        let rows = try Row.fetchCursor(db, sql: """
            SELECT start_at, end_at FROM activity_segments WHERE end_at > ? AND event NOT IN ('idle','locked')
            """, arguments: [from])
        var result: [(Double, Double)] = []
        while let row = try rows.next() { result.append((row[0], row[1])) }
        return result
    }

    /// Where the record stops (latest segment end), the default "now" for the live part.
    static func horizon(_ db: Database) throws -> Double? { try Double.fetchOne(db, sql: "SELECT max(end_at) FROM activity_segments") }

    /// All periods: frozen ones plus the live ones after the last frozen wake (computed, not stored).
    public static func all(_ db: Database, now: Double, config: Config? = nil) throws -> [DayPeriod] {
        let c = try config ?? self.config(db)
        let fr = try frozen(db)
        let origin: Double
        let originIsWake: Bool
        if let last = fr.last, let e = last.end { origin = e.unix; originIsWake = true }
        else if let first = try Double.fetchOne(db, sql: "SELECT min(start_at) FROM activity_segments WHERE event NOT IN ('idle','locked')") {
            origin = first; originIsWake = false
        } else { return fr }
        let live = try presence(db, from: origin)
        let b = detect(presence: live, origin: origin, originIsWake: originIsWake, now: max(now, origin),
                       previousSleepStart: fr.last?.sleepStart?.unix, config: c)
        return fr + periods(origin: origin, boundaries: b, previousDay: fr.last?.day)
    }

    /// The period holding `t`. `now` is how far the record is read (default: `t` or the record's end, whichever is
    /// later); pass the real time to see an ongoing absence. Calendar mode, or no record yet: the calendar day.
    public static func period(_ db: Database, for t: Date, now: Date? = nil) throws -> DayPeriod {
        guard try mode(db) == .waking else { return .calendar(for: t) }
        let n = max(now?.unix ?? t.unix, t.unix, try horizon(db) ?? 0)
        return period(for: t, in: try all(db, now: n))
    }

    static func period(for t: Date, in ps: [DayPeriod]) -> DayPeriod {
        if let p = ps.last(where: { $0.start <= t }), p.contains(t) { return p }
        if let first = ps.first, t < first.start {
            // Before the first record: calendar days, cut where the record starts.
            var c = DayPeriod.calendar(for: t)
            if let e = c.end, e > first.start { c.end = first.start }
            return c
        }
        return ps.last.map { p in
            // Past an open period's horizon (a future time): the next period.
            DayPeriod(day: nextDay(p.day), start: p.end ?? p.upper, end: nil)
        } ?? .calendar(for: t)
    }

    /// The period that holds most of the activity in `[t, t + span)` (e.g. a calendar date → its waking period); the
    /// period holding `t` when there is none.
    public static func period(_ db: Database, mostOf t: Date, span: TimeInterval = 86_400, now: Date) throws -> DayPeriod {
        guard try mode(db) == .waking else { return .calendar(for: t) }
        let ps = try all(db, now: max(now.unix, try horizon(db) ?? 0))
        let pres = merge(try presence(db, from: t.unix).filter { $0.0 < t.unix + span })
        func overlap(_ p: DayPeriod) -> Double {
            pres.reduce(0) { $0 + max(0, min($1.1, p.upper.unix, t.unix + span) - max($1.0, p.start.unix, t.unix)) }
        }
        if let best = ps.max(by: { overlap($0) < overlap($1) }), overlap(best) > 0 { return best }
        return try period(db, for: t, now: now)
    }

    /// Median awake length (wake → sleep onset) of the last 7 closed periods that started at a real wake (the first
    /// period starts at the first record, and fallback cuts aren't sleeps); nil without any.
    public static func medianAwake(_ periods: [DayPeriod]) -> Double? {
        let closed = periods.dropFirst().filter { $0.end != nil && $0.sleepStart != nil && !$0.fallback && !$0.isCalendar }.suffix(7)
        let xs = closed.map { $0.sleepStart!.unix - $0.start.unix }.sorted()
        guard !xs.isEmpty else { return nil }
        return xs.count % 2 == 1 ? xs[xs.count / 2] : (xs[xs.count / 2 - 1] + xs[xs.count / 2]) / 2
    }

    /// Median sleep length (onset → wake) of the same periods; nil without any.
    public static func medianSleep(_ periods: [DayPeriod]) -> Double? {
        let closed = periods.dropFirst().filter { $0.end != nil && $0.sleepStart != nil && !$0.fallback && !$0.isCalendar }.suffix(7)
        let xs = closed.map { $0.end!.unix - $0.sleepStart!.unix }.sorted()
        guard !xs.isEmpty else { return nil }
        return xs.count % 2 == 1 ? xs[xs.count / 2] : (xs[xs.count / 2 - 1] + xs[xs.count / 2]) / 2
    }

    /// Where an open period's plan is read up to: the sleep onset once known, else the expected sleep (median awake
    /// length), else 24 h after the wake — but never before `now`. Reading to `upper` (36 h) would pull the next
    /// period's plan into this one.
    public static func planEnd(_ db: Database, _ p: DayPeriod, now: Date) throws -> Date {
        try planEnd(db, p, now: now, periods: nil)
    }

    static func planEnd(_ db: Database, _ p: DayPeriod, now: Date, periods: [DayPeriod]?) throws -> Date {
        if let e = p.end { return e }
        let expected: Date
        if let s = p.sleepStart { expected = s }
        else if p.isCalendar { expected = p.upper }
        else if let a = medianAwake(try periods ?? all(db, now: max(now.unix, try horizon(db) ?? 0))) { expected = p.start.addingTimeInterval(a) }
        else { expected = p.start.addingTimeInterval(24 * 3600) }
        return min(p.upper, max(now, expected))
    }

    /// `offset` periods from the one holding `now` (negative = earlier). +1 is the next period, estimated: it starts at
    /// the current period's end, or 24 h after its start while that end isn't known yet.
    public static func period(_ db: Database, offset: Int, from now: Date) throws -> DayPeriod? {
        var p = try period(db, for: now, now: now)
        if offset > 0 {
            for _ in 0..<offset {
                if p.isCalendar { p = .calendar(for: p.start.addingTimeInterval(86_400 + 3600)); continue }
                let s = p.end ?? p.start.addingTimeInterval(24 * 3600)
                p = DayPeriod(day: nextDay(p.day), start: s, end: nil)
            }
            return p
        }
        for _ in 0..<(-offset) {
            let t = p.start.addingTimeInterval(-1)
            guard let first = try Double.fetchOne(db, sql: "SELECT min(start_at) FROM activity_segments"), t.unix >= first - 86_400 else { return nil }
            p = try period(db, for: t, now: now)
        }
        return p
    }

    /// Freeze every boundary whose following period has run `freezeAfter`: one derivation with the newly frozen
    /// periods. Nothing new → nothing written (so it is idempotent). Returns how many periods were frozen.
    @discardableResult
    public static func refresh(_ db: Database, now: Date, createdAt: Date = Date()) throws -> Int {
        if try mode(db) == .adaptive { return 0 }
        let c = try config(db)
        let fr = try frozen(db)
        let ps = try all(db, now: now.unix, config: c).dropFirst(fr.count)
        // A period is frozen when it is closed and the one after it has run freezeAfter.
        var newly: [DayPeriod] = []
        for p in ps {
            guard let e = p.end, now.unix - e.unix >= c.freezeAfter else { break }
            newly.append(p)
        }
        guard let first = newly.first, let last = newly.last?.end else { return 0 }
        let d = Derivation(kind: "waking_periods", producer: .rule, promptVersion: version, scopeStart: first.start.unix, scopeEnd: last.unix,
                           createdAt: createdAt, note: "min_sleep:\(Int(c.minSleep / 60))")
        try d.insert(db)
        for p in newly {
            try db.execute(sql: """
                INSERT INTO waking_periods (id, derivation_id, day, start_at, end_at, sleep_start, fallback) VALUES (?,?,?,?,?,?,?)
                """, arguments: [IDs.new(), d.id, p.day, p.start.unix, p.end!.unix, (p.sleepStart ?? p.end!).unix, p.fallback ? 1 : 0])
        }
        return newly.count
    }
}
