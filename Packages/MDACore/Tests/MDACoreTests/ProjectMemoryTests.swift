import Foundation
import GRDB
import Testing
@testable import MDACore

@Suite struct ProjectMemoryTests {
    let now = bj("2026-12-09 08:30")
    let folder = "/tmp/Research"

    @Test func groupedHistoryKeepsItsOriginalOwners() throws {
        let (store, parent) = try ReplanTests().fixture()
        let child = Sphere(name: "宠物互动 Demo", status: .active, slot: 1)
        try store.writer.write { db in
            try child.insert(db)
            try ProjectMemory.add(db, sphere: parent.id, kind: .decision, text: "探索方向", now: now)
            try ProjectMemory.add(db, sphere: child.id, kind: .progress, text: "完成交互", now: now.addingTimeInterval(1))
        }
        let lines = SphereStore(store)
        try lines.setParent(child.id, parentID: parent.id, now: now)
        try store.writer.read { db in
            let combined = try ProjectMemory.history(db, sphere: parent.id, includeChildren: true)
            #expect(combined.map(\.text) == ["完成交互", "探索方向"])
            #expect(combined.first?.childID == child.id)
            #expect(combined.first?.childName == child.name)
            #expect(try ProjectMemory.history(db, sphere: parent.id).count == 1)
            #expect(try ProjectMemory.context(db).joined().contains(parent.name + " › " + child.name))
        }
        try lines.setParent(child.id, parentID: nil, now: now)
        try store.writer.read { db throws in
            #expect(try ProjectMemory.history(db, sphere: parent.id, includeChildren: true).count == 1)
            #expect(try ProjectMemory.history(db, sphere: child.id).first?.text == "完成交互")
        }
    }

    @Test func versionedFactsStayScopedAndRetire() throws {
        let (store,line) = try ReplanTests().fixture()
        try store.writer.write { db in
            let brief = ProjectBrief(goal: "完成核对", waiting: "等材料")
            try brief.save(db, sphere: line.id, now: now)
            try brief.save(db, sphere: line.id, now: now)
            try ProjectBrief(goal: brief.goal).save(db, sphere: line.id, now: now.addingTimeInterval(1))
            try ProjectMemory.add(db, sphere: line.id, kind: .decision, text: "用统一样本", now: now)
            try ProjectMemory.add(db, sphere: line.id, kind: .blocker, text: "待审批", now: now, id: "b")
            try ProjectMemory.add(db, sphere: line.id, kind: .agent, text: "仅限本机", now: now)
            let history = try ProjectMemory.history(db, sphere: line.id)
            #expect(history.filter { $0.kind == .waiting }.count == 2)
            #expect(history.filter { $0.kind == .goal }.count == 1)
            let input = try Replan.prepare(db, now: now, reason: "复查").input.secretary ?? ""
            #expect(input.contains("用统一样本") && input.contains("待审批"))
            #expect(!input.contains("仅限本机") && !input.contains("等材料"))
            try ProjectMemory.retire(db, note: "b", now: now.addingTimeInterval(30))
            #expect(try !ProjectMemory.context(db).joined().contains("待审批"))
            #expect(try ProjectMemory.history(db, sphere: line.id).first { $0.id == "b" }?.retired == true)
        }
        try SphereStore(store).complete(line.id, now: now)
        #expect(try store.writer.read { try ProjectMemory.context($0) }.isEmpty)
    }

    @Test func contextBudgetPreservesFullLocalNotes() throws {
        let (store,line) = try ReplanTests().fixture()
        try store.writer.write { db in
            let value = String(repeating: "例", count: 10000)
            try ProjectBrief(goal: value, waiting: "等审批").save(db, sphere: line.id, now: now)
            try ProjectMemory.add(db, sphere: line.id, kind: .progress, text: value, now: now)
            let context = try ProjectBrief.context(db).joined(separator: "\n")
            #expect(context.contains("等审批") && context.contains("进展"))
            #expect(context.unicodeScalars.count <= 3600)
            #expect(try ProjectMemory.history(db, sphere: line.id).contains { $0.text == value })
        }
    }

    @Test func protectFocusAndReturnAtNaturalBreaks() throws {
        let (store,line) = try ReplanTests().fixture()
        try store.writer.read { db in
            let state = try SecretaryState.compute(db, now: now)
            var snap = try TodayReader.snapshot(db, now: now)
            var moment = Intervention.Moment(state: state, snap: snap)
            #expect(moment.priority(.running, sphere: line.id, waiting: true) == 0)
            #expect(moment.priority(.stale, sphere: line.id, waiting: true) == 0)
            moment.returning = false
            moment.current = nil
            #expect(moment.priority(.ended, sphere: line.id, waiting: false) == 0)
            #expect(moment.priority(.completed, sphere: line.id, waiting: false) == 0)
            moment.returning = true
            #expect(moment.priority(.completed, sphere: line.id, waiting: false) > 0)
            moment.streak = 10
            #expect(moment.priority(.decision, sphere: line.id, waiting: true) == 0)
            moment.present = false; moment.streak = 0
            #expect(moment.priority(.blocked, sphere: line.id, waiting: false) == 0)
            snap.focus = FocusBlockState(sphereName: line.name, colorToken: "s1", title: nil, nextStep: nil, start: now, end: now.addingTimeInterval(300))
            #expect(Intervention.Moment(state: state, snap: snap).priority(.decision, sphere: line.id, waiting: true) == 0)
        }
    }

    @Test func snoozeAndSeenSurviveRefreshAndDuplicateEvents() throws {
        let (store,line) = try ReplanTests().fixture()
        try ReplanTests().present(store,"2026-12-09 08:30","2026-12-09 09:10")
        let event = AgentActivity(client: "Claude",session: "a",folder: folder,phase: .decision,time: now,detail: "不应写入历史原文")
        let other = AgentActivity(client: "Codex",session: "b",folder: folder,phase: .blocked,time: now,detail: "不应写入历史原文")
        try store.writer.write { db in
            try ProjectMemory.link(db, sphere: line.id, path: folder, now: now)
            func hint(_ delay: Double, _ events: [AgentActivity]) throws -> Intervention.Hint? {
                let snap = try TodayReader.snapshot(db, now: now.addingTimeInterval(delay))
                return try Intervention.observe(db, events: events, bindings: ProjectMemory.folders(db), snap: snap)
            }
            #expect(try hint(0, [other,event])?.id == event.eventID)
            try Intervention.respond(db, event: event.eventID, sphere: line.id, response: .shown, now: now)
            #expect(try hint(250, [other,event]) == nil)
            try Intervention.respond(db, event: event.eventID, sphere: line.id, response: .later, now: now)
            #expect(try hint(1799, [event]) == nil)
            #expect(try hint(1801, [event])?.id == event.eventID)
            try Intervention.respond(db, event: event.eventID, sphere: line.id, response: .seen, now: now.addingTimeInterval(1802))
            #expect(try hint(1803, [event]) == nil)
            let notes = try ProjectMemory.history(db, sphere: line.id)
            #expect(notes.count == 2 && notes.allSatisfy { !$0.text.contains("原文") })
            try ProjectMemory.unlink(db, sphere: line.id, path: folder)
            #expect(try hint(1804, [other]) == nil)
        }
    }
}
