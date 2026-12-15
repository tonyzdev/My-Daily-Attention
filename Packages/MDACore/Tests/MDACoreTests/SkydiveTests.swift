import Foundation
import GRDB
import Testing

@testable import MDACore

@Suite struct SkydiveTests {
  func example(_ id: String = "A", title: String = "项目跟进") -> Delegation {
    Delegation(id: id, number: 1, title: title, created: 10, changed: 20, phase: .active)
  }
  @Test func liveReadOnlySwitchesAndAmbiguity() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let account = dir.appendingPathComponent("account")
    try FileManager.default.createDirectory(at: account, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = account.appendingPathComponent("primary.sqlite3")
    let writer = try DatabaseQueue(path: url.path)
    try await writer.write { db in
      try db.execute(
        sql: """
          PRAGMA user_version=4;
          CREATE TABLE history_session(singleton INTEGER, writer_pid INTEGER,confirmed INTEGER);
          INSERT INTO history_session VALUES(1,42,1);
          CREATE TABLE tasks(id INTEGER PRIMARY KEY,record BLOB);
          CREATE TABLE history_items(created REAL,kind TEXT,record BLOB);
          INSERT INTO tasks VALUES
           (1,'{"title":"","hidden":false,"source":"spoken_summary","state":"active","created":1}'),
           (2,'{"title":"排队","hidden":false,"source":"spoken_summary","state":"queued","created":2}'),
           (3,'{"title":"隐藏","hidden":true,"source":"spoken_summary","state":"active","created":3}'),
           (4,'{"title":"中断","hidden":false,"source":"spoken_summary","state":"done","reason":"paused","created":4}'),
           (5,'{"title":"完成","hidden":false,"source":"spoken_summary","state":"done","reason":"success","created":5}');
          INSERT INTO history_items VALUES(10,'command','{"task_ids":[1]}'),(11,'command','{"task_ids":[1,2]}'),(12,'command','{"task_ids":[3]}');
          """)
    }
    let reader = SkydiveReader(directory: dir)
    let first = try #require(try await reader.poll(pid: 42, since: 0))
    #expect(first.tasks.map(\.phase) == [.active, .queued, .paused, .success])
    #expect(first.tasks[0].activity == 10)
    #expect(first.tasks[0].displayTitle == "委托 #1")
    #expect(first.events.compactMap(\.task).count == 1)
    #expect(try await reader.poll(pid: 42, since: 0) == nil)
    try await writer.write {
      try $0.execute(
        sql: "UPDATE tasks SET record=json_set(record,'$.state','queued','$.title','补充') WHERE id=1"
      )
    }
    let next = try #require(try await reader.poll(pid: 42, since: 0))
    #expect(next.tasks.first?.id == first.tasks.first?.id)
    #expect(next.tasks.first?.title == "补充")
    #expect(next.events.isEmpty)
    await #expect(throws: SkydiveReader.Failure.self) {
      _ = try await reader.poll(pid: 43, since: 0)
    }
    let ro = try SkydiveReader.open(url)
    await #expect(throws: (any Error).self) {
      try await ro.write { try $0.execute(sql: "DELETE FROM tasks") }
    }
    let count = try await writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM tasks") }
    #expect(count == 5)
  }
  @Test func assistedIsASubsetAndPrivateAndManualWin() throws {
    let store = try AppDatabase.inMemory()
    let work = Sphere(name: "目标", status: .active, slot: 1)
    let task = example()
    let frame = SkydiveFrame(
      source: "s", tasks: [task],
      events: [0, 5, 8, 10, 13, 18, 35, 42].map { .init(at: $0, task: $0 == 10 ? nil : "A") })
    try store.writer.write { db throws -> Void in
      try work.insert(db)
      for (a, b, name, event) in [
        (0, 3, "Chat", "app_switch"), (3, 5, "私密", "app_switch"), (5, 15, "Terminal", "app_switch"),
        (15, 17, "Away", "idle"), (17, 45, "Terminal", "app_switch"),
      ] {
        try SegmentDraft(
          start: Date(timeIntervalSince1970: Double(a)),
          end: Date(timeIntervalSince1970: Double(b)), bundleID: name, appName: name,
          windowTitle: nil, url: nil, tabTitle: nil, event: event, idleSeconds: nil, extra: [:]
        ).insert(db)
      }
      try AttentionRules.setPrivate(db, app: "私密", excluded: true)
      try SkydiveStore.ingest(db, frame)
      try SkydiveStore.ingest(db, frame)
      #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM sky_events") == 8)
      let run = TodayReader.RunRow(
        id: "1", derivationId: "d", start: 0, end: 45, sphereId: nil, isSwitch: false, label: "x")
      func overlay(_ source: String = "ai_quick", _ claimed: Set<String> = []) throws
        -> [TodayReader.RunRow]
      {
        try SkydiveStore.overlay(
          db, runs: [(run, source)], from: 0, to: 45, claims: claimed, spheres: [work]
        ).map(\.0)
      }
      #expect(try overlay().allSatisfy { $0.sphereId == nil })
      try SkydiveStore.assign(db, id: task.id, line: work.id)
      let result = try overlay()
      #expect(result.reduce(0) { $0 + $1.end - $1.start } == 45)
      #expect(result.filter { $0.delegationID != nil }.reduce(0) { $0 + $1.end - $1.start } == 16)
      #expect(try overlay("user") == [run])
      #expect(try overlay("ai_quick", ["d"]) == [run])
      #expect(try overlay("private_app") == [run])
      try SkydiveStore.disconnect(db)
      #expect(try overlay() == [run])
    }
  }
  @Test func staleModelCannotOverwriteManualAssignmentOrRenamedTask() throws {
    let store = try AppDatabase.inMemory()
    let work = Sphere(name: "目标", status: .active, slot: 0)
    let a = example()
    let b = example("B")
    try store.writer.write { db throws -> Void in
      try work.insert(db)
      try SkydiveStore.ingest(db, .init(source: "s", tasks: [a, b], events: []))
      let batch = try #require(try DelegationMatch.prepare(db, tasks: [a, b], source: "s"))
      try SkydiveStore.assign(db, id: a.id, line: work.id)
      try SkydiveStore.ingest(
        db, .init(source: "s", tasks: [a, example("B", title: "另一件事")], events: []))
      let out = DelegationMatch.Output(
        choices: [0, 1].map { .init(index: $0, kind: .new, line: nil, group: "临时") })
      try DelegationMatch.apply(db, batch: batch, output: out)
      let tasks = try SkydiveStore.linked(db, [a, b], source: "s")
      #expect(tasks[0].line == work.id && tasks[0].manual)
      #expect(tasks[1].temporary == nil)
      #expect(throws: LLMError.self) {
        try DelegationMatch().validate(
          .init(choices: [
            .init(index: 0, kind: .existing, line: "不存在", group: nil), out.choices[1],
          ]), for: batch.input)
      }
      try SkydiveStore.promote(db, id: "B", title: "独立事项", now: Date())
      #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM spheres WHERE status='active'") == 2)
    }
    #expect(
      SchemaCheck.strictProblems(
        try JSONSerialization.jsonObject(with: Data(DelegationMatch.outputSchema.utf8))
      ).isEmpty)
  }
}

extension SkydiveTests {
  @Test func sourceChangesNeverMixAndPastDaysStayMapped() throws {
    let store = try AppDatabase.inMemory()
    let p = Sphere(name: "line", status: .active, slot: 0)
    let original = example()
    try store.writer.write { db throws -> Void in
      try p.insert(db)
      try SkydiveStore.ingest(
        db,
        .init(
          source: "s", tasks: [original],
          events: [.init(at: 20, task: "A"), .init(at: 21, task: "A")]))
      try SkydiveStore.assign(db, id: "A", line: p.id)
      try SkydiveStore.ingest(db, .init(source: "other", tasks: [], events: []))
      #expect(try SkydiveStore.spans(db, from: 0, to: 30).isEmpty)
      try SkydiveStore.ingest(db, .init(source: "s", tasks: [], events: [], since: 86400))
      #expect(try SkydiveStore.spans(db, from: 0, to: 30).first?.line == p.id)
      try SkydiveStore.ingest(db, .init(source: "s", tasks: [], events: []))
      #expect(try SkydiveStore.spans(db, from: 0, to: 30).isEmpty)
    }
  }
}
