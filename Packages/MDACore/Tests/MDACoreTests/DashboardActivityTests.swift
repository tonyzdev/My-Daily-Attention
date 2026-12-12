import Foundation
import GRDB
import Testing
@testable import MDACore

@Suite struct DashboardActivityTests {
    @Test func onlySuccessfulCompletionsAndWaitingJobs() async throws {
        let store = try AppDatabase.inMemory()
        let empty = try await store.dashboardActivity()
        #expect(empty.attribution == nil && empty.tidy == nil && empty.waiting == 0)
        try await store.writer.write { db in
            try db.execute(sql: """
                INSERT INTO jobs(kind,priority,payload,status,not_before,created_at,finished_at) VALUES
                (?,0,'{}','done',0,0,20), (?,0,'{}','done',0,0,10),
                (?,0,'{}','failed',0,0,30), (?,0,'{}','done',0,0,15),
                ('other',0,'{}','done',0,0,40), ('other',0,'{}','running',0,0,NULL),
                ('other',0,'{}','queued',0,0,NULL)
                """, arguments: [SubtitleAttributionJob.kind, SubtitleAttributionJob.kind,
                                 SubtitleAttributionJob.kind, QuickTidyJob.kind])
        }
        let activity = try await store.dashboardActivity()
        #expect(activity.attribution?.timeIntervalSince1970 == 20)
        #expect(activity.tidy?.timeIntervalSince1970 == 15)
        #expect(activity.waiting == 1)
    }
}
