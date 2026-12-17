import Foundation
import GRDB

// Read model for the widget: everything the UI shows for "today" (Beijing time), resolved from
// the derived layer. The UI never queries tables directly; M2–M6 only add rows, not new paths.

/// "休息/娱乐": a fixed category, not a work line. Stored as sphere_id = "leisure" on attributed runs;
/// counts as at the computer, never as work (no streaks, switches or cards), and has its own colour.
public enum Leisure {
    public static let id = "leisure"
    public static let name = "休息/娱乐"
    public static let colorToken = "s5"
}

/// The chores line (杂务: messages, admin, upkeep). Together with 休息/娱乐 and unattributed time it is one
/// "not project work" tier: moving among the three is not a switch between lines and doesn't take "现在" from a
/// project the user was just on. Found by name, as the attribution prompt names it.
public enum Chores {
    public static func matches(_ name: String) -> Bool { name.contains("杂务") }
    public static func ids(_ spheres: [Sphere]) -> Set<String> { Set(spheres.filter { matches($0.name) }.map(\.id)) }
}

public struct TimelineBlock: Sendable, Equatable, Identifiable {
    public enum Lane: String, Sendable { case plan, actual }
    public var id: String
    public var lane: Lane
    public var start: Date
    public var end: Date
    public var sphereId: String?
    public var colorToken: String?      // s1…s4; nil for away / unattributed
    public var title: String?
    public var isAway: Bool
    public var activityKind: ActivityKind? = nil
    public var source: String           // plan: ai_quick/daydream/user; actual: derivation producer
    public var isFocus: Bool
    /// Plan only: the block's step was ticked off before the block started.
    public var doneEarly: Bool = false
    /// Its to-do is done (at any time): such a block is never "missed".
    public var stepDone: Bool = false
    /// Unconfirmed daydream and quick suggestions share the same presentation.
    public var suggested: Bool = false
    public var reason: String? = nil
    public var nextStepID: String? = nil
}

/// An open to-do (with or without a line) and when it is planned, if it is.
/// A reminder on the timeline's plan lane: at its clock time (`at`), or — for one that waits for a state or event
/// (睡醒后 / 回到电脑前 / 这段计划结束后) — when its condition was met, else when it is expected (`estimated`).
/// A marker, never a block: it is not focus and never collapses the widget.
public struct TimelineMarker: Sendable, Equatable, Identifiable {
    public var id: String
    public var at: Date
    public var text: String
    public var trigger: String
    /// The time is a guess (the condition hasn't been met yet).
    public var estimated: Bool
    /// Already sent (notification, or shown as due).
    public var sent: Bool
    public var condition: String? { ReminderTrigger(rawValue: trigger)?.label }
}

public struct TodoItem: Sendable, Equatable, Identifiable {
    public var id: String
    public var text: String
    public var sphereId: String?
    public var sphereName: String?
    public var colorToken: String?
    public var createdAt: Date
    /// A plan block in this period for it (start, end, suggested?, reason).
    public var scheduledStart: Date?
    public var scheduledEnd: Date?
    public var suggested: Bool = false
    public var reason: String?
    /// Rough "when" kept for the next re-plan (AI's guess or what the user said).
    public var whenHint: String?
    public var hintByUser: Bool = false
    public var followUp: FollowUp? = nil
    public var estimateMinutes: Int? = nil
    public var timing: TodoTiming.State? = nil
    public var timingDetail: String? = nil
    public var reviewAt: Date? = nil
    public var originalRequest: String? = nil
    public var isDeferred: Bool { timing != nil && timing != .schedule }
    public var awaitingReplan: Bool = false
}

public struct SphereCard: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var colorToken: String
    public var isCurrent: Bool
    public var nextStep: String?
    public var nextStepID: String?
    public var plannedSeconds: Double
    public var actualSeconds: Double
    public var longestRunSeconds: Double
    public var switchAways: Int
    /// active / shelved / archived (completed) / proposed — non-active only appear when browsing a day.
    public var status: String = "active"
    /// Steps ticked off on the snapshot's day (newest first).
    public var doneSteps: [DoneStep] = []
    /// This line's continuous stretches today in time order (same streaks as "最长连续段"), seconds each.
    public var runSeconds: [Double] = []
    /// Part of `actualSeconds` that came from claiming earlier time ("含追溯 42m").
    public var claimedSeconds: Double = 0
    public var assistedSeconds: Double = 0
    public var parentID: String? = nil
    public var children: [SphereCard] = []
    public var inactiveChildren: [String: String] = [:]
    public var directSeconds: Double = 0
}

