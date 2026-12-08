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
