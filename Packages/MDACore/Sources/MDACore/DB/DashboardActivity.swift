import Foundation
import GRDB

/// Only timestamps reach the dashboard. No job payloads, prompts or captured text.
public struct DashboardActivity: Sendable, Equatable {
    public let attribution: Date?
    public let tidy: Date?
    public let waiting: Int
}

extension AppDatabase {
    public func dashboardActivity() async throws -> DashboardActivity {
        try await writer.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT max(CASE WHEN kind = ? THEN finished_at END),
                       max(CASE WHEN kind = ? THEN finished_at END)
                FROM jobs WHERE status = 'done'
                """, arguments: [SubtitleAttributionJob.kind, QuickTidyJob.kind])
            let attribution: Double? = row?[0]
            let tidy: Double? = row?[1]
            let waiting = try Int.fetchOne(db, sql: "SELECT count(*) FROM jobs WHERE status = 'queued'") ?? 0
            return DashboardActivity(attribution: attribution.map(Date.init(timeIntervalSince1970:)),
                                     tidy: tidy.map(Date.init(timeIntervalSince1970:)), waiting: waiting)
        }
    }
}