public struct DoneStep: Sendable, Equatable, Identifiable {
    public var id: String
    public var text: String
    public var at: Date
    /// Set when the completion came from something the user typed/pasted ("回复了…").
    public var saidEntryID: String?
}

/// "Is this line over?" — from the user's own words (said_done) or the nightly review (maybe_done / stale).
public struct SphereCheck: Sendable, Equatable, Identifiable {
    public var id: String
    public var sphereId: String
    public var sphereName: String
    public var kind: String
    public var evidence: String
    public var createdAt: Date
}

public struct ProposedSphere: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    /// Titles of the material that made the AI propose it (most recent first).
    public var evidence: [String]
    /// A line the user rejected before, proposed again: when, and what is new since.
    public var reproposal: String? = nil
    public var suggestedParentID: String? = nil
}

public struct TidiedItem: Sendable, Equatable, Identifiable {
    public var correction: RecentCorrection? = nil
    public var id: String          // entry id
    public var at: Date
    public var title: String
    public var materialType: String
    public var sphereName: String?
    public var sphereStatus: String?
    public var contentRead: Bool
    /// Steps this entry ticked off ("贡献数据邮件已回复" → 回复 contribution data).
    public var completed: [DoneStep] = []
    /// QuickTidy.Intent raw values (empty for tidies made before intents existed).
    public var intents: [String] = []
    public var originalText: String? = nil
    public var remindAt: Date? = nil
    public var dueAt: Date? = nil
    /// Waiting in the inbox (no line, not filed yet).
    public var inInbox: Bool = false
}

/// A paste waiting in the inbox: it has no clear line; the user files it to one or clears it.
public struct InboxRow: Sendable, Equatable, Identifiable {
    public var id: String          // entry id
    public var at: Date
    public var title: String
    public var intents: [String]
    public var text: String?
}

/// A reminder or deadline that hasn't passed / been cancelled.
public struct ReminderItem: Sendable, Equatable, Identifiable {
    public var id: String
    public var kind: String        // remind / deadline
    public var text: String
    public var due: Date
    /// ReminderTrigger raw value; not `at` = waits for a state/event, and `due` is only when it was made.
    public var trigger: String = "at"
    /// Why it is held right now (focus / away / asleep), if it is.
    public var held: String? = nil
    /// "睡醒后" etc. for a conditional reminder.
    public var condition: String? { ReminderTrigger(rawValue: trigger)?.label }
}

/// A finished line (archived with completed_at): history, can be reopened.
public struct CompletedSphere: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var completedAt: Date
}

public struct ShelvedSphere: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var unseen: Int
    public var parentID: String? = nil
}

/// A continuous stretch on one sphere (same-sphere window switches and gaps < 2 min don't break it).
public struct Streak: Sendable, Equatable {
    public var start: Date
    public var end: Date
    public var sphereId: String
}

public struct DayStats: Sendable, Equatable {
    public var atComputerSeconds: Double
    public var longestRunSeconds: Double
    public var switches: Int
}

/// Recorded per-sphere numbers for the day (all spheres seen in plan or actual, incl. archived/proposed).
public struct SphereDayStats: Sendable, Equatable, Codable {
    public var plannedSeconds: Double
    public var actualSeconds: Double
    public var longestRunSeconds: Double
    public var switchAways: Int
}

public struct FocusBlockState: Sendable, Equatable {
    public var sphereName: String
    public var colorToken: String
    public var title: String?
    public var nextStep: String?
    public var start: Date
    public var end: Date
    /// plan_blocks.id (to say yes to it).
    public var blockID: String? = nil
}

public struct TodaySnapshot: Sendable, Equatable {
    public var day: String
    public var now: Date
    public var dayStart: Date
    /// When the waking period ended (the next wake); nil while it goes on. Calendar day: midnight.
    public var dayEnd: Date? = nil
    public var plan: [TimelineBlock]
    public var actual: [TimelineBlock]
    public var streaks: [Streak]
    public var stats: DayStats
    public var active: [SphereCard]
    /// For menus and actions targeting a specific line. Do not sum these cards.
    public var allActiveCards: [SphereCard] {
        active.flatMap { [$0] + $0.children.filter { $0.status == "active" } }
    }
    public var shelved: [ShelvedSphere]
    public var proposedCount: Int
    public var proposed: [ProposedSphere]
    public var pendingJobs: Int
    /// Raw entries without any tidy yet ("待处理").
    public var untidied: Int
    public var tidyRunning: Bool
    public var recent: [TidiedItem]
    public var hasDaydreamReport: Bool
    public var focus: FocusBlockState?
    /// M6 blue band: 72 values (15-min slots 06:00–24:00), 0…1. nil until 14 days of data.
    public var band: [Double]?
    /// Includes lines without a visible card.
    public var matterLinks: [String:[String:String]] = [:]
    public var projectMemory: [ProjectProgress] = []
    public var hierarchy = SphereHierarchy([])
    public var directStats: [String: SphereDayStats] = [:]
    /// Totals by root. Never add these to directStats.
    public var perSphere: [String: SphereDayStats] = [:]

