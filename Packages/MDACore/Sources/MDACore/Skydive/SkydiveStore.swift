import CryptoKit
import Foundation
import GRDB

public enum SkydiveStore {
  public static let accountKey = "sky.activeSource"
  static func revision(_ title: String) -> String {
    SHA256.hash(data: Data(title.utf8)).map { String(format: "%02x", $0) }.joined()
  }
  /// No titles or command payloads are copied into the event ledger.
  public static func ingest(_ db: Database, _ frame: SkydiveFrame) throws {
    let existing = try Row.fetchAll(
      db, sql: "SELECT id,revision,visible,born FROM sky_links WHERE source=?",
      arguments: [frame.source])
    let visible = Set(frame.tasks.map(\.id))
    let known = Dictionary(uniqueKeysWithValues: existing.map { ($0["id"] as String, $0) })
    for row in existing
    where (row["born"] as Double) >= frame.since && (row["visible"] as Bool)
      && !visible.contains(row["id"])
    {
      try db.execute(
        sql: "UPDATE sky_links SET visible=0 WHERE id=?", arguments: [row["id"] as String])
    }
    for task in frame.tasks {
      let rev = revision(task.title)
      if let row = known[task.id], (row["revision"] as String) == rev, row["visible"] as Bool {
        continue
      }
      try db.execute(
        sql: """
          INSERT INTO sky_links(id,source,revision,born) VALUES (?,?,?,?)
          ON CONFLICT(id) DO UPDATE SET visible=1,revision=excluded.revision,
              line=CASE WHEN manual THEN line ELSE NULL END,
              temporary=NULL,reviewed=manual
          """, arguments: [task.id, frame.source, rev, task.created])
    }
    if !frame.events.isEmpty {
      let insert = try db.makeStatement(
        sql: "INSERT OR IGNORE INTO sky_events(source,at,task) VALUES (?,?,?)")
      for e in frame.events { try insert.execute(arguments: [frame.source, e.at, e.task]) }
    }
    try db.execute(
      sql:
        "INSERT INTO settings(key,value) VALUES (?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value WHERE value!=excluded.value",
      arguments: [accountKey, try JSON.string(frame.source)])
  }

  public static func disconnect(_ db: Database) throws {
    try db.execute(sql: "DELETE FROM settings WHERE key=?", arguments: [accountKey])
  }

  public static func linked(_ db: Database, _ tasks: [Delegation], source: String) throws
    -> [Delegation]
  {
    let records = try Row.fetchAll(
      db, sql: "SELECT id,line,temporary,manual FROM sky_links WHERE source=? AND visible=1",
      arguments: [source])
    let map = Dictionary(uniqueKeysWithValues: records.map { ($0["id"] as String, $0) })
    return tasks.map { raw in
      var task = raw
      if let r = map[task.id] {
        task.line = r["line"]
        task.temporary = r["temporary"]
        task.manual = r["manual"]
      }
      return task
    }
  }

  public static func assign(_ db: Database, id: String, line: String?) throws {
    if let line {
      guard
        try Bool.fetchOne(
          db,
          sql: "SELECT EXISTS(SELECT 1 FROM spheres WHERE id=? AND status IN ('active','shelved'))",
          arguments: [line]) == true
      else { throw SphereStore.Failure.notFound }
    }
    try db.execute(
      sql:
        "UPDATE sky_links SET line=?,manual=1,reviewed=1,temporary=NULL WHERE id=? AND visible=1",
      arguments: [line, id])
    guard db.changesCount == 1 else { throw SphereStore.Failure.notFound }
  }

  public static func promote(_ db: Database, id: String, title: String, now: Date) throws {
    let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { throw SphereStore.Failure.emptyName }
    guard
      try Int.fetchOne(
        db, sql: "SELECT count(*) FROM spheres WHERE name=? COLLATE NOCASE AND status!='archived'",
        arguments: [name]) == 0
    else { throw SphereStore.Failure.invalidState("已有同名工作线，请直接归入") }
    var s = Sphere(name: name, status: .shelved, now: now)
    try s.insert(db)
    try SphereStore.event(db, s.id, "confirmed", [:], now)
    if try SphereStore.activeCount(db) < SphereStore.maxActive {
      try SphereStore.makeActive(db, &s, now: now)
      try s.update(db)
    } else {
      try SphereStore.event(db, s.id, "shelved", ["reason": "active_full"], now)
    }
    try assign(db, id: id, line: s.id)
  }

