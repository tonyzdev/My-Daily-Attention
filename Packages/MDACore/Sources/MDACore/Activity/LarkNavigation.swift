import Foundation

/// A selected sidebar button can expose only AXDescription. Never use a
/// description from the conversation itself, which may contain other content.
public enum LarkNavigation {
    /// Only reuse element references, never the previous conversation name.
    public static func canReuse(age: TimeInterval, timeSinceClick: TimeInterval) -> Bool {
        age >= 0 && age < 30 && timeSinceClick > age
    }

    public static func tabLabel(title: String?, value: String?, description: String?) -> String? {
        for field in [title, value, description] {
            if let text = field?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
        }
        return nil
    }

    public static func isMessenger(_ tab: String?) -> Bool {
        tab == nil || tab == "消息" || tab == "Messenger"
    }

    public static func label(tab: String?, chat: String?) -> String? {
        guard isMessenger(tab) else { return tab }
        guard let chat, !chat.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return "会话：" + chat
    }
}
