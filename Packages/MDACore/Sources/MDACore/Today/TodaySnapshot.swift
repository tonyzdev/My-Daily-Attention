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
    public static func ids(_ spheres: [Sphere]) -> Set<String> { Set(spheres.filter { $0.name.contains("杂务") }.map(\.id)) }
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
}

public struct TidiedItem: Sendable, Equatable, Identifiable {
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
    public var answer: String? = nil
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
    /// Keyed by sphere id. Used by the daydream reconciliation.
    public var perSphere: [String: SphereDayStats] = [:]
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
    static func markers(_ db: Database, period p: DayPeriod, from: Date, to: Date, now: Date, plan: [TimelineBlock]) throws -> [TimelineMarker] {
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
            let present = WakingPeriods.merge(try WakingPeriods.presence(db, from: n - 72 * 3600).filter { $0.0 < n }.map { ($0.0, min($0.1, n)) })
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
            let cur = try WakingPeriods.period(db, for: now, now: now)
            ctx = ReminderPolicy.Context(now: now, presence: (present.last?.1 ?? 0) >= n - SecretaryState.presentWithin ? .atComputer : .away,
                                         present: present, periodStart: cur.start, focusEnd: nil, blockEnds: ends,
                                         blocks: plan.map { (start: $0.start, end: $0.end) },
                                         afterWakeMin: min(max(m, ReminderPolicy.afterWakeRange.lowerBound), ReminderPolicy.afterWakeRange.upperBound),
                                         minSleep: try WakingPeriods.config(db).minSleep)
            if try WakingPeriods.mode(db) == .waking { periods = try WakingPeriods.all(db, now: max(n, try WakingPeriods.horizon(db) ?? 0)) }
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
            FROM plan_blocks p LEFT JOIN next_steps s ON s.id = p.next_step_id
            LEFT JOIN plan_choices c ON c.block_id=p.id
            LEFT JOIN project_briefs brief ON brief.sphere_id=coalesce(p.sphere_id,s.sphere_id)
            LEFT JOIN spheres line ON line.id=coalesce(p.sphere_id,s.sphere_id)
            WHERE p.derivation_id IN (\(marks))
              AND coalesce(c.accepted,1)=1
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
        for c in cover {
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
    static func rank(_ d: DerivRow) -> Double { Double(precedence(d.producer)) + (d.coversRunsOnly && d.producer == "ai_quick" ? 1.5 : 0) }

    public struct RunRow: Sendable, Equatable, Codable {
        public var id: String
        public var derivationId: String
        public var start: Double
        public var end: Double
        public var sphereId: String?
        public var isSwitch: Bool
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
    public static func storedResolved(_ db: Database, from: Double, to: Double) throws -> ([DerivRow], [(RunRow, String)]) {
        let derivs = try Row.fetchAll(db, sql: """
            SELECT id, producer, created_at, scope_start, scope_end, note FROM derivations
            WHERE kind = 'attribution' AND scope_start < ? AND scope_end > ? AND \(LineClaims.inEffectSQL("derivations"))
              AND NOT EXISTS (SELECT 1 FROM undone_corrections WHERE batch=derivations.note)
            """, arguments: [to, from]).map {
                DerivRow(id: $0["id"], producer: $0["producer"], createdAt: $0["created_at"],
                         scopeStart: $0["scope_start"], scopeEnd: $0["scope_end"],
                         coversRunsOnly: ($0["note"] as String?)?.hasPrefix(LineClaims.notePrefix) ?? false)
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
        // Resolving the day and predicting its end use the same activity horizon.
        let periods: [DayPeriod]?
        let p: DayPeriod
        if let given {
            periods = nil
            p = given
        } else if try WakingPeriods.mode(db) == .waking {
            let horizon = max(now.unix, try WakingPeriods.horizon(db) ?? 0)
            let all = try WakingPeriods.all(db, now: horizon)
            periods = all
            p = WakingPeriods.period(for: now, in: all)
        } else {
            periods = nil
            p = .calendar(for: now)
        }
        let d0 = p.start
        let d1 = p.upper
        let day = p.day
        let nowU = now.unix

        let allSpheres = try Sphere.fetchAll(db, sql: "SELECT * FROM spheres ORDER BY slot, created_at")
        let spheres = allSpheres.filter { $0.status != .archived }
        var color: [String: String] = [:]
        for s in allSpheres {
            switch s.status {
            case .active: color[s.id] = s.color ?? SphereStore.activeColors[min(max(s.slot ?? 0, 0), SphereStore.maxActive - 1)]
            default: color[s.id] = s.color ?? "s4"
            }
        }
        color[Leisure.id] = Leisure.colorToken

        // Plan: resolved by time span over the period (user > newest AI; a re-plan replaces only what it covers).
        func block(_ r: Row) -> TimelineBlock {
            let sid: String? = r["sphere_id"]
            return TimelineBlock(id: r["id"], lane: .plan, start: Date(timeIntervalSince1970: r["start_at"]),
                                 end: Date(timeIntervalSince1970: r["end_at"]), sphereId: sid,
                                 colorToken: sid.flatMap { color[$0] }, title: r["title"], isAway: false,
                                 source: r["source"], isFocus: (r["is_focus"] as Int? ?? 0) != 0,
                                 doneEarly: (r["step_done_at"] as Double?).map { $0 < r["start_at"] } ?? false,
                                 stepDone: (r["step_done_at"] as Double?) != nil,
                                 suggested: (r["source"] as String) != "user" && (r["accepted"] as Bool?) != true, reason: r["reason"], nextStepID: r["next_step_id"])
        }
        // An open period's plan stops at its (expected) sleep: the next period's plan isn't today's.
        let planTo = try WakingPeriods.planEnd(db, p, now: now, periods: periods)
        let plan = try planRows(db, from: d0.unix, to: planTo.unix).map(block)

        // Actual: resolve overlapping attribution derivations, clip to [dayStart, now].
        let (derivs, storedRuns) = try storedResolved(db, from: d0.unix, to: min(nowU, d1.unix))
        var resolved = storedRuns
        // Live tail after the last AI/daydream batch: rough rule attribution from raw segments (not stored).
        let tailFrom = max(d0.unix, derivs.filter { $0.producer != "rule" && $0.producer != "user" && !$0.coversRunsOnly }.map(\.scopeEnd).max() ?? d0.unix)
        if tailFrom < min(nowU, d1.unix) {
            let edits = storedRuns.filter { $0.1 == "user" }.map { Interval($0.0.start, $0.0.end) }
            for r in try RuleAttribution.runs(db, from: tailFrom, to: min(nowU, d1.unix), cache: cache) {
                for span in subtract(Interval(r.start, r.end), edits) {
                    var piece = r
                    piece.start = span.start
                    piece.end = span.end
                    resolved.append((piece, "rule_live"))
                }
            }
            resolved.sort { $0.0.start < $1.0.start }
        }
        let confirmedClaims = Set(derivs.filter(\.coversRunsOnly).map(\.id))
        resolved = try AttentionRules.apply(db, runs: resolved, from: d0.unix, to: min(nowU, d1.unix),
                                            claims: confirmedClaims, spheres: allSpheres)
        let effective = resolved.map(\.0)
        let actual = resolved.map { r, p in
            TimelineBlock(id: r.id + "@\(Int(r.start))", lane: .actual, start: .init(timeIntervalSince1970: r.start),
                          end: .init(timeIntervalSince1970: r.end), sphereId: r.sphereId,
                          colorToken: r.sphereId.flatMap { color[$0] }, title: r.label == "away" ? nil : r.label, isAway: r.label == "away",
                          source: confirmedClaims.contains(r.derivationId) ? "claim" : p, isFocus: false)
        }
        let streaks = streaks(effective)
        let chores = Chores.ids(allSpheres)
        /// A project line: work, and not the chores line.
        func isProject(_ sid: String?) -> Bool { isWork(sid) && !chores.contains(sid!) }

        // Stats (recorded values only).
        let work = effective.filter { isWork($0.sphereId) }
        let present = effective.filter { $0.label != "away" }
        let stats = DayStats(atComputerSeconds: present.reduce(0) { $0 + $1.end - $1.start },
                             longestRunSeconds: streaks.map { $0.end.timeIntervalSince($0.start) }.max() ?? 0,
                             switches: projectSwitches(effective, isProject: isProject))

        // Switch-aways: a switch run whose previous non-away run was on sphere X.
        var aways: [String: Int] = [:]
        var prev: String?
        for r in effective where isWork(r.sphereId) {
            if r.isSwitch, let p = prev, p != r.sphereId { aways[p, default: 0] += 1 }
            prev = r.sphereId
        }
        // "现在": the project line of the last 5 min; the chores line only when no project was on in that time.
        let lastFive = work.filter { nowU - $0.end < 300 }
        let current: String? = lastFive.last(where: { isProject($0.sphereId) })?.sphereId ?? lastFive.last?.sphereId

        let steps = try Row.fetchAll(db, sql: """
            SELECT id, sphere_id, text FROM next_steps WHERE done_at IS NULL AND dropped_at IS NULL AND sphere_id IS NOT NULL ORDER BY created_at
            """)
        var nextStep: [String: String] = [:]
        var nextStepID: [String: String] = [:]
        for r in steps { nextStep[r["sphere_id"]] = r["text"]; nextStepID[r["sphere_id"]] = r["id"] }

        // Steps ticked off on this day.
        var doneBySphere: [String: [DoneStep]] = [:]
        var doneByEntry: [String: [DoneStep]] = [:]
        for r in try Row.fetchAll(db, sql: """
            SELECT id, sphere_id, text, done_at, done_entry_id FROM next_steps
            WHERE done_at >= ? AND done_at < ? AND sphere_id IS NOT NULL ORDER BY done_at DESC
            """, arguments: [d0.unix, d1.unix]) {
            let d = DoneStep(id: r["id"], text: r["text"], at: Date(timeIntervalSince1970: r["done_at"]), saidEntryID: r["done_entry_id"])
            doneBySphere[r["sphere_id"], default: []].append(d)
            if let e = d.saidEntryID { doneByEntry[e, default: []].append(d) }
        }

        func card(_ s: Sphere) -> SphereCard {
            SphereCard(id: s.id, name: s.name, colorToken: color[s.id] ?? "s1", isCurrent: current == s.id,
                       nextStep: s.status == .archived ? nil : nextStep[s.id], nextStepID: s.status == .archived ? nil : nextStepID[s.id],
                       plannedSeconds: plan.filter { !$0.suggested && $0.sphereId == s.id }.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) },
                       actualSeconds: work.filter { $0.sphereId == s.id }.reduce(0) { $0 + $1.end - $1.start },
                       longestRunSeconds: streaks.filter { $0.sphereId == s.id }.map { $0.end.timeIntervalSince($0.start) }.max() ?? 0,
                       switchAways: aways[s.id] ?? 0, status: s.status.rawValue, doneSteps: doneBySphere[s.id] ?? [],
                       runSeconds: streaks.filter { $0.sphereId == s.id }.map { $0.end.timeIntervalSince($0.start) },
                       claimedSeconds: work.filter { $0.sphereId == s.id && confirmedClaims.contains($0.derivationId) }.reduce(0) { $0 + $1.end - $1.start })
        }
        let active = spheres.filter { $0.status == .active }.prefix(SphereStore.maxActive).map(card)
        let dayLines = allSpheres.filter { $0.status != .active }.map(card)
            .filter { $0.plannedSeconds > 0 || $0.actualSeconds > 0 || !$0.doneSteps.isEmpty }
            .sorted { $0.actualSeconds > $1.actualSeconds }
        let names = Dictionary(uniqueKeysWithValues: allSpheres.map { ($0.id, $0.name) })
        let checks = try Row.fetchAll(db, sql: """
            SELECT c.* FROM sphere_checks c JOIN spheres s ON s.id = c.sphere_id
            WHERE c.resolved_at IS NULL AND s.status IN ('active','shelved') ORDER BY c.created_at DESC
            """).map { r in
                SphereCheck(id: r["id"], sphereId: r["sphere_id"], sphereName: names[r["sphere_id"] as String] ?? "?", kind: r["kind"],
                            evidence: r["evidence"], createdAt: Date(timeIntervalSince1970: r["created_at"]))
            }
        let shelved = spheres.filter { $0.status == .shelved }.map { ShelvedSphere(id: $0.id, name: $0.name, unseen: $0.shelvedUnseen) }

        // Only an explicit commitment may collapse the widget.
        let nowFocus: (TimelineBlock, FocusBlockState)? = plan.first { !$0.stepDone && $0.isFocus && $0.start <= now && now < $0.end }.map { b in
            let s = spheres.first { $0.id == b.sphereId }
            return (b, FocusBlockState(sphereName: s?.name ?? "专注", colorToken: b.colorToken ?? "s1", title: b.title,
                                       nextStep: b.sphereId.flatMap { nextStep[$0] }, start: b.start, end: b.end, blockID: b.id))
        }
        let agreed = nowFocus?.0.suggested == false
        let focus = agreed ? nowFocus?.1 : nil
        let pendingFocus = agreed ? nil : nowFocus?.1

        // Latest tidy per entry (a later derivation supersedes an earlier one for the same entry).
        let latestTidy = """
            SELECT t.*, e.created_at AS e_at, f.filed_at, e.text AS e_text, e.url AS e_url, (e.url IS NOT NULL OR e.image_path IS NOT NULL) AS has_content, d.created_at AS d_at FROM entry_tidies t
            JOIN entries e ON e.id = t.entry_id JOIN derivations d ON d.id = t.derivation_id LEFT JOIN entry_filings f ON f.entry_id = e.id
            WHERE d.created_at = (SELECT max(d2.created_at) FROM entry_tidies t2 JOIN derivations d2 ON d2.id = t2.derivation_id
                                  WHERE t2.entry_id = t.entry_id)
            """
        let byID = Dictionary(uniqueKeysWithValues: allSpheres.map { ($0.id, $0) })
        var remindersByEntry: [String: [String: Date]] = [:]
        for r in try Row.fetchAll(db, sql: """
            SELECT r.entry_id, r.kind, r.due_at FROM reminders r JOIN entries e ON e.id = r.entry_id
            WHERE r.cancelled_at IS NULL AND e.created_at >= ? AND e.created_at < ?
            """, arguments: [d0.unix, d1.unix]) {
            remindersByEntry[r["entry_id"], default: [:]][r["kind"]] = Date(timeIntervalSince1970: r["due_at"])
        }
        // This day's pasted material only (browsing another day shows that day's).
        let recent = try Row.fetchAll(db, sql: latestTidy + " AND e.created_at >= ? AND e.created_at < ? ORDER BY e.created_at DESC LIMIT 3",
                                      arguments: [d0.unix, d1.unix]).map { r -> TidiedItem in
            let sid: String? = r["sphere_id"]
            let tags = (try? JSON.decode([String].self, r["tags"] as String? ?? "[]")) ?? []
            let eid: String = r["entry_id"]
            return TidiedItem(id: eid, at: Date(timeIntervalSince1970: r["e_at"]), title: r["title"] ?? "",
                              materialType: r["material_type"] ?? "other", sphereName: sid.flatMap { byID[$0]?.name },
                              sphereStatus: sid.flatMap { byID[$0]?.status.rawValue }, contentRead: !(r["has_content"] as Bool? ?? false) || !tags.contains("未读到内容"),
                              completed: doneByEntry[eid] ?? [],
                              intents: (try? JSON.decode([String].self, r["intents"] as String? ?? "[]")) ?? [],
                              answer: r["answer"],
                              remindAt: remindersByEntry[eid]?["remind"], dueAt: remindersByEntry[eid]?["deadline"],
                              inInbox: (r["filed_at"] as Double?) == nil)
        }
        let inbox = try Row.fetchAll(db, sql: latestTidy + " AND f.filed_at IS NULL ORDER BY e.created_at DESC LIMIT 50").map { r in
            InboxRow(id: r["entry_id"], at: Date(timeIntervalSince1970: r["e_at"]), title: r["title"] ?? "",
                     intents: (try? JSON.decode([String].self, r["intents"] as String? ?? "[]")) ?? [], text: (r["e_text"] as String?) ?? (r["e_url"] as String?))
        }
        // Reminders not yet notified, deadlines from yesterday on (an overdue one stays visible for a day).
        let upcoming = try Row.fetchAll(db, sql: """
            SELECT id, kind, text, due_at, trigger, held_reason FROM reminders WHERE cancelled_at IS NULL
              AND ((kind = 'remind' AND notified_at IS NULL) OR (kind = 'deadline' AND due_at >= ?)) ORDER BY due_at LIMIT 20
            """, arguments: [nowU - 86_400]).map {
            ReminderItem(id: $0["id"], kind: $0["kind"], text: $0["text"], due: Date(timeIntervalSince1970: $0["due_at"]),
                         trigger: $0["trigger"], held: $0["held_reason"])
        }
        var evidence: [String: [String]] = [:]
        for r in try Row.fetchAll(db, sql: latestTidy + " AND t.sphere_id IN (SELECT id FROM spheres WHERE status = 'proposed') ORDER BY e.created_at DESC") {
            evidence[r["sphere_id"], default: []].append(r["title"] ?? "")
        }
        let proposed = try spheres.filter { $0.status == .proposed }.map { ProposedSphere(id: $0.id, name: $0.name, evidence: Array((evidence[$0.id] ?? []).prefix(3)),
                                                                               reproposal: try LineProposals.note(db, sphere: $0.id)) }

        var perSphere: [String: SphereDayStats] = [:]
        for sid in Set(plan.filter { !$0.suggested }.compactMap(\.sphereId) + effective.compactMap(\.sphereId)) {
            perSphere[sid] = SphereDayStats(
                plannedSeconds: plan.filter { !$0.suggested && $0.sphereId == sid }.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) },
                actualSeconds: effective.filter { $0.sphereId == sid }.reduce(0) { $0 + $1.end - $1.start },
                longestRunSeconds: streaks.filter { $0.sphereId == sid }.map { $0.end.timeIntervalSince($0.start) }.max() ?? 0,
                switchAways: aways[sid] ?? 0)
        }

        var snap = TodaySnapshot(
            day: day, now: now, dayStart: d0, plan: plan, actual: actual, streaks: streaks, stats: stats,
            active: Array(active), shelved: shelved,
            proposedCount: proposed.count, proposed: proposed,
            pendingJobs: try Int.fetchOne(db, sql: "SELECT count(*) FROM jobs WHERE status IN ('queued','running')") ?? 0,
            untidied: try Int.fetchOne(db, sql: "SELECT count(*) FROM entries WHERE id NOT IN (SELECT entry_id FROM entry_tidies)") ?? 0,
            tidyRunning: try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM jobs WHERE kind = 'quick_tidy' AND status = 'running')") ?? false,
            recent: recent,
            hasDaydreamReport: try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM daydream_reports)") ?? false,
            focus: focus, band: nil)
        snap.perSphere = perSphere
        snap.briefs = try ProjectBrief.active(db)
        snap.pendingFocus = pendingFocus
        snap.dayEnd = p.end
        // Every open to-do (lines archived or finished left out), with its block in this period if it has one.
        let blockFor = Dictionary(plan.filter { $0.nextStepID != nil && $0.end.unix > nowU }.map { ($0.nextStepID!, $0) }, uniquingKeysWith: { a, _ in a })
        snap.todos = try Row.fetchAll(db, sql: """
            SELECT n.id, n.text, n.sphere_id, n.created_at, n.when_hint, n.hint_by FROM next_steps n LEFT JOIN spheres s ON s.id = n.sphere_id
            WHERE n.done_at IS NULL AND n.dropped_at IS NULL AND (n.sphere_id IS NULL OR s.status IN ('active','shelved','proposed'))
            ORDER BY n.created_at
            """).map { r in
            let sid: String? = r["sphere_id"]
            let b = blockFor[r["id"]]
            return TodoItem(id: r["id"], text: r["text"], sphereId: sid, sphereName: sid.flatMap { names[$0] }, colorToken: sid.flatMap { color[$0] },
                            createdAt: Date(timeIntervalSince1970: r["created_at"]), scheduledStart: b?.start, scheduledEnd: b?.end,
                            suggested: b?.suggested ?? false, reason: b?.reason, whenHint: r["when_hint"], hintByUser: (r["hint_by"] as String?) == "user")
        }
        snap.inbox = inbox
        snap.upcoming = upcoming
        snap.markers = try markers(db, period: p, from: d0, to: planTo, now: now, plan: plan)
        snap.runs = effective
        snap.dayLines = dayLines
        snap.checks = checks
        snap.claims = try LineClaims.suggestions(db, dayStart: d0, activeIDs: Set(active.map(\.id)))
        let done = allSpheres.filter { $0.completedAt != nil }.sorted { $0.completedAt! > $1.completedAt! }
        snap.completedCount = done.count
        snap.completed = done.prefix(TodaySnapshot.completedShown).map {
            CompletedSphere(id: $0.id, name: $0.name, completedAt: Date(timeIntervalSince1970: $0.completedAt!))
        }
        return snap
    }
}
