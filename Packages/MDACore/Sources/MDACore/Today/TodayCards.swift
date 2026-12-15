import Foundation
import GRDB

extension TodayReader {
    struct Cards {
        let active: [SphereCard]
        let dayLines: [SphereCard]
        let shelved: [ShelvedSphere]
        let checks: [SphereCheck]
        let focus: FocusBlockState?
        let pendingFocus: FocusBlockState?
        let doneByEntry: [String: [DoneStep]]
    }

    static func cards(_ db: Database, timeline t: Timeline) throws -> Cards {
        let allSpheres = t.allSpheres, color = t.color, current = t.current
        let d0 = t.period.start, d1 = t.period.upper
        let work = t.runs.filter { isWork($0.sphereId) }
        let spheres = allSpheres.filter { $0.status != .archived }
        let steps = try Row.fetchAll(db, sql: """
            SELECT id, sphere_id, text, when_hint, hint_by FROM next_steps WHERE done_at IS NULL AND dropped_at IS NULL AND sphere_id IS NOT NULL ORDER BY created_at
            """)
        var nextStep: [String: String] = [:]
        var nextStepID: [String: String] = [:]
        let held = try TodoTiming.deferredIDs(db)
        for r in steps where !held.contains(r["id"]) { nextStep[r["sphere_id"]] = r["text"]; nextStepID[r["sphere_id"]] = r["id"] }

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

        func visible(_ card: SphereCard) -> Bool {
            card.plannedSeconds > 0 || card.actualSeconds > 0 || !card.doneSteps.isEmpty || card.children.contains(where: visible)
        }
        func card(_ s: Sphere) -> SphereCard {
            let stats = s.parentID == nil ? t.perSphere[s.id] : t.direct[s.id]
            let members = t.hierarchy.directChildren(s.id)
            let scope: SphereScope = s.parentID == nil ? .group(s.id) : .direct(s.id)
            let assisted = t.hierarchy.select(work, in: scope, by: \.sphereId)
                .filter { $0.delegationID != nil }.reduce(0.0) { $0 + $1.end - $1.start }
            let inactive = Dictionary(uniqueKeysWithValues: members.filter { $0.status != .active }.map { ($0.id, $0.name) })
            let children = members.map(card).filter { $0.status == "active" || visible($0) }
            let stretches = s.parentID == nil ? t.streaks : t.directStreaks
            return SphereCard(id: s.id, name: s.name, colorToken: color[s.id] ?? "s1", isCurrent: current == s.id || children.contains(where: \.isCurrent),
                       nextStep: s.status == .archived ? nil : nextStep[s.id], nextStepID: s.status == .archived ? nil : nextStepID[s.id],
                       plannedSeconds: stats?.plannedSeconds ?? 0,
                       actualSeconds: isWork(s.id) ? stats?.actualSeconds ?? 0 : 0,
                       longestRunSeconds: stats?.longestRunSeconds ?? 0,
                       switchAways: stats?.switchAways ?? 0, status: s.status.rawValue, doneSteps: doneBySphere[s.id] ?? [],
                       runSeconds: stretches.filter { $0.sphereId == s.id }.map { $0.end.timeIntervalSince($0.start) },
                       claimedSeconds: work.filter { $0.sphereId == s.id && t.confirmedClaims.contains($0.derivationId) }.reduce(0) { $0 + $1.end - $1.start },
                       assistedSeconds: assisted, parentID: s.parentID, children: children, inactiveChildren: inactive, directSeconds: t.direct[s.id]?.actualSeconds ?? 0)
        }
        let active = spheres.filter { $0.status == .active && $0.parentID == nil }.prefix(SphereStore.maxActive).map(card)
        let dayLines = allSpheres.filter { $0.status != .active && $0.parentID == nil }.map(card)
            .filter(visible)
            .sorted { $0.actualSeconds > $1.actualSeconds }
        let names = Dictionary(uniqueKeysWithValues: allSpheres.map { ($0.id, $0.name) })
        let checks = try Row.fetchAll(db, sql: """
            SELECT c.* FROM sphere_checks c JOIN spheres s ON s.id = c.sphere_id
            WHERE c.resolved_at IS NULL AND s.status IN ('active','shelved') ORDER BY c.created_at DESC
            """).map { r in
                SphereCheck(id: r["id"], sphereId: r["sphere_id"], sphereName: names[r["sphere_id"] as String] ?? "?", kind: r["kind"],
                            evidence: r["evidence"], createdAt: Date(timeIntervalSince1970: r["created_at"]))
            }
        let shelved = spheres.filter { $0.status == .shelved }.map { ShelvedSphere(id: $0.id, name: $0.name, unseen: $0.shelvedUnseen, parentID: $0.parentID) }

        // Only an explicit commitment may collapse the widget.
        let nowFocus: (TimelineBlock, FocusBlockState)? = t.currentFocus.map { b in
            let s = spheres.first { $0.id == b.sphereId }
            return (b, FocusBlockState(sphereName: s?.name ?? "专注", colorToken: b.colorToken ?? "s1", title: b.title,
                                       nextStep: b.sphereId.flatMap { nextStep[$0] }, start: b.start, end: b.end, blockID: b.id))
        }
        let agreed = nowFocus?.0.suggested == false
        let focus = agreed ? nowFocus?.1 : nil
        let pendingFocus = agreed ? nil : nowFocus?.1
        return Cards(active: Array(active), dayLines: dayLines, shelved: shelved, checks: checks,
                     focus: focus, pendingFocus: pendingFocus, doneByEntry: doneByEntry)
    }

