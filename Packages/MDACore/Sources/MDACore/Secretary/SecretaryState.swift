import Foundation
import GRDB

/// What the user said about their own state ("要去睡了", "出门一下，6 点回来", "在做 X"), kept with an expiry.
public struct StatedStatus: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable { case sleep, away, busy, doing, back, other }
    public var id: String
    public var entryId: String?
    public var kind: Kind
    public var text: String
    public var sphereId: String?
    public var saidAt: Date
    /// When the user said it ends ("6 点回来"), if they did.
    public var until: Date?
    public var expiresAt: Date

    /// Expiry set here, not by the model: the stated end (plus grace), else a default by kind; never beyond 24 h.
    public static func expiry(kind: Kind, saidAt: Date, until: Date?) -> Date {
        let cap = saidAt.addingTimeInterval(24 * 3600)
        if let u = until, u > saidAt { return min(u.addingTimeInterval(kind == .back || kind == .away ? 3 * 3600 : 3600), cap) }
        let h: Double = switch kind { case .sleep: 14; case .away: 6; case .back: 6; case .busy, .doing, .other: 3 }
        return min(saidAt.addingTimeInterval(h * 3600), cap)
    }
}

/// The secretary's picture of "now", computed on this Mac from the record (no model call): where the user is, the
/// day so far and what is expected, what they said about themselves (and whether the record agrees), the plan,
/// free time and every open to-do. Each LLM step gets `promptBlock`. When what the user said and what the record
/// shows disagree, the record wins.
public struct SecretaryState: Codable, Sendable, Equatable {
    public enum Presence: String, Codable, Sendable { case atComputer = "at_computer", away, asleep }
    public struct Block: Codable, Sendable, Equatable {
        public var start: Date; public var end: Date; public var sphereId: String?; public var line: String?; public var title: String?
        public var isFocus: Bool; public var source: String?
    }
    public struct Todo: Codable, Sendable, Equatable {
        public var id: String; public var text: String; public var sphereId: String?; public var line: String?; public var createdAt: Date
    }
    public struct Said: Codable, Sendable, Equatable {
        public var status: StatedStatus
        /// Why the record contradicts it; nil = it stands.
        public var conflict: String?
        public var fulfilled: Bool
        /// A newer statement of the same kind replaced it, or its expiry passed: shown with its time, not acted on.
        public var stale: Bool = false
        /// What the record shows from when it was said until now ("01:40 起在电脑前；00:47–01:40 离开").
        public var since: String? = nil
    }
    public struct Span: Codable, Sendable, Equatable { public var start: Date; public var end: Date }

    public var now: Date
    public var presence: Presence
    /// Away / asleep since.
    public var since: Date?
    public var period: DayPeriod
    public var expectedSleep: Date?
    public var expectedWake: Date?
    /// How many closed periods the expectations come from.
    public var basis: Int
    /// Median awake / asleep length of those periods (seconds).
    public var medianAwake: Double? = nil
    public var medianSleep: Double? = nil
    public var lastLongAbsence: Span?
    public var currentLine: String?
    public var currentLineId: String?
    public var currentStreakMin: Int
    public var said: [Said]
    public var currentBlock: Block?
    public var remaining: [Block]
    public var missed: [Block]
    public var freeGaps: [Span]
    public var todos: [Todo]
    /// Longest focus block that fits this user (P5 fills it).
    public var focusBaselineMin: Int?
    public var deskRhythm: DeskRhythm? = nil

    var planningEnd: Double {
        if deskRhythm != nil { return period.upper.unix }
        return expectedSleep.flatMap { $0.unix > now.unix + 1800 ? $0.unix : nil }
            ?? max(period.start.unix + 16 * 3600, now.unix + 2 * 3600)
    }

    public var conflicts: [String] { said.filter { !$0.stale }.compactMap(\.conflict) }
    /// What the user said that still stands (not contradicted, not over, not replaced or expired).
    public var standing: [StatedStatus] { said.filter { $0.conflict == nil && !$0.fulfilled && !$0.stale }.map(\.status) }

    // MARK: Rules

    public static let presentWithin: TimeInterval = 150
    public static let longAbsence: TimeInterval = 45 * 60
    static let sayAwayButHere: TimeInterval = 30 * 60
    static let sayDoingButOther: TimeInterval = 20 * 60
    static let backLate: TimeInterval = 30 * 60

