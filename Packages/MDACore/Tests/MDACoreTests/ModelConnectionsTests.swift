import Foundation
import GRDB
import Testing

@testable import MDACore

private final class ModelStub: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() {
    let uri = request.url!
    #expect(uri.host == "proxy.invalid")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic")
    let list = uri.path.hasSuffix("/models")
    #expect(uri.path == (list ? "/tenant/v1/models" : "/tenant/v1/chat/completions"))
    let data =
      list
      ? #"{"data":[{"id":"model-a"}]}"#
      : #"{"model":"test","choices":[{"message":{"content":"{\"ok\":true}"},"finish_reason":"stop"}]}"#
    client?.urlProtocol(
      self,
      didReceive: HTTPURLResponse(url: uri, statusCode: 200, httpVersion: nil, headerFields: nil)!,
      cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(data.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}

@Suite struct ModelConnectionsTests {
  @Test func normalizesOnlyChatSuffix() throws {
    for value in [
      "https://proxy.invalid/tenant/v1/", "https://proxy.invalid/tenant/v1/chat/completions/",
    ] {
      #expect(try ModelConnection.normalize(value) == "https://proxy.invalid/tenant/v1")
    }
    #expect(
      try ModelConnection.normalize("http://127.0.0.1:11434/v1") == "http://127.0.0.1:11434/v1")
    for invalid in [
      "https://bad:secret@host/v1", "http://example.com", "http://localhost.evil.test",
      "https://host?token=key", "file:///tmp", "https://host/v1#key", "",
    ] {
      #expect(throws: ConnectionError.self) { try ModelConnection.normalize(invalid) }
    }
  }
  @Test func customModelPaths() async throws {
    let c = ModelConnection(
      title: "Example", baseURL: "https://proxy.invalid/tenant/v1/chat/completions", fast: "model-a"
    )
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [ModelStub.self]
    let backend = CompatibleBackend(
      c, model: c.fast, key: "synthetic", session: URLSession(configuration: cfg))
    #expect(try await backend.models() == ["model-a"])
    let request = LLMRequest(
      callID: "q", prompt: "test", schemaJSON: Data("{}".utf8), model: .defaultFast,
      webSearch: false, images: [], timeout: 10)
    let response = try await backend.run(request)
    #expect(response.model == "test")
  }
  @Test func routesPersistAndMissingKeyNeverFallsBack() throws {
    let db = try AppDatabase.inMemory()
    let builtIn = FakeBackend { _ in "unexpected" }
    let runner = LLMRunner(db: db, backend: builtIn, archiveRoot: nil)
    var a = ModelConnection(title: "A", baseURL: "http://localhost:1234/v1", fast: "a")
    var b = ModelConnection(
      title: "B", baseURL: "https://second.invalid/v1", fast: "b", deep: "vision")
    b.shareImages = true
    b.visionModels = ["vision"]
    var routes = ModelRoutes()
    routes.connections = [a, b]
    routes.primary = a.id
    routes.overrides = [DaydreamReview.name: b.id, QuickTidy.name: "codex"]
    try runner.settings.set(ModelRoutes.key, routes)
    #expect(try ModelRoutes.load(runner.settings) == routes)
    #expect(runner.supportsImages(for: .deep, task: DaydreamReview.name))
    #expect(!runner.supportsImages(for: .fast, task: SubtitleAttribution.name))
    #expect(!runner.usesLocalPages(QuickTidy.self))
    #expect(runner.usesLocalPages(DaydreamReview.self))
    guard case .run(let be, let config) = runner.route(tier: .deep, task: DaydreamReview.name)
    else {
      Issue.record("expected custom")
      return
    }
    #expect(be.name == "compatible/" + b.id && config.model == "vision")
    guard case .run(_, let fast) = runner.route(tier: .deep, task: DaydreamPlan.name) else {
      Issue.record("expected default")
      return
    }
    #expect(fast.model == "a")
    a.credential = UUID()
    routes.connections = [a]
    try runner.settings.set(ModelRoutes.key, routes)
    #expect(!runner.canRun(tier: .fast))
    #expect(!runner.canRun(tier: .deep, task: DaydreamReview.name))
    #expect(builtIn.requests.isEmpty)
    try runner.settings.set(ModelRoutes.key, "corrupt")
    #expect(!runner.canRun(tier: .fast))
  }
}
