import Foundation
import GRDB

/// A channel is not a project. Only the project match changes work-line totals.
public enum ActivityKind: String, Codable, Sendable, CaseIterable {
  case project, communication, upkeep, leisure, unknown, away
  public var label: String {
    switch self {
    case .project: "项目投入"
    case .communication: "日常沟通"
    case .upkeep: "工具维护与杂务"
    case .leisure: "休息娱乐"
    case .unknown: "待确认"
    case .away: "离开电脑"
    }
  }
}

enum ActivityKinds {
  typealias Run = TodayReader.RunRow

  static func normalized(_ title: String) -> String {
    title.precomposedStringWithCompatibilityMapping.lowercased().filter { !$0.isWhitespace }
  }

  static func chatMap(_ spheres: [Sphere]) -> [String: String] {
    let groups = Dictionary(
      grouping: spheres.filter { $0.status == .active || $0.status == .shelved }
    ) {
      normalized($0.name)
    }
    return groups.filter { $0.key.count >= 3 && $0.value.count == 1 }.mapValues { $0[0].id }
  }

  static func identify(bundle: String, title: String, url: String?, map: [String: String]) -> (
    ActivityKind, String?
  ) {
    if LarkNavigation.isLark(bundle) {
      if title.hasPrefix("会话：") {
        let chat = normalized(String(title.dropFirst(3)))
        if let id = map[chat] { return (.project, id) }
        return (chat.isEmpty ? .unknown : .communication, nil)
      }
      return (["消息", "Messenger", "邮件", "Mail"].contains(title) ? .communication : .unknown, nil)
    }
    if ["com.tencent.xinWeChat", "com.apple.mail", "com.microsoft.Outlook", "com.apple.MobileSMS"]
      .contains(bundle)
    {
      return (.communication, nil)
    }
    if let host = url.flatMap({ URL(string: $0)?.host()?.lowercased() }),
      ["mail.google.com", "outlook.live.com", "outlook.office.com", "outlook.office365.com"]
        .contains(host)
    {
      return (.communication, nil)
    }
    if ["com.example.MyDailyAttention", "com.apple.systempreferences"].contains(bundle) {
      return (.upkeep, nil)
    }
    if bundle == CodexWorkspace.bundle {
      let t = title.lowercased()
      if ["settings", "设置"].contains(t) || t.hasPrefix("排查 mac ") || t.hasPrefix("修复 macos ")
        || (t.contains("codex") && (t.contains("上下文窗口") || t.contains("context window")))
      {
        return (.upkeep, nil)
      }
    }
    return (.unknown, nil)
  }

