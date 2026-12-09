import Foundation
import GRDB
import Testing
@testable import MDACore

/// Statements keep their time and what the record shows since; switches only between project lines;
/// an all-absence stretch waits for activity before it goes to the model.
@Suite struct SecretaryTuningTests {
    @Test func recordSinceNamesAbsencesAndReturn() {
        let t = bj("2026-12-10 00:42").unix, now = bj("2026-12-10 03:42").unix
        let p = [(t, bj("2026-12-10 00:47").unix), (bj("2026-12-10 01:40").unix, now)]
        #expect(SecretaryState.recordSince(t, presence: p, now: now) == "00:47–01:40 离开；01:40 起在电脑前")
        #expect(SecretaryState.recordSince(t, presence: [(t, now)], now: now) == "之后一直在电脑前")
        #expect(SecretaryState.ago(3 * 3600) == "3.0 小时前")
    }

    @Test func goingToChoresAndBackIsNotASwitch() {
        func r(_ a: Double, _ s: String?, _ sw: Bool) -> TodayReader.RunRow {
            .init(id: "\(a)", derivationId: "d", start: a, end: a + 60, sphereId: s, isSwitch: sw, label: nil)
        }
        let runs = [r(0, "x", false), r(60, "chores", true), r(120, Leisure.id, true), r(180, "x", true), r(240, "y", true), r(300, nil, false)]
        #expect(TodayReader.projectSwitches(runs) { $0 == "x" || $0 == "y" } == 1)
    }

    @Test func absenceOnlyBatchWaits() throws {
        let db = try AppDatabase.inMemory()
        try db.writer.write { db in
            try SegmentDraft(start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 900), bundleID: nil, appName: nil,
                             windowTitle: nil, url: nil, tabTitle: nil, event: "idle", idleSeconds: 900, extra: [:]).insert(db)
        }
        #expect(try db.writer.write { try SubtitleBatcher.cut($0, until: Date(timeIntervalSince1970: 1000)) } == nil)
        #expect(try db.writer.write { try SubtitleBatcher.cut($0, until: Date(timeIntervalSince1970: 3700)) } != nil)
    }
}
