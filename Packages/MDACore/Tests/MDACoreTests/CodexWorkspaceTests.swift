import Foundation
import GRDB
import Testing

@testable import MDACore

@Suite struct CodexWorkspaceTests {
  let now = bj("2026-12-13 01:00")
  let title = "Review session"
  let red = "/private/Project Red", blue = "/private/Project Blue"
  var links: [String: CodexWorkspace.Link] {
    [red: .init(sphere: "R", since: now), blue: .init(sphere: "B", since: now)]
  }
  func draft(_ offset: Double = 0, _ duration: Double = 30) -> SegmentDraft {
    SegmentDraft(
      start: now.addingTimeInterval(offset), end: now.addingTimeInterval(offset + duration),
      bundleID: CodexWorkspace.bundle, appName: "ChatGPT", windowTitle: title,
      url: nil, tabTitle: nil, event: "space_switch", idleSeconds: nil, extra: [:])
  }

  @Test func sameNameAndBackgroundWorkCannotStealTime() {
    let index = CodexWorkspace(
      names: ["a": title, "b": title],
      selected: [
        "a": .init(folder: red, submissions: [now.addingTimeInterval(5)]),
        "b": .init(folder: blue, submissions: [now.addingTimeInterval(32)]),
      ])
    #expect(index.resolve(draft(), links: links, markers: []) == "R")
    #expect(index.resolve(draft(30), links: links, markers: []) == "B")
    #expect(index.resolve(draft(0, 60), links: links, markers: []) == nil)
    #expect(index.resolve(draft(60), links: links, markers: []) == nil)
    #expect(index.resolve(draft(-2), links: links, markers: []) == nil)
    var other = draft()
    other.bundleID = "other"
    #expect(index.resolve(other, links: links, markers: []) == nil)
    other = draft()
    other.event = "idle"
    #expect(index.resolve(other, links: links, markers: []) == nil)
    #expect(
      index.headerFolder(title: title, lines: ["Compare Project Red with Project Blue"]) == nil)
    #expect(index.headerFolder(title: title, lines: ["g° Project Blue • main"]) == blue)
    #expect(index.headerFolder(title: title, lines: ["Project Red", "Project Blue"]) == nil)
    #expect(
      index.resolve(draft(), links: links, markers: [.init(at: now, title: title, folder: blue)])
        == nil)
  }

  @Test func duplicateOutsideScopeAndTruncatedIndex() {
    let selected = ["a": CodexWorkspace.Candidate(folder: red, submissions: [])]
    let unique = CodexWorkspace(names: ["a": title], selected: selected)
    #expect(unique.resolve(draft(), links: links, markers: []) == "R")
    #expect(unique.resolve(draft(), links: [:], markers: []) == nil)
    let partial = CodexWorkspace(names: ["a": title], selected: selected, complete: false)
    #expect(partial.resolve(draft(), links: links, markers: []) == nil)
    let duplicate = CodexWorkspace(names: ["a": title, "unlinked": title], selected: selected)
    #expect(duplicate.resolve(draft(), links: links, markers: []) == nil)
    #expect(
      duplicate.resolve(draft(), links: links, markers: [.init(at: now, title: title, folder: red)])
        == "R")
  }

  @Test func sameTitleSpaceSwitchSeparatesWindows() {
    var segmenter = ActivitySegmenter()
    func sample(_ offset: Double) -> ActivitySample {
      ActivitySample(
        at: now.addingTimeInterval(offset), bundleID: CodexWorkspace.bundle,
        appName: "ChatGPT", windowTitle: title)
    }
    _ = segmenter.ingest(sample(0))
    segmenter.mark("space_switch")
    let first = segmenter.ingest(sample(12))
    let next = segmenter.stop(at: now.addingTimeInterval(30))
    #expect(first.count == 1 && next.count == 1)
    #expect(first.first?.end == next.first?.start)
    #expect(next.first?.event == "space_switch")
  }

  @Test func liveQuickAndNightlyAgreeEvenAcrossOneModelRun() throws {
    let store = try AppDatabase.inMemory()
    let a = Sphere(name: "Red", status: .active, slot: 0)
    let b = Sphere(name: "Blue", status: .active, slot: 1)
    try store.writer.write { db in
      try a.insert(db)
      try b.insert(db)
      let expected: [String?] = [a.id, b.id, nil]
      for (i, id) in expected.enumerated() {
        var segment = draft(Double(i) * 30)
        segment.extra[CodexWorkspace.field] = id
        try segment.insert(db)
      }
      let range = (now.unix, now.unix + 90)
      let live = try RuleAttribution.runs(db, from: range.0, to: range.1)
      #expect(live.map(\.sphereId) == expected)
      let lines = try Daydream.dayLines(db, from: range.0, to: range.1)
      #expect(lines.count == 3)
      let input = SubtitleBatcher.llmJSON(lines)
      #expect(input.contains("codex_sphere_id") && !input.contains("/private/"))
      let output = SubtitleAttribution.Output(runs: [
        .init(
          first_line: 0, last_line: 2, kind: "unclear", sphere_id: nil, proposed_sphere_name: nil,
          is_switch: false, label: "Unknown")
      ])
      for producer in [Derivation.Producer.aiQuick, .daydream] {
        let n = try SubtitleAttributionJob.apply(
          output, callID: nil, batchID: "batch", lines: lines, range: range, spheres: [a, b],
          producer: producer, promptVersion: "test", db: db)
        #expect(n == 3)
        let rows = try Row.fetchAll(
          db,
          sql:
            "SELECT r.sphere_id FROM attributed_runs r JOIN derivations d ON d.id=r.derivation_id WHERE d.producer=? ORDER BY r.start_at",
          arguments: [producer.rawValue])
        #expect(rows.map { $0["sphere_id"] as String? } == expected)
      }
      #expect(try RuleAttribution.keyMap(db, since: 0).isEmpty)
    }
  }

  @Test func replayIsSparseIdempotentAndRespectsManualEdits() throws {
    let store = try AppDatabase.inMemory()
    let active = Sphere(name: "Active", status: .active, slot: 0)
    let other = Sphere(name: "Other", status: .active, slot: 1)
    let original = draft()
    let next = draft(30)
    try store.writer.write { db in
      try active.insert(db)
      try other.insert(db)
      try original.insert(db)
      try next.insert(db)
      let later = now.addingTimeInterval(70)
      let matches = [original.id: active.id]
      #expect(try CodexReplay.apply(db, matches: matches, now: later) == 1)
      #expect(try CodexReplay.apply(db, matches: matches, now: later) == 0)
      let lines = try Daydream.dayLines(db, from: now.unix, to: later.unix)
      #expect(lines.count == 2)
      #expect(lines.first?.record?.activity?.codex_sphere_id == active.id)
      #expect(lines.last?.record?.activity?.codex_sphere_id == nil)
      try AttentionRules.correct(
        db, start: now, end: now.addingTimeInterval(10), sphereID: other.id, now: later)
      let runs = try TodayReader.storedResolved(db, from: now.unix, to: later.unix).1
      #expect(runs.map { $0.1 } == ["user", CodexReplay.source])
      #expect(runs.map { $0.0.sphereId } == [other.id, active.id])
      let timeline = try TodayReader.snapshot(db, now: later)
      #expect(timeline.actual.filter { $0.sphereId == active.id }.count == 1)
      #expect(timeline.actual.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) } == 60)
      #expect(
        try Int.fetchOne(db, sql: "SELECT count(*) FROM activity_segments WHERE extra IS NULL") == 2
      )
    }
  }

  @Test func liveMonitorUsesMetadataIdentityAndHandlesNewSubmissionsBetweenScans() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(IDs.new())
    let sessions = home.appendingPathComponent(".codex/sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    let index = home.appendingPathComponent(".codex/session_index.jsonl")
    let file = sessions.appendingPathComponent("not-the-id.jsonl")
    let names = """
      {"id":"selected","thread_name":"Review session"}
      {"id":"outside","thread_name":"Review session"}
      """
    try Data(names.utf8).write(to: index)
    let header = """
      {"type":"session_meta","payload":{"id":"selected","cwd":"/private/Project Red"}}
      {"type":"event_msg","timestamp":"2026-12-12T17:00:04Z","payload":{"type":"task_started"}}
      """
    try Data(header.utf8).write(to: file)
    let monitor = AgentMonitor(home: home)
    let initial = await monitor.foreground([draft()], links: links)
    #expect(initial.first?.extra[CodexWorkspace.field] == nil)
    let submitted =
      #"{"type":"event_msg","timestamp":"2026-12-12T17:00:09Z","payload":{"type":"item_completed","item":{"type":"UserMessage"}}}"#
    try Data((header + "\n" + submitted).utf8).write(to: file)
    let after = await monitor.foreground([draft()], links: links)
    #expect(after.first?.extra[CodexWorkspace.field] == "R")
    let unlinked = await monitor.foreground([draft()], links: [:])
    #expect(unlinked.first?.extra.isEmpty == true)
  }
}