  /// Intersect evidence with the resolved intervals. Don't extend activity over
  /// gaps, override private/manual/claimed intervals or change time at computer.
  static func apply(
    _ db: Database, runs: [(Run, String)], from: Double, to: Double,
    claims: Set<String>, spheres: [Sphere], excluded: Set<String>
  ) throws -> [(Run, String)] {
    let chores = Chores.ids(spheres)
    let map = chatMap(spheres)
    guard !runs.isEmpty else { return [] }
    let screens = try Row.fetchAll(
      db,
      sql: """
        SELECT captured_at,window_title,app_bundle_id FROM screenshots
        WHERE captured_at>=? AND captured_at<? AND window_title LIKE '会话：%'
          AND app_bundle_id IN ('com.larksuite.larkApp','com.bytedance.macos.feishu')
        ORDER BY captured_at
        """, arguments: [from, to])
    var screenIndex = 0
    var context = ProjectVocabulary()
    var trained: ProjectVocabulary?
    let cursor = try Row.fetchCursor(
      db,
      sql: """
        SELECT start_at,end_at,app_bundle_id,app_name,window_title,url FROM activity_segments
        WHERE start_at < ? AND end_at > ? AND app_bundle_id IS NOT NULL
        AND coalesce(event,'') NOT IN ('idle','locked') ORDER BY start_at
        """, arguments: [to, from])
    var result = [(Run, String)]()
    var row = try cursor.next()
    for (raw, source) in runs {
      var r = raw
      let chore = r.sphereId.map(chores.contains) == true
      let base: ActivityKind =
        r.label == "away"
        ? .away
        : r.sphereId == Leisure.id
          ? .leisure : chore ? .upkeep : r.sphereId == nil ? .unknown : .project
      r.activityKind = base
      guard base != .away, source != "user",
        !claims.contains(r.derivationId)
      else {
        result.append((r, source))
        continue
      }
      var start = r.start
      func append(
        _ end: Double, kind: ActivityKind, project: String? = nil, local: Bool = false,
        inferred: Bool = false
      ) {
        guard end > start else { return }
        var part = r
        part.start = start
        part.end = end
        part.activityKind = kind
        part.isSwitch = start == r.start && r.isSwitch
        if let project {
          part.sphereId = project
          if !inferred { part.label = "飞书同名会话" }
        }
        if local {
          part.sphereId = nil
          part.isSwitch = false
          part.label = kind == .upkeep ? "桌面组件" : "无可见前台窗口"
        }
        let origin =
          inferred
          ? "codex_semantic" : local ? "local_window" : project == nil ? source : "lark_chat"
        if let (last, previous) = result.last, last.id == part.id, last.end == start,
          previous == origin, last.activityKind == kind, last.sphereId == part.sphereId
        {
          result[result.count - 1].0.end = end
        } else {
          result.append((part, origin))
        }
        start = end
      }
      while let segment = row, (segment["start_at"] as Double) < r.end {
        let end: Double = segment["end_at"]
        if end > start {
          append(segment["start_at"], kind: base)
          let bundle: String = segment["app_bundle_id"]
          let blocked = source == "private_app" || excluded.contains(segment["app_name"] ?? "")
          var title: String = segment["window_title"] ?? ""
          var inferredID: String?
          if !blocked && bundle == CodexWorkspace.bundle && !title.isEmpty {
            if base == .project, let id = r.sphereId {
              context.observe(title: title, line: id, start: start, end: min(end, r.end))
            } else if base == .unknown, let label = r.label, min(end, r.end) - start >= 8,
              context.hasContext(title: title, at: start)
            {
              if trained == nil {
                trained = try ProjectVocabulary.history(db, before: from, spheres: spheres)
              }
              if let trained {
                let texts = try String.fetchAll(
                  db,
                  sql: """
                    SELECT ocr_text FROM screenshots WHERE captured_at>=? AND captured_at<?
                    AND app_bundle_id=? AND window_title=? AND ocr_text IS NOT NULL ORDER BY captured_at LIMIT 3
                    """, arguments: [start, min(end, r.end), bundle, title])
                let body = texts.flatMap { OCRLayout.decode($0) }.filter {
                  $0.title == OCRLayout.main
                }
                .flatMap(\.lines).joined(separator: " ")
                inferredID = context.infer(
                  title: title, label: label, at: start, using: trained, body: body)
              }
            }
          }
          if let inferredID {
            append(min(end, r.end), kind: .project, project: inferredID, inferred: true)
          } else if bundle == WindowSnapshot.desktopBundle
            || (bundle == "com.example.MyDailyAttention" && title == "桌面组件")
          {
            append(
              min(end, r.end), kind: bundle == WindowSnapshot.desktopBundle ? .unknown : .upkeep,
              local: true)
          } else if base == .project || base == .leisure {
            append(min(end, r.end), kind: base)
          } else {
            if !blocked, LarkNavigation.isLark(bundle), LarkNavigation.needsHeader(title) {
              while screenIndex < screens.count,
                (screens[screenIndex]["captured_at"] as Double) < start
              { screenIndex += 1 }
              var candidates = Set<String>()
              for screen in screens[screenIndex...] {
                let at: Double = screen["captured_at"]
                if at >= min(end, r.end) { break }
                if (screen["app_bundle_id"] as String) == bundle {
                  candidates.insert(screen["window_title"])
                }
              }
              if candidates.count == 1, let header = candidates.first { title = header }
            }
            // An exclusion forbids project inference. The app identity alone
            // can still describe a communication channel without reading its title.
            let (kind, id) = identify(
              bundle: bundle, title: blocked ? "" : title, url: blocked ? nil : segment["url"],
              map: map)
            append(
              min(end, r.end), kind: kind == .unknown ? base : kind, project: blocked ? nil : id)
          }
        }
        if end > r.end { break }
        row = try cursor.next()
      }
      append(r.end, kind: base)
    }
    return result
  }
}
