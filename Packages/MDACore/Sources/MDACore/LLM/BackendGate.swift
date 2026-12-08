import Foundation

/// Which backend a tier uses, whether a backend is paused for quota, and the fallback rule. All in `settings`,
/// so a pause survives a restart.
public enum BackendChoice: String, Codable, Sendable, CaseIterable { case codex, deepseek }

public struct BackendGate: Sendable {
    public let settings: SettingsStore
    public init(_ settings: SettingsStore) { self.settings = settings }

    static func pauseKey(_ backend: String) -> String { "llm.pause.\(backend)" }

    /// Until when `backend` is out of quota (nil: not paused, or the pause has passed).
    public func pausedUntil(_ backend: String, now: Date = Date()) -> Date? {
        let t: Double = settings.get(Self.pauseKey(backend), default: 0)
        return t > now.unix ? Date(timeIntervalSince1970: t) : nil
    }
    /// A pause that was set and whose time has come (the resume work hasn't run yet).
    public func expiredPause(_ backend: String, now: Date = Date()) -> Date? {
        let t: Double = settings.get(Self.pauseKey(backend), default: 0)
        return t > 0 && t <= now.unix ? Date(timeIntervalSince1970: t) : nil
    }
    public func pause(_ backend: String, until: Date) throws { try settings.set(Self.pauseKey(backend), until.unix) }
    public func clearPause(_ backend: String) throws { try settings.set(Self.pauseKey(backend), 0.0) }

    public func choice(for tier: LLMTier) -> BackendChoice {
        BackendChoice(rawValue: settings.get(tier == .fast ? SettingKey.fastBackend : SettingKey.deepBackend, default: "codex")) ?? .codex
    }
    /// "Codex 额度用完时，文字任务改用 DeepSeek" (default on).
    public var fallbackToDeepSeek: Bool { settings.get(SettingKey.deepseekFallback, default: true) }
    public var deepseekModel: String { settings.get(SettingKey.deepseekModel, default: DeepSeekBackend.defaultModel) }
}
