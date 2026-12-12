import Foundation
import Observation
import Synchronization

@MainActor @Observable
final class Credential {
    enum Status: String {
        case pending = "未读取", missing = "未设置", saved = "已存入本机", environment = "环境变量", failed = "读取失败"
    }
    enum Action: Sendable { case refresh, save(String), delete, importLegacy }

    let title: String
    let variable: String
    private let item: LocalCredential
    private let legacyRead: @Sendable () throws -> String?
    private(set) var status: Status = .pending
    private(set) var busy = false
    private(set) var error: String?
    // The AI worker reads synchronously off the main actor.
    private nonisolated let cache = Mutex<String?>(nil)
    nonisolated var value: String? { cache.withLock { $0 } }

    init(_ title: String, variable: String, item: LocalCredential,
         legacyRead: @escaping @Sendable () throws -> String?,
         environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.title = title
        self.variable = variable
        self.item = item
        self.legacyRead = legacyRead
        if let override = environment[variable], !override.isEmpty {
            cache.withLock { $0 = override }
            status = .environment
        }
    }

    @discardableResult
    func perform(_ action: Action) async -> Bool {
        guard !busy, status != .environment else { return false }
        busy = true
        defer { busy = false }
        error = nil
        do {
            let result = try await Task.detached(priority: .userInitiated) { [item, legacyRead] () throws -> String? in
                switch action {
                case .refresh: return try item.read()
                case .save(let draft):
                    let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !value.isEmpty, !value.contains(where: \.isNewline) else {
                        throw LocalCredential.Failure.invalid
                    }
                    try item.save(value)
                    return value
                case .importLegacy:
                    guard try item.read() == nil else { throw LocalCredential.Failure.exists }
                    guard let value = try legacyRead() else { throw LocalCredential.Failure.missing }
                    try item.save(value, replace: false)
                    return value
                case .delete:
                    try item.delete()
                    return nil
                }
            }.value
            cache.withLock { $0 = result }
            status = result == nil ? .missing : .saved
            return true
        } catch {
            if case .refresh = action {
                status = .failed
                self.error = error.localizedDescription + (value == nil ? "" : "。仍在使用上次读取的值。")
            } else {
                self.error = error.localizedDescription
            }
            return false
        }
    }
}
