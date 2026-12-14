import Foundation
import Testing
@testable import MDACore

@Suite struct DeepSeekVisionTests {
    @Test func independentTiers() throws {
        let (runner, _) = try LiveDeepSeekTests.runner()
        try runner.settings.set(SettingKey.deepseekFastModel, "deepseek-chat")
        try runner.settings.set(SettingKey.deepseekDeepModel, "deepseek-v4-pro")
        #expect(runner.secondaryConfig(for: .fast).model == "deepseek-flash")
        #expect(runner.supportsImages(for: .fast))
        #expect(!runner.supportsImages(for: .deep))
        try runner.settings.set(SettingKey.deepseekFastModel, "unknown")
        try runner.settings.set(SettingKey.deepseekDeepModel, "deepseek-flash")
        #expect(!runner.supportsImages(for: .fast))
        #expect(runner.supportsImages(for: .deep))
    }

    @Test func orderedImagesAndModelGuard() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let urls = try ["A", "B"].map { label in
            let src = dir.appendingPathComponent(label + ".png")
            try QuotaTests.textPNG(label).write(to: src)
            return try ImageDownscale.uploadCopy(of: src, to: dir.appendingPathComponent(label + ".jpg"))
        }
        var req = LLMRequest(callID: "c", prompt: "test", schemaJSON: Data("{}".utf8),
                             model: .init(model: "deepseek-flash", reasoningEffort: "high"),
                             webSearch: false, images: urls, timeout: 60)
        let body = try DeepSeekBackend.body(req)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try #require(json["messages"] as? [[String: Any]])
        let blocks = try #require(messages.last?["content"] as? [[String: Any]])
        #expect(blocks.first?["text"] as? String == "test")
        let images = blocks.compactMap { ($0["image_url"] as? [String: String])?["url"] }
        let expected = try urls.map { "data:image/jpeg;base64," + (try Data(contentsOf: $0)).base64EncodedString() }
        #expect(images == expected)
        req.model.model = "deepseek-v4-pro"
        #expect(throws: LLMError.self) { try DeepSeekBackend.body(req) }
    }
}
