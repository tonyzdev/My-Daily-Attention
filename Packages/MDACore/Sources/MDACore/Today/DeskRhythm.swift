import Foundation
import GRDB

/// A calendar date owns the records. Only observed computer use is learned.
/// No inferred wake or bedtime is an input to the next estimate.
public struct DeskRhythm: Codable, Equatable, Sendable {
  public var days: Int
  public var regularHours: [Int]
  public var quietHours: [Int]
  public var recordingGap: Bool
  public var currentSession: Date?
  public var likelyReturn: Date?
  public var similarBreaks: Int = 0
  public static let returnKey = "desk.marked_return"

  public static func markReturn(_ db: Database, at now: Date) throws {
    try db.execute(
      sql: "INSERT OR REPLACE INTO settings(key,value) VALUES (?,?)",
      arguments: [returnKey, try JSON.string(now.unix)])
  }

  /// Compare breaks at similar local times. Missing log coverage does not
  /// supply negative examples. Require a concentrated distribution.
  static func returnEstimate(_ db: Database, since start: Double, now: Date) throws -> (Date?, Int)
  {
    let elapsed = now.unix - start
    guard elapsed >= 900, elapsed < 16 * 3600 else { return (nil, 0) }
    let lower = start - 14 * 86400
    let data = try Row.fetchAll(
      db,
      sql: """
        SELECT start_at,end_at FROM activity_segments WHERE event IN ('idle','locked')
        AND start_at>=? AND end_at<=? ORDER BY start_at
        """, arguments: [lower, start])
    let spans = WakingPeriods.merge(data.map { ($0[0] as Double, $0[1] as Double) })
    var samples = [String: Double]()
    for (s, e) in spans where e - s > elapsed && e - s <= 16 * 3600 {
      let delta = (start - s).truncatingRemainder(dividingBy: 86400)
      guard min(delta, 86400 - delta) <= 7200 else { continue }
      // Require a real return after the idle run, not the app disappearing.
      guard
        try Bool.fetchOne(
          db,
          sql: """
            SELECT EXISTS(SELECT 1 FROM activity_segments WHERE start_at>=? AND start_at<? AND end_at<=?
                AND event NOT IN ('idle','locked') AND coalesce(app_name,'')<>'SecurityAgent'
                AND coalesce(app_bundle_id,'')<>'mda.desktop')
            """, arguments: [e - 1, e + 120, start]) == true
      else { continue }
      samples[DayKey.string(for: Date(timeIntervalSince1970: s))] = e - s
    }
    let values = samples.values.sorted()
    guard values.count >= 3, let median = SecretaryState.median(values) else {
      return (nil, values.count)
    }
    let close = values.filter { abs($0 - median) <= min(3600, median * 0.3) }.count
    guard close * 4 >= values.count * 3 else { return (nil, values.count) }
    return (Date(timeIntervalSince1970: start + median), values.count)
  }

  public var description: String {
    guard !regularHours.isEmpty else { return "可比记录不足或用电脑的时段比较分散，暂不推测作息" }
    var spans: [String] = []
    var i = 0
    while i < regularHours.count {
      let start = regularHours[i]
      while i + 1 < regularHours.count && regularHours[i + 1] == regularHours[i] + 1 { i += 1 }
      spans.append(String(format: "%02d–%02d", start, regularHours[i] + 1))
      i += 1
    }
    return "近 14 天中有记录的 \(days) 天，常用电脑时段 " + spans.joined(separator: "、") + " 点"
  }

