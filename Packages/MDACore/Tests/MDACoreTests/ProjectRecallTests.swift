import Foundation
import GRDB
import Testing

@testable import MDACore

@Suite struct ProjectRecallTests {
  let now = bj("2026-12-16 02:00")
  let quote = "打开了 PR #91 的本地预览窗口"
  func setup(_ db: Database) throws {
    try Sphere(id: "p", name: "Demo", status: .active, slot: 0).insert(db)
    try Sphere(id: "q", name: "Other", status: .active, slot: 1).insert(db)
    let task = Delegation(
      id: "one", number: 1, title: "等本地 PR 版本", created: 1, changed: 2, phase: .active)
    try SkydiveStore.ingest(db, .init(source: "acct", tasks: [task], events: []))
    try SkydiveStore.assign(db, id: "one", line: "p")
  }
  func request(
    _ db: Database, phase: ProjectProgress.Phase = .reported, session: String = "s",
    line: String = "p", title: String = "等本地 PR 版本", age: Double = 1, useNote: Bool = false
  ) throws -> ProjectDigest.Request {
    var event = AgentActivity(
      client: "Codex", session: session, folder: "private-folder", phase: .ended, time: now,
      detail: "")
    event.contextTurns = [.init(at: now.addingTimeInterval(-age), text: quote)]
    let context = ProjectContext(
      day: try TodayReader.snapshot(db, now: now), events: useNote ? [] : [event],
      bindings: ["private-folder": line], memory: try ProjectContext.Memory.read(db, at: now))
    let item = ProjectProgress(
      line: line, id: "sky:one", source: "Skydive", phase: phase, actor: .agent, time: now,
      detail: title, destination: .delegation)
    return .init(project: "Demo", selected: item, others: [], context: context)
  }
  func record(_ req: ProjectDigest.Request) throws -> ProjectRecall {
    let detail = ProjectDigest.Detail(
      key: req.detailKey, focus: "PR #91", quote: quote, object: "本地 PR 版本", merged: "PR #91 的本地版本")
    let out = ProjectDigest.Output(
      subject: "已跟进", evidence: quote, related: [], detail: detail,
      frame: .init(kind: .wait, verb: "等", object: "本地 PR 版本"))
    return try #require(ProjectRecall(req, output: out))
  }

  @Test func reopenUsesCurrentPhaseAndOriginalSource() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let path = url.appendingPathComponent("memory.db")
    do {
      let store = try AppDatabase.onDisk(at: path)
      try store.writer.write { db in
        try setup(db)
        let r = try record(request(db))
        #expect(try r.save(db))
        #expect(try r.save(db))
        let encoded = try #require(
          try String.fetchOne(db, sql: "SELECT payload FROM project_recall"))
        for privateText in [quote, "等本地 PR 版本", "private-folder", "reported", "已跟进"] {
          #expect(!encoded.contains(privateText))
        }
      }
    }
    let store = try AppDatabase.onDisk(at: path)
    try store.writer.write { db in
      let all = try ProjectRecall.read(db)
      #expect(all.count == 1)
      let r = try #require(all.first)
      let paused = try request(db, phase: .paused)
      #expect(paused.title(r.restore(paused), child: nil) == "AI 暂停前在等 PR #91 的本地版本")
      #expect(try r.restore(request(db, session: "different")) == nil)
      #expect(try r.restore(request(db, age: 200000)) == nil)
      #expect(try r.restore(request(db, phase: .reply)) == nil)
      #expect(try r.restore(request(db, line: "q")) == nil)
      #expect(try r.restore(request(db, title: "等另一个版本")) == nil)
      #expect(try ProjectRecall.read(db, line: "p").first?.focus == "PR #91")
      #expect(try ProjectMemory.history(db, sphere: "p").isEmpty)
      try r.forget(db)
      #expect(try !r.save(db))
      #expect(try ProjectRecall.read(db, line: "p").isEmpty)
      #expect(try ProjectRecall.read(db).first?.forgotten == true)
    }
  }
  @Test func reassignAndRetireRejectLateWrite() throws {
    let store = try AppDatabase.inMemory()
    try store.writer.write { db in
      try setup(db)
      let r = try record(request(db))
      #expect(try r.save(db))
      try SkydiveStore.assign(db, id: "one", line: "q")
      #expect(try ProjectRecall.read(db).isEmpty)
      #expect(try !r.save(db))
      try SkydiveStore.assign(db, id: "one", line: "p")
      try ProjectMemory.add(
        db, sphere: "p", kind: .progress, text: quote, now: now.addingTimeInterval(-10), id: "note")
      let fromNote = try record(request(db, useNote: true))
      #expect(try fromNote.save(db))
      try ProjectMemory.retire(db, note: "note", now: now)
      #expect(try ProjectRecall.read(db).isEmpty)
      #expect(try !fromNote.save(db))
    }
  }
  @Test func oldDatabaseAndDamagedMemory() throws {
    let q = try DatabaseQueue()
    try Schema.migrator().migrate(q, upTo: "v24_project_matter_links")
    try q.write { db in try setup(db) }
    let store = try AppDatabase(q)
    try store.writer.write { db in
      let r = try record(request(db))
      #expect(try r.save(db))
      try db.execute(sql: "UPDATE project_recall SET payload='invalid'")
      #expect(try ProjectRecall.read(db).isEmpty)
      #expect(try String.fetchOne(db, sql: "SELECT line FROM sky_links") == "p")
    }
  }
}
