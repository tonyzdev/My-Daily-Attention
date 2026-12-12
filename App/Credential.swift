import Foundation
import Observation
import Security
import Synchronization

/// Keep the original service/account pairs so existing installations need no migration.
struct KeychainItem: Sendable {
    let service: String
    let account: String

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    struct Failure: LocalizedError {
        let status: OSStatus
        var errorDescription: String? {
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "无法访问钥匙串"
            return "\(message)（\(status)）"
        }
    }

    func read() throws -> String? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure(status: status) }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8), !value.isEmpty
        else { throw Failure(status: errSecDecode) }
        return value
    }

    func save(_ value: String) throws {
        let data = Data(value.utf8)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}

@MainActor @Observable
final class Credential {
    enum Status: String {
        case pending = "未读取", missing = "未设置", saved = "已存入钥匙串", environment = "环境变量", failed = "读取失败"
    }
    enum Action: Sendable { case refresh, save(String), delete }

    let title: String
    let variable: String
    private let item: KeychainItem
    private(set) var status: Status = .pending
    private(set) var busy = false
    private(set) var error: String?
    // The AI worker reads synchronously off the main actor.
    private nonisolated let cache = Mutex<String?>(nil)
    nonisolated var value: String? { cache.withLock { $0 } }

    init(_ title: String, variable: String, item: KeychainItem, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.title = title
        self.variable = variable
        self.item = item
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
            let result = try await Task.detached(priority: .userInitiated) { [item] () throws -> String? in
                switch action {
                case .refresh: return try item.read()
                case .save(let draft):
                    let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !value.isEmpty, !value.contains(where: \.isNewline) else {
                        throw KeychainItem.Failure(status: errSecParam)
                    }
                    try item.save(value)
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
