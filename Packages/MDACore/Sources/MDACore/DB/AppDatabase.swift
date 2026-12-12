import Foundation
import GRDB

public enum AppPaths {
    /// ~/Library/Application Support/MyDailyAttention
    /// `MDA_SUPPORT_DIR` overrides the location (acceptance runs keep test data out of the real DB).
    public static var supportDir: URL {
        if let o = ProcessInfo.processInfo.environment["MDA_SUPPORT_DIR"], !o.isEmpty {
            return URL(fileURLWithPath: o, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("MyDailyAttention", isDirectory: true)
    }
    public static var databaseURL: URL { supportDir.appendingPathComponent("attention.sqlite") }
    public static var llmArchiveDir: URL { supportDir.appendingPathComponent("llm_calls", isDirectory: true) }
    public static var screenshotsDir: URL { supportDir.appendingPathComponent("screenshots", isDirectory: true) }
    public static var inboxDir: URL { supportDir.appendingPathComponent("inbox", isDirectory: true) }
    /// Phone images that couldn't be decoded, kept as received (so nothing sent is silently lost).
    public static var phoneQuarantineDir: URL { supportDir.appendingPathComponent("phone-quarantine", isDirectory: true) }
    /// The App's own temp dir; codex runs with its cwd here, never in a user project.
    public static var codexWorkDir: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("MyDailyAttention-codex", isDirectory: true)
    }
}

public final class AppDatabase: Sendable {
    public let writer: any DatabaseWriter
    let attributionCache = RuleAttribution.Cache()

    public func todaySnapshot(now: Date) async throws -> TodaySnapshot {
        try await writer.read { db in
            try TodayReader.snapshot(db, now: now, period: nil, cache: self.attributionCache)
        }
    }

    public func menuCounts(now t: Date) async throws -> [String: Int] {
        try await writer.read { db in
            let d0 = try TodayReader.period(db, for: t).start.timeIntervalSince1970
            var c: [String: Int] = [:]
            let calls = try Row.fetchOne(db, sql: """
                SELECT count(*), count(CASE WHEN backend = 'codex-cli' THEN 1 END),
                       count(CASE WHEN backend = 'deepseek' THEN 1 END), coalesce(sum(image_count), 0)
                FROM llm_calls WHERE started_at >= ?
                """, arguments: [d0])
            c["llm_calls_today"] = calls?[0] ?? 0
            c["llm_codex_today"] = calls?[1] ?? 0
            c["llm_deepseek_today"] = calls?[2] ?? 0
            c["images_today"] = calls?[3] ?? 0
            c["jobs_queued"] = try Int.fetchOne(db, sql: "SELECT count(*) FROM jobs WHERE status IN ('queued','running')") ?? 0
            let shots = try Row.fetchOne(db, sql: """
                SELECT count(*) - count(duplicate_of), count(duplicate_of) FROM screenshots WHERE captured_at >= ?
                """, arguments: [d0])
            c["shots_kept"] = shots?[0] ?? 0
            c["shots_dup"] = shots?[1] ?? 0
            return c
        }
    }

    public init(_ writer: any DatabaseWriter) throws {
        self.writer = writer
        try Schema.migrator().migrate(writer)
    }

    public static func onDisk(at url: URL = AppPaths.databaseURL) throws -> AppDatabase {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        let pool = try DatabasePool(path: url.path, configuration: config)
        return try AppDatabase(pool)
    }

    public static func inMemory() throws -> AppDatabase {
        var config = Configuration()
        config.foreignKeysEnabled = true
        return try AppDatabase(DatabaseQueue(configuration: config))
    }
}

public enum IDs {
    public static func new() -> String { UUID().uuidString.lowercased() }
}

public extension Date {
    var unix: Double { timeIntervalSince1970 }
}

public enum JSON {
    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()
    public static func string<T: Encodable>(_ v: T) throws -> String {
        String(decoding: try encoder.encode(v), as: UTF8.self)
    }
    public static func decode<T: Decodable>(_ t: T.Type, _ s: String) throws -> T {
        try JSONDecoder().decode(t, from: Data(s.utf8))
    }
}
