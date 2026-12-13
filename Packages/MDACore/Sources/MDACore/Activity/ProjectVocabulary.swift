import Foundation
import GRDB

/// Fallback for an unassigned Codex foreground segment, including temporary
/// workspaces. No access to unlinked logs. Never feed a guess back as training.
struct ProjectVocabulary {
  private var owners: [String: [String: Set<String>]] = [:]
  private var phrases: [String: [String: Set<String>]] = [:]
  private var duration: [String: [String: Double]] = [:]
  private var latest: [String: Double] = [:]

  private static let stop: Set<String> = [
    "codex", "claude", "session", "lark", "app", "chatgpt", "demo", "查看", "阅读", "切换", "消息", "会话",
    "打开", "生成", "搜索", "整理", "文件", "回复", "处理", "继续", "工作", "项目", "视频", "图片", "微信", "飞书", "浏览", "讨论",
    "进度", "研究", "方案", "任务", "修改", "检查", "排查", "代码", "登录", "设置", "界面", "窗口", "测试", "应用", "内容", "截图",
    "群聊", "聊天", "记录", "分析", "优化", "工具", "进行", "下载", "网站", "来回", "快速", "短暂", "开发", "确认", "设计", "流程",
    "网页",
  ]
  static func terms(_ text: String) -> Set<String> {
    var terms = Set<String>()
    var word = ""
    var previous: Character?
    func finish() {
      if word.count >= 4 && word.contains(where: \.isLetter) { terms.insert(word) }
      word = ""
    }
    for c in text.lowercased().prefix(1200) {
      if c.isASCII && (c.isLetter || c.isNumber) {
        word.append(c)
        previous = nil
      } else {
        finish()
        if c.isLetter {
          if let previous { terms.insert(String(previous) + String(c)) }
          previous = c
        } else {
          previous = nil
        }
      }
    }
    finish()
    return terms.subtracting(stop)
  }

  static func phrasesIn(_ text: String) -> Set<String> {
    let chars = Array(text.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(110))
    guard chars.count >= 5 else { return [] }
    return Set((0...(chars.count - 5)).map { String(chars[$0..<($0 + 5)]) })
  }

  mutating func teach(line: String, label: String, sample: String) {
    for phrase in Self.phrasesIn(label) {
      phrases[phrase, default: [:]][line, default: []].insert(sample)
    }
    for term in Self.terms(label) { owners[term, default: [:]][line, default: []].insert(sample) }
  }

  private final class Cache: @unchecked Sendable {
    struct Entry {
      weak var db: Database?
      let key: String
      let profile: ProjectVocabulary
    }
    private let lock = NSLock()
    private var values = [Entry]()
    func get(_ db: Database, _ key: String) -> ProjectVocabulary? {
      lock.lock()
      defer { lock.unlock() }
      return values.first { $0.db === db && $0.key == key }?.profile
    }
    func put(_ db: Database, _ key: String, _ profile: ProjectVocabulary) {
      lock.lock()
      defer { lock.unlock() }
      values.removeAll { $0.db == nil || ($0.db === db && $0.key == key) }
      values.insert(Entry(db: db, key: key, profile: profile), at: 0)
      if values.count > 16 { values.removeLast() }
    }
  }
  private static let cache = Cache()

  static func history(_ db: Database, before: Double, spheres: [Sphere]) throws -> Self {
    var result = Self()
    let eligible = Set(spheres.filter { $0.status == .active }.map(\.id)).subtracting(
      Chores.ids(spheres))
    let version =
      try String.fetchOne(
        db,
        sql: """
          SELECT json_array(
              (SELECT id FROM derivations WHERE kind='attribution' AND scope_start<? ORDER BY rowid DESC LIMIT 1),
              (SELECT json_group_array(batch) FROM undone_corrections),
              (SELECT json_group_array(derivation_id) FROM line_claims WHERE status='claimed'))
          """, arguments: [before]) ?? ""
    let key = String(before) + ":" + eligible.sorted().joined(separator: ",") + ":" + version
    if let saved = cache.get(db, key) { return saved }
    let past = try TodayReader.storedResolved(db, from: before - 7 * 86400, to: before).1
    for (r, _) in past where r.end - r.start >= 10 {
      guard let id = r.sphereId, eligible.contains(id), let label = r.label else { continue }
      result.teach(line: id, label: label, sample: r.id)
    }
    cache.put(db, key, result)
    return result
  }

  mutating func observe(title: String, line: String, start: Double, end: Double) {
    guard title.count >= 4, end - start >= 5 else { return }
    if start - (latest[title] ?? start) > 3 * 3600 { duration[title] = nil }
    duration[title, default: [:]][line, default: 0] += end - start
    latest[title] = end
  }

  func hasContext(title: String, at: Double) -> Bool {
    guard let last = latest[title], at >= last, at - last <= 3 * 3600,
      let history = duration[title], let first = history.max(by: { $0.value < $1.value }),
      first.value >= 120
    else { return false }
    return true
  }

  func infer(title: String, label: String, at: Double, using profile: Self, body: String = "")
    -> String?
  {
    guard hasContext(title: title, at: at),
      let first = duration[title]?.max(by: { $0.value < $1.value })
    else { return nil }
    let inLabel = Self.terms(label).subtracting(Self.terms(title))
    let signals = inLabel.union(Self.terms(body).subtracting(Self.terms(title)))
    var corroborated = false
    var strongBody = Set<String>()
    var evidence = Set<String>()
    for term in signals {
      guard let map = profile.owners[term], map.count == 1, let entry = map.first,
        entry.value.count >= 2
      else { continue }
      evidence.insert(entry.key)
      if inLabel.contains(term) { corroborated = true } else { strongBody.insert(term) }
    }
    guard let distribution = duration[title] else { return nil }
    // Require two independent strong phrases to agree if the label and
    // main pane contain conflicting subjects. A stray short OCR token
    // cannot outweigh a distinctive, repeated multi-character label.
    func strong(_ text: String) -> Set<String> {
      let extras = Self.phrasesIn(text).subtracting(Self.phrasesIn(title))
      return Set(
        extras.compactMap { phrase in
          guard let support = profile.phrases[phrase], support.count == 1, let pair = support.first,
            pair.value.count >= 2
          else { return nil }
          return pair.key
        })
    }
    let labelOwners = strong(label)
    if !labelOwners.isEmpty {
      guard labelOwners.count == 1, let owner = labelOwners.first,
        distribution[owner, default: 0] >= 120,
        evidence.contains(owner), strong(body).subtracting([owner]).isEmpty
      else { return nil }
      return owner
    }
    guard evidence == [first.key], first.value >= 0.75 * distribution.values.reduce(0, +) else {
      return nil
    }
    return (corroborated || strongBody.count >= 2) ? first.key : nil
  }
}