  /// Only completed hours with >=30 minutes of actual observation count.
  /// Give the latest week twice the weight. Require support on three separate
  /// days before calling any clock hour regular or quiet.
  public static func read(_ db: Database, now: Date) throws -> DeskRhythm {
    let midnight = TodayReader.dayStart(for: now).unix
    let rows = try Row.fetchAll(
      db,
      sql: """
        SELECT CAST((start_at-?)/3600 AS INTEGER) AS slot,
               sum(min(60,end_at-start_at)) AS observed,
               sum(CASE WHEN event NOT IN ('idle','locked') AND coalesce(app_name,'') <> 'SecurityAgent'
                        AND coalesce(app_bundle_id,'') <> 'mda.desktop'
                   THEN min(60,end_at-start_at) ELSE 0 END) AS active
        FROM activity_segments WHERE start_at>=? AND end_at<=? AND end_at>start_at
        GROUP BY slot
        """, arguments: [midnight - 14 * 86400, midnight - 14 * 86400, midnight])
    var counts = [Int: Int]()
    var total = [Int: Int]()
    var active = [Int: Int]()
    var quiet = [Int: Int]()
    var days = Set<Int>()
    for row in rows where (row["observed"] as Double) >= 1800 {
      let slot: Int = row["slot"]
      let hour = slot % 24
      let weight = slot >= 168 ? 2 : 1
      days.insert(slot / 24)
      counts[hour, default: 0] += 1
      total[hour, default: 0] += weight
      if (row["active"] as Double) >= 600 { active[hour, default: 0] += weight }
      if (row["active"] as Double) < 120 { quiet[hour, default: 0] += weight }
    }
    func supported(_ values: [Int: Int]) -> [Int] {
      (0..<24).filter { h in
        counts[h, default: 0] >= 3 && values[h, default: 0] * 10 >= total[h, default: 0] * 7
      }
    }
    let last = try Double.fetchOne(
      db, sql: "SELECT max(end_at) FROM activity_segments WHERE end_at<=?", arguments: [now.unix])
    let session = try recentPresence(db, now: now, hours: 24)
    var begin: Double?
    for (s, e) in session.reversed() {
      if (begin ?? now.unix) - e >= 30 * 60 { break }
      begin = s
    }
    let missing = last.map { now.unix - $0 > 300 } ?? true
    let estimate =
      missing ? (nil, 0) : try returnEstimate(db, since: session.last?.1 ?? now.unix, now: now)
    return DeskRhythm(
      days: days.count, regularHours: supported(active), quietHours: supported(quiet),
      recordingGap: missing, currentSession: begin.map(Date.init(timeIntervalSince1970:)),
      likelyReturn: estimate.0, similarBreaks: estimate.1)
  }

  static func recentPresence(_ db: Database, now: Date, hours: Double = 72) throws -> [(
    Double, Double
  )] {
    let rows = try Row.fetchAll(
      db,
      sql: """
        SELECT start_at,end_at FROM activity_segments WHERE end_at>? AND start_at<?
        AND event NOT IN ('idle','locked') AND coalesce(app_name,'') <> 'SecurityAgent'
        AND coalesce(app_bundle_id,'') <> 'mda.desktop'
        """, arguments: [now.unix - hours * 3600, now.unix])
    return WakingPeriods.merge(rows.map { ($0[0] as Double, min($0[1] as Double, now.unix)) })
  }

  /// A return is a reminder opportunity, never a claim that the user slept.
  /// Ignore one-off short activations. Recording outages cannot establish rest.
  static func returns(_ db: Database, now: Date, present: [(Double, Double)]) throws -> [Double] {
    let confirmed = try SecretaryState.recentStatements(
      db, now: now.unix, from: now.unix - 72 * 3600)
    let stable = present.filter { $0.1 - $0.0 >= 90 }
    let gaps = WakingPeriods.gaps(stable, now: now.unix).filter { !$0.open && $0.length >= 30 * 60 }
    var result = [Double]()
    if let stamp = try String.fetchOne(
      db, sql: "SELECT value FROM settings WHERE key=?", arguments: [returnKey]),
      let explicit = Double(stamp), explicit <= now.unix
    {
      result.append(explicit)
    }
    for gap in gaps {
      let statement = confirmed.last {
        $0.saidAt.unix <= gap.start + 60 && $0.saidAt.unix >= gap.start - 1800
      }
      if statement?.kind == .sleep {
        result.append(gap.end)
        continue
      }
      if let statement, [.away, .busy, .doing].contains(statement.kind) { continue }
      guard gap.length >= 4 * 3600, gap.length <= 16 * 3600 else { continue }
      let spans = try Row.fetchAll(
        db,
        sql: """
          SELECT start_at,end_at FROM activity_segments WHERE event IN ('idle','locked') AND end_at>? AND start_at<?
          """, arguments: [gap.start, gap.end])
      let observed = WakingPeriods.merge(
        spans.map { (max($0[0] as Double, gap.start), min($0[1] as Double, gap.end)) })
      guard observed.reduce(0, { $0 + $1.1 - $1.0 }) >= gap.length * 0.9 else { continue }
      let start = Date(timeIntervalSince1970: gap.start)
      let end = Date(timeIntervalSince1970: gap.end)
      let crossesDate = DayKey.string(for: start) != DayKey.string(for: end)
      let night = Daydream.hour(start) < 6 && Daydream.hour(end) >= 6
      guard crossesDate || night else { continue }
      let hours = stride(from: gap.start + 1800, to: gap.end, by: 3600).map {
        Daydream.hour(Date(timeIntervalSince1970: $0))
      }
      let overnight = gap.length >= 6 * 3600 && hours.filter({ $0 < 6 }).count >= 4
      if overnight {
        result.append(gap.end)
        continue
      }
      // For shorter breaks require a recurring quiet → active transition.
      let history = try read(db, now: start)
      if hours.filter({ history.quietHours.contains($0) }).count >= 2
        && history.regularHours.contains(Daydream.hour(end))
      {
        result.append(gap.end)
      }
    }
    return result
  }
}

