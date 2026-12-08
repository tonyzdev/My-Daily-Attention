import Foundation
import GRDB

// MARK: Raw

public struct Entry: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "entries"
    public enum Kind: String, Codable, Sendable { case text, link, image }
    public var id: String
    public var createdAt: Double
    public var kind: Kind
    public var text: String?
    public var url: String?
    public var imagePath: String?
    public var source: String

    public init(id: String = IDs.new(), createdAt: Date = Date(), kind: Kind,
                text: String? = nil, url: String? = nil, imagePath: String? = nil, source: String = "paste") {
        self.id = id; self.createdAt = createdAt.unix; self.kind = kind
        self.text = text; self.url = url; self.imagePath = imagePath; self.source = source
    }
    enum CodingKeys: String, CodingKey {
        case id, kind, text, url, source
        case createdAt = "created_at", imagePath = "image_path"
    }
}

// MARK: Derived

public struct Derivation: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "derivations"
    public enum Producer: String, Codable, Sendable { case rule, aiQuick = "ai_quick", daydream, user }
    public var id: String
    public var kind: String
    public var producer: Producer
    public var promptVersion: String?
    public var llmCallId: String?
    public var scopeStart: Double?
    public var scopeEnd: Double?
    public var createdAt: Double
    public var note: String?

    public init(id: String = IDs.new(), kind: String, producer: Producer, promptVersion: String? = nil,
                llmCallId: String? = nil, scopeStart: Double? = nil, scopeEnd: Double? = nil,
                createdAt: Date = Date(), note: String? = nil) {
        self.id = id; self.kind = kind; self.producer = producer; self.promptVersion = promptVersion
        self.llmCallId = llmCallId; self.scopeStart = scopeStart; self.scopeEnd = scopeEnd
        self.createdAt = createdAt.unix; self.note = note
    }
    enum CodingKeys: String, CodingKey {
        case id, kind, producer, note
        case promptVersion = "prompt_version", llmCallId = "llm_call_id"
        case scopeStart = "scope_start", scopeEnd = "scope_end", createdAt = "created_at"
    }
}

public struct EntryTidy: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "entry_tidies"
    public var id: String = IDs.new()
    public var derivationId: String
    public var entryId: String
    public var sphereId: String?
    public var proposedSphereName: String?
    public var materialType: String?
    public var title: String?
    public var summary: String?
    public var nextStep: String?
    public var tags: String?
    /// JSON array of QuickTidy.Intent raw values; nil for tidies made before v8.
    public var intents: String? = nil
    public var answer: String? = nil
    enum CodingKeys: String, CodingKey {
        case id, title, summary, tags, intents, answer
        case derivationId = "derivation_id", entryId = "entry_id", sphereId = "sphere_id"
        case proposedSphereName = "proposed_sphere_name", materialType = "material_type", nextStep = "next_step"
    }
}

// MARK: Memory

public struct Sphere: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "spheres"
    public enum Status: String, Codable, Sendable { case proposed, active, shelved, archived }
    public var id: String
    public var name: String
    public var status: Status
    public var slot: Int?
    public var color: String?
    public var createdAt: Double
    public var updatedAt: Double
    public var confirmedAt: Double?
    public var shelvedUnseen: Int
    /// Set when the user completed the line (status archived). nil for rejected / never finished.
    public var completedAt: Double?

    public init(id: String = IDs.new(), name: String, status: Status, slot: Int? = nil, color: String? = nil,
                now: Date = Date()) {
        self.id = id; self.name = name; self.status = status; self.slot = slot; self.color = color
        self.createdAt = now.unix; self.updatedAt = now.unix
        self.confirmedAt = status == .proposed ? nil : now.unix; self.shelvedUnseen = 0
    }
    enum CodingKeys: String, CodingKey {
        case id, name, status, slot, color
        case createdAt = "created_at", updatedAt = "updated_at", confirmedAt = "confirmed_at"
        case shelvedUnseen = "shelved_unseen", completedAt = "completed_at"
    }
}

public struct ProfileFact: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "profile_facts"
    public var id: String
    public var statement: String
    public var confidence: Double
    public var evidence: String
    public var derivationId: String?
    public var createdAt: Double
    public var supersededBy: String?
    enum CodingKeys: String, CodingKey {
        case id, statement, confidence, evidence
        case derivationId = "derivation_id", createdAt = "created_at", supersededBy = "superseded_by"
    }
}

// MARK: Settings

/// Typed key/value settings stored as JSON in `settings`.
public struct SettingsStore: Sendable {
    let db: AppDatabase
    public init(_ db: AppDatabase) { self.db = db }

    public func get<T: Codable>(_ key: String, default d: T) -> T {
        (try? db.writer.read { db -> T? in
            guard let s = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key = ?", arguments: [key]) else { return nil }
            return try JSON.decode(T.self, s)
        }) ?? d
    }
    public func set<T: Codable>(_ key: String, _ value: T) throws {
        let s = try JSON.string(value)
        try db.writer.write { db in
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                           arguments: [key, s])
        }
    }
}

public enum SettingKey {
    public static let aiPaused = "ai_paused"
    public static let fastModel = "llm.fast.model"
    public static let fastEffort = "llm.fast.effort"
    public static let deepModel = "llm.deep.model"
    public static let deepEffort = "llm.deep.effort"
    /// The one AI backend for every task: "codex" | "deepseek" (default codex). Nothing goes to the other one.
    public static let backend = "llm.backend"
    /// DeepSeek's model per tier (fast: thinking off, deep: thinking on).
    public static let deepseekFastModel = "llm.deepseek.fast.model"
    public static let deepseekDeepModel = "llm.deepseek.deep.model"
}
