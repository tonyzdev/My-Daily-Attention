import Foundation
import GRDB

/// What a reminder waits for: a clock time, or a state/event of the user's.
public enum ReminderTrigger: String, Codable, Sendable, CaseIterable {
    /// At `due_at`.
    case at
    /// When the user is back at the computer after a long absence that started after the reminder was made.
    case onReturn = "on_return"
    /// In the next waking period, once the user has been at the computer for a while (sleep inertia).
    case afterWake = "after_wake"
    /// When a plan block ends.
    case afterBlock = "after_block"

    /// How the condition reads in the UI.
    public var label: String? {
        switch self {
        case .at: nil
        case .onReturn: "回到电脑前"
        case .afterWake: "睡醒后"
        case .afterBlock: "这段计划结束后"
        }
    }
}

public enum ReminderKeys {
    /// Minutes at the computer after waking before an after_wake reminder (15–60, default 25).
    public static let afterWakeMinutes = "reminder.after_wake_min"
}

/// When a reminder may actually reach the user. Its condition must be met; then it is held while the user is in a
/// focus block they agreed to (until the block ends) or not at the computer (asleep/away: it goes out on return,
/// marked as missed). Nothing is dropped silently: a held reminder waits however long the user is away, and one that
/// went out stays until the user has seen it (notification sent, or 知道了 on the widget's due row).
public enum ReminderPolicy {
    public struct Reminder: Sendable, Equatable {
        public var id: String
        public var text: String
        public var trigger: ReminderTrigger
        /// Clock time for `at`; creation time otherwise.
        public var due: Date
        public var createdAt: Date
        public var delayMin: Int?
        public var notBefore: Date?
        public var blockID: String?
        public init(id: String, text: String, trigger: ReminderTrigger, due: Date, createdAt: Date, delayMin: Int? = nil,
                    notBefore: Date? = nil, blockID: String? = nil) {
            self.id = id; self.text = text; self.trigger = trigger; self.due = due; self.createdAt = createdAt
            self.delayMin = delayMin; self.notBefore = notBefore; self.blockID = blockID
        }
    }

    public enum Decision: Sendable, Equatable {
        /// Condition not met yet.
        case wait
        /// Met, but not now ("focus", "away", "asleep").
        case hold(String)
        /// Send it. `missed`: later than its moment (held, or the app wasn't running).
        case fire(missed: Bool)
    }

    /// What the policy needs to know about now (from SecretaryState and the snapshot).
    public struct Context: Sendable {
        public var now: Date
        public var presence: SecretaryState.Presence
        /// Merged presence intervals (unix), recent.
        public var present: [(Double, Double)]
        /// Start of the current waking period.
        public var periodStart: Date
        /// End of the focus block the user is in (agreed or their own), if any.
        public var focusEnd: Date?
        /// End of known plan blocks by id.
        public var blockEnds: [String: Date]
        /// Plan blocks in effect around now (start, end), for an after_block reminder made without a block.
        public var blocks: [(start: Date, end: Date)] = []
        public var afterWakeMin: Int
        /// Absence this long is sleep (day.min_sleep_minutes).
        public var minSleep: TimeInterval = 3 * 3600
        /// Non-nil in adaptive mode, including when no return qualified.
        public var observedReturns: [Double]? = nil
    }

    public static let defaultAfterWakeMin = 25
    public static let afterWakeRange = 15...60
    static let missedAfter: TimeInterval = 120

    /// When the condition was met, or nil if it hasn't been.
    public static func moment(_ r: Reminder, _ c: Context) -> Date? {
        let delay = TimeInterval(r.delayMin ?? 0) * 60
        var m: Date?
        switch r.trigger {
        case .at:
            m = r.due
        case .onReturn:
            let gaps = WakingPeriods.gaps(c.present, now: c.now.unix)
            m = gaps.first { !$0.open && $0.start >= r.createdAt.unix && $0.length >= SecretaryState.longAbsence }
                .map { Date(timeIntervalSince1970: $0.end + delay) }
        case .afterWake:
            // Woke after it was made: a new waking period began, or an absence of sleep length started after it and
            // ended (a sleep the period detector doesn't split on, e.g. early in the day). Then `need` minutes at the
            // computer since.
            let created = r.createdAt.unix
            let slept = WakingPeriods.gaps(c.present, now: c.now.unix)
                .first { !$0.open && $0.start >= created - 60 && $0.length >= c.minSleep }?.end
            let wakes = [c.periodStart.unix > created ? c.periodStart.unix : nil, slept].compactMap { $0 }
            let eligible = c.observedReturns?.filter { $0 > created } ?? wakes
            guard let wake = eligible.min() else { return nil }
            let need = TimeInterval(r.delayMin ?? c.afterWakeMin) * 60
            var acc = 0.0
            for (a, b) in c.present where b > wake {
                let s = max(a, wake)
                if acc + (b - s) >= need { m = Date(timeIntervalSince1970: s + need - acc); break }
                acc += b - s
            }
        case .afterBlock:
            // Its block's end. A block no longer in the plan (replaced): the end recorded when it was made. Made with
            // no block at all: the block under way or next after it was made, once there is one; until then it waits
            // (never "right away").
            if let id = r.blockID, let e = c.blockEnds[id] {
                m = e.addingTimeInterval(delay)
            } else if r.blockID != nil, r.due > r.createdAt {
                m = r.due.addingTimeInterval(delay)
            } else if let b = c.blocks.filter({ $0.end > r.createdAt }).min(by: { $0.start < $1.start }) {
                m = b.end.addingTimeInterval(delay)
            }
        }
        guard var t = m else { return nil }
        if let nb = r.notBefore, nb > t { t = nb }
        return t
    }

