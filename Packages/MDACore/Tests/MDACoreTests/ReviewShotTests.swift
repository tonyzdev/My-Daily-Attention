import Foundation
import Testing
@testable import MDACore

@Suite struct ReviewShotTests {
    @Test func textOnlyKeepsEvidenceWithoutDecodingImages() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bad.png")
        try Data("not an image".utf8).write(to: url)
        let shots = ["a", "b"].map {
            (ShotRow(id: $0, captured_at: 10, path: url.path, ocr_text: "OCR", app_bundle_id: nil, purged: false), "Line")
        }
        let text = try DaydreamStepJob.prepareShots(shots, textOnly: true)
        #expect(text.paths.isEmpty)
        #expect(text.ids == ["a", "b"])
        #expect(text.refs.map(\.ref) == ["S1", "S2"])
        #expect(text.refs.map(\.ocr) == ["OCR", "OCR"])
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("upload").path))
        #expect(throws: ImageDownscale.Failure.self) { try DaydreamStepJob.prepareShots(shots, textOnly: false) }
    }
}
