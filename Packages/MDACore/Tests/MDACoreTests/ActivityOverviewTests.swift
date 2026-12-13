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
}
