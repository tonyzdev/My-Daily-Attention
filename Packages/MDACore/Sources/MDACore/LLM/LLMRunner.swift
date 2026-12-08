import Foundation
import GRDB

/// The single path through which every LLM call goes: pick the backend (tier setting, what the task needs,
/// quota pauses) → run → validate (backends that don't enforce the schema get one retry with the problems) →
/// archive every attempt (DB row in `llm_calls` + files) → decode.
public struct LLMRunner: Sendable {
    public let db: AppDatabase
    /// The primary backend (codex). Tasks with images or web search always use it.
    public let backend: any LLMBackend
    /// Optional second backend for text-only tasks (DeepSeek).
    public let secondary: (any LLMBackend)?
    public let archiveRoot: URL?
    public let settings: SettingsStore
    public var gate: BackendGate { BackendGate(settings) }

    public init(db: AppDatabase, backend: any LLMBackend, secondary: (any LLMBackend)? = nil, archiveRoot: URL? = AppPaths.llmArchiveDir) {
        self.db = db; self.backend = backend; self.secondary = secondary; self.archiveRoot = archiveRoot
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
    /// The secondary's model: thinking off for the fast tier (latency), on for deep.
    public func secondaryConfig(for tier: LLMTier) -> ModelConfig {
        ModelConfig(model: gate.deepseekModel, reasoningEffort: tier == .fast ? "none" : "high")
    }

    public enum Route: Sendable {
        case run(any LLMBackend, ModelConfig)
        case wait(backend: String, until: Date)
    }

    /// Where a call goes now. The tier's chosen backend; tasks with images / web search always go to the primary.
    /// The primary paused for quota: text tasks go to the secondary when the fallback is on, the rest wait.
    public func route(tier: LLMTier, needsPrimary: Bool, now: Date = Date(), forcePrimary: Bool = false) -> Route {
        if forcePrimary { return .run(backend, modelConfig(for: tier)) }
        let g = gate
        let second = secondary.flatMap { $0.isConfigured && !needsPrimary ? $0 : nil }
        if let second, g.choice(for: tier) == .deepseek { return .run(second, secondaryConfig(for: tier)) }
        if let until = g.pausedUntil(backend.name, now: now) {
            if let second, g.fallbackToDeepSeek { return .run(second, secondaryConfig(for: tier)) }
            return .wait(backend: backend.name, until: until)
        }
        return .run(backend, modelConfig(for: tier))
    }

    public func canRun(tier: LLMTier, needsPrimary: Bool, now: Date = Date()) -> Bool {
        if case .run = route(tier: tier, needsPrimary: needsPrimary, now: now) { return true }
        return false
    }

    public struct Result<O: Sendable>: Sendable { public var output: O; public var callID: String }

    /// `forcePrimary`: the primary only, even while paused (the "现在重试" probe); a quota error is thrown.
    public func run<T: LLMTask>(_ task: T, _ input: T.Input, jobID: Int64? = nil,
                                timeout: TimeInterval? = nil, forcePrimary: Bool = false) async throws -> Result<T.Output> {
        if settings.get(SettingKey.aiPaused, default: false) { throw LLMError.paused }
        let prompt = task.prompt(for: input)
        let images = task.images(for: input)
        let search = task.needsWebSearch(for: input)
        let inputJSON = try JSON.string(input)
        var feedback: String?
        var lastBackend: String?
        for _ in 0..<4 {
            let (be, model): (any LLMBackend, ModelConfig)
            switch route(tier: T.tier, needsPrimary: !images.isEmpty || search, forcePrimary: forcePrimary) {
            case .wait(let b, let until): throw LLMError.waiting(backend: b, until: until)
            case .run(let b, let m): (be, model) = (b, m)
            }
            if lastBackend != be.name { feedback = nil }
            lastBackend = be.name
            let callID = IDs.new()
            let fullPrompt = feedback.map { prompt + "\n\n【上一次输出不符合要求】\n\($0)\n请重新输出完整的 JSON，严格符合 schema。" } ?? prompt
            let req = LLMRequest(callID: callID, prompt: fullPrompt, schemaJSON: Data(T.outputSchema.utf8), model: model,
                                 webSearch: search, images: images,
                                 timeout: timeout ?? (T.tier == .deep ? 1800 : 240))
            let started = Date()
            var raw: String?
            var served: String?
            var failure: Error?
            var decoded: T.Output?
            do {
                let resp = try await be.run(req)
                raw = resp.rawOutput
                served = resp.model
                let problems = be.enforcesSchema ? [] : JSONSchemaValidator.problems(json: resp.rawOutput, schema: T.outputSchema)
                if !problems.isEmpty { failure = LLMError.schemaMismatch(problems.joined(separator: "; ")) }
                else {
                    do { decoded = try JSONDecoder().decode(T.Output.self, from: Data(resp.rawOutput.utf8)) }
                    catch { failure = LLMError.decodeFailed("\(error)") }
                }
            } catch { failure = error }
            try await record(T.self, callID: callID, backend: be.name, model: served ?? model.model, effort: model.reasoningEffort,
                             search: search, images: images, jobID: jobID, started: started, input: inputJSON,
                             prompt: fullPrompt, raw: raw, failure: failure)
            guard let failure else { return Result(output: decoded!, callID: callID) }
            switch failure {
            case LLMError.quotaExhausted(let b, let resetAt):
                // Pause it (persisted) and route again: the fallback takes text tasks, otherwise this waits.
                try gate.pause(b, until: resetAt)
                if forcePrimary { throw failure }
                continue
            case LLMError.schemaMismatch(let p) where feedback == nil && !be.enforcesSchema:
                feedback = p; continue
            case LLMError.decodeFailed(let p) where feedback == nil && !be.enforcesSchema:
                feedback = p; continue
            case LLMError.emptyOutput where feedback == nil && !be.enforcesSchema:
                feedback = "输出是空的"; continue
            default:
                throw failure
            }
        }
        throw LLMError.backendUnavailable("no backend could run \(T.name)")
    }

    private func record<T: LLMTask>(_: T.Type, callID: String, backend: String, model: String, effort: String, search: Bool,
                                    images: [URL], jobID: Int64?, started: Date, input: String, prompt: String,
                                    raw: String?, failure: Error?) async throws {
        let finished = Date()
        let errorText = failure.map { ($0 as? LLMError)?.description ?? "\($0)" }
        let archiveDir = writeArchive(callID: callID, started: started, prompt: prompt, schema: T.outputSchema,
                                      input: input, output: raw, error: failure.map { ($0 as? LLMError)?.detail ?? "\($0)" }, images: images)
        try await db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO llm_calls (id, task_name, prompt_version, tier, backend, model, reasoning_effort, web_search,
                  image_count, job_id, started_at, finished_at, duration_ms, status, input_json, prompt_text,
                  output_json, error, archive_dir)
                VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """, arguments: [callID, T.name, T.promptVersion, T.tier.rawValue, backend, model,
                                 effort, search, images.count, jobID, started.unix, finished.unix,
                                 Int(finished.timeIntervalSince(started) * 1000), errorText == nil ? "ok" : "error",
                                 input, prompt, raw, errorText, archiveDir?.path])
        }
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
