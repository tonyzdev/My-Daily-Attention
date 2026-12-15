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
    public var parentID: String?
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
        case parentID = "parent_id"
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
    /// "stated" (the user said it) or "observed" (the review saw it in the records).
    public var source: String
    /// Observed only: how many separate waking periods it was seen in.
    public var evidenceDays: Int
    public init(id: String, statement: String, confidence: Double, evidence: String, derivationId: String?, createdAt: Double,
                supersededBy: String?, source: String = ProfileFacts.observed, evidenceDays: Int = 1) {
        self.id = id; self.statement = statement; self.confidence = confidence; self.evidence = evidence
        self.derivationId = derivationId; self.createdAt = createdAt; self.supersededBy = supersededBy
        self.source = source; self.evidenceDays = evidenceDays
    }
    enum CodingKeys: String, CodingKey {
        case id, statement, confidence, evidence, source
        case derivationId = "derivation_id", createdAt = "created_at", supersededBy = "superseded_by", evidenceDays = "evidence_days"
    }
}

/// The preference profile as the prompts see it. The user's own rules always count; a tendency the review observed
/// reaches the steps that act on it only after it has been seen on `minObservedDays` separate waking periods.
public enum ProfileFacts {
    public static let stated = "stated"
    public static let observed = "observed"
    public static let minObservedDays = 3

    /// The heading every prompt prints above `lines`.
    public static let heading = "偏好档案（【自述】是用户自己说的规则，照着做；【观察】是从记录里看出、在多个清醒期重复出现的倾向，只作参考，和自述冲突时以自述为准）："

    /// "【自述】…" first (newest first), then "【观察 · N 天】…（置信度 0.xx）" by confidence. `limit` in total.
    public static func lines(_ db: Database, minObservedDays: Int = minObservedDays, limit: Int = 30) throws -> [String] {
        try Row.fetchAll(db, sql: """
            SELECT statement, confidence, source, evidence_days FROM profile_facts
            WHERE superseded_by IS NULL AND (source = 'stated' OR evidence_days >= ?)
            ORDER BY source = 'stated' DESC, CASE WHEN source = 'stated' THEN created_at ELSE confidence END DESC
            LIMIT ?
            """, arguments: [minObservedDays, limit]).map { r in
            let s: String = r["statement"]
            if (r["source"] as String) == stated { return "【自述】\(s)" }
            return "【观察 · \(r["evidence_days"] as Int) 天】\(s)（置信度 \(String(format: "%.2f", r["confidence"] as Double))）"
        }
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
