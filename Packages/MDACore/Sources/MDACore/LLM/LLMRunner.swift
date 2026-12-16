import Foundation
import GRDB

/// The single path through which every LLM call goes: pick the backend (tier setting, what the task needs,
/// quota pauses) → run → validate (backends that don't enforce the schema get one retry with the problems) →
/// archive every attempt (DB row in `llm_calls` + files) → decode.
public struct LLMRunner: Sendable {
    public let db: AppDatabase
    /// Codex.
    public let backend: any LLMBackend
    /// DeepSeek. Used only when it is the selected backend; never as a fallback.
    public let secondary: (any LLMBackend)?
    let secret: CompatibleBackend.Secret
    public let archiveRoot: URL?
    public let settings: SettingsStore
    public var gate: BackendGate { BackendGate(settings) }

    public init(db: AppDatabase, backend: any LLMBackend, secondary: (any LLMBackend)? = nil, archiveRoot: URL? = AppPaths.llmArchiveDir, secret: @escaping CompatibleBackend.Secret = {_,_ in nil}) {
        self.secret = secret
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
        ModelConfig(model: gate.deepseekModel(for: tier), reasoningEffort: tier == .fast ? "none" : "high")
    }
    public func supportsImages(for tier: LLMTier, task: String = "") -> Bool {
        switch route(tier: tier, task: task) {
        case .run(let client, let model): return client.supportsImages(model: model.model)
        case .wait(let name, _):
            if name == backend.name { return backend.supportsImages(model: modelConfig(for:tier).model) }
            if name == Self.deepseekName { return secondary?.supportsImages(model:secondaryConfig(for:tier).model) ?? false }
            return false
        }
    }

    func usesLocalPages<T: LLMTask>(_ task: T.Type) -> Bool {
        if case .run(let client, _) = route(tier: T.tier, task: T.name) { return client.name != backend.name || !client.supportsWebSearch }
        return true
    }

    public enum Route: Sendable {
        case run(any LLMBackend, ModelConfig)
        case wait(backend: String, until: Date)
    }

    static let deepseekName = "deepseek"

    /// Where a call goes now: always the selected backend, never the other one. Codex paused for quota → wait
    /// (until the reset, or until the user switches). DeepSeek without a key → wait (until a key is saved).
    public func route(tier: LLMTier, task: String = "", now: Date = Date(), forcePrimary: Bool = false) -> Route {
        if forcePrimary { return .run(backend, modelConfig(for: tier)) }
        let wait = Route.wait(backend: "compatible", until: now.addingTimeInterval(3600))
        guard let routes = try? ModelRoutes.load(settings) else { return wait }
        let id = routes.selected(task, fallback: gate.choice)
        guard let builtin = BackendChoice(rawValue:id) else {
            guard let profile = routes.connections.first(where: { $0.id == id }) else { return wait }
            let model = profile.model(tier)
            let client = CompatibleBackend(profile,model:model,key:profile.credential.flatMap { secret($0,profile.baseURL) })
            guard client.isConfigured else { return wait }
            return .run(client,ModelConfig(model:model,reasoningEffort:"none"))
        }
        switch builtin {
        case .deepseek:
            guard let s = secondary, s.isConfigured else { return .wait(backend: Self.deepseekName, until: now.addingTimeInterval(3600)) }
            return .run(s, secondaryConfig(for: tier))
        case .codex:
            if let until = gate.pausedUntil(backend.name, now: now) { return .wait(backend: backend.name, until: until) }
            return .run(backend, modelConfig(for: tier))
        }
    }

    public func canRun(tier: LLMTier, task: String = "", now: Date = Date()) -> Bool {
        if case .run = route(tier: tier, task: task, now: now) { return true }
        return false
    }

    public struct Result<O: Sendable>: Sendable { public var output: O; public var callID: String }

    /// `forcePrimary`: the primary only, even while paused (the "现在重试" probe); a quota error is thrown.
    public func run<T: LLMTask>(_ task: T, _ input: T.Input, jobID: Int64? = nil,
                                timeout: TimeInterval? = nil, forcePrimary: Bool = false, privatePayload: Bool = false) async throws -> Result<T.Output> {
        if settings.get(SettingKey.aiPaused, default: false) { throw LLMError.paused }
        let prompt = task.prompt(for: input)
        let images = task.images(for: input)
        let search = task.needsWebSearch(for: input)
        let inputJSON = try JSON.string(input)
        var feedback: String?
        var selected: Route?
        for _ in 0..<4 {
            let (be, model): (any LLMBackend, ModelConfig)
            // Never send a retry, or the contents of an earlier reply, to another connection.
            let current = selected ?? route(tier: T.tier, task: T.name, forcePrimary: forcePrimary)
            selected = current
            switch current {
            case .wait(let b, let until): throw LLMError.waiting(backend: b, until: until)
            case .run(let b, let m): (be, model) = (b, m)
            }
            if (T.name == ConversationReview.name || T.name == ConversationCheck.name || T.name == FollowUpSignal.name) && !(be is DeepSeekBackend) {
                throw LLMError.backendUnavailable("会话跟进仅允许内置 DeepSeek")
            }
            // Jobs turn images / links into local text for a text-only backend; anything left is a bug, not a call.
            if (!images.isEmpty && !be.supportsImages(model: model.model)) || (search && !be.supportsWebSearch) {
                throw LLMError.backendUnavailable("\(be.name) can't take images or read links (\(T.name))")
            }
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
                    if let decoded { try task.validate(decoded, for: input) }
                }
            } catch { failure = error }
            // Contextual requests may contain transient conversation excerpts. Keep
            // timing/status for diagnostics, but never persist payloads or raw errors.
            try await record(T.self, callID: callID, backend: be.name, model: served ?? model.model, effort: model.reasoningEffort,
                             search: search, images: images, jobID: jobID, started: started, input: inputJSON,
                             prompt: fullPrompt, raw: raw, failure: failure, privatePayload: privatePayload)
            guard let failure else { return Result(output: decoded!, callID: callID) }
            switch failure {
            case LLMError.quotaExhausted(let b, let resetAt):
                // Wait for this provider. A model switch will wake queued jobs.
                try gate.pause(b, until: resetAt)
                if forcePrimary { throw failure }
                throw LLMError.waiting(backend: b, until: resetAt)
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
                                    raw: String?, failure: Error?, privatePayload: Bool) async throws {
        let finished = Date()
        let errorText = failure.map { ($0 as? LLMError)?.description ?? "\($0)" }
        let archiveDir = privatePayload ? nil : writeArchive(callID: callID, started: started, prompt: prompt, schema: T.outputSchema,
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
                                 privatePayload ? "{}" : input, privatePayload ? "" : prompt, privatePayload ? nil : raw, privatePayload && errorText != nil ? "private request failed" : errorText, archiveDir?.path])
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
