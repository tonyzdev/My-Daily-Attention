import Foundation

/// DeepSeek over its OpenAI-compatible Chat Completions API (https://api-docs.deepseek.com).
/// - Flash accepts inline JPEGs. Links are still read locally.
/// - JSON: `response_format: json_object` guarantees valid JSON, not the shape, so the task's JSON Schema goes
///   into the system prompt and the runner validates the output (and retries once) — `enforcesSchema` is false.
/// - Thinking: on by default at DeepSeek; the request's reasoning effort decides ("none" turns it off, used for
///   the fast tier).
/// - Non-streaming requests get blank keep-alive lines while queued; the server closes after 10 min without
///   starting, so the overall timeout is the request's.
public struct DeepSeekBackend: LLMBackend {
    public static let defaultModel = "deepseek-flash"
    public static let endpoint = URL(string: "https://api.deepseek.com/chat/completions")!

    public let name = "deepseek"
    public var enforcesSchema: Bool { false }
    public func supportsImages(model: String) -> Bool {
        Self.visionModels.contains(model)
    }
    static let visionModels: Set<String> = [defaultModel, "deepseek-v4-flash", "deepseek-v4-flash-vision-exp"]
    public var supportsWebSearch: Bool { false }

    let apiKey: @Sendable () -> String?
    let endpoint: URL
    let session: URLSession

    public init(endpoint: URL = DeepSeekBackend.endpoint, apiKey: @escaping @Sendable () -> String?) {
        self.endpoint = endpoint
        self.apiKey = apiKey
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 660        // between bytes; keep-alive lines arrive meanwhile
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: c)
    }

    public var isConfigured: Bool { !(apiKey() ?? "").isEmpty }

    static func systemPrompt(schema: String) -> String {
        """
        你只输出 JSON。输出必须是一个 JSON 对象，严格符合下面的 JSON Schema：
        - required 里的每个字段都要有，不能有 schema 没列出的字段；
        - 类型必须对：boolean 就写 true/false，integer 写整数，字符串写字符串；只有 schema 允许 null 时才用 null；
        - enum 只能取列出的值；
        - 不要输出 JSON 之外的任何文字，不要用 markdown 代码块。

        JSON Schema：
        \(schema)
        """
    }

    /// All three image producers supply downscaled JPEG copies in prompt order.
    static func body(_ r: LLMRequest) throws -> Data {
        let schema = String(decoding: r.schemaJSON, as: UTF8.self)
        let thinking = r.model.reasoningEffort != "none"
        guard !r.webSearch else { throw LLMError.backendUnavailable("DeepSeek: web search disabled") }
        var content: Any = r.prompt
        if !r.images.isEmpty {
            guard visionModels.contains(r.model.model) else { throw LLMError.backendUnavailable("此 DeepSeek 模型不支持图片") }
            var parts: [[String: Any]] = [["type": "text", "text": r.prompt]]
            for url in r.images {
                guard url.isFileURL else { throw LLMError.backendUnavailable("需要本地图片") }
                let data = try Data(contentsOf: url)
                guard data.starts(with: [0xff, 0xd8, 0xff]) else { throw LLMError.backendUnavailable("需要 JPEG 图片") }
                let uri = "data:image/jpeg;base64," + data.base64EncodedString()
                parts.append(["type": "image_url", "image_url": ["url": uri]])
            }
            content = parts
        }
        let body: [String: Any] = [
            "model": r.model.model,
            "messages": [["role": "system", "content": systemPrompt(schema: schema)], ["role": "user", "content": content]],
            "response_format": ["type": "json_object"],
            "reasoning_effort": r.model.reasoningEffort,
            "max_tokens": thinking ? 65_536 : 16_384,
            "stream": false,
        ]
        let encoded = try JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes)
        guard encoded.count <= 48 * 1024 * 1024 else { throw LLMError.backendUnavailable("DeepSeek 请求超过 48 MiB") }
        return encoded
    }

    public func run(_ request: LLMRequest) async throws -> LLMResponse {
        guard let key = apiKey(), !key.isEmpty else { throw LLMError.backendUnavailable("没有 DeepSeek API key") }
        var req = URLRequest(url: endpoint, timeoutInterval: request.timeout)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try Self.body(request)
        let (data, resp): (Data, URLResponse)
        let session = self.session, sent = req, limit = request.timeout
        do {
            (data, resp) = try await withThrowingTaskGroup(of: (Data, URLResponse).self) { g in
                g.addTask { try await session.data(for: sent) }
                g.addTask { try await Task.sleep(for: .seconds(limit)); throw LLMError.timeout(limit) }
                defer { g.cancelAll() }
                return try await g.next()!
            }
        } catch let e as URLError where e.code == .timedOut { throw LLMError.timeout(request.timeout) }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard status == 200 else {
            let msg = ((try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any])
                .flatMap { ($0["error"] as? [String: Any])?["message"] as? String } ?? String(text.prefix(200))
            switch status {
            case 401: throw LLMError.backendUnavailable("DeepSeek API key 无效")
            case 402: throw LLMError.backendUnavailable("DeepSeek 余额不足")
            default: throw LLMError.http(status: status, message: msg)
            }
        }
        // Keep-alive blank lines precede the JSON body.
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let choice = (obj["choices"] as? [[String: Any]])?.first,
              let msg = choice["message"] as? [String: Any] else { throw LLMError.decodeFailed("deepseek: unexpected response") }
        let content = (msg["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let finish = choice["finish_reason"] as? String ?? ""
        if finish == "length" { throw LLMError.decodeFailed("deepseek: output cut off at max_tokens") }
        guard !content.isEmpty else { throw LLMError.emptyOutput }
        var note = "finish=\(finish)"
        if let u = obj["usage"] as? [String: Any] { note += " usage=\(u["prompt_tokens"] ?? "?")/\(u["completion_tokens"] ?? "?")" }
        return LLMResponse(rawOutput: content, stderrTail: note, backendName: name, model: obj["model"] as? String)
    }
}
