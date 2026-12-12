import Foundation
import GRDB

/// Offline replay adds sparse evidence only. No synthetic user edits, batch
/// cursor advances, original record updates or changes to project activation.
enum CodexReplay {
  static let version = "codex-workspace.v1"
  static let source = "codex_workspace"

  /// Supply the same boundaries to the subtitle viewer and future daydreams.
  /// Raw rows stay immutable.
  static func annotated(_ db: Database, _ segments: [SegmentRow]) throws -> [SegmentRow] {
    guard let first = segments.first, let last = segments.last,
      segments.contains(where: { $0.app_bundle_id == CodexWorkspace.bundle })
    else { return segments }
    let rows = try Row.fetchAll(
      db,
      sql: """
        SELECT json_extract(r.segment_ids,'$[0]') AS segment, r.sphere_id FROM attributed_runs r
        JOIN derivations d ON d.id=r.derivation_id WHERE d.producer='rule' AND d.note=?
        AND r.start_at >= ? AND r.end_at <= ?
        """, arguments: [version, first.start_at, last.end_at])
    var bySegment = [String: String]()
    for row in rows { bySegment[row["segment"]] = row["sphere_id"] }
    guard !bySegment.isEmpty else { return segments }
    return try segments.map { row in
      guard let id = bySegment[row.id] else { return row }
      var result = row
      var extra = (try? JSON.decode([String: String].self, row.extra ?? "")) ?? [:]
      extra[CodexWorkspace.field] = id
      result.extra = try JSON.string(extra)
      return result
    }
  }

  /// Caller supplies a single write transaction and matches keyed by raw
  /// segment ID. Re-read boundaries from the DB, not the caller.
  static func apply(_ db: Database, matches: [String: String], now: Date) throws -> Int {
    guard !matches.isEmpty else { return 0 }
    let valid = Set(
      try String.fetchAll(db, sql: "SELECT id FROM spheres WHERE status IN ('active','shelved')"))
    let prior = Set(
      try String.fetchAll(
        db,
        sql: """
          SELECT json_extract(r.segment_ids,'$[0]') FROM attributed_runs r
          JOIN derivations d ON d.id=r.derivation_id WHERE d.producer='rule' AND d.note=?
          """, arguments: [version]))
    let segments = try SegmentRow.fetchAll(
      db,
      sql: """
        SELECT * FROM activity_segments WHERE app_bundle_id=? AND end_at<=? ORDER BY start_at
        """, arguments: [CodexWorkspace.bundle, now.unix]
    ).filter {
      !$0.isAway && $0.codexSphere == nil && !prior.contains($0.id) && $0.start_at < $0.end_at
        && matches[$0.id].map(valid.contains) == true
    }
    guard let first = segments.first, let last = segments.last else { return 0 }
    let d = Derivation(
      kind: "attribution", producer: .rule, promptVersion: version,
      scopeStart: first.start_at, scopeEnd: last.end_at, createdAt: now, note: version)
    try d.insert(db)
    for segment in segments {
      try db.execute(
        sql: """
          INSERT INTO attributed_runs(id,derivation_id,start_at,end_at,sphere_id,is_switch,label,segment_ids)
          VALUES (?,?,?,?,?,0,'Codex 工作区',?)
          """,
        arguments: [
          IDs.new(), d.id, segment.start_at, segment.end_at, matches[segment.id],
          try JSON.string([segment.id]),
        ])
    }
    for period in try WakingPeriods.frozen(db)
    where segments.contains(where: {
      $0.start_at < period.upper.unix && $0.end_at > period.start.unix
    }) {
      try DayRecompute.writeStats(db, period: period)
    }
    return segments.count
  }
}
