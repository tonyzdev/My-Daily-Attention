import Foundation

/// Model tier. Fast = paste tidy / subtitle attribution; deep = daydream.
public enum LLMTier: String, Codable, Sendable { case fast, deep }

/// A single kind of AI job: typed input/output, JSON Schema for the output, tier, prompt version.
/// Every concrete task (QuickTidy, SubtitleAttribution, KeyframeDescribe, Daydream sub-steps)
/// conforms to this and is run through `LLMRunner`, so all calls get the same archiving.
public protocol LLMTask: Sendable {
    associatedtype Input: Codable & Sendable
    associatedtype Output: Codable & Sendable

    static var name: String { get }
    static var promptVersion: String { get }
    static var tier: LLMTier { get }
    /// JSON Schema text (strict: every object has `additionalProperties: false` and all keys required).
    static var outputSchema: String { get }

    func validate(_ output: Output, for input: Input) throws
    func prompt(for input: Input) -> String
    func images(for input: Input) -> [URL]
    func needsWebSearch(for input: Input) -> Bool
}

public extension LLMTask {
    func validate(_ output: Output, for input: Input) throws {}
    func images(for input: Input) -> [URL] { [] }
    func needsWebSearch(for input: Input) -> Bool { false }
}

/// Model choice for a tier, resolved from settings at call time.
public struct ModelConfig: Codable, Sendable, Equatable {
    public var model: String
    public var reasoningEffort: String
    public init(model: String, reasoningEffort: String) { self.model = model; self.reasoningEffort = reasoningEffort }

    public static let defaultFast = ModelConfig(model: "gpt-6.2-sol", reasoningEffort: "low")
    public static let defaultDeep = ModelConfig(model: "gpt-6.2-astra", reasoningEffort: "high")
}

/// Backend-agnostic request. Backends only see this, never task types.
public struct LLMRequest: Sendable {
    public var callID: String
    public var prompt: String
    public var schemaJSON: Data
    public var model: ModelConfig
    public var webSearch: Bool
    public var images: [URL]
    public var timeout: TimeInterval
}

public struct LLMResponse: Sendable {
    public var rawOutput: String
    public var stderrTail: String
    public var backendName: String
    /// The model that actually answered, when the backend reports it (DeepSeek maps aliases).
    public var model: String?
    public init(rawOutput: String, stderrTail: String, backendName: String, model: String? = nil) {
        self.rawOutput = rawOutput; self.stderrTail = stderrTail; self.backendName = backendName; self.model = model
    }
}

public protocol LLMBackend: Sendable {
    var name: String { get }
    /// True when the backend itself constrains output to the schema (codex `--output-schema`). Otherwise the
    /// runner validates the output and retries once with the validation error.
    var enforcesSchema: Bool { get }
    /// Can take image inputs / search the web.
    func supportsImages(model: String) -> Bool
    var supportsWebSearch: Bool { get }
    var isConfigured: Bool { get }
    func run(_ request: LLMRequest) async throws -> LLMResponse
}

public extension LLMBackend {
    /// Has what it needs to run (e.g. an API key).
    var isConfigured: Bool { true }
    var enforcesSchema: Bool { true }
    func supportsImages(model: String) -> Bool { true }
    var supportsWebSearch: Bool { true }
}

public enum LLMError: Error, CustomStringConvertible {
    case backendUnavailable(String)
    case processFailed(code: Int32, stderr: String)
    case timeout(TimeInterval)
    case emptyOutput
    case decodeFailed(String)
    case paused
    /// The account is out of quota until `resetAt` (codex: "You've hit your usage limit … try again at …").
    case quotaExhausted(backend: String, resetAt: Date)
    /// Not run: the backend it needs is paused until `until`. The job waits (it is not a failure).
    case waiting(backend: String, until: Date)
    case http(status: Int, message: String)
    case schemaMismatch(String)

    /// One line, safe to show and to store on runs/jobs: the cause only, never the prompt or input that codex
    /// echoes to stderr (window titles, URLs, OCR text). The full stderr stays in the call archive (`detail`).
    public var description: String {
        switch self {
        case .backendUnavailable(let s): "backend unavailable: \(s)"
        case .processFailed(let c, let e): "codex exited \(c): \(Self.causeLine(e))"
        case .timeout(let t): "timeout after \(Int(t))s"
        case .emptyOutput: "empty output"
        case .decodeFailed(let s): "decode failed: \(String(s.prefix(300)))"
        case .paused: "AI paused"
        case .quotaExhausted(let b, let t): "quota: \(b) usage limit until \(BeijingTime.iso(t))"
        case .waiting(let b, let t): "waiting: \(b) until \(BeijingTime.iso(t))"
        case .http(let s, let m): "HTTP \(s): \(String(m.prefix(200)))"
        case .schemaMismatch(let s): "schema: \(String(s.prefix(300)))"
        }
    }

    /// Everything known, for the call archive only.
    public var detail: String {
        if case .processFailed(let c, let e) = self { return "codex exited \(c)\n\(e)" }
        return description
    }

    /// Not a failure: the job goes back to the queue untouched (AI paused, or waiting for a backend).
    public var isDeferral: Bool {
        switch self { case .paused, .waiting: true; default: false }
    }

    /// The line of a CLI's stderr that says what went wrong: the last "ERROR:" line, else the last line that
    /// isn't part of an echoed JSON/prompt dump. At most 240 characters.
    public static func causeLine(_ stderr: String) -> String {
        let lines = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let e = lines.last(where: { $0.hasPrefix("ERROR") || $0.hasPrefix("Error:") }) { return String(e.prefix(240)) }
        let plain = lines.last { l in
            guard let c = l.first else { return false }
            return !"{}[]\",".contains(c) && !l.hasPrefix("WARNING") && !l.contains("\": ")
        }
        return String((plain ?? "unknown error").prefix(240))
    }

    /// For errors stored before causes were extracted (e.g. a daydream run's error): keep the leading
    /// "step: codex exited 1:" and the cause, drop the dump.
    public static func displayCause(_ stored: String) -> String {
        guard let r = stored.range(of: "codex exited ") else { return String(stored.prefix(240)) }
        let head = stored[..<r.upperBound]
        let rest = stored[r.upperBound...]
        let code = rest.prefix { $0 != ":" }
        let tail = rest.dropFirst(code.count + 1)
        return "\(head)\(code): \(causeLine(String(tail)))"
    }
}

/// Validates that a schema is usable as a strict structured-output schema.
public enum SchemaCheck {
    public static func strictProblems(_ schema: Any, path: String = "$") -> [String] {
        guard let obj = schema as? [String: Any] else { return [] }
        var problems: [String] = []
        let type = obj["type"]
        let isObject = (type as? String) == "object" || ((type as? [String])?.contains("object") ?? false)
        if isObject {
            let props = obj["properties"] as? [String: Any] ?? [:]
            if (obj["additionalProperties"] as? Bool) != false { problems.append("\(path): additionalProperties must be false") }
            let req = Set(obj["required"] as? [String] ?? [])
            if req != Set(props.keys) { problems.append("\(path): required must list all properties") }
            for (k, v) in props { problems += strictProblems(v, path: "\(path).\(k)") }
        }
        if let items = obj["items"] { problems += strictProblems(items, path: "\(path)[]") }
        return problems
    }
}
