import Foundation
import GRDB
import Testing

@testable import MDACore

@Suite struct UnifiedCardsTests {
  @Test func foldedSummariesUseOneSourceAndExcludeSiblingsOnExpansion() {
    let parent = Sphere(id: "p", name: "Group", status: .active, slot: 0)
    var child = Sphere(id: "c", name: "Project", status: .active)
    child.parentID = parent.id
    let tree = SphereHierarchy([parent, child])
    let direct = ProjectProgress(
      line: "p", id: "ref-next", source: "test", phase: .next, actor: .unknown, time: Date(),
      detail: "next", destination: .nextStep("a"))
    let run = ProjectProgress(
      line: "c", id: "ref-running", source: "test", phase: .running, actor: .unknown, time: Date(),
      detail: "running", destination: .delegation)
    let decision = ProjectProgress(
      line: "c", id: "ref-approve", source: "test", phase: .decision, actor: .unknown,
      time: .distantPast, detail: "approve", destination: .project)
    let blank = ProjectProgress(
      line: "p", id: "ref-  ", source: "test", phase: .decision, actor: .unknown, time: Date(),
      detail: "  ", destination: .project)
    let items = [blank, run, direct, decision]
    #expect(ProjectProgress.select(items, card: "p", expanded: false, hierarchy: tree) == decision)
    #expect(ProjectProgress.select(items, card: "p", expanded: true, hierarchy: tree) == direct)
    #expect(ProjectProgress.select(items, card: "c", expanded: false, hierarchy: tree) == decision)
    #expect(ProjectProgress.select([run], card: "p", expanded: true, hierarchy: tree) == nil)
    #expect(
      ProjectProgress.select([run, direct], card: "p", expanded: false, hierarchy: tree) == run)
  }

  @Test(arguments: ["v21_verify_manual_timing", "v22_delegations"])
  func migrationAndAssistedTime(_ version: String) throws {
    let q = try DatabaseQueue()
    try Schema.migrator().migrate(q, upTo: version)
    try q.write { db in
      try db.execute(sql: "INSERT INTO settings(key,value) VALUES('kept','1')")
      if version == "v22_delegations" {
        try db.execute(
          sql: "INSERT INTO sky_links(id,source,revision,born) VALUES('existing','x','v',1)")
      }
    }
    let store = try AppDatabase(q)
    let now = bj("2026-12-15 15:00")
    let start = now.addingTimeInterval(-1800)
    let task = Delegation(
      id: "a", number: 1, title: "Verify", created: start.unix, changed: now.unix, phase: .success)
    try q.write { db throws -> Void in
      #expect(try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key='kept'") == "1")
      if version == "v22_delegations" {
        #expect(try String.fetchOne(db, sql: "SELECT id FROM sky_links") == "existing")
      }
      for (i, id) in ["p", "c"].enumerated() {
        try Sphere(id: id, name: id, status: .active, slot: i).insert(db)
      }
      try SegmentDraft(
        start: start, end: now, bundleID: "example", appName: "test", windowTitle: nil, url: nil,
        tabTitle: nil, event: "start", idleSeconds: nil, extra: [:]
      ).insert(db)
      let derivation = Derivation(
        kind: "attribution", producer: .aiQuick, scopeStart: start.unix, scopeEnd: now.unix)
      try derivation.insert(db)
      for (id, a, b) in [("p", 0, 600), ("c", 600, 1800)] {
        try db.execute(
          sql:
            "INSERT INTO attributed_runs (id,derivation_id,start_at,end_at,sphere_id,is_switch,label,segment_ids) VALUES (?,?,?,?,?,1,'run','[]')",
          arguments: [id, derivation.id, start.unix + Double(a), start.unix + Double(b), id])
      }
      let events = stride(from: 600, through: 1080, by: 10).map {
        SkydiveFrame.Event(at: start.unix + Double($0), task: task.id)
      }
      try SkydiveStore.ingest(db, .init(source: "local", tasks: [task], events: events))
      try SkydiveStore.assign(db, id: task.id, line: "c")
    }
    let lines = SphereStore(store)
    try lines.setParent("c", parentID: "p", now: now)
    let snap = try q.read { try TodayReader.snapshot($0, now: now) }
    let p = try #require(snap.active.first)
    #expect(p.actualSeconds == 1800)
    #expect(p.directSeconds == 600)
    #expect(p.children.first?.actualSeconds == 1200)
    #expect(p.assistedSeconds == 480)
    #expect(p.children.first?.assistedSeconds == 480)
    #expect(snap.stats.switches == 0)
    #expect(snap.stats.atComputerSeconds == 1800)
    try lines.setParent("c", parentID: nil, now: now)
    let split = try q.read { try TodayReader.snapshot($0, now: now) }
    #expect(split.runs == snap.runs)
    #expect(split.active.reduce(0) { $0 + $1.assistedSeconds } == 480)
  }
}
