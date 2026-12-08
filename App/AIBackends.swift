import Foundation
import MDACore
import Security

/// The DeepSeek API key: in the Keychain (entered in 菜单 → AI 模型), cached in memory so calls don't hit the
/// Keychain each time. Never logged or written anywhere else. For local testing, MDA_DEEPSEEK_API_KEY in the
/// environment takes precedence (nothing is stored).
final class DeepSeekKey: @unchecked Sendable {
    static let shared = DeepSeekKey()
    private let lock = NSLock()
    private var cached: String?
    private var loaded = false
    private static let service = "My Daily Attention · DeepSeek"

    var value: String? {
        lock.lock(); defer { lock.unlock() }
        if let env = ProcessInfo.processInfo.environment["MDA_DEEPSEEK_API_KEY"], !env.isEmpty { return env }
        if !loaded { cached = Self.read(); loaded = true }
        return cached
    }
    var isSet: Bool { !(value ?? "").isEmpty }

    func save(_ key: String) {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        Self.delete()
        var q = Self.query; q[kSecValueData as String] = Data(k.utf8); q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
        lock.lock(); cached = k; loaded = true; lock.unlock()
    }
    func forget() { Self.delete(); lock.lock(); cached = nil; loaded = true; lock.unlock() }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "api_key"]
    }
    private static func read() -> String? {
        var q = query; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    private static func delete() { SecItemDelete(query as CFDictionary) }
}

extension Date {
    /// "12/12 16:52" (Beijing).
    var monthDayHM: String {
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN"); f.timeZone = DayKey.timeZone; f.dateFormat = "M/d HH:mm"
        return f.string(from: self)
    }
}
