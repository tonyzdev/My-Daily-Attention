import Foundation
import Testing

@testable import MDACore

@Suite struct ActivityOverviewTests {
  func block(
    _ start: Double, _ end: Double, _ id: String?, _ kind: ActivityKind, source: String = "ai_quick"
  ) -> TimelineBlock {
    TimelineBlock(
      id: IDs.new(), lane: .actual, start: Date(timeIntervalSince1970: start),
      end: Date(timeIntervalSince1970: end), sphereId: id, colorToken: "s3", title: nil,
      isAway: kind == .away, activityKind: kind, source: source, isFocus: false)
  }

  @Test func recycledColorDoesNotLinkUnrelatedCards() {
    let rows = [
      block(0, 12, "hidden", .project), block(12, 32, "visible", .communication),
      block(32, 50, nil, .communication), block(50, 60, Leisure.id, .leisure),
      block(60, 64, nil, .unknown), block(64, 70, nil, .away),
    ]
    let view = ActivityOverview(actual: rows, cardIDs: ["visible"])
    #expect(
      view.spans.map(\.tone) == [
        .otherLine, .line("visible"), .communication, .leisure, .unknown, .away,
      ])
    #expect(view.byLine == ["visible": 20])
    #expect(view.other == 12 && view.unlinked == 32)
    #expect(view.byKind[.communication] == 38)
    #expect(view.byKind.values.reduce(0, +) == 70)
    #expect(view.byLine.values.reduce(0, +) + view.other + view.unlinked == 64)
  }

  @Test func adjacentPiecesMergeWithoutFillingGapsOrLosingManualBoundaries() {
    let rows = [
      block(0, 1, "x", .upkeep), block(1, 10, "x", .communication),
      block(10, 13, "x", .upkeep, source: "user"), block(20, 30, "x", .project),
      block(40, 40, nil, .unknown),
    ]
    let view = ActivityOverview(actual: rows, cardIDs: ["x"])
    #expect(view.spans.count == 3)
    #expect(view.spans[0].end.timeIntervalSince1970 == 10)
    #expect(view.spans[1].corrected)
    #expect(view.byLine["x"] == 23)
    #expect(view.byKind[.upkeep] == 4)
  }

  @Test func solidSpansFollowCardStreaksWithoutChangingTotals() {
    let rows = [block(0, 240, "x", .project), block(240, 300, nil, .unknown),
                block(300, 600, "x", .project, source: "user"), block(600, 2400, "y", .project),
                block(2400, 2460, "x", .project)]
    let streaks = TodayReader.streaks(rows.map {
      TodayReader.RunRow(id: $0.id, derivationId: "demo", start: $0.start.timeIntervalSince1970,
                         end: $0.end.timeIntervalSince1970, sphereId: $0.sphereId, isSwitch: false, label: nil)
    })
    let view = ActivityOverview(actual: rows, cardIDs: ["x", "y"], streaks: streaks)
    #expect(view.spans.count == 5)
    #expect(view.spans[0].opacity == ActivityOverview.runOpacity(600))
    #expect(view.spans[0].opacity == view.spans[2].opacity)
    #expect(view.spans[1].opacity == 0.25)
    #expect(view.spans[3].opacity == 1)
    #expect(view.spans[4].opacity < view.spans[0].opacity)
    #expect(ActivityOverview.runOpacity(3600) == 1)
    #expect(view.byLine["x"] == 600)
    #expect(view.unlinked == 60)
  }
}
