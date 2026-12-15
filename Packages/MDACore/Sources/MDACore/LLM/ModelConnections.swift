import Foundation
import GRDB

/// A credential reference belongs to one exact base URL. The credential itself never goes into settings.
public struct ModelConnection: Identifiable, Codable, Equatable, Sendable {
  public let id: String
  public var title: String
  public var baseURL: String
  public var fast: String
  public var deep: String
  public var credential: UUID?
  public var jsonModels: Set<String> = []
  public var visionModels: Set<String> = []
  public var shareImages = false
  public init(title: String = "", baseURL: String = "", fast: String = "", deep: String = "") {
    id = UUID().uuidString
    self.title = title
    self.baseURL = baseURL
    self.fast = fast
    self.deep = deep
  }
  public func model(_ tier: LLMTier) -> String { tier == .deep && !deep.isEmpty ? deep : fast }

  public static func normalize(_ raw: String) throws -> String {
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let c = URLComponents(string: value), let host = c.host?.lowercased(), !host.isEmpty,
      c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
      c.scheme == "https"
        || (c.scheme == "http" && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)),
      !value.contains("\\"), !value.contains(where: { $0.isWhitespace }),
      c.url != nil, (1...65535).contains(c.port ?? 443)
    else { throw ConnectionError.address }
    var base = value
    while base.hasSuffix("/") { base.removeLast() }
    if base.hasSuffix("/chat/completions") { base.removeLast("/chat/completions".count) }
    return base
  }
}

public enum ConnectionError: LocalizedError {
  case address, key, response, probe
  case status(Int)
  public var errorDescription: String? {
    switch self {
    case .address: "请输入 HTTPS API 地址，本机回环地址也可使用 HTTP。地址不能包含密钥、查询或片段。"
    case .key: "无法读取此连接的密钥，请重新填写。"
    case .response: "未收到完整的 Chat Completions 文本。请检查模型和地址。"
    case .probe: "模型未按要求返回 JSON，未通过测试。"
    case .status(let code): "服务返回 HTTP \(code)，请检查地址、密钥和模型。"
    }
  }
}

public struct ModelRoutes: Codable, Equatable, Sendable {
  public static let key = "llm.routes.v1"
  public static let jobs: [(String, String)] = [
    (ProjectDigest.name,"项目现状"),
    (DelegationMatch.name,"Skydive 委托归线"),
    (QuickTidy.name, "输入整理"), (SubtitleAttribution.name, "活动归类"), (KeyframeDescribe.name, "关键截图"),
    (LineClaim.name, "工作线认领"), (TimingTask.name, "待办时间"), (SilenceReview.name, "停提醒复核"),
    (Replan.name, "动态排程"), (DaydreamAttribution.name, "日梦归类"), (DaydreamReview.name, "日梦回顾"),
    (DaydreamPlan.name, "日梦计划"),
  ]
  public var connections: [ModelConnection] = []
  public var primary: String?
  public var overrides: [String: String] = [:]
  public init() {}
  public func selected(_ task: String, fallback: BackendChoice) -> String {
    overrides[task] ?? primary ?? fallback.rawValue
  }
  public func save(_ settings: SettingsStore, builtin: BackendChoice) throws {
    try settings.db.writer.write { db in
      for (key, value) in [
        (Self.key, try JSON.string(self)), (SettingKey.backend, try JSON.string(builtin.rawValue)),
      ] {
        try db.execute(
          sql:
            "INSERT INTO settings(key,value) VALUES (?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
          arguments: [key, value])
      }
    }
  }
  public static func load(_ settings: SettingsStore) throws -> Self {
    try settings.db.writer.read { db in
      guard
        let raw = try String.fetchOne(
          db, sql: "SELECT value FROM settings WHERE key=?", arguments: [key])
      else { return Self() }
      return try JSON.decode(Self.self, raw)
    }
  }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

public struct CompatibleBackend: LLMBackend {
  public typealias Secret = @Sendable (UUID, String) -> String?
  public var name: String { "compatible/" + connection.id }
  public var enforcesSchema: Bool { false }
  public func supportsImages(model: String) -> Bool {
    connection.shareImages && connection.visionModels.contains(model)
  }
  public var supportsWebSearch: Bool { false }
  public var isConfigured: Bool {
    !model.isEmpty && (connection.credential == nil || key?.isEmpty == false)
  }
  let connection: ModelConnection
  let model: String
  let key: String?
  let session: URLSession
  private static let client: URLSession = {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.httpShouldSetCookies = false
    cfg.urlCredentialStorage = nil
    cfg.urlCache = nil
    return URLSession(configuration: cfg, delegate: NoRedirect(), delegateQueue: nil)
  }()
  public init(
    _ connection: ModelConnection, model: String, key: String?, session: URLSession? = nil
  ) {
    self.connection = connection
    self.model = model
    self.key = key
    self.session = session ?? Self.client
  }