    public func metrics(in scope: SphereScope) -> SphereDayStats? {
        switch scope {
        case .direct(let id): directStats[id]
        case .group(let id): perSphere[hierarchy.rootID(id)]
        }
    }

    /// Direct ids and sources are kept even for a group query.
    public func intervals(in scope: SphereScope) -> [TimelineBlock] {
        hierarchy.select(actual, in: scope, by: \.sphereId)
    }

    public func runs(in scope: SphereScope) -> [TodayReader.RunRow] {
        hierarchy.select(runs, in: scope, by: \.sphereId)
    }
    /// Effective (resolved) runs of the day, for the daydream timeline.
    public var runs: [TodayReader.RunRow] = []
    /// Non-active lines (shelved / completed / proposed) that had plan, activity or a ticked step on this day.
    public var dayLines: [SphereCard] = []
    /// Open "is this line over?" checks (current state, not per day).
    public var checks: [SphereCheck] = []
    public var completedCount: Int = 0
    /// Most recently completed lines first (at most `completedShown`).
    public var completed: [CompletedSphere] = []
    public static let completedShown = 10
    public var inbox: [InboxRow] = []
    public var upcoming: [ReminderItem] = []
    /// Every open to-do, with or without a line (oldest first).
    public var todos: [TodoItem] = []
    /// Today's open "this earlier time may belong to the new line" suggestions (active lines only).
    public var claims: [ClaimSuggestion] = []
    public var briefs: [String: ProjectBrief] = [:]
    public var pendingFocus: FocusBlockState? = nil
    /// Reminders placed on the timeline (in this day's plan range).
    public var markers: [TimelineMarker] = []
}

public enum TodayReader {
    public static let breakGap: TimeInterval = 120

    /// A real work line (not away, not unattributed, not 休息/娱乐).
    public static func isWork(_ sid: String?) -> Bool { sid != nil && sid != Leisure.id }