    public static func decide(_ r: Reminder, _ c: Context) -> Decision {
        guard let m = moment(r, c), m <= c.now else { return .wait }
        switch c.presence {
        case .asleep: return .hold("asleep")
        case .away: return .hold("away")
        case .atComputer: break
        }
        if let f = c.focusEnd, f > c.now { return .hold("focus") }
        return .fire(missed: c.now.timeIntervalSince(m) > missedAfter)
    }

    public static func context(_ db: Database, now: Date) throws -> Context {
        try context(db, now: now, cache: nil)
    }

    private static func context(_ db: Database, now: Date, cache: RuleAttribution.Cache?) throws -> Context {
        let period = try TodayReader.period(db, for: now, now: now)
        let snap = try TodayReader.timeline(db, now: now, period: period, cache: cache)
        let state = try SecretaryState.compute(db, now: now, period: period, snapshot: snap)
        let n = now.unix
        let adaptive = try WakingPeriods.mode(db) == .adaptive
        let present = adaptive ? try DeskRhythm.recentPresence(db,now:now) : WakingPeriods.merge(try WakingPeriods.presence(db, from: n - 72 * 3600).filter { $0.0 < n }.map { ($0.0, min($0.1, n)) })
        // Blocks from the last two days: an after_block reminder can outlive its period.
        let ends = try Row.fetchAll(db, sql: "SELECT id, end_at FROM plan_blocks WHERE end_at >= ?", arguments: [n - 48 * 3600])
        let blocks = try TodayReader.planRows(db, from: n - 48 * 3600, to: n + 48 * 3600)
            .map { (start: Date(timeIntervalSince1970: $0["start_at"]), end: Date(timeIntervalSince1970: $0["end_at"])) }
        let m = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key = ?", arguments: [ReminderKeys.afterWakeMinutes])
            .flatMap { try? JSON.decode(Int.self, $0) } ?? defaultAfterWakeMin
        return Context(now: now, presence: state.presence, present: present, periodStart: state.period.start,
                       focusEnd: snap.currentFocus.flatMap { $0.suggested ? nil : $0.end },
                       blockEnds: Dictionary(ends.map { ($0["id"] as String, Date(timeIntervalSince1970: $0["end_at"])) }, uniquingKeysWith: { a, _ in a }),
                       blocks: blocks,
                       afterWakeMin: min(max(m, afterWakeRange.lowerBound), afterWakeRange.upperBound), minSleep: try WakingPeriods.config(db).minSleep,
                       observedReturns: adaptive ? try DeskRhythm.returns(db,now:now,present:present) : nil)
    }

    /// Reminders not yet sent or cancelled.
    public static func pending(_ db: Database) throws -> [Reminder] {
        try Row.fetchAll(db, sql: """
            SELECT id, text, trigger, due_at, created_at, delay_min, not_before, block_id FROM reminders
            WHERE kind = 'remind' AND notified_at IS NULL AND cancelled_at IS NULL ORDER BY due_at
            """).map {
            Reminder(id: $0["id"], text: $0["text"], trigger: ReminderTrigger(rawValue: $0["trigger"]) ?? .at,
                     due: Date(timeIntervalSince1970: $0["due_at"]), createdAt: Date(timeIntervalSince1970: $0["created_at"]),
                     delayMin: $0["delay_min"], notBefore: ($0["not_before"] as Double?).map(Date.init(timeIntervalSince1970:)),
                     blockID: $0["block_id"])
        }
    }

    /// Every pending reminder with its decision now.
    public static func evaluate(_ db: Database, now: Date) throws -> [(Reminder, Decision)] {
        try evaluate(db, now: now, cache: nil)
    }

    static func evaluate(_ db: Database, now: Date, cache: RuleAttribution.Cache?) throws -> [(Reminder, Decision)] {
        let rs = try pending(db)
        // Clock and not-before gates alone can rule out all pending items.
        if rs.allSatisfy({ ($0.trigger == .at && $0.due > now) || ($0.notBefore.map { $0 > now } ?? false) }) {
            return rs.map { ($0, .wait) }
        }
        let c = try context(db, now: now, cache: cache)
        return rs.map { ($0, decide($0, c)) }
    }
}
