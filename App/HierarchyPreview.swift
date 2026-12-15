#if HIERARCHY_PREVIEW
import Foundation
import MDACore

enum HierarchyPreview {
    static let name = "MDA · 现状预览 02"
    static let arguments = ["--demo", "--demo-hierarchy", "--demo-now", "16:08"]

    static func prepare() {
        precondition(Bundle.main.bundleIdentifier == "dev.tonglin.MyDailyAttention.ProjectStatusPreview02")
        // The database is in memory. Route auxiliary files (e.g. pasted images) away from daily data.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MDAHierarchy-\(UUID())")
        guard setenv("MDA_SUPPORT_DIR", root.path, 1) == 0 else { fatalError("无法隔离预览目录") }
        precondition(AppPaths.supportDir.path == root.path)
    }

    struct Offline: LLMBackend {
        let name = "offline-preview"
        let isConfigured = false
        func run(_ request: LLMRequest) async throws -> LLMResponse {
            throw LLMError.backendUnavailable("预览不调用模型")
        }
    }
}
#endif
