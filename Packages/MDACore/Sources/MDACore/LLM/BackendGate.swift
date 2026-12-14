import Foundation

/// Which backend the app uses (one for everything) and whether codex is paused for quota. All in `settings`,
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

    public var choice: BackendChoice { BackendChoice(rawValue: settings.get(SettingKey.backend, default: "codex")) ?? .codex }
    public func setChoice(_ c: BackendChoice) throws { try settings.set(SettingKey.backend, c.rawValue) }
    public func deepseekModel(for tier: LLMTier) -> String {
        let model = settings.get(tier == .fast ? SettingKey.deepseekFastModel : SettingKey.deepseekDeepModel, default: DeepSeekBackend.defaultModel)
        // Earlier releases saved the old default even when the user never edited it.
        return model == "deepseek-chat" ? DeepSeekBackend.defaultModel : model
    }
}
