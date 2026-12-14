import Foundation

/// A selected sidebar button can expose only AXDescription. Never use a
/// description from the conversation itself, which may contain other content.
public enum LarkNavigation {
  public static func isLark(_ bundle: String?) -> Bool {
    bundle == "com.larksuite.larkApp" || bundle == "com.bytedance.macos.feishu"
  }

  static func needsHeader(_ title: String) -> Bool {
    ["", "消息", "Messenger", "Lark", "飞书", "Feishu"].contains(title)
  }

  /// Only a known project name above the adjacent chat toolbar qualifies.
  /// Ignore the conversation list, message body and ambiguous matches.
  static func header(_ boxes: [OCRLayout.Box], projects: [String: String]) -> String? {
    let tabs = boxes.filter { box in
      box.y < 0.25 && ["消息", "Messenger"].contains(box.text.trimmingCharacters(in: .whitespaces))
    }
    let names = Set(
      boxes.compactMap { box -> String? in
        guard box.x >= 0.26, box.y < 0.18,
          tabs.contains(where: {
            $0.y > box.y && $0.y - box.y < 0.10 && abs($0.x - box.x) < 0.07
          })
        else { return nil }
        let name = box.text.trimmingCharacters(in: .whitespaces)
        return projects[ActivityKinds.normalized(name)] == nil ? nil : name
      })
    guard names.count == 1, let name = names.first else { return nil }
    return "会话：" + name
  }

  /// Only reuse element references, never the previous conversation name.
  public static func canReuse(age: TimeInterval, timeSinceClick: TimeInterval) -> Bool {
    age >= 0 && age < 30 && timeSinceClick > age
  }

  public static func tabLabel(title: String?, value: String?, description: String?) -> String? {
    for field in [title, value, description] {
      if let text = field?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
        return text
      }
    }
    return nil
  }

  public static func isMessenger(_ tab: String?) -> Bool {
    tab == nil || tab == "消息" || tab == "Messenger"
  }

  public static func label(tab: String?, chat: String?) -> String? {
    guard isMessenger(tab) else { return tab }
    guard let chat, !chat.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return nil
    }
    return "会话：" + chat
  }
}

/// Never archive arbitrary WeChat names from the conversation list. Only expose
/// a verified existing project in the main pane's title strip.
enum WeChatHeader {
  static func generic(_ title: String) -> Bool {
    ["", "微信", "微信 (窗口)", "微信（窗口）", "WeChat", "WeChat (Window)"].contains(title)
  }
  static func header(_ boxes: [OCRLayout.Box], projects: [String: String]) -> String? {
    let matches = Set(
      boxes.compactMap { box -> String? in
        guard box.x >= 0.32, box.x < 0.8, box.y >= 0, box.y + box.h <= 0.095 else { return nil }
        let text = box.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard projects[ActivityKinds.normalized(text)] != nil else { return nil }
        return text
      })
    guard matches.count == 1, let name = matches.first else { return nil }
    return "会话：" + name
  }
}