  private func send(_ path: String, body: Data? = nil, timeout: TimeInterval) async throws -> Data {
    let base = try ModelConnection.normalize(connection.baseURL)
    guard let url = URL(string: base + "/" + path) else { throw ConnectionError.address }
    var request = URLRequest(url: url, timeoutInterval: timeout)
    if connection.credential != nil && key?.isEmpty != false { throw ConnectionError.key }
    if let key, !key.isEmpty {
      guard !key.contains(where: \.isNewline) else { throw ConnectionError.key }
      request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
    }
    if let body {
      request.httpMethod = "POST"
      request.httpBody = body
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw ConnectionError.response }
    guard (200..<300).contains(http.statusCode) else {
      throw ConnectionError.status(http.statusCode)
    }
    return data
  }

  public func models() async throws -> [String] {
    struct List: Decodable {
      struct Entry: Decodable { let id: String }
      let data: [Entry]
    }
    let data = try await send("models", timeout: 20)
    return try JSONDecoder().decode(List.self, from: data).data.map(\.id).sorted()
  }

  private func complete(
    system: String, prompt: String, json: Bool, images: [String], timeout: TimeInterval
  ) async throws -> LLMResponse {
    var user: [String: Any] = ["role": "user", "content": prompt]
    if !images.isEmpty {
      var parts: [[String: Any]] = [["type": "text", "text": prompt]]
      for image in images { parts.append(["type": "image_url", "image_url": ["url": image]]) }
      user["content"] = parts
    }
    var body: [String: Any] = [
      "model": model, "messages": [["role": "system", "content": system], user], "stream": false,
    ]
    if json { body["response_format"] = ["type": "json_object"] }
    let data = try await send(
      "chat/completions", body: JSONSerialization.data(withJSONObject: body), timeout: timeout)
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let choice = (obj["choices"] as? [[String: Any]])?.first,
      choice["finish_reason"] as? String != "length",
      let message = choice["message"] as? [String: Any],
      let content = message["content"] as? String,
      !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { throw ConnectionError.response }
    return LLMResponse(
      rawOutput: content, stderrTail: "", backendName: name, model: obj["model"] as? String)
  }
  public func run(_ request: LLMRequest) async throws -> LLMResponse {
    guard !request.webSearch, request.images.isEmpty || supportsImages(model: model) else {
      throw ConnectionError.response
    }
    let images = try request.images.map { url -> String in
      guard url.isFileURL else { throw ConnectionError.response }
      let data = try Data(contentsOf: url)
      guard data.starts(with: [0xff, 0xd8, 0xff]) || data.starts(with: [0x89, 0x50, 0x4e, 0x47])
      else { throw ConnectionError.response }
      let type = data.starts(with: [0x89, 0x50, 0x4e, 0x47]) ? "png" : "jpeg"
      return "data:image/\(type);base64," + data.base64EncodedString()
    }
    return try await complete(
      system: DeepSeekBackend.systemPrompt(
        schema: String(decoding: request.schemaJSON, as: UTF8.self)), prompt: request.prompt,
      json: connection.jsonModels.contains(model), images: images, timeout: request.timeout)
  }

  /// Probe only synthetic content. A server accepting a flag is not proof of JSON schema enforcement.
  public func probe(image: (uri: String, digits: String)? = nil) async throws -> Bool {
    let challenge = UUID().uuidString
    let prompt =
      image == nil
      ? "Return JSON with a single field check containing \(challenge)"
      : "Read the digits in this image. Return JSON with a single string field check containing those digits."
    for json in image == nil ? [true, false] : [connection.jsonModels.contains(model)] {
      do {
        let output = try await complete(
          system: "Return only JSON.", prompt: prompt, json: json,
          images: image.map { [$0.uri] } ?? [], timeout: 40)
        let answer =
          (try? JSONDecoder().decode([String: String].self, from: Data(output.rawOutput.utf8)))?[
            "check"]
        guard answer == (image?.digits ?? challenge) else { throw ConnectionError.probe }
        return json
      } catch ConnectionError.status(let code) where json && [400, 422].contains(code) { continue }
    }
    throw ConnectionError.probe
  }
}