    static func merge(_ p: [(Double, Double)]) -> [(Double, Double)] { WakingPeriods.merge(p) }
    static func overlap(_ p: [(Double, Double)], _ a: Double, _ b: Double) -> Double {
        p.reduce(0) { $0 + max(0, min($1.1, b) - max($1.0, a)) }
    }

    /// Conflict checks for one statement against the record (pure).
    static func judge(_ s: StatedStatus, presence: [(Double, Double)], runs: [TodayReader.RunRow], names: [String: String],
                      now: Double) -> (conflict: String?, fulfilled: Bool) {
        let t = s.saidAt.unix
        let gaps = WakingPeriods.gaps(presence.filter { $0.1 > t }.map { (max($0.0, t), $0.1) }, now: now)
        let left = gaps.first { $0.length >= longAbsence && $0.start >= t }
        switch s.kind {
        case .sleep, .away:
            // "Out, back at 6": past 6 + 30 min and not back since.
            if s.kind == .away, let u = s.until?.unix, now >= u + backLate, overlap(presence, u, now) < 60,
               !(presence.last.map { $0.1 >= now - presentWithin } ?? false) {
                return ("说了 \(BeijingTime.hm(s.until!)) 回来，已过 \(Int((now - u) / 60)) 分钟仍不在电脑前", false)
            }
            if let g = left {
                // They did leave. Still away, or back (the statement is over).
                return (nil, !g.open)
            }
            let here = overlap(presence, t, now)
            if here >= sayAwayButHere {
                return ("说了「\(s.text)」，但之后在电脑前 \(Int(here / 60)) 分钟，一直没有长时间离开", false)
            }
            return (nil, false)
        case .back:
            guard let u = s.until?.unix else { return (nil, false) }
            let backSince = presence.last.map { $0.1 >= now - presentWithin } ?? false
            if now >= u + backLate, !backSince, overlap(presence, u, now) < 60 {
                return ("说了 \(BeijingTime.hm(s.until!)) 回来，已过 \(Int((now - u) / 60)) 分钟仍不在电脑前", false)
            }
            return (nil, backSince && now >= u)
        case .doing:
            guard let x = s.sphereId else { return (nil, false) }
            var other: [String: Double] = [:]
            for r in runs where r.end > t && TodayReader.isWork(r.sphereId) && r.sphereId != x {
                other[r.sphereId!, default: 0] += min(r.end, now) - max(r.start, t)
            }
            let onX = runs.filter { $0.sphereId == x && $0.end > t }.reduce(0) { $0 + min($1.end, now) - max($1.start, t) }
            if let (y, secs) = other.max(by: { $0.value < $1.value }), secs >= sayDoingButOther, secs > onX {
                return ("说了在做「\(names[x] ?? "?")」，但之后 \(Int(secs / 60)) 分钟记在「\(names[y] ?? "?")」", false)
            }
            return (nil, false)
        case .busy, .other:
            return (nil, false)
        }
    }

    /// The record from `t` to `now` in a few words: absences of at least `minAbsence`, then where the user is now.
    static func recordSince(_ t: Double, presence: [(Double, Double)], now: Double, minAbsence: TimeInterval = 15 * 60) -> String {
        let gaps = WakingPeriods.gaps(presence.filter { $0.1 > t }.map { (max($0.0, t), $0.1) }, now: now)
            .filter { $0.length >= minAbsence && $0.start >= t }
        let hm = { (x: Double) in BeijingTime.hm(Date(timeIntervalSince1970: x)) }
        var parts = gaps.suffix(3).map { g in g.open ? "\(hm(g.start)) 起离开" : "\(hm(g.start))–\(hm(g.end)) 离开" }
        let here = presence.last.map { $0.1 >= now - presentWithin } ?? false
        if here {
            let back = gaps.last.map { $0.end } ?? t
            parts.append(back > t ? "\(hm(back)) 起在电脑前" : "之后一直在电脑前")
        } else if gaps.last?.open != true {
            parts.append("现在不在电脑前")
        }
        return parts.joined(separator: "；")
    }