extension DeskRhythm {
  /// Never close today just because the machine went idle. Once yesterday has
  /// ended, prefer a recorded break, otherwise catch up after sustained use.
  static func review(_ db: Database, now: Date, settings: DaydreamSettings) throws -> DayPeriod? {
    let midnight = TodayReader.dayStart(for: now)
    let day = DayPeriod.calendar(for: midnight.addingTimeInterval(-1))
    let start = day.start.unix
    let end = midnight.unix
    // Compare time ranges, not old wake labels (which can be a day ahead).
    let rows = try Row.fetchAll(
      db,
      sql: """
        SELECT status,scope_start,scope_end,trigger FROM daydream_runs
        WHERE scope_start < ? AND scope_end > ? AND started_at <= ?
        """, arguments: [end, start, now.unix])
    if rows.contains(where: {
      ($0["status"] as String) == "done" && ($0["scope_start"] as Double) == start
        && ($0["scope_end"] as Double) >= end
    }) {
      return nil
    }
    if rows.filter({
      ($0["status"] as String) == "failed" && ($0["trigger"] as String) == "auto"
        && ($0["scope_start"] as Double) == start
    }).count >= Daydream.maxFailedAutoRuns {
      return nil
    }

    let covered = rows.filter { ($0["status"] as String) == "done" }.map {
      TodayReader.Interval($0["scope_start"], $0["scope_end"])
    }
    // Ignore an old misleading label, but don't re-review a day that was
    // already covered by one or more legacy/partial reports.
    let intervals = TodayReader.subtract(.init(start, end), covered)
    if intervals.isEmpty { return nil }
    let latest = try Double.fetchOne(
      db, sql: "SELECT max(end_at) FROM activity_segments WHERE end_at<=?", arguments: [now.unix])
    guard let latest, now.unix - latest <= 300 else { return nil }
    let last = try Double.fetchOne(
      db,
      sql: """
        SELECT max(end_at) FROM activity_segments WHERE end_at>? AND end_at<=?
          AND event NOT IN ('idle','locked') AND coalesce(app_name,'') <> 'SecurityAgent'
          AND coalesce(app_bundle_id,'') <> 'mda.desktop'
        """, arguments: [start, now.unix])
    guard let last else { return nil }
    let away = now.unix - last
    if away < Double(settings.awayMinutes) * 60 {
      guard away <= SecretaryState.presentWithin, Daydream.hour(now) >= Daydream.morningHour else {
        return nil
      }
      let recent = try recentPresence(db, now: now, hours: 1)
      let use = recent.reduce(0.0) { $0 + max(0, $1.1 - max($1.0, now.unix - 1200)) }
      guard use >= 600 else { return nil }
    }
    let spans = try recentPresence(db, now: now, hours: 48)
    var uncovered = 0.0
    for (a, b) in spans {
      for i in intervals { uncovered += max(0, min(b, i.end) - max(a, i.start)) }
    }
    return uncovered >= Daydream.minActiveSeconds ? day : nil
  }
}
