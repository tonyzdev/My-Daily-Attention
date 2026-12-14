import Foundation
import GRDB

/// A diagnostic on selected, corrected intervals, never an overall accuracy estimate.
public struct AttributionReview: Sendable {
  public struct Sample: Sendable {
    public var seconds: Double = 0
    public var different: Double = 0
    var edits = Set<String>()
    public var count: Int { edits.count }
  }
  public var models = [String: Sample]()
  public var corrections = 0
  public static func read(_ db: Database, now: Date) throws -> Self {
    var result = Self()
    let lower = now.unix - 28 * 86400
    let edits = try Row.fetchAll(
      db,
      sql: """
        SELECT d.id,d.created_at,r.start_at,r.end_at,r.sphere_id
        FROM derivations d JOIN attributed_runs r ON r.derivation_id=d.id
        WHERE d.kind='attribution' AND d.producer='user' AND r.end_at>? AND d.created_at<=?
        AND NOT EXISTS (SELECT 1 FROM undone_corrections WHERE batch=d.note)
        ORDER BY d.created_at DESC,d.rowid DESC
        """, arguments: [lower, now.unix])
    var covered = [TodayReader.Interval]()
    for edit in edits {
      let interval = TodayReader.Interval(
        max(lower, edit["start_at"]), min(now.unix, edit["end_at"]))
      let remaining = TodayReader.subtract(interval, covered)
      guard !remaining.isEmpty else { continue }
      covered.append(interval)
      result.corrections += 1
      let rows = try Row.fetchAll(
        db,
        sql: """
          SELECT r.start_at,r.end_at,r.sphere_id,l.model,d.producer
          FROM derivations d JOIN llm_calls l ON l.id=d.llm_call_id
          JOIN attributed_runs r ON r.derivation_id=d.id
          WHERE d.kind='attribution' AND d.created_at<=? AND l.status='ok'
          AND l.task_name IN ('SubtitleAttribution','DaydreamAttribution')
          AND d.scope_end>? AND d.scope_start<? AND r.end_at>? AND r.start_at<?
          ORDER BY d.created_at DESC,d.rowid DESC
          """,
        arguments: [
          edit["created_at"] as Double, interval.start, interval.end, interval.start, interval.end,
        ])
      var used = [TodayReader.Interval]()
      for row in rows {
        let key =
          (row["model"] as String) + ((row["producer"] as String) == "daydream" ? " · 日梦" : " · 即时")
        for span in remaining {
          let a = max(span.start, row["start_at"])
          let b = min(span.end, row["end_at"])
          guard b > a else { continue }
          let part = TodayReader.Interval(a, b)
          for piece in TodayReader.subtract(part, used) {
            let seconds = piece.end - piece.start
            result.models[key, default: Sample()].seconds += seconds
            result.models[key, default: Sample()].edits.insert(edit["id"])
            if (row["sphere_id"] as String?) != (edit["sphere_id"] as String?) {
              result.models[key, default: Sample()].different += seconds
            }
          }
          used.append(part)
        }
      }
    }
    return result
  }
}