    static func ago(_ secs: Double) -> String {
        let m = Int(secs / 60)
        return m < 60 ? "\(m) 分钟前" : String(format: "%.1f 小时前", secs / 3600)
    }

    static func median(_ xs: [Double]) -> Double? {
        guard !xs.isEmpty else { return nil }
        let s = xs.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    // MARK: Compute

    // Equivalent to the last merged presence ending within presentWithin.
    // Ignore zero-length and future segments, just as in presenceHistory.
    static func atComputer(_ db: Database, now: Date) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM activity_segments
              WHERE end_at >= ? AND start_at < ? AND end_at > start_at
                AND event NOT IN ('idle','locked'))
            """, arguments: [now.unix - presentWithin, now.unix]) == true
    }

    private static func presenceHistory(_ db: Database, now n: Double) throws -> [(Double, Double)] {
        merge(try WakingPeriods.presence(db, from: n - 48 * 3600).filter { $0.0 < n }.map { ($0.0, min($0.1, n)) })
    }

    private static func statements(_ db: Database, period: DayPeriod, now n: Double) throws -> [StatedStatus] {
        try recentStatements(db,now:n,from:period.isCalendar ? n-86400 : max(n-86400,period.start.unix-3600))
    }

    static func recentStatements(_ db: Database, now n: Double, from: Double) throws -> [StatedStatus] {
        // What the user said in this waking period (and the last 24 h), judged against the record. Every statement is
        // kept with its time; one replaced by a newer one of its kind, or past its expiry, is marked stale.
        // Per entry only the row of its newest tidy (a re-tidy restates or drops the status).
        return try Row.fetchAll(db, sql: """
            SELECT s.* FROM stated_status s WHERE s.said_at <= ? AND s.said_at >= ?
              AND (s.entry_id IS NULL OR s.derivation_id IS NULL OR s.derivation_id = (
                   SELECT d.id FROM entry_tidies t JOIN derivations d ON d.id = t.derivation_id WHERE t.entry_id = s.entry_id
                   ORDER BY d.created_at DESC, d.rowid DESC LIMIT 1))
            ORDER BY s.said_at
            """, arguments: [n, from]).map { r in
            StatedStatus(id: r["id"], entryId: r["entry_id"], kind: StatedStatus.Kind(rawValue: r["kind"]) ?? .other, text: r["text"],
                         sphereId: r["sphere_id"], saidAt: Date(timeIntervalSince1970: r["said_at"]),
                         until: (r["until_at"] as Double?).map(Date.init(timeIntervalSince1970:)), expiresAt: Date(timeIntervalSince1970: r["expires_at"]))
        }
    }

    static func standingSleep(_ db: Database, period: DayPeriod, now: Date) throws -> Bool {
        // Only the newest sleep statement can stand, even when it has expired.
        guard let sleep = try statements(db, period: period, now: now.unix).last(where: { $0.kind == .sleep }),
              sleep.saidAt >= period.start, sleep.expiresAt > now else { return false }
        // Sleep, unlike a "doing" statement, is judged solely from presence.
        let result = try judge(sleep, presence: presenceHistory(db, now: now.unix), runs: [], names: [:], now: now.unix)
        return result.conflict == nil && !result.fulfilled
    }

    static func assessPlan(_ snap: TodayReader.Timeline, names: [String: String], now: Date) -> (Block?, [Block], [Block]) {
        // Plan: current, rest of the period, missed (mostly not done in its time).
        func block(_ b: TimelineBlock) -> Block {
            Block(start: b.start, end: b.end, sphereId: b.sphereId, line: b.sphereId.flatMap { names[$0] }, title: b.title, isFocus: b.isFocus, source: b.suggested ? "suggestion" : b.source)
        }
        let currentBlock = snap.plan.first { $0.start <= now && now < $0.end }.map(block)
        let remaining = snap.plan.filter { $0.start > now }.map(block)
        // A block whose to-do got done (then or since) wasn't missed.
        let missed = snap.plan.filter { !$0.suggested && $0.sphereId != nil && $0.end <= now && !$0.doneEarly && !$0.stepDone }.filter { b in
            let len = b.end.timeIntervalSince(b.start)
            let did = snap.runs.filter { $0.sphereId == b.sphereId }.reduce(0) { $0 + max(0, min($1.end, b.end.unix) - max($1.start, b.start.unix)) }
            return did < 0.5 * len
        }.map(block)

        return (currentBlock, remaining, missed)
    }

    public static func compute(_ db: Database, now: Date) throws -> SecretaryState {
        let snap = try TodayReader.timeline(db, now: now)
        let period = snap.period
        return try compute(db, now: now, period: period, snapshot: snap)
    }

    static func compute(_ db: Database, now: Date, period: DayPeriod, snapshot snap: TodayReader.Timeline) throws -> SecretaryState {
        let n = now.unix
        let names = snap.lineNames
        let adaptive = try WakingPeriods.mode(db) == .adaptive
        let rhythm = adaptive ? try DeskRhythm.read(db,now:now) : nil
        let pres = adaptive ? try DeskRhythm.recentPresence(db,now:now,hours:48) : try presenceHistory(db, now: n)

        // Where the user is.
        let lastEnd = pres.last?.1
        let atComputer = lastEnd.map { $0 >= n - presentWithin } ?? false
        var presence: Presence = atComputer ? .atComputer : .away
        var since: Date? = atComputer ? nil : lastEnd.map(Date.init(timeIntervalSince1970:))

        let statuses = try statements(db, period: period, now: n)
        // A newer statement of the same kind replaces an older one (for acting on it; both are shown).
        var latest: [StatedStatus.Kind: String] = [:]
        for s in statuses { latest[s.kind] = s.id }
        let said = statuses.map { s -> Said in
            let j = judge(s, presence: pres, runs: snap.runs, names: names, now: n)
            return Said(status: s, conflict: j.conflict, fulfilled: j.fulfilled,
                        stale: latest[s.kind] != s.id || s.expiresAt.unix <= n,
                        since: recordSince(s.saidAt.unix, presence: pres, now: n))
        }

        // Asleep: the detector says so, or they said so (uncontradicted) and have been away a while.
        if !adaptive, period.sleepStart != nil, period.end == nil, !atComputer {
            presence = .asleep; since = period.sleepStart
        } else if !atComputer, let s = since, n - s.unix >= longAbsence,
                  said.last(where: { !$0.stale && $0.conflict == nil && !$0.fulfilled })?.status.kind == .sleep {
            presence = .asleep
        }

        // Expectations from recent closed periods (median, at most 7).
        // The first period starts at the first record, not at a wake: left out.
        // A future segment can extend the display horizon beyond the time
        // used for expectations and history. Only share matching horizons.
        let periods: [DayPeriod]
        if let waking = snap.waking, waking.horizon == n { periods = waking.periods }
        else { periods = try WakingPeriods.baselinePeriods(db, now: now) }
        let ps = periods.dropFirst()
        let closed = ps.filter { $0.end != nil && $0.sleepStart != nil && !$0.fallback && !$0.isCalendar }.suffix(7)
        let awake = median(closed.map { $0.sleepStart!.unix - $0.start.unix })
        let slept = median(closed.map { $0.end!.unix - $0.sleepStart!.unix })
        var expectedSleep: Date? = nil, expectedWake: Date? = nil
        if presence == .asleep, let s = since ?? period.sleepStart {
            expectedWake = slept.map { s.addingTimeInterval($0) }
        } else if let a = awake {
            expectedSleep = period.start.addingTimeInterval(a)
            if let sl = slept { expectedWake = expectedSleep!.addingTimeInterval(sl) }
        }

        // Last long absence in the past 24 h.
        let gaps = WakingPeriods.gaps(pres.filter { $0.1 > n - 24 * 3600 }, now: n).filter { $0.length >= longAbsence }
        let lastLong = gaps.last.map { Span(start: Date(timeIntervalSince1970: $0.start), end: Date(timeIntervalSince1970: $0.end)) }

        // Current line and how long.
        let current = snap.allSpheres.filter { $0.status == .active }.prefix(SphereStore.maxActive).first { $0.id == snap.current }
        let streak = snap.streaks.last.flatMap { s -> Int? in s.end.unix >= n - 300 ? Int(s.end.timeIntervalSince(s.start) / 60) : nil } ?? 0

        let (currentBlock, remaining, missed) = assessPlan(snap, names: names, now: now)

        // Free time from now to the expected sleep (or 16 h after waking), outside plan blocks, ≥ 15 min.
        // Up later than usual: the expected sleep is past, so look 2 h ahead at least.
        let horizon = adaptive ? period.upper.unix : expectedSleep.flatMap { $0.unix > n + 1800 ? $0.unix : nil } ?? max(period.start.unix + 16 * 3600, n + 2 * 3600)
        var free: [Span] = []
        if presence != .asleep, (!adaptive || presence == .atComputer), horizon > n {
            free = TodayReader.subtract(TodayReader.Interval(n, horizon), snap.plan.filter { !$0.suggested }.map { TodayReader.Interval($0.start.unix, $0.end.unix) })
                .filter { $0.end - $0.start >= 15 * 60 }
                .map { Span(start: Date(timeIntervalSince1970: $0.start), end: Date(timeIntervalSince1970: $0.end)) }
        }

        // Every open to-do, with or without a line (lines that are archived or finished left out).
        let todos = try Row.fetchAll(db, sql: """
            SELECT n.id, n.text, n.sphere_id, n.created_at FROM next_steps n LEFT JOIN spheres s ON s.id = n.sphere_id
            WHERE n.done_at IS NULL AND n.dropped_at IS NULL AND (n.sphere_id IS NULL OR s.status IN ('active','shelved','proposed'))
            ORDER BY n.created_at
            """).map { r in
            Todo(id: r["id"], text: r["text"], sphereId: r["sphere_id"], line: (r["sphere_id"] as String?).flatMap { names[$0] },
                 createdAt: Date(timeIntervalSince1970: r["created_at"]))
        }

        return SecretaryState(now: now, presence: presence, since: since, period: period, expectedSleep: expectedSleep,
                              expectedWake: expectedWake, basis: closed.count, medianAwake: awake, medianSleep: slept, lastLongAbsence: lastLong,
                              currentLine: current?.name, currentLineId: current?.id, currentStreakMin: current == nil ? 0 : streak,
                              said: said, currentBlock: currentBlock, remaining: remaining, missed: missed, freeGaps: free,
                              todos: todos, focusBaselineMin: try? FocusBaseline.compute(db, now: now, periods: periods), deskRhythm: rhythm)
    }

    // MARK: Prompt

    public enum Detail: Sendable { case full, brief }
    public static let principle = "用户自述的状态和实际活动记录不一致时，以实际活动为准；已标明冲突的自述不要采用。"

    func hm(_ d: Date) -> String {
        Calendar.beijing.isDate(d, inSameDayAs: now) ? BeijingTime.hm(d) : BeijingTime.mdhm(d)
    }
    func blockLine(_ b: Block) -> String {
        "\(hm(b.start))–\(hm(b.end)) \(b.line ?? "未归线")\(b.title.map { "·\($0)" } ?? "")\(b.isFocus ? "（专注）" : "")\(b.source == "suggestion" ? "（未确认建议）" : "（已确认）")"
    }

    public var presenceText: String {
        switch presence {
        case .atComputer: return "在电脑前"
        case .away:
            if deskRhythm?.recordingGap == true { return "近期采集有缺口，状态未知" }
            return since.map { "离开（自 \(hm($0))，约 \(Int(now.timeIntervalSince($0) / 60)) 分钟）" } ?? "离开"
        case .asleep:
            if deskRhythm != nil { return "已表示去睡觉，当前不在电脑前" }
            return since.map { "可能在睡觉（自 \(hm($0)) 没有活动）" } ?? "可能在睡觉"
        }
    }

    /// One line for the menu: "在电脑前 · 醒了 5.2h · 预计 02:30 睡 · 当前：线A 25 分钟".
    public var summary: String {
        var parts = [presenceText]
        if let rhythm = deskRhythm {
            if presence == .away, let estimate = rhythm.likelyReturn {
                parts.append("按 \(rhythm.similarBreaks) 次相似离开，约 \(hm(estimate)) 返回")
            }
            if presence == .atComputer, let start = rhythm.currentSession {
                parts.append("本次使用从 " + hm(start) + " 开始")
            }
        } else if presence != .asleep { parts.append("醒了 \(String(format: "%.1f", now.timeIntervalSince(period.start) / 3600))h") }
        if let s = expectedSleep, presence != .asleep { parts.append("预计 \(hm(s)) 睡") }
        if let w = expectedWake, presence == .asleep { parts.append("预计 \(hm(w)) 醒") }
        if let l = currentLine { parts.append("当前：\(l) \(currentStreakMin) 分钟") }
        if !conflicts.isEmpty { parts.append("自述与记录不符 \(conflicts.count) 条") }
        return parts.joined(separator: " · ")
    }

    public func promptBlock(_ detail: Detail) -> String {
        var out = ["秘书的当前认知（前台活动为记录，工作归属和作息为估计。建议未经确认，不代表意图）：", "- 现在：\(BeijingTime.iso(now))；状态：\(presenceText)"]
        if let rhythm = deskRhythm {
            if presence == .away, let estimate = rhythm.likelyReturn {
                out.append("- 近 \(rhythm.similarBreaks) 次相似离开推测可能在 \(hm(estimate)) 返回，只作参考，不能据此确认到场。")
            }
            out.append("- 按北京时间自然日统计。离开电脑、锁屏或采集缺失均不能证明睡眠。"+rhythm.description+"。常用时段仅供排序，不能当成可用时间或睡眠证据。")
        } else {
            out.append("- 这一天（按睡眠切分）：\(hm(period.start)) 醒来，已醒 \(String(format: "%.1f", now.timeIntervalSince(period.start) / 3600)) 小时"
                   + (expectedSleep.map { "；预计 \(hm($0)) 入睡" } ?? "") + (expectedWake.map { "，\(hm($0)) 醒来" } ?? "")
                   + (basis > 0 ? "（近 \(basis) 天的中位数）" : "（作息记录还不够，无法预计）"))
        }
        if let l = lastLongAbsence { out.append("- 最近一次长时间离开：\(hm(l.start))–\(hm(l.end))") }
        if let c = currentLine { out.append("- 正在做：\(c)（连续 \(currentStreakMin) 分钟）") }
        if !said.isEmpty { out.append("- 用户这一天说过的状态（按时间；说的时刻、距现在多久、之后的活动记录）：") }
        for s in said.suffix(8) {
            let tail = s.conflict.map { "——与记录冲突：\($0)，不采用" } ?? (s.stale ? "（已被更新的说法取代或已过时）" : s.fulfilled ? "（已过去）" : "")
            out.append("  - \(hm(s.status.saidAt))（\(Self.ago(now.timeIntervalSince(s.status.saidAt)))）：「\(s.status.text)」"
                       + (s.status.until.map { "（说到 \(hm($0))）" } ?? "")
                       + (s.since.map { $0.isEmpty ? "" : "；之后：\($0)" } ?? "") + tail)
        }
        if detail == .full {
            if let b = currentBlock { out.append("- 当前计划块：\(blockLine(b))") }
            if !remaining.isEmpty { out.append("- 这一天剩下的计划：" + remaining.prefix(8).map(blockLine).joined(separator: "；")) }
            if !missed.isEmpty { out.append("- 错过的计划块：" + missed.prefix(6).map(blockLine).joined(separator: "；")) }
            if !freeGaps.isEmpty { out.append("- 空档：" + freeGaps.prefix(6).map { "\(hm($0.start))–\(hm($0.end))" }.joined(separator: "、")) }
            if let f = focusBaselineMin { out.append("- 专注块上限（个人基线）：\(f) 分钟") }
            out.append("- 未完成的待办（\(todos.count)）：" + (todos.isEmpty ? "无" : ""))
            for t in todos.prefix(30) { out.append("  - \(t.text)（\(t.line ?? "未归线")）") }
        }
        out.append(Self.principle)
        return out.joined(separator: "\n")
    }
}

extension Calendar {
    static var beijing: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = DayKey.timeZone; return c }
}

public extension BeijingTime {
    static func hm(_ d: Date) -> String { fmt(d, "HH:mm") }
    static func mdhm(_ d: Date) -> String { fmt(d, "MM-dd HH:mm") }
    static func fmt(_ d: Date, _ f: String) -> String {
        let x = DateFormatter(); x.locale = Locale(identifier: "en_US_POSIX"); x.timeZone = DayKey.timeZone; x.dateFormat = f
        return x.string(from: d)
    }
}
