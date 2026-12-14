import Foundation
import GRDB
import Testing

@testable import MDACore

@Suite struct ForegroundEvidenceTests {
  let lark = "com.larksuite.larkApp"
  func segment(
    _ bundle: String, _ title: String, _ start: Double, _ end: Double, event: String = "start",
    extra: [String: String] = [:]
  ) -> SegmentDraft {
    SegmentDraft(
      start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: end),
      bundleID: bundle, appName: bundle, windowTitle: title, url: nil, tabTitle: nil, event: event,
      idleSeconds: nil, extra: extra)
  }

  @Test func chatOverridesOnlyWithEvidenceAndManualEditsWin() throws {
    let db = try AppDatabase.inMemory()
    let red = Sphere(name: "Research A", status: .active, slot: 0)
    let blue = Sphere(name: "Research B", status: .active, slot: 1)
    try db.writer.write { db throws -> Void in
      try red.insert(db)
      try blue.insert(db)
      try segment(lark, "会话：Research A", 0, 10).insert(db)
      try segment(ForegroundEvidence.wechat, "会话：Research B", 10, 20).insert(db)
      try segment(ForegroundEvidence.wechat, "微信", 20, 30, extra: ["watching": "1"]).insert(db)
      func read(_ source: String, privateChat: Bool = false) throws -> [TodayReader.RunRow] {
        let run = TodayReader.RunRow(
          id: "1", derivationId: "d", start: 0, end: 30, sphereId: Leisure.id, isSwitch: false,
          label: "x")
        return try ActivityKinds.apply(
          db, runs: [(run, source)], from: 0, to: 30, claims: [], spheres: [red, blue],
          excluded: privateChat ? [ForegroundEvidence.wechat] : []
        ).map(\.0)
      }
      let parts = try read("daydream")
      #expect(parts.map(\.sphereId) == [red.id, blue.id, nil])
      let excluded = try read("ai_quick", privateChat: true)
      #expect(excluded.map(\.sphereId) == [red.id, nil, Leisure.id])
      #expect(excluded.map(\.activityKind) == [.project, .communication, .leisure])
      #expect(try read("user").map(\.sphereId) == [Leisure.id])
    }
  }
  @Test func onlyPriorConsistentChatEditsTeachAndUndoRemovesThem() throws {
    let store = try AppDatabase.inMemory()
    let project = Sphere(name: "Research", status: .active, slot: 0)
    try store.writer.write { db throws -> Void in
      try project.insert(db)
      let title = "会话：Weekly"
      for t in [10.0, 20.0] {
        try segment(lark, title, t, t + 8).insert(db)
        try AttentionRules.correct(
          db, start: Date(timeIntervalSince1970: t), end: Date(timeIntervalSince1970: t + 8),
          sphereID: project.id, now: Date(timeIntervalSince1970: t + 9), batch: "edit-\(t)")
      }
      func read() throws -> ForegroundEvidence {
        try ForegroundEvidence(db, from: 0, to: 100, spheres: [project], excluded: [])
      }
      let index = try read()
      #expect(index.correctedChat(lark, title, at: 25) == nil)
      #expect(index.correctedChat(lark, title, at: 31) == project.id)
      #expect(index.correctedChat(ForegroundEvidence.wechat, title, at: 31) == nil)
      try db.execute(sql: "INSERT INTO undone_corrections VALUES ('edit-20.0')")
      #expect(try read().correctedChat(lark, title, at: 31) == nil)
      let report = try AttributionReview.read(db, now: Date(timeIntervalSince1970: 100))
      #expect(report.corrections == 1 && report.models.isEmpty)
    }
  }
  @Test func codexWindowsSplitAndOnlyContinuationInherits() throws {
    var segmenter = ActivitySegmenter()
    func sample(_ i: UInt32, _ t: Double) -> ActivitySample {
      var s = ActivitySample(
        at: Date(timeIntervalSince1970: t), bundleID: CodexWorkspace.bundle, appName: "Codex",
        windowTitle: "Same")
      s.windowID = i
      return s
    }
    _ = segmenter.ingest(sample(1, 0))
    #expect(segmenter.ingest(sample(2, 5)).count == 1)
    #expect(segmenter.stop(at: Date(timeIntervalSince1970: 10)).first?.event == "window_change")
    let store = try AppDatabase.inMemory()
    let p = Sphere(name: "Linked", status: .active, slot: 1)
    try store.writer.write { db throws -> Void in
      try p.insert(db)
      let first = segment(CodexWorkspace.bundle, "Same", 0, 10, extra: [CodexWorkspace.field: p.id])
      let second = segment(CodexWorkspace.bundle, "Same", 10, 20, event: "continue")
      let third = segment(CodexWorkspace.bundle, "Same", 20, 25, event: "window_change")
      let last = segment(CodexWorkspace.bundle, "Same", 25, 30, event: "continue")
      for s in [first, second, third, last] { try s.insert(db) }
      let evidence = try ForegroundEvidence(db, from: 0, to: 31, spheres: [p], excluded: [])
      #expect(evidence.codex[second.id]?.line == p.id)
      #expect(evidence.codex[third.id] == nil && evidence.codex[last.id] == nil)
      let hidden = try ForegroundEvidence(
        db, from: 0, to: 31, spheres: [p], excluded: [CodexWorkspace.bundle])
      #expect(hidden.codex.isEmpty)
    }
  }
  @Test func exclusiveProofAndHeaderGeometry() {
    var pane = PaneIndex()
    pane.observe(title: "Same", hashes: [1, 2, 3], at: 1, line: "A")
    #expect(pane.match(title: "Same", hashes: [1, 2, 3], at: 5) == "A")
    #expect(pane.match(title: "Same", hashes: [1, 2, 3], at: 1900) == nil)
    #expect(pane.match(title: "Same", hashes: [1, 2], at: 5) == nil)
    pane.observe(title: "Same", hashes: [1, 2, 3], at: 2, line: "B")
    #expect(pane.match(title: "Same", hashes: [1, 2, 3], at: 5) == nil)
    pane.teach([10, 11, 12, 13], line: "A", segment: "a")
    pane.teach([20, 21], line: "B", segment: "b")
    #expect(pane.topic([10, 11, 12, 13]) == nil)
    pane.teach([10, 11, 12, 13], line: "A", segment: "c")
    #expect(pane.topic([10, 11, 12, 13]) == "A")
    pane.teach([11], line: "B", segment: "d")
    #expect(pane.topic([10, 11, 12, 13]) == nil)
    let h = OCRLayout.Box("Alpha", x: 0.45, y: 0.03, w: 0.1, h: 0.03)
    #expect(WeChatHeader.header([h], projects: ["alpha": "1"]) == "会话：Alpha")
    #expect(
      WeChatHeader.header(
        [.init("Alpha", x: 0.1, y: 0.03, w: 0.1, h: 0.03)], projects: ["alpha": "1"]) == nil)
    #expect(
      WeChatHeader.header(
        [.init("Alpha", x: 0.5, y: 0.5, w: 0.1, h: 0.03)], projects: ["alpha": "1"]) == nil)
  }
}

