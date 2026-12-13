import Foundation
import GRDB

/// No system notification or focus stealing. Only one time-sensitive hint on the
/// widget, with all other events available on demand in the project panel.
public enum Intervention {
    public struct Moment: Sendable {
        public var present: Bool
        public var protected: Bool
        public var streak: Int
        public var returning: Bool
        public var current: String?

        public init(state: SecretaryState, snap: TodaySnapshot) {
            present = state.presence == .atComputer
            protected = snap.focus != nil || state.standing.contains { [.busy, .sleep, .away, .doing].contains($0.kind) }
            streak = state.currentStreakMin
            returning = state.lastLongAbsence.map { state.now.timeIntervalSince($0.end) < 300 } ?? false
            current = state.currentLineId
        }

        public func priority(_ phase: AgentPhase, sphere: String, waiting: Bool) -> Int {
            guard present, !protected, streak < 10 else { return 0 }
            let related = current == sphere
            guard returning || related || streak < 3 else { return 0 }
            switch phase {
            case .decision: return related ? 6 : 5
            case .blocked: return related ? 4 : 3
            case .completed: return waiting || returning || related ? 2 : 0
            case .ended: return waiting ? 1 : 0
            default: return 0
            }
        }
    }

    public struct Hint: Sendable, Equatable, Identifiable {
        public var id: String { activity.eventID }
        public let sphere: String
        public let activity: AgentActivity
        public let reason: String
    }

    public static func observe(_ db: Database, events: [AgentActivity], bindings: [String:String], snap: TodaySnapshot, quieter: Bool = false) throws -> Hint? {
        let now = snap.now
        var candidates: [(String, AgentActivity)] = []
        for event in events {
            guard let sphere = bindings[event.folder],
                  let linked = try Double.fetchOne(db, sql: "SELECT linked_at FROM project_folders WHERE path=? AND sphere_id=?", arguments: [event.folder,sphere]),
                  event.time.unix >= linked, event.time <= now else { continue }
            let phase = event.phase(at: now)
            if phase != .running && phase != .stale {
                // Only metadata goes to disk. No folder paths or agent prose in the history.
                try ProjectMemory.add(db, sphere: sphere, kind: .agent, text: event.client + " · " + phase.label,
                                      now: event.time, origin: event.client, id: sphere + ":" + event.eventID)
                if now.timeIntervalSince(event.time) < 86400 { candidates.append((sphere,event)) }
            }
        }
        guard !candidates.isEmpty else { return nil }
        if try WakingPeriods.mode(db) == .adaptive,
           try !DecisionHabits.settled(db,now:now,minutes:3) { return nil }
        let moment = Moment(state: try SecretaryState.compute(db, now: now), snap: snap)
        let last = try Double.fetchOne(db, sql: "SELECT max(shown) FROM agent_notices") ?? 0
        var best: Hint?
        var score = 0
        for (sphere,event) in candidates.sorted(by: { $0.1.time > $1.1.time }) {
            let row = try Row.fetchOne(db, sql: "SELECT * FROM agent_notices WHERE event=?", arguments: [event.eventID])
            guard (row?["acknowledged"] as Double?) == nil else { continue }
            let snooze: Double? = row?["deferred"]
            if let snooze, snooze > now.unix { continue }
            let shown: Double? = row?["shown"]
            let visible = shown.map { now.unix - $0 < 240 && snooze == nil } ?? false
            let interval:Double = quieter && event.phase != .decision && snooze == nil ? 2700 : 900
            if !visible && (now.unix - last < interval || (shown != nil && snooze == nil)) { continue }
            let waiting = snap.briefs[sphere]?.waiting.isEmpty == false
            var rank = moment.priority(event.phase, sphere: sphere, waiting: waiting || snooze != nil)
            guard rank > 0 else { continue }
            if visible { rank += 10 }
            guard rank > score else { continue }
            score = rank
            let reason = snooze != nil ? "稍后提醒已到" : moment.returning ? "刚回到电脑前" :
                moment.current == sphere ? "与当前项目相关" : waiting ? "这条线有等待项" : "可能需要你处理"
            best = Hint(sphere: sphere, activity: event, reason: reason)
        }
        return best
    }

    public enum Response: Sendable { case shown, later, seen }
    public static func respond(_ db: Database, event: String, sphere: String, response: Response, now: Date) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO agent_notices(event,sphere_id) VALUES (?,?)", arguments: [event,sphere])
        switch response {
        case .shown:
            try db.execute(sql: """
                UPDATE agent_notices SET shown=?,deferred=NULL WHERE event=? AND acknowledged IS NULL
                AND (shown IS NULL OR deferred <= ?) AND (deferred IS NULL OR deferred <= ?)
                """, arguments: [now.unix,event,now.unix,now.unix])
        case .later:
            try db.execute(sql: "UPDATE agent_notices SET deferred=? WHERE event=?", arguments: [now.unix + 1800,event])
        case .seen:
            try db.execute(sql: "UPDATE agent_notices SET acknowledged=?,deferred=NULL WHERE event=?", arguments: [now.unix,event])
        }
    }
}
