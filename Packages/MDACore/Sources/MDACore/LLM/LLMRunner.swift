import Foundation
import GRDB

/// The single path through which every LLM call goes: resolve model for tier → backend →
/// archive (DB row in `llm_calls` + files) → decode. Archiving happens on success *and* failure.
public struct LLMRunner: Sendable {
    public let db: AppDatabase
    public let backend: any LLMBackend
    public let archiveRoot: URL?
    public let settings: SettingsStore

    public init(db: AppDatabase, backend: any LLMBackend, archiveRoot: URL? = AppPaths.llmArchiveDir) {
        self.db = db; self.backend = backend; self.archiveRoot = archiveRoot
        self.settings = SettingsStore(db)
    }

    public func modelConfig(for tier: LLMTier) -> ModelConfig {
        switch tier {
        case .fast: ModelConfig(model: settings.get(SettingKey.fastModel, default: ModelConfig.defaultFast.model),
                                reasoningEffort: settings.get(SettingKey.fastEffort, default: ModelConfig.defaultFast.reasoningEffort))
        case .deep: ModelConfig(model: settings.get(SettingKey.deepModel, default: ModelConfig.defaultDeep.model),
                                reasoningEffort: settings.get(SettingKey.deepEffort, default: ModelConfig.defaultDeep.reasoningEffort))
        }
    }

    public struct Result<O: Sendable>: Sendable { public var output: O; public var callID: String }

    public func run<T: LLMTask>(_ task: T, _ input: T.Input, jobID: Int64? = nil,
                                timeout: TimeInterval? = nil) async throws -> Result<T.Output> {
        if settings.get(SettingKey.aiPaused, default: false) { throw LLMError.paused }
        let callID = IDs.new()
        let model = modelConfig(for: T.tier)
        let prompt = task.prompt(for: input)
        let images = task.images(for: input)
        let search = task.needsWebSearch(for: input)
        let inputJSON = try JSON.string(input)
        let req = LLMRequest(callID: callID, prompt: prompt, schemaJSON: Data(T.outputSchema.utf8), model: model,
                             webSearch: search, images: images,
                             timeout: timeout ?? (T.tier == .deep ? 1800 : 240))
        let started = Date()
        var raw: String?
        var failure: Error?
        var decoded: T.Output?
        do {
            let resp = try await backend.run(req)
            raw = resp.rawOutput
            do { decoded = try JSONDecoder().decode(T.Output.self, from: Data(resp.rawOutput.utf8)) }
            catch { failure = LLMError.decodeFailed("\(error)") }
        } catch { failure = error }
        let finished = Date()

        let errorText = failure.map { "\($0)" }
        let rawOut = raw
        let archiveDir = writeArchive(callID: callID, started: started, prompt: prompt, schema: T.outputSchema,
                                      input: inputJSON, output: raw, error: failure.map { "\($0)" }, images: images)
        try await db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO llm_calls (id, task_name, prompt_version, tier, backend, model, reasoning_effort, web_search,
                  image_count, job_id, started_at, finished_at, duration_ms, status, input_json, prompt_text,
                  output_json, error, archive_dir)
                VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """, arguments: [callID, T.name, T.promptVersion, T.tier.rawValue, backend.name, model.model,
                                 model.reasoningEffort, search, images.count, jobID, started.unix, finished.unix,
                                 Int(finished.timeIntervalSince(started) * 1000), errorText == nil ? "ok" : "error",
                                 inputJSON, prompt, rawOut, errorText, archiveDir?.path])
        }
        if let failure { throw failure }
        return Result(output: decoded!, callID: callID)
    }

    private func writeArchive(callID: String, started: Date, prompt: String, schema: String, input: String,
                              output: String?, error: String?, images: [URL]) -> URL? {
        guard let root = archiveRoot else { return nil }
        let day = DayKey.string(for: started)
        let dir = root.appendingPathComponent(day, isDirectory: true).appendingPathComponent(callID, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try prompt.write(to: dir.appendingPathComponent("prompt.txt"), atomically: true, encoding: .utf8)
            try schema.write(to: dir.appendingPathComponent("schema.json"), atomically: true, encoding: .utf8)
            try input.write(to: dir.appendingPathComponent("input.json"), atomically: true, encoding: .utf8)
            if let output { try output.write(to: dir.appendingPathComponent("output.json"), atomically: true, encoding: .utf8) }
            if let error { try error.write(to: dir.appendingPathComponent("error.txt"), atomically: true, encoding: .utf8) }
            if !images.isEmpty {
                try images.map(\.path).joined(separator: "\n").write(to: dir.appendingPathComponent("images.txt"), atomically: true, encoding: .utf8)
            }
            return dir
        } catch { return nil }
    }
}

/// All "day" keys use Beijing time.
public enum DayKey {
    public static let timeZone = TimeZone(identifier: "Asia/Shanghai")!
    public static func string(for date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = timeZone; f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
}
