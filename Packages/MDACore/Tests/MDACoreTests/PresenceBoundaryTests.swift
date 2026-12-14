import Testing
@testable import MDACore

@Suite struct PresenceBoundaryTests {
    @Test func longAbsenceAndActivityCannotBeMergedIntoOneModelDecision() {
        let lines: [SubtitleBatcher.Line] = [
            .init(i: 0, start: 0, end: 158, text: "", segmentIDs: [], record: .init(type: "away")),
            .init(i: 1, start: 158, end: 218, text: "", segmentIDs: [], record: .init(type: "activity")),
            .init(i: 2, start: 218, end: 248, text: "", segmentIDs: [], record: .init(type: "away"))
        ]
        func split(_ kind: String) -> [SubtitleAttribution.Run] {
            SubtitleAttributionJob.splitByWorkspace([
                .init(first_line: 0, last_line: 2, kind: kind, sphere_id: kind == "work" ? "s" : nil,
                      proposed_sphere_name: nil, is_switch: true, label: kind)
            ], lines: lines, valid: ["s"])
        }
        let work = split("work")
        #expect(work.map(\.kind) == ["away", "work"])
        #expect(work.first?.sphere_id == nil && work.first?.is_switch == false)
        #expect(work.last?.first_line == 1 && work.last?.last_line == 2)
        let away = split("away")
        #expect(away.map(\.kind) == ["away", "unclear", "away"])
        #expect(away[1].label != "away" && away[1].sphere_id == nil)
    }
}
