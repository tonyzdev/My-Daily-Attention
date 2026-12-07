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

    func prompt(for input: Input) -> String
    func images(for input: Input) -> [URL]
    func needsWebSearch(for input: Input) -> Bool
}

public extension LLMTask {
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
}

public protocol LLMBackend: Sendable {
    var name: String { get }
    func run(_ request: LLMRequest) async throws -> LLMResponse
}

public enum LLMError: Error, CustomStringConvertible {
    case backendUnavailable(String)
    case processFailed(code: Int32, stderr: String)
    case timeout(TimeInterval)
    case emptyOutput
    case decodeFailed(String)
    case paused

    public var description: String {
        switch self {
        case .backendUnavailable(let s): "backend unavailable: \(s)"
        case .processFailed(let c, let e): "codex exited \(c): \(e)"
        case .timeout(let t): "timeout after \(Int(t))s"
        case .emptyOutput: "empty output"
        case .decodeFailed(let s): "decode failed: \(s)"
        case .paused: "AI paused"
        }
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
