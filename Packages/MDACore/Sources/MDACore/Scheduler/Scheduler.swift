import Foundation
import GRDB

/// One scheduler for every trigger: paste debounce (20 s), subtitle batches (every 20 min),
/// daydream (condition: after 22:00 & away ≥ 45 min, or manual), screenshot cleanup.
/// Trigger state is persisted, so a trigger missed while the Mac slept fires once on the next tick.
/// Actions should be cheap (typically: enqueue a job on `JobQueue`).
public actor Scheduler {
    public enum Rule: Sendable {
        /// Fires when `every` has elapsed since last fire. Missed periods collapse into one catch-up fire.
        case interval(every: TimeInterval)
        /// Fires `quiet` seconds after the last `notify`, if any event is pending.
        case debounce(quiet: TimeInterval)
        /// Fires when the predicate returns true (given now and last fire time).
        case condition(@Sendable (Date, Date?) async -> Bool)
    }

    public struct Trigger: Sendable {
        public var id: String
        public var rule: Rule
        public var action: @Sendable (Date) async throws -> Void
        public init(id: String, rule: Rule, action: @escaping @Sendable (Date) async throws -> Void) {
            self.id = id; self.rule = rule; self.action = action
        }
    }

    public struct State: Sendable, Equatable {
        public var lastFiredAt: Date?
        public var pendingSince: Date?
        public var lastEventAt: Date?
        public init(lastFiredAt: Date? = nil, pendingSince: Date? = nil, lastEventAt: Date? = nil) {
            self.lastFiredAt = lastFiredAt; self.pendingSince = pendingSince; self.lastEventAt = lastEventAt
        }
    }

    let db: AppDatabase
    private var triggers: [String: Trigger] = [:]
    private var order: [String] = []
    private var loop: Task<Void, Never>?
    public private(set) var lastErrors: [String: String] = [:]

    public init(db: AppDatabase) { self.db = db }

    public func register(_ t: Trigger) {
        if triggers[t.id] == nil { order.append(t.id) }
        triggers[t.id] = t
    }

    /// Pure due-check for interval/debounce rules (condition rules are evaluated in `tick`).
    public static func isDue(_ rule: Rule, state: State, now: Date) -> Bool {
        switch rule {
        case .interval(let every):
            guard let last = state.lastFiredAt else { return true }
            return now.timeIntervalSince(last) >= every
        case .debounce(let quiet):
            guard state.pendingSince != nil, let ev = state.lastEventAt else { return false }
            return now.timeIntervalSince(ev) >= quiet
        case .condition:
            return false
        }
    }

    /// Record an event for a debounce trigger (e.g. a paste).
    public func notify(_ id: String, at now: Date = Date()) async throws {
        try await db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO trigger_state (trigger_id, pending_since, last_event_at) VALUES (?, ?, ?)
                ON CONFLICT(trigger_id) DO UPDATE SET
                  pending_since = COALESCE(trigger_state.pending_since, excluded.pending_since),
                  last_event_at = excluded.last_event_at
                """, arguments: [id, now.unix, now.unix])
        }
    }

    public func state(_ id: String) async throws -> State {
        try await db.writer.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM trigger_state WHERE trigger_id = ?", arguments: [id]) else { return State() }
            func d(_ c: String) -> Date? { (row[c] as Double?).map(Date.init(timeIntervalSince1970:)) }
            return State(lastFiredAt: d("last_fired_at"), pendingSince: d("pending_since"), lastEventAt: d("last_event_at"))
        }
    }

    /// Evaluate all triggers once. Returns ids that fired.
    @discardableResult
    public func tick(now: Date = Date()) async -> [String] {
        var fired: [String] = []
        for id in order {
            guard let t = triggers[id] else { continue }
            let st = (try? await state(id)) ?? State()
            let due: Bool
            if case .condition(let pred) = t.rule { due = await pred(now, st.lastFiredAt) }
            else { due = Self.isDue(t.rule, state: st, now: now) }
            guard due else { continue }
            do {
                try await t.action(now)
                try await markFired(id, at: now)
                lastErrors[id] = nil
                fired.append(id)
            } catch {
                lastErrors[id] = "\(error)"
            }
        }
        return fired
    }

    /// Manual fire (e.g. "立即日梦" button), recorded like a scheduled fire.
    public func fireNow(_ id: String, now: Date = Date()) async throws {
        guard let t = triggers[id] else { return }
        try await t.action(now)
        try await markFired(id, at: now)
    }

    private func markFired(_ id: String, at now: Date) async throws {
        try await db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO trigger_state (trigger_id, last_fired_at) VALUES (?, ?)
                ON CONFLICT(trigger_id) DO UPDATE SET last_fired_at = excluded.last_fired_at, pending_since = NULL
                """, arguments: [id, now.unix])
        }
    }

    /// Tick every `period` seconds. Call `tick()` additionally on system wake.
    public func start(period: TimeInterval = 5) {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                try? await Task.sleep(for: .seconds(period))
            }
        }
    }

    public func stop() { loop?.cancel(); loop = nil }
}

public enum TriggerID {
    public static let pasteTidy = "paste_tidy"
    public static let subtitleBatch = "subtitle_batch"
    public static let daydream = "daydream"
    public static let screenshotCleanup = "screenshot_cleanup"
    public static let llmResume = "llm_resume"
    public static let daydreamBackfill = "daydream_backfill"
    public static let wakingPeriods = "waking_periods"
    public static let replan = "replan"
}
