import Foundation
import GRDB

extension TodayReader {
    struct Timeline {
        let period: DayPeriod
        let waking: (horizon: Double, periods: [DayPeriod])?
        let now: Date
        let allSpheres: [Sphere]
        let hierarchy: SphereHierarchy
        let color: [String: String]
        let planTo: Date
        let plan: [TimelineBlock]
        let actual: [TimelineBlock]
        let runs: [RunRow]
        let confirmedClaims: Set<String>
        let streaks: [Streak]
        let stats: DayStats
        let current: String?
        let perSphere: [String: SphereDayStats]
        let direct: [String: SphereDayStats]
        let directStreaks: [Streak]
        let projectRuns: [RunRow]

        var day: String { period.day }
        var currentFocus: TimelineBlock? {
            plan.first { !$0.stepDone && $0.isFocus && $0.start <= now && now < $0.end }
        }
        var lineNames: [String: String] {
            var names = Dictionary(uniqueKeysWithValues: allSpheres.map { ($0.id, $0.name) })
            names[Leisure.id] = Leisure.name
            return names
        }
    }

    static func plan(_ db: Database, period p: DayPeriod, now: Date,
                     periods: [DayPeriod]? = nil, color: [String: String] = [:]) throws -> (blocks: [TimelineBlock], end: Date) {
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
        let plan = try planRows(db, from: p.start.unix, to: planTo.unix).map(block)
        return (plan, planTo)
    }

