import Foundation
import GRDB
import Testing

@testable import MDACore

@Suite struct ActivityKindTests {
  let lark = "com.larksuite.larkApp"

  @Test func splitsOnlyMatchingForegroundTimeAndPreservesOverrides() throws {
    let db = try AppDatabase.inMemory()
    let project = Sphere(name: "Lab Diary", status: .active, slot: 1)
    let work = TodayReader.RunRow(
      id: "r", derivationId: "d", start: 0, end: 60, sphereId: nil, isSwitch: false, label: "mixed")
    try db.writer.write { db in
      let samples: [(String, String)] = [
        (lark, "会话：Lab  Diary"), (lark, ""), ("com.tencent.xinWeChat", "微信"),
        ("com.example.MyDailyAttention", "桌面组件"), (WindowSnapshot.desktopBundle, ""),
        (lark, "会话：Lab Diary 2"),
      ]
      for (i, s) in samples.enumerated() {
        let t = Double(i) * 10
        try SegmentDraft(
          start: Date(timeIntervalSince1970: t), end: Date(timeIntervalSince1970: t + 10),
          bundleID: s.0, appName: s.0, windowTitle: s.1, url: nil, tabTitle: nil, event: "start",
          idleSeconds: nil, extra: [:]
        ).insert(db)
      }
      func parts(_ source: String, excluded: Set<String> = [], claims: Set<String> = []) throws
        -> [TodayReader.RunRow]
      {
        try ActivityKinds.apply(
          db, runs: [(work, source)], from: 0, to: 60, claims: claims, spheres: [project],
          excluded: excluded
        ).map { $0.0 }
      }
      let result = try parts("daydream", excluded: ["com.tencent.xinWeChat"])
      #expect(
        result.map(\.activityKind) == [
          .project, .unknown, .communication, .upkeep, .unknown, .communication,
        ])
      #expect(result.compactMap(\.sphereId) == [project.id])
      #expect(result.reduce(0) { $0 + $1.end - $1.start } == 60)
      #expect(try parts("user").count == 1)
      #expect(try parts("ai_quick", claims: ["d"]).count == 1)
      #expect(try parts("ai_quick", excluded: [lark]).compactMap(\.sphereId).isEmpty)
    }
  }

  @Test func chatRequiresExactUniqueNameAndVerifiedToolbar() {
    let project = Sphere(name: "Lab Diary", status: .active, slot: 0)
    let other = Sphere(name: "labdiary", status: .active, slot: 1)
    let map = ActivityKinds.chatMap([project])
    #expect(ActivityKinds.chatMap([project, other]).isEmpty)
    #expect(
      ActivityKinds.identify(bundle: lark, title: "会话：Lab Diary", url: nil, map: map).1
        == project.id)
    #expect(
      ActivityKinds.identify(bundle: lark, title: "会话：Other Lab Diary", url: nil, map: map).1 == nil
    )
    let tab = OCRLayout.Box("消息", x: 0.52, y: 0.11, w: 0.1, h: 0.03)
    let header = OCRLayout.Box("Lab Diary", x: 0.51, y: 0.06, w: 0.1, h: 0.04)
    #expect(LarkNavigation.header([header, tab], projects: map) == "会话：Lab Diary")
    #expect(LarkNavigation.header([header], projects: map) == nil)
    #expect(
      LarkNavigation.header(
        [tab, .init("Lab Diary", x: 0.1, y: 0.06, w: 0.1, h: 0.03)], projects: map) == nil)
  }

  @Test func desktopAndWidgetSignalExpireWithoutNewInput() {
    var interaction = WidgetInteraction()
    interaction.received(at: 10)
    #expect(interaction.active(at: 11, sinceOtherInput: 1))
    #expect(!interaction.active(at: 12, sinceOtherInput: 0.1))
    #expect(!interaction.active(at: 14, sinceOtherInput: 4))
    interaction.reset()
    #expect(!interaction.active(at: 11, sinceOtherInput: 1))
    let panel = WindowSnapshot.Window(
      pid: 2, id: 7, frame: .init(x: 0, y: 0, width: 640, height: 400), title: "widget", layer: -10)
    let screen = WindowSnapshot([panel])
    #expect(screen.missingForeground(pid: 1, bundle: lark, ownPID: 2) == "桌面")
    #expect(WindowSnapshot([]).missingForeground(pid: 1, bundle: lark, ownPID: 2) == nil)
    let larkWindow = WindowSnapshot.Window(pid: 1, id: 8, frame: panel.frame, title: nil, layer: 0)
    #expect(
      WindowSnapshot([larkWindow, panel]).missingForeground(pid: 1, bundle: lark, ownPID: 2) == nil)
  }

  @Test func sameTitleRequiresSeveralDistinctVisibleSequences() {
    let now = Date()
    let text =
      "one independent passage with several completely different visible sentences and a few more words"
    let reply = ReplyEvidence(at: now, text: text)
    let table = CodexWorkspace(
      names: ["1": "Same", "2": "Same"],
      selected: [
        "1": .init(folder: "/red", submissions: [], replies: [reply]),
        "2": .init(
          folder: "/blue", submissions: [],
          replies: [
            .init(
              at: now, text: "unrelated conversation with another project and a very different task"
            )
          ]),
      ])
    #expect(table.replyFolder(title: "Same", at: now, lines: [text]) == "/red")
    #expect(table.replyFolder(title: "Same", at: now, lines: ["one independent passage"]) == nil)
    #expect(table.replyFolder(title: "Same", at: now.addingTimeInterval(-10), lines: [text]) == nil)
    #expect(
      table.replyFolder(title: "Same", at: now.addingTimeInterval(7201), lines: [text]) == nil)
    let tied = CodexWorkspace(
      names: ["1": "Same", "2": "Same"],
      selected: [
        "1": .init(folder: "/red", submissions: [], replies: [reply]),
        "2": .init(folder: "/blue", submissions: [], replies: [reply]),
      ])
    #expect(tied.replyFolder(title: "Same", at: now, lines: [text]) == nil)
  }
}