extension ForegroundEvidenceTests {
  @Test func reviewCountsOnlyOriginalPredictionBeforeCorrectionAndNoDoubleCounting() throws {
    let store = try AppDatabase.inMemory()
    let work = Sphere(name: "Study", status: .active, slot: 1)
    try store.writer.write { db throws -> Void in
      try work.insert(db)
      let segment = segment("example", "Study", 0, 60)
      try segment.insert(db)
      func predict(_ id: String, _ producer: Derivation.Producer, _ at: Double, _ sid: String?)
        throws
      {
        let task = producer == .daydream ? DaydreamAttribution.name : SubtitleAttribution.name
        try db.execute(
          sql: """
            INSERT INTO llm_calls(id,task_name,prompt_version,tier,backend,model,reasoning_effort,web_search,image_count,started_at,finished_at,duration_ms,status,input_json,prompt_text)
            VALUES (?,?,'test','fast','test','example','none',0,0,?,?,1,'ok','{}','test')
            """, arguments: [id, task, at, at])
        let d = Derivation(
          kind: "attribution", producer: producer, llmCallId: id, scopeStart: 0, scopeEnd: 60,
          createdAt: Date(timeIntervalSince1970: at))
        try d.insert(db)
        try db.execute(
          sql:
            "INSERT INTO attributed_runs(id,derivation_id,start_at,end_at,sphere_id,is_switch,label,segment_ids) VALUES (?,?,0,60,?,0,'test','[]')",
          arguments: [id, d.id, sid])
      }
      try predict("fast", .aiQuick, 70, work.id)
      try predict("deep", .daydream, 80, nil)
      let period = DayPeriod(
        day: "1970-01-01", start: Date(timeIntervalSince1970: 0),
        end: Date(timeIntervalSince1970: 120))
      let now = Date(timeIntervalSince1970: 120)
      let rows = try SubtitleLog.day(db, period: period, now: now)
      #expect(rows.first?.earlierEstimate == "Study")
      try AttentionRules.correct(
        db, start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 60),
        sphereID: work.id, now: Date(timeIntervalSince1970: 90))
      try AttentionRules.correct(
        db, start: Date(timeIntervalSince1970: 10), end: Date(timeIntervalSince1970: 20),
        sphereID: nil, now: Date(timeIntervalSince1970: 95))
      try predict("later", .daydream, 100, work.id)
      let report = try AttributionReview.read(db, now: now)
      #expect(report.models.count == 1)
      #expect(report.models["example · 日梦"]?.different == 50)
      #expect(report.models["example · 日梦"]?.seconds == 60)
      #expect(try SubtitleLog.day(db, period: period, now: now).first?.earlierEstimate == nil)
    }
  }
}