    static func todos(_ db: Database, timeline t: Timeline) throws -> [TodoItem] {
        let nowU = t.now.unix, plan = t.plan, color = t.color
        let names = Dictionary(uniqueKeysWithValues: t.allSpheres.map { ($0.id, $0.name) })
        // Every open to-do (lines archived or finished left out), with its block in this period if it has one.
        let tracking=Dictionary(uniqueKeysWithValues:try FollowUp.active(db).map{($0.step,$0)})
        let lastAttempt = try Replan.lastAttempt(db)
        let running = try Bool.fetchOne(db,sql:"SELECT EXISTS(SELECT 1 FROM jobs WHERE kind='replan' AND status IN ('queued','running'))") == true
        let blockFor = Dictionary(plan.filter { $0.nextStepID != nil && $0.end.unix > nowU }.map { ($0.nextStepID!, $0) }, uniquingKeysWith: { a, _ in a })
        return try Row.fetchAll(db, sql: """
            SELECT n.id, n.text, n.sphere_id, n.created_at, n.estimate_min, n.when_hint, n.hint_by, n.hint_at, i.state, i.explanation, i.review, i.raw FROM next_steps n LEFT JOIN todo_intents i ON i.step=n.id LEFT JOIN spheres s ON s.id = n.sphere_id
            WHERE n.done_at IS NULL AND n.dropped_at IS NULL AND (n.sphere_id IS NULL OR s.status IN ('active','shelved','proposed'))
            ORDER BY n.created_at
            """).map { r in
            let sid: String? = r["sphere_id"]
            let b = blockFor[r["id"]]
            let timing = (r["state"] as String?).flatMap(TodoTiming.State.init)
            return TodoItem(id: r["id"], text: r["text"], sphereId: sid, sphereName: sid.flatMap { names[$0] }, colorToken: sid.flatMap { color[$0] },
                            createdAt: Date(timeIntervalSince1970: r["created_at"]), scheduledStart: b?.start, scheduledEnd: b?.end,
                            suggested: b?.suggested ?? false, reason: b?.reason, whenHint: r["when_hint"], hintByUser: (r["hint_by"] as String?) == "user",
                            followUp: tracking[r["id"]], estimateMinutes:r["estimate_min"], timing: timing, timingDetail: r["explanation"], reviewAt: (r["review"] as Double?).map(Date.init(timeIntervalSince1970:)),
                            originalRequest: r["raw"], awaitingReplan: (r["hint_by"] as String?) == "user" && (timing == nil || timing == .schedule) &&
                                (r["hint_at"] as Double?).map { $0 > lastAttempt || (running && $0 >= lastAttempt-300) } == true)
        }
    }
}
