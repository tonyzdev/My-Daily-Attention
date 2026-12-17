import Foundation
import GRDB

extension TodayReader {
    struct InboxSection {
        let proposed: [ProposedSphere]
        let recent: [TidiedItem]
        let inbox: [InboxRow]
        let upcoming: [ReminderItem]
    }

    static func inboxSection(_ db: Database, period: DayPeriod, now: Date, allSpheres: [Sphere],
                             doneByEntry: [String: [DoneStep]]) throws -> InboxSection {
        let d0 = period.start, d1 = period.upper, nowU = now.unix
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
            return TidiedItem(correction: (r["correction"] as String?).flatMap { try? JSON.decode(RecentCorrection.self, $0) }, id: eid, at: Date(timeIntervalSince1970: r["e_at"]), title: r["title"] ?? "",
                              materialType: r["material_type"] ?? "other", sphereName: sid.flatMap { byID[$0]?.name },
                              sphereStatus: sid.flatMap { byID[$0]?.status.rawValue }, contentRead: !(r["has_content"] as Bool? ?? false) || !tags.contains("未读到内容"),
                              completed: doneByEntry[eid] ?? [],
                              intents: (try? JSON.decode([String].self, r["intents"] as String? ?? "[]")) ?? [],
                              originalText: r["e_text"],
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
        let proposed = try allSpheres.filter { $0.status == .proposed }.map { ProposedSphere(id: $0.id, name: $0.name, evidence: Array((evidence[$0.id] ?? []).prefix(3)),
                                                                               reproposal: try LineProposals.note(db, sphere: $0.id),
                                                                               suggestedParentID: try ParentProposal.suggestion(db, child: $0.id)) }

        return InboxSection(proposed: proposed, recent: recent, inbox: inbox, upcoming: upcoming)
    }
}