    /// Beijing midnight. Only for calendar-day things (the calendar rollback, labels); "the day" is `period(_:for:)`.
    public static func dayStart(for now: Date) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = DayKey.timeZone
        return cal.startOfDay(for: now)
    }

    /// The day holding `t`: a waking period, or the calendar day when `day.boundary = calendar`.
    public static func period(_ db: Database, for t: Date, now: Date? = nil) throws -> DayPeriod {
        try WakingPeriods.period(db, for: t, now: now)
    }

    // MARK: Reminders on the timeline

    /// Reminders that fall in [from, to]: clock reminders at their time; condition reminders when the condition was
    /// met (ReminderPolicy.moment), else at their expected time, marked estimated. One with no basis for a guess
    /// (回到电脑前 while the user is here) isn't placed — it stays in the 提醒 list.
    static func markers(_ db: Database, period p: DayPeriod, from: Date, to: Date, now: Date, plan: [TimelineBlock], waking: [DayPeriod]?) throws -> [TimelineMarker] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT id, text, trigger, due_at, created_at, delay_min, not_before, block_id, notified_at FROM reminders
            WHERE kind = 'remind' AND cancelled_at IS NULL AND (notified_at IS NULL OR notified_at >= ?) AND created_at < ?
            ORDER BY due_at
            """, arguments: [from.unix - 86_400, to.unix])
        guard !rows.isEmpty else { return [] }
        let n = now.unix
        let rs = rows.map { r in
            (ReminderPolicy.Reminder(id: r["id"], text: r["text"], trigger: ReminderTrigger(rawValue: r["trigger"]) ?? .at,
                                     due: Date(timeIntervalSince1970: r["due_at"]), createdAt: Date(timeIntervalSince1970: r["created_at"]),
                                     delayMin: r["delay_min"], notBefore: (r["not_before"] as Double?).map(Date.init(timeIntervalSince1970:)),
                                     blockID: r["block_id"]),
             (r["notified_at"] as Double?).map(Date.init(timeIntervalSince1970:)))
        }
        // What the policy needs to place condition reminders (built here: ReminderPolicy.context reads this snapshot).
        let needsContext = rs.contains { $0.0.trigger != .at && $0.1 == nil }
        var ctx: ReminderPolicy.Context? = nil
        var periods: [DayPeriod] = []
        if needsContext {
            let adaptive = try WakingPeriods.mode(db) == .adaptive
            let present = adaptive ? try DeskRhythm.recentPresence(db,now:now) : WakingPeriods.merge(try WakingPeriods.presence(db, from: n - 72 * 3600).filter { $0.0 < n }.map { ($0.0, min($0.1, n)) })
            let ids = rs.compactMap(\.0.blockID)
            var ends: [String: Date] = [:]
            if !ids.isEmpty {
                for r in try Row.fetchAll(db, sql: "SELECT id, end_at FROM plan_blocks WHERE id IN (\(databaseQuestionMarks(count: ids.count)))",
                                          arguments: StatementArguments(ids)) {
                    ends[r["id"]] = Date(timeIntervalSince1970: r["end_at"])
                }
            }
            let m = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key = ?", arguments: [ReminderKeys.afterWakeMinutes])
                .flatMap { try? JSON.decode(Int.self, $0) } ?? ReminderPolicy.defaultAfterWakeMin
            let cur: DayPeriod
            if let waking {
                periods = waking
                cur = WakingPeriods.period(for: now, in: periods)
            } else if try WakingPeriods.mode(db) == .waking {
                periods = try WakingPeriods.all(db, now: max(n, try WakingPeriods.horizon(db) ?? 0))
                cur = WakingPeriods.period(for: now, in: periods)
            } else {
                cur = .calendar(for: now)
            }
            ctx = ReminderPolicy.Context(now: now, presence: (present.last?.1 ?? 0) >= n - SecretaryState.presentWithin ? .atComputer : .away,
                                         present: present, periodStart: cur.start, focusEnd: nil, blockEnds: ends,
                                         blocks: plan.map { (start: $0.start, end: $0.end) },
                                         afterWakeMin: min(max(m, ReminderPolicy.afterWakeRange.lowerBound), ReminderPolicy.afterWakeRange.upperBound),
                                         minSleep: try WakingPeriods.config(db).minSleep,
                                         observedReturns: adaptive ? try DeskRhythm.returns(db,now:now,present:present) : nil)
        }
        func guess(_ r: ReminderPolicy.Reminder, _ c: ReminderPolicy.Context) throws -> Date? {
            let delay = TimeInterval(r.delayMin ?? 0) * 60
            switch r.trigger {
            case .at, .afterBlock:
                return nil   // `at` has its time; after_block without any block has no basis
            case .onReturn:
                // Away now: it goes out on return; the record can't say when. A stated return time is the guess.
                let st = try Row.fetchOne(db, sql: """
                    SELECT until_at FROM stated_status WHERE kind IN ('away','back') AND until_at IS NOT NULL AND said_at >= ? AND until_at > ?
                    ORDER BY said_at DESC LIMIT 1
                    """, arguments: [r.createdAt.unix, n])
                if let u = st?["until_at"] as Double? { return Date(timeIntervalSince1970: u + delay) }
                return c.presence == .away ? now : nil
            case .afterWake:
                if c.observedReturns != nil { return nil }
                let need = TimeInterval(r.delayMin ?? c.afterWakeMin) * 60
                // Already woke since it was made: needs a little more time at the computer.
                if c.periodStart > r.createdAt { return max(now, c.periodStart.addingTimeInterval(need)) }
                // The next wake: sleep onset (known or expected) + usual sleep.
                let cur = periods.last { $0.start <= now } ?? p
                let awake = WakingPeriods.medianAwake(periods) ?? 16 * 3600
                let slept = WakingPeriods.medianSleep(periods) ?? 8 * 3600
                let onset = cur.sleepStart ?? max(now, cur.start.addingTimeInterval(awake))
                return onset.addingTimeInterval(slept + need)
            }
        }
        var out: [TimelineMarker] = []
        for (r, sent) in rs {
            var at: Date, estimated = false
            if r.trigger == .at {
                at = max(r.due, r.notBefore ?? r.due)
            } else if let s = sent {
                at = s
            } else if let c = ctx, let m = ReminderPolicy.moment(r, c) {
                at = m; estimated = m > now   // e.g. a block's planned end: it may still move
            } else if let c = ctx, var g = try guess(r, c) {
                if let nb = r.notBefore, nb > g { g = nb }
                at = g; estimated = true
            } else { continue }
            guard at >= from, at <= to else { continue }
            out.append(TimelineMarker(id: r.id, at: at, text: r.text, trigger: r.trigger.rawValue, estimated: estimated,
                                      sent: sent != nil))
        }
        return out.sorted { $0.at < $1.at }
    }

    // MARK: Plan resolution (pure)

    public struct PlanDeriv: Sendable, Equatable {
        public var id: String; public var producer: String; public var createdAt: Double
        public var scopeStart: Double; public var scopeEnd: Double
        public init(id: String, producer: String, createdAt: Double, scopeStart: Double, scopeEnd: Double) {
            self.id = id; self.producer = producer; self.createdAt = createdAt; self.scopeStart = scopeStart; self.scopeEnd = scopeEnd
        }
    }
    public struct PlanRow: Sendable, Equatable {
        public var id: String; public var derivationId: String; public var start: Double; public var end: Double
        public init(id: String, derivationId: String, start: Double, end: Double) {
            self.id = id; self.derivationId = derivationId; self.start = start; self.end = end
        }
    }

    /// Effective plan by time span. The user's blocks always stand, and an AI block overlapping one of them is
    /// dropped. AI plans then go newest first, each owning its scope: a re-plan scoped `[now, end)` replaces only the
    /// rest of the period, so the past plan stays as it was planned ("计划 vs 实际" keeps its meaning); an older block
    /// running across the new scope's start keeps its part before it.
    public static func resolvePlan(_ derivs: [PlanDeriv], _ blocks: [PlanRow]) -> [PlanRow] {
        let byDeriv = Dictionary(grouping: blocks, by: \.derivationId)
        let users = derivs.filter { $0.producer == "user" }
        // Newer user edits win among themselves.
        var out: [PlanRow] = []
        var userCovered: [Interval] = []
        for d in users.sorted(by: { $0.createdAt > $1.createdAt }) {
            for b in (byDeriv[d.id] ?? []) where !userCovered.contains(where: { $0.start < b.end && b.start < $0.end }) { out.append(b) }
            userCovered += (byDeriv[d.id] ?? []).map { Interval($0.start, $0.end) }
        }
        var covered: [Interval] = []
        for d in derivs.filter({ $0.producer != "user" }).sorted(by: { $0.createdAt > $1.createdAt }) {
            for b in (byDeriv[d.id] ?? []).sorted(by: { $0.start < $1.start })
            where !userCovered.contains(where: { $0.start < b.end && b.start < $0.end }) {
                for piece in subtract(Interval(b.start, b.end), covered) where piece.end - piece.start >= 60 {
                    var c = b; c.start = piece.start; c.end = piece.end; out.append(c)
                }
            }
            covered.append(Interval(d.scopeStart, d.scopeEnd))
        }
        return out.sorted { $0.start < $1.start }
    }

    /// Plan blocks in effect over [from, to), with their stored columns (start/end clipped).
    public static func planRows(_ db: Database, from: Double, to: Double) throws -> [Row] {
        var derivs = try Row.fetchAll(db, sql: """
            SELECT d.id, d.producer, d.created_at, COALESCE(d.scope_start, min(p.start_at)) AS s, COALESCE(d.scope_end, max(p.end_at)) AS e
            FROM derivations d JOIN plan_blocks p ON p.derivation_id = d.id
            WHERE d.kind = 'plan' GROUP BY d.id HAVING s < ? AND e > ?
            """, arguments: [to, from]).map {
                PlanDeriv(id: $0["id"], producer: $0["producer"], createdAt: $0["created_at"], scopeStart: $0["s"], scopeEnd: $0["e"])
            }
        guard !derivs.isEmpty else { return [] }
        let marks = databaseQuestionMarks(count: derivs.count)
        // Every block of every plan touching the range: a newer plan's scope decides what older blocks keep.
        let all = try Row.fetchAll(db, sql: """
            SELECT p.*, s.done_at AS step_done_at, c.accepted, c.at AS choice_at
            FROM plan_blocks p JOIN derivations origin ON origin.id=p.derivation_id
            LEFT JOIN next_steps s ON s.id = p.next_step_id
            LEFT JOIN plan_choices c ON c.block_id=p.id
            LEFT JOIN project_briefs brief ON brief.sphere_id=coalesce(p.sphere_id,s.sphere_id)
            LEFT JOIN spheres line ON line.id=coalesce(p.sphere_id,s.sphere_id)
            WHERE p.derivation_id IN (\(marks))
              AND coalesce(c.accepted,1)=1
              -- Supersede only outstanding AI suggestions for this task. Keep
              -- earlier history and all user-confirmed time boxes.
              AND (p.source='user' OR c.accepted=1 OR s.hint_by IS NOT 'user' OR s.hint_at IS NULL
                   OR p.end_at <= s.hint_at OR (origin.created_at >= s.hint_at AND NOT EXISTS (
                      SELECT 1 FROM todo_intents i WHERE i.step=s.id AND i.state!='schedule')))
              AND (p.source='user' OR (
                (brief.waiting IS NULL OR brief.waiting='' OR p.end_at <= brief.updated_at OR c.accepted=1) AND
                (line.status IS NOT 'archived' OR p.end_at <= line.completed_at)
                AND (s.dropped_at IS NULL OR p.end_at <= s.dropped_at)
                -- A legacy replan sometimes lost the archived line ID but kept its slot and title.
                -- Unlinked time boxes with no such predecessor remain valid.
                AND (p.sphere_id IS NOT NULL OR p.next_step_id IS NOT NULL OR NOT EXISTS (
                    SELECT 1 FROM plan_blocks prior JOIN spheres old ON old.id=prior.sphere_id
                    WHERE prior.start_at=p.start_at AND prior.title=p.title AND old.status='archived'
                    AND p.end_at > old.completed_at
                ))
              ))
            """, arguments: StatementArguments(derivs.map(\.id)))
        let byID = Dictionary(all.map { ($0["id"] as String, $0) }, uniquingKeysWith: { a, _ in a })
        // Pin only the accepted block. The remainder of its AI plan stays replaceable.
        var rows: [PlanRow] = []
        for row in all {
            var block = PlanRow(id: row["id"], derivationId: row["derivation_id"], start: row["start_at"], end: row["end_at"])
            if (row["accepted"] as Bool?) == true {
                block.derivationId = "accepted:" + block.id
                derivs.append(PlanDeriv(id: block.derivationId, producer: "user", createdAt: row["choice_at"],
                                        scopeStart: block.start, scopeEnd: block.end))
            }
            rows.append(block)
        }
        let resolved = resolvePlan(derivs, rows)
        return resolved.compactMap { r -> Row? in
            let s = max(r.start, from), e = min(r.end, to)
            guard e - s >= 60, let src = byID[r.id] else { return nil }
            var dict = Dictionary(uniqueKeysWithValues: src.columnNames.map { ($0, src[$0] as DatabaseValue) })
            dict["start_at"] = s.databaseValue; dict["end_at"] = e.databaseValue
            return Row(dict)
        }
    }

    // MARK: Derivation resolution (pure)

    public struct Interval: Sendable, Equatable {
        public var start: Double; public var end: Double
        public init(_ s: Double, _ e: Double) { start = s; end = e }
    }

    /// `a` minus the union of `cover`.
    public static func subtract(_ a: Interval, _ cover: [Interval]) -> [Interval] {
        var parts = [a]
        for c in cover where c.end > a.start && c.start < a.end {
            if parts.isEmpty { break }
            parts = parts.flatMap { p -> [Interval] in
                if c.end <= p.start || c.start >= p.end { return [p] }
                var out: [Interval] = []
                if c.start > p.start { out.append(Interval(p.start, c.start)) }
                if c.end < p.end { out.append(Interval(c.end, p.end)) }
                return out
            }
        }
        return parts.filter { $0.end - $0.start > 0.5 }
    }

    public static func precedence(_ producer: String) -> Int {
        switch producer { case "user": 3; case "daydream": 2; case "ai_quick": 1; default: 0 }
    }
    /// A line claim the user confirmed (认领) ranks above every other ai_quick pass, however much newer (a later
    /// keyframe or subtitle batch can't take the time back), and above daydream. Direct edits still win.
    static func rank(_ d: DerivRow) -> Double {
        if d.producer == CodexReplay.source { return 2.25 } // below claims and direct edits
        return Double(precedence(d.producer)) + (d.coversRunsOnly && d.producer == "ai_quick" ? 1.5 : 0)
    }

    public struct RunRow: Sendable, Equatable, Codable {
        public var id: String
        public var derivationId: String
        public var start: Double
        public var end: Double
        public var sphereId: String?
        public var isSwitch: Bool
        public var activityKind: ActivityKind? = nil
        public var delegationID: String? = nil
        public var candidateID: String? = nil
        public var label: String?
        public init(id: String, derivationId: String, start: Double, end: Double, sphereId: String?, isSwitch: Bool, label: String?) {
            self.id = id; self.derivationId = derivationId; self.start = start; self.end = end
            self.sphereId = sphereId; self.isSwitch = isSwitch; self.label = label
        }
    }

    public struct DerivRow: Sendable, Equatable {
        public var id: String; public var producer: String; public var createdAt: Double
        public var scopeStart: Double; public var scopeEnd: Double
        /// A line claim: it owns only the stretches it wrote, not its whole scope (the gaps between them
        /// keep their earlier attribution).
        public var coversRunsOnly = false
        public init(id: String, producer: String, createdAt: Double, scopeStart: Double, scopeEnd: Double, coversRunsOnly: Bool = false) {
            self.id = id; self.producer = producer; self.createdAt = createdAt; self.scopeStart = scopeStart; self.scopeEnd = scopeEnd
            self.coversRunsOnly = coversRunsOnly
        }
    }

    /// Effective attribution: higher-precedence (then newer) derivations own their scope; older ones
    /// only fill what is not yet covered. Nothing is deleted — superseded rows just aren't shown.
    public static func resolveRuns(_ derivs: [DerivRow], _ runs: [RunRow]) -> [(RunRow, String)] {
        let ordered = derivs.sorted { (rank($0), $0.createdAt) > (rank($1), $1.createdAt) }
        let byDeriv = Dictionary(grouping: runs, by: \.derivationId)
        var covered: [Interval] = []
        var out: [(RunRow, String)] = []
        for d in ordered {
            for r in byDeriv[d.id] ?? [] {
                for piece in subtract(Interval(r.start, r.end), covered) {
                    var c = r
                    if piece.start != r.start { c.isSwitch = false }
                    c.start = piece.start; c.end = piece.end
                    out.append((c, d.producer))
                }
            }
            if d.coversRunsOnly { covered += (byDeriv[d.id] ?? []).map { Interval($0.start, $0.end) } }
            else { covered.append(Interval(d.scopeStart, d.scopeEnd)) }
        }
        return out.sorted { $0.0.start < $1.0.start }
    }

    /// Switches between project lines: a run the attribution marked as a switch counts when it is on a project line
    /// and the last project line before it was a different one. Going to chores, 休息/娱乐 or unattributed and back
    /// to the same project is not a switch.
    static func projectSwitches(_ runs: [RunRow], isProject: (String?) -> Bool) -> Int {
        var prev: String?, n = 0
        for r in runs.sorted(by: { $0.start < $1.start }) where isProject(r.sphereId) {
            if r.isSwitch, let p = prev, p != r.sphereId { n += 1 }
            prev = r.sphereId
        }
        return n
    }

    /// Continuous stretches. Same sphere continues across gaps/away shorter than `breakGap`.
    public static func streaks(_ runs: [RunRow]) -> [Streak] {
        var out: [Streak] = []
        var cur: (start: Double, end: Double, sphere: String)?
        for r in runs.sorted(by: { $0.start < $1.start }) {
            let away = !isWork(r.sphereId)
            if away {
                if r.label == "私人活动" || r.end - r.start >= breakGap, let c = cur { out.append(.init(start: .init(timeIntervalSince1970: c.start), end: .init(timeIntervalSince1970: c.end), sphereId: c.sphere)); cur = nil }
                continue
            }
            let s = r.sphereId!
            if let c = cur, c.sphere == s, r.start - c.end < breakGap {
                cur = (c.start, max(c.end, r.end), s)
            } else {
                if let c = cur { out.append(.init(start: .init(timeIntervalSince1970: c.start), end: .init(timeIntervalSince1970: c.end), sphereId: c.sphere)) }
                cur = (r.start, r.end, s)
            }
        }
        if let c = cur { out.append(.init(start: .init(timeIntervalSince1970: c.start), end: .init(timeIntervalSince1970: c.end), sphereId: c.sphere)) }
        return out
    }

    /// Stored attribution for [from, to): derivations in effect (undone line claims left out) and the
    /// resolved runs clipped to the range, with their producer.
    public static func storedResolved(_ db: Database, from: Double, to: Double, includeDaydream:Bool = true) throws -> ([DerivRow], [(RunRow, String)]) {
        let derivs = try Row.fetchAll(db, sql: """
            SELECT id, producer, created_at, scope_start, scope_end, note FROM derivations
            WHERE kind = 'attribution' AND scope_start < ? AND scope_end > ?
              \(includeDaydream ? "" : "AND producer != 'daydream'") AND \(LineClaims.inEffectSQL("derivations"))
              AND NOT EXISTS (SELECT 1 FROM undone_corrections WHERE batch=derivations.note)
            """, arguments: [to, from]).map {
                let note: String? = $0["note"]
                let producer: String = $0["producer"]
                let workspace = producer == "rule" && note == CodexReplay.version
                return DerivRow(id: $0["id"], producer: workspace ? CodexReplay.source : producer, createdAt: $0["created_at"],
                                scopeStart: $0["scope_start"], scopeEnd: $0["scope_end"],
                                coversRunsOnly: workspace || note?.hasPrefix(LineClaims.notePrefix) == true)
            }
        guard !derivs.isEmpty else { return ([], []) }
        let marks = databaseQuestionMarks(count: derivs.count)
        let runs = try Row.fetchAll(db, sql: """
            SELECT * FROM attributed_runs WHERE derivation_id IN (\(marks)) AND end_at > ? AND start_at < ?
            """, arguments: StatementArguments(derivs.map(\.id) + [from, to])).map {
                RunRow(id: $0["id"], derivationId: $0["derivation_id"], start: $0["start_at"], end: $0["end_at"],
                       sphereId: $0["sphere_id"], isSwitch: ($0["is_switch"] as Int? ?? 0) != 0, label: $0["label"])
            }
        let resolved: [(RunRow, String)] = resolveRuns(derivs, runs).compactMap { pair in
            var (r, p) = pair
            r.start = max(r.start, from); r.end = min(r.end, to)
            return r.end > r.start ? (r, p) : nil
        }
        return (derivs, resolved)
    }

    // MARK: Snapshot

    /// The day holding `now` (or `period`, for a day not yet started), as of `now`.
    public static func snapshot(_ db: Database, now: Date, period given: DayPeriod? = nil) throws -> TodaySnapshot {
        try snapshot(db, now: now, period: given, cache: nil)
    }

    static func snapshot(_ db: Database, now: Date, period given: DayPeriod?, cache: RuleAttribution.Cache?) throws -> TodaySnapshot {
        let t = try timeline(db, now: now, period: given, cache: cache)
        let cards = try cards(db, timeline: t)
        let items = try inboxSection(db, period: t.period, now: now, allSpheres: t.allSpheres, doneByEntry: cards.doneByEntry)
        let jobs = try Row.fetchOne(db, sql: """
            SELECT count(*) AS pending, count(CASE WHEN kind = 'quick_tidy' AND status = 'running' THEN 1 END) AS tidy
            FROM jobs WHERE status IN ('queued','running')
            """)
        var snap = TodaySnapshot(
            day: t.day, now: now, dayStart: t.period.start, plan: t.plan, actual: t.actual, streaks: t.streaks, stats: t.stats,
            active: cards.active, shelved: cards.shelved,
            proposedCount: items.proposed.count, proposed: items.proposed,
            pendingJobs: jobs?["pending"] ?? 0,
            untidied: try Int.fetchOne(db, sql: "SELECT count(*) FROM entries WHERE id NOT IN (SELECT entry_id FROM entry_tidies)") ?? 0,
            tidyRunning: (jobs?["tidy"] as Int? ?? 0) > 0,
            recent: items.recent,
            hasDaydreamReport: try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM daydream_reports)") ?? false,
            focus: cards.focus, band: nil)
        if given == nil {
            snap.matterLinks = try ProjectMatter.links(db)
            snap.projectMemory = try ProjectProgress.memory(db,at:now,dayStart:t.period.start)
        }
        snap.hierarchy = t.hierarchy
        snap.directStats = t.direct
        snap.perSphere = t.perSphere
        snap.briefs = try ProjectBrief.active(db)
        snap.pendingFocus = cards.pendingFocus
        snap.dayEnd = t.period.end
        snap.todos = try todos(db, timeline: t)
        snap.inbox = items.inbox
        snap.upcoming = items.upcoming
        snap.markers = try markers(db, period: t.period, from: t.period.start, to: t.planTo, now: now, plan: t.plan, waking: t.waking?.periods)
        snap.runs = t.runs
        snap.dayLines = cards.dayLines
        snap.checks = cards.checks
        snap.claims = try LineClaims.suggestions(db, dayStart: t.period.start, activeIDs: Set(snap.allActiveCards.map(\.id)))
        let done = t.allSpheres.filter { $0.completedAt != nil }.sorted { $0.completedAt! > $1.completedAt! }
        snap.completedCount = done.count
        snap.completed = done.prefix(TodaySnapshot.completedShown).map {
            CompletedSphere(id: $0.id, name: $0.name, completedAt: Date(timeIntervalSince1970: $0.completedAt!))
        }
        return snap
    }
}