  struct Span {
    var start: Double
    var end: Double
    let id: String
    let line: String?
  }
  /// Bracket an interval with two consecutive events for the same unambiguous
  /// task. Never count quiet time, or add a second, overlapping clock.
  static func spans(_ db: Database, from: Double, to: Double) throws -> [Span] {
    guard
      let raw = try String.fetchOne(
        db, sql: "SELECT value FROM settings WHERE key=?", arguments: [accountKey]),
      let src = try? JSON.decode(String.self, raw)
    else { return [] }
    let rows = try Row.fetchCursor(
      db,
      sql: """
        SELECT e.at,l.id AS task,l.line FROM sky_events e LEFT JOIN sky_links l ON l.id=e.task AND l.visible=1 AND l.source=e.source
        WHERE e.source=? AND e.at>=? AND e.at<=? ORDER BY e.at
        """, arguments: [src, from - 12, to])
    var previous: (Double, String?)?
    var result = [Span]()
    while let r = try rows.next() {
      let at: Double = r["at"]
      let task: String? = r["task"]
      defer { previous = (at, task) }
      let line: String? = r["line"]
      guard let id = task, let (start, prior) = previous, prior == id, at - start <= 12, at > from
      else { continue }
      if let last = result.last, last.id == id, last.end == start {
        result[result.count - 1].end = at
      } else {
        result.append(.init(start: max(start, from), end: at, id: id, line: line))
      }
    }
    return result
  }

  static func overlay(
    _ db: Database, runs: [(TodayReader.RunRow, String)], from: Double, to: Double,
    claims: Set<String>, spheres: [Sphere]
  ) throws -> [(TodayReader.RunRow, String)] {
    let evidence = try spans(db, from: from, to: to)
    guard !evidence.isEmpty else { return runs }
    let valid = Set(spheres.filter { $0.status == .active || $0.status == .shelved }.map(\.id))
    let chores = Chores.ids(spheres)
    let privateApps = try AttentionRules.privateApps(db)
    let activity = try Row.fetchAll(
      db,
      sql:
        "SELECT start_at,end_at,event,app_name FROM activity_segments WHERE end_at>? AND start_at<? ORDER BY start_at",
      arguments: [from, to])
    var safe = [Span]()
    var j = 0
    for seg in activity {
      let start: Double = seg["start_at"]
      let end: Double = seg["end_at"]
      let event: String? = seg["event"]
      guard event != "idle", event != "locked", !privateApps.contains(seg["app_name"] ?? "") else {
        continue
      }
      while j < evidence.count && evidence[j].end <= start { j += 1 }
      for span in evidence[j...] {
        if span.start >= end { break }
        let a = max(span.start, start)
        let b = min(span.end, end)
        guard b > a else { continue }
        if let last = safe.last, last.id == span.id, last.end == a {
          safe[safe.count - 1].end = b
        } else {
          safe.append(.init(start: a, end: b, id: span.id, line: span.line))
        }
      }
    }
    var result = [(TodayReader.RunRow, String)]()
    var i = 0
    for (run, origin) in runs {
      guard origin != "user", origin != "private_app", !claims.contains(run.derivationId),
        run.label != "away", run.activityKind != .away
      else {
        result.append((run, origin))
        continue
      }
      while i < safe.count && safe[i].end <= run.start { i += 1 }
      var cursor = run.start
      func append(_ end: Double, _ span: Span? = nil) {
        guard end > cursor else { return }
        var piece = run
        piece.start = cursor
        piece.end = end
        piece.isSwitch = cursor == run.start && run.isSwitch
        piece.candidateID = span?.id
        if let span, let line = span.line, valid.contains(line) {
          piece.delegationID = span.id
          piece.sphereId = line
          piece.activityKind = chores.contains(line) ? .upkeep : .project
          piece.label = "Skydive 协助"
        }
        result.append((piece, piece.delegationID == nil ? origin : "skydive"))
        cursor = end
      }
      for span in safe[i...] {
        if span.start >= run.end { break }
        append(span.start)
        append(min(run.end, span.end), span)
      }
      append(run.end)
    }
    return result
  }
}
