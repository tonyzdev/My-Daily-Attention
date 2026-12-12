import Foundation
import GRDB

/// Maps only foreground Codex intervals. A running task, tool call or recently
/// modified transcript is never evidence that its window was being viewed.
struct CodexWorkspace: Sendable {
  static let bundle = "com.openai.codex"
  static let field = "codexSphere"
  struct Candidate: Sendable {
    var folder: String
    var submissions: [Date]
    var replies: [ReplyEvidence] = []
  }
  struct Group: Sendable {
    var candidates: [Candidate] = []
    var incomplete = false
  }
  var groups: [String: Group] = [:]

  // Include collisions outside the user's selection without keeping their paths,
  // titles or reading their messages. A truncated index cannot prove uniqueness.
  init(names: [String: String] = [:], selected: [String: Candidate] = [:], complete: Bool = true) {
    for (id, candidate) in selected {
      guard let title = names[id], !title.isEmpty, title != "Codex", title != "ChatGPT" else {
        continue
      }
      groups[title, default: Group()].candidates.append(candidate)
      if !complete { groups[title]?.incomplete = true }
    }
    for (id, title) in names where selected[id] == nil && groups[title] != nil {
      groups[title]?.incomplete = true
    }
  }

  struct Link: Sendable {
    let sphere: String
    let since: Date
  }
  static func links(_ db: Database) throws -> [String: Link] {
    let rows = try Row.fetchAll(
      db,
      sql: """
        SELECT path,sphere_id,linked_at FROM project_folders JOIN spheres ON spheres.id=sphere_id
        WHERE status='active'
        """)
    return Dictionary(
      uniqueKeysWithValues: rows.map {
        (
          $0["path"] as String,
          Link(sphere: $0["sphere_id"], since: Date(timeIntervalSince1970: $0["linked_at"]))
        )
      })
  }

  struct Marker: Sendable {
    let at: Date
    let title: String
    let folder: String
  }

  /// Accept an exact project name in the foreground window's chrome, never
  /// a reference to a project in chat content, the sidebar, or a substring.
  func headerFolder(title: String, lines: [String]) -> String? {
    guard let group = groups[title] else { return nil }
    let folders = Set(group.candidates.map(\.folder))
    let matches = folders.filter { path in
      let name = URL(fileURLWithPath: path).lastPathComponent
      return name.count >= 4
        && lines.contains { line in
          let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
          if text == name || text == path { return true }
          // A clipped absolute path is useful only with the exact parent and
          // a distinctive prefix. Never resolve a path by basename alone.
          let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path + "/"
          if text.hasPrefix(parent) {
            let component = text.dropFirst(parent.count)
            let shared = name.commonPrefix(with: String(component))
            if shared.count >= 6 && shared.count >= component.count - 2 { return true }
          }
          // The branch control may have a small icon before the folder name.
          guard let hit = text.range(of: name), text[..<hit.lowerBound].count <= 3,
            hit.lowerBound == text.startIndex || text[..<hit.lowerBound].last?.isWhitespace == true
          else { return false }
          let suffix = text[hit.upperBound...]
          return suffix.hasPrefix(" · ") || suffix.hasPrefix(" • ") || suffix.hasPrefix(" - ")
        }
    }
    return matches.count == 1 ? matches.first : nil
  }

  func resolve(_ draft: SegmentDraft, links: [String: Link], markers: [Marker]) -> String? {
    guard !draft.isAway, draft.bundleID == Self.bundle, let title = draft.windowTitle,
      let group = groups[title], draft.end > draft.start
    else { return nil }
    let eligible = group.candidates.filter {
      links[$0.folder].map { $0.since <= draft.start } == true
    }
    let spheres = Set(eligible.compactMap { links[$0.folder]?.sphere })
    guard !spheres.isEmpty else { return nil }
    if !group.incomplete && eligible.count == group.candidates.count && spheres.count == 1 {
      return spheres.first
    }
    let range = draft.start..<draft.end
    let folders = Set(eligible.map(\.folder))
    var anchors = markers.filter {
      $0.title == title && range.contains($0.at) && folders.contains($0.folder)
    }
    for c in eligible {
      for time in c.submissions where range.contains(time) {
        anchors.append(Marker(at: time, title: title, folder: c.folder))
      }
    }
    let ids = Set(anchors.compactMap { links[$0.folder]?.sphere })
    guard ids.count == 1 else { return nil }
    return ids.first
  }
}

extension SegmentRow {
  var codexSphere: String? {
    guard !isAway, app_bundle_id == CodexWorkspace.bundle else { return nil }
    return SubtitleBatcher.extraValue(self, CodexWorkspace.field)
  }
}
