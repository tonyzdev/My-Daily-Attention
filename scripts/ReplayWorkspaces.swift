import AppKit
import Foundation
import GRDB
import ImageIO

@testable import MDACore

/// Local maintenance tool. No agent invocations, network services or prompts.
/// The default run applies to an in-memory copy only.
@main enum ReplayWorkspaces {
  enum Failure: Error { case invalidArguments, invalidMapping, appRunning, invalidDatabase }
  struct Title: Decodable {
    let id: String
    let thread_name: String
  }

  static func requireStopped() throws {
    guard
      NSRunningApplication.runningApplications(withBundleIdentifier: "com.example.MyDailyAttention")
        .isEmpty
    else {
      throw Failure.appRunning
    }
  }

  static func main() throws {
    var args = Array(CommandLine.arguments.dropFirst())
    let apply = args.first == "--apply"
    if apply {
      args.removeFirst()
      try requireStopped()
    }
    guard args.isEmpty || (args.count == 3 && args[0] == "--also") else {
      throw Failure.invalidArguments
    }
    let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    var config = Configuration()
    config.readonly = true
    let source = try DatabaseQueue(path: AppPaths.databaseURL.path, configuration: config)
    let index = try DatabaseQueue(
      path: home.appendingPathComponent("state_5.sqlite").path, configuration: config)
    let now = Date()
    var links = try source.read { try CodexWorkspace.links($0) }
    // Explicit one-off historical assignment, without changing live directory access.
    if !args.isEmpty {
      let name = args[1]
      let path = args[2]
      let ids = try source.read {
        try String.fetchAll(
          $0, sql: "SELECT id FROM spheres WHERE name=? AND status IN ('active','shelved')",
          arguments: [name])
      }
      guard ids.count == 1, links[path] == nil, path.hasPrefix("/") else {
        throw Failure.invalidMapping
      }
      links[path] = .init(sphere: ids[0], since: .distantPast)
    }
    // Only this explicit replay can consider intervals before the folder was linked.
    links = links.mapValues { .init(sphere: $0.sphere, since: .distantPast) }
    let segments = try source.read {
      try SegmentRow.fetchAll(
        $0,
        sql: """
          SELECT * FROM activity_segments WHERE app_bundle_id=? AND end_at<=? ORDER BY start_at
          """, arguments: [CodexWorkspace.bundle, now.unix])
    }
    guard let start = segments.first?.start_at else {
      print("No Codex segments")
      return
    }
    let titles = Set(segments.compactMap(\.window_title))
    var names = [String: String]()
    for row in try Data(contentsOf: home.appendingPathComponent("session_index.jsonl")).split(
      separator: 10)
    {
      if let t = try? JSONDecoder().decode(Title.self, from: Data(row)) {
        names[t.id] = t.thread_name
      }
    }
    let rows = try index.read {
      try Row.fetchAll(
        $0, sql: "SELECT id,cwd,rollout_path,created_at FROM threads WHERE created_at<=?",
        arguments: [now.unix])
    }
    var selected = [String: CodexWorkspace.Candidate]()
    var created = [String: Double]()
    let decoder = JSONDecoder()
    for row in rows {
      let path: String = row["cwd"]
      let id: String = row["id"]
      guard let title = names[id], titles.contains(title), links[path] != nil else { continue }
      let file = URL(fileURLWithPath: row["rollout_path"] as String).resolvingSymlinksInPath()
      guard
        ["sessions", "archived_sessions"].contains(where: {
          file.path.hasPrefix(home.appendingPathComponent($0).path + "/")
        }),
        let data = try? Data(contentsOf: file, options: .mappedIfSafe),
        let head = data.prefix(262144).split(separator: 10, maxSplits: 1).first,
        let meta = try? decoder.decode(AgentLog.Line.self, from: Data(head)),
        meta.type == "session_meta", meta.payload?.id == id, meta.payload?.cwd == path
      else { continue }
      var times = [Date]()
      var replies = [ReplyEvidence]()
      if names.values.filter({ $0 == title }).count > 1 {
        let token = Data("Message".utf8)
        for l in data.split(separator: 10) where l.count < 524288 && l.range(of: token) != nil {
          guard let o = try? decoder.decode(AgentLog.Line.self, from: Data(l)),
            o.type == "event_msg",
            o.payload?.type == "item_completed", let item = o.payload?.item,
            let t = o.timestamp.flatMap(AgentLog.date), t.unix >= start
          else { continue }
          if item.type == "UserMessage" { times.append(t) }
          if item.type == "AgentMessage" {
            let text = item.content?.compactMap(\.text).joined(separator:" ") ?? ""
            if text.count >= 36 { replies.append(.init(at:t,text:text)) }
          }
        }
      }
      selected[id] = .init(folder: path, submissions: times, replies: replies)
      created[title] = min(created[title] ?? .infinity, row["created_at"] as Double)
    }
    let table = CodexWorkspace(names: names, selected: selected)
    let shots = try source.read {
      try Row.fetchAll(
        $0,
        sql: """
          SELECT s.captured_at,s.window_title,coalesce(s.path,o.path) AS path FROM screenshots s
          LEFT JOIN screenshots o ON o.id=s.duplicate_of AND o.window_title=s.window_title AND o.app_bundle_id=s.app_bundle_id
          WHERE s.captured_at BETWEEN ? AND ? AND s.app_bundle_id=? ORDER BY s.captured_at
          """, arguments: [start, now.unix, CodexWorkspace.bundle])
    }
    var markers = [CodexWorkspace.Marker]()
    var headers = [String: [String]]()
    var bodies = [String:[String]]()
    let prior = try source.read { db in
      Set(try String.fetchAll(db,sql:"SELECT json_extract(r.segment_ids,'$[0]') FROM attributed_runs r JOIN derivations d ON d.id=r.derivation_id WHERE d.note=?",arguments:[CodexReplay.version]))
    }
    for row in shots {
      guard let title: String = row["window_title"], let group = table.groups[title],
        group.incomplete || group.candidates.count > 1, let file: String = row["path"]
      else { continue }
      let t: Double = row["captured_at"]
      guard
        segments.contains(where: {
          !prior.contains($0.id) && $0.codexSphere == nil && $0.start_at <= t && $0.end_at > t && $0.window_title == title
            && SubtitleBatcher.extraValue($0, "fullscreen") == "1"
        })
      else { continue }
      let path = URL(fileURLWithPath: file).resolvingSymlinksInPath()
      guard path.path.hasPrefix(AppPaths.screenshotsDir.resolvingSymlinksInPath().path + "/") else {
        continue
      }
      if headers[file] == nil {
        headers[file] = autoreleasepool {
          guard let src = CGImageSourceCreateWithURL(path as CFURL, nil),
            let img = CGImageSourceCreateImageAtIndex(src, 0, nil)
          else { return [] }
          bodies[file] = ScreenshotPipeline.codexPane(img)
          return ScreenshotPipeline.codexHeader(img)
        }
      }
      let header = table.headerFolder(title: title, lines: headers[file] ?? [])
      let reply = table.replyFolder(title:title,at:Date(timeIntervalSince1970:t),lines:bodies[file] ?? [])
      if let p = header ?? reply, header == nil || reply == nil || header == reply {
        markers.append(.init(at: Date(timeIntervalSince1970: t), title: title, folder: p))
      }
    }
    var matches = [String: String]()
    for s in segments {
      guard let title = s.window_title, let began = created[title], began <= s.start_at else {
        continue
      }
      let draft = SegmentDraft(
        start: Date(timeIntervalSince1970: s.start_at), end: Date(timeIntervalSince1970: s.end_at),
        bundleID: s.app_bundle_id, appName: s.app_name, windowTitle: title, url: nil, tabTitle: nil,
        event: s.event ?? "", idleSeconds: nil, extra: [:])
      matches[s.id] = table.resolve(draft, links: links, markers: markers)
    }
    let target: AppDatabase
    if apply {
      try requireStopped()
      let backup = AppPaths.supportDir.appendingPathComponent(
        "backups/before-codex-\(IDs.new()).sqlite")
      target = try AppDatabase.onDisk()
      try DayRecompute.backup(target, to: backup)
      print("Backup", backup.path)
    } else {
      let copy = try DatabaseQueue()
      try source.backup(to: copy)
      target = try AppDatabase(copy)
    }
    let n = try target.writer.write { db in
      try CodexReplay.apply(db, matches: matches, now: now)
    }
    print(
      apply ? "APPLIED" : "DRY RUN", "segments", segments.count, "headers", headers.count,
      "markers", markers.count, "matched", matches.count, "added", n)
    try target.writer.read { db in
      guard try String.fetchOne(db, sql: "PRAGMA integrity_check") == "ok",
        try Row.fetchOne(db, sql: "PRAGMA foreign_key_check") == nil
      else { throw Failure.invalidDatabase }
      for row in try Row.fetchAll(
        db,
        sql: """
          SELECT date(r.start_at,'unixepoch','localtime') AS day,s.name,round(sum(r.end_at-r.start_at),1) AS seconds
          FROM attributed_runs r JOIN derivations d ON d.id=r.derivation_id JOIN spheres s ON s.id=r.sphere_id
          WHERE d.note=? GROUP BY day,s.id ORDER BY day,seconds DESC
          """, arguments: [CodexReplay.version])
      {
        print(row["day"] as String, row["name"] as String, row["seconds"] as Double)
      }
    }
  }
}