    static func activity(_ db: Database, period p: DayPeriod, now: Date, allSpheres: [Sphere],
                         cache: RuleAttribution.Cache? = nil, includeDaydream:Bool = true) throws -> (resolved: [(RunRow, String)], claims: Set<String>) {
        let d0 = p.start, d1 = p.upper, nowU = now.unix
        // Actual: resolve overlapping attribution derivations, clip to [dayStart, now].
        let (derivs, storedRuns) = try storedResolved(db, from: d0.unix, to: min(nowU, d1.unix),includeDaydream:includeDaydream)
        var resolved = storedRuns
        // Live tail after the last AI/daydream batch: rough rule attribution from raw segments (not stored).
        let tailFrom = max(d0.unix, derivs.filter { $0.producer != "rule" && $0.producer != "user" && !$0.coversRunsOnly }.map(\.scopeEnd).max() ?? d0.unix)
        if tailFrom < min(nowU, d1.unix) {
            let edits = storedRuns.filter { $0.1 == "user" || $0.1 == CodexReplay.source }.map { Interval($0.0.start, $0.0.end) }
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
        let confirmedClaims = Set(derivs.filter { $0.coversRunsOnly && $0.producer != CodexReplay.source }.map(\.id))
        resolved = try AttentionRules.apply(db, runs: resolved, from: d0.unix, to: min(nowU, d1.unix),
                                            claims: confirmedClaims, spheres: allSpheres)
        resolved = try ActivityKinds.apply(db,runs:resolved,from:d0.unix,to:min(nowU,d1.unix),
                                           claims:confirmedClaims,spheres:allSpheres,excluded:AttentionRules.privateApps(db))
        resolved = try SkydiveStore.overlay(db, runs: resolved, from: d0.unix, to: min(nowU,d1.unix),
                                             claims: confirmedClaims, spheres: allSpheres)
        return (resolved, confirmedClaims)
    }

    // All queries run inside the caller's read transaction. No widget-only tables.
    static func timeline(_ db: Database, now: Date, period given: DayPeriod? = nil,
                         cache: RuleAttribution.Cache? = nil) throws -> Timeline {
        // Resolving the day and predicting its end use the same activity horizon.
        var waking: (horizon: Double, periods: [DayPeriod])?
        let p: DayPeriod
        if let given {
            p = given
        } else if try WakingPeriods.mode(db) == .waking {
            let horizon = max(now.unix, try WakingPeriods.horizon(db) ?? 0)
            let all = try WakingPeriods.all(db, now: horizon)
            waking = (horizon, all)
            p = WakingPeriods.period(for: now, in: all)
        } else {
            p = .calendar(for: now)
        }
        let nowU = now.unix

        let allSpheres = try Sphere.fetchAll(db, sql: "SELECT * FROM spheres ORDER BY slot, created_at")
        var color = Dictionary(uniqueKeysWithValues: allSpheres.map { ($0.id, $0.displayColorToken) })
        color[Leisure.id] = Leisure.colorToken

        let (plan, planTo) = try plan(db, period: p, now: now, periods: waking?.periods, color: color)
        let (resolved, confirmedClaims) = try activity(db, period: p, now: now, allSpheres: allSpheres, cache: cache)
        let effective = resolved.map(\.0)
        let actual = resolved.map { r, p in
            TimelineBlock(id: r.id + "@\(r.start)", lane: .actual, start: .init(timeIntervalSince1970: r.start),
                          end: .init(timeIntervalSince1970: r.end), sphereId: r.sphereId,
                          colorToken: r.sphereId.flatMap { color[$0] }, title: r.label == "away" ? nil : r.label, isAway: r.label == "away", activityKind:r.activityKind,
                          source: confirmedClaims.contains(r.derivationId) ? "claim" : p, isFocus: false)
        }
        // Project only the statistics. Corrections, claims, session identity and the timeline
        // continue to use the original line, even when browsing a day before grouping.
        let hierarchy = SphereHierarchy(allSpheres)
        var projectRuns = effective
        var projectPlan = plan
        if !hierarchy.parents.isEmpty {
            var previous: String?
            for i in projectRuns.indices {
                guard let id = projectRuns[i].sphereId, isWork(id) else { continue }
                let root = hierarchy.rootID(id)
                projectRuns[i].sphereId = root
                if previous == root { projectRuns[i].isSwitch = false }
                previous = root
            }
            for i in projectPlan.indices {
                if let id = plan[i].sphereId { projectPlan[i].sphereId = hierarchy.rootID(id) }
            }
        }
        let streaks = Self.streaks(projectRuns)
        let directStreaks = hierarchy.parents.isEmpty ? streaks : Self.streaks(effective)
        let chores = Chores.ids(allSpheres)
        /// A project line: work, and not the chores line.
        func isProject(_ sid: String?) -> Bool { isWork(sid) && !chores.contains(sid!) }

        // Stats (recorded values only).
        let work = effective.filter { isWork($0.sphereId) }
        let present = effective.filter { $0.label != "away" }
        let stats = DayStats(atComputerSeconds: present.reduce(0) { $0 + $1.end - $1.start },
                             longestRunSeconds: streaks.map { $0.end.timeIntervalSince($0.start) }.max() ?? 0,
                             switches: projectSwitches(projectRuns, isProject: isProject))

        // "现在": the project line of the last 5 min; the chores line only when no project was on in that time.
        let lastFive = work.filter { nowU - $0.end < 300 }
        let current: String? = lastFive.last(where: { isProject($0.sphereId) })?.sphereId ?? lastFive.last?.sphereId

        func metrics(_ effective: [RunRow], _ plan: [TimelineBlock], _ streaks: [Streak]) -> [String: SphereDayStats] {
            // Switch-aways: a switch run whose previous non-away run was on sphere X.
            var aways: [String: Int] = [:]
            var prev: String?
            for r in effective where isWork(r.sphereId) {
                if r.isSwitch, let p = prev, p != r.sphereId { aways[p, default: 0] += 1 }
                prev = r.sphereId
            }
            var perSphere: [String: SphereDayStats] = [:]
            for sid in Set(plan.filter { !$0.suggested }.compactMap(\.sphereId) + effective.compactMap(\.sphereId)) {
                perSphere[sid] = SphereDayStats(
                    plannedSeconds: plan.filter { !$0.suggested && $0.sphereId == sid }.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) },
                    actualSeconds: effective.filter { $0.sphereId == sid }.reduce(0) { $0 + $1.end - $1.start },
                    longestRunSeconds: streaks.filter { $0.sphereId == sid }.map { $0.end.timeIntervalSince($0.start) }.max() ?? 0,
                    switchAways: aways[sid] ?? 0)
            }
            return perSphere
        }
        let perSphere = metrics(projectRuns, projectPlan, streaks)
        let direct = hierarchy.parents.isEmpty ? perSphere : metrics(effective, plan, directStreaks)

        return Timeline(period: p, waking: waking, now: now, allSpheres: allSpheres, hierarchy: hierarchy, color: color, planTo: planTo,
                        plan: plan, actual: actual, runs: effective, confirmedClaims: confirmedClaims,
                        streaks: streaks, stats: stats, current: current, perSphere: perSphere,
                        direct: direct, directStreaks: directStreaks, projectRuns: projectRuns)
    }
}
