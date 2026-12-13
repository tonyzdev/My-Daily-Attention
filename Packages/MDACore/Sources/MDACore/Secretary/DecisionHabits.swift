import Foundation
import GRDB

/// The time a person makes a decision is different from the start of the proposed task.
/// Only explicit responses count. No per-click identifiers or new event stream.
public struct DecisionHabits: Sendable, Equatable {
  public let responses: Int
  public let days: Int
  public let preferredHours: [Int]
  public let avoidHours: [Int]
  public let settleMinutes: Int
  public let scheduledHours: [Int]

  public var explanation: String {
    let prefix = "近 28 天有 \(days) 天、\(responses) 次明确选择。"
    let bands = preferredHours.map { String(format: "%02d–%02d", $0, $0 + 4) }.joined(
      separator: "、")
    let slots = scheduledHours.map { String(format: "%02d–%02d", $0, $0 + 4) }.joined(
      separator: "、")
    let timing = slots.isEmpty ? "任务时段证据不足，不能把用机活跃当作愿意接任务。" : "曾多次选择的任务时段为 " + slots + " 点，仅作参考。"
    return prefix + (bands.isEmpty ? "还不能判断偏好时段。" : "较常采纳建议的操作时段为 \(bands) 点。")
      + timing + "长时间离开后，累计使用 \(settleMinutes) 分钟再主动重排。"
  }

  public static func read(_ db: Database, now: Date) throws -> Self {
    let choices = try Row.fetchAll(
      db,
      sql: """
        SELECT c.at,c.accepted,p.start_at FROM plan_choices c JOIN plan_blocks p ON p.id=c.block_id
        WHERE p.source <> 'user' AND c.at BETWEEN ? AND ? ORDER BY c.at
        """, arguments: [now.unix - 28 * 86400, now.unix])
    var dates = Set<Int>()
    var supported = [Int: Set<Int>]()
    var yes = [Int: Int]()
    var no = [Int: Int]()
    var waits = [Int]()
    var slotDays = [Int: Set<Int>]()
    var slotScore = [Int: Int]()
    for row in choices {
      let t: Double = row["at"]
      let day = Int((t + 28800) / 86400)
      let band = Int((t + 28800).truncatingRemainder(dividingBy: 86400) / 14400) * 4
      let weight = now.unix - t < 7 * 86400 ? 2 : 1
      let start: Double = row["start_at"]
      let slot = Int((start + 28800).truncatingRemainder(dividingBy: 86400) / 14400) * 4
      if row["accepted"] as Bool { slotDays[slot, default: []].insert(day) }
      slotScore[slot, default: 0] += (row["accepted"] as Bool) ? weight : -weight
      supported[band, default: []].insert(day)
      if row["accepted"] as Bool {
        yes[band, default: 0] += weight
      } else {
        no[band, default: 0] += weight
      }
      if dates.insert(day).inserted {
        let spans = try DeskRhythm.recentPresence(
          db, now: Date(timeIntervalSince1970: t), hours: 24)
        // Only learn latency after a verifiable long break with a prior session.
        if let gap = WakingPeriods.gaps(spans, now: t).last(where: { !$0.open && $0.length >= 1800 }
        ),
          t - gap.end <= 3600, let end = spans.last?.1, t - end <= 150
        {
          waits.append(Int(used(spans, since: gap.end) / 60))
        }
      }
    }
    let bands = supported.keys.filter { (supported[$0]?.count ?? 0) >= 3 }.sorted()
    let preferred = bands.filter {
      yes[$0, default: 0] >= 3 && yes[$0, default: 0] >= 2 * no[$0, default: 0]
    }
    let avoid = bands.filter {
      no[$0, default: 0] >= 3 && no[$0, default: 0] >= 2 * yes[$0, default: 0]
    }
    let delay = waits.count >= 3 ? min(30, max(10, waits.sorted()[waits.count / 2])) : 10
    return Self(
      responses: choices.count, days: dates.count, preferredHours: preferred, avoidHours: avoid,
      settleMinutes: delay,
      scheduledHours: slotDays.keys.filter {
        slotDays[$0, default: []].count >= 3 && slotScore[$0, default: 0] >= 3
      }.sorted())
  }

  static func used(_ spans: [(Double, Double)], since start: Double) -> Double {
    spans.reduce(0) { $0 + max(0, $1.1 - max(start, $1.0)) }
  }

  /// Count actual presence after the last 30-minute break. A one-minute
  /// system activation during an absence is not a new working session.
  static func settled(_ db: Database, now: Date, minutes: Int) throws -> Bool {
    let spans = try DeskRhythm.recentPresence(db, now: now, hours: 4)
    guard let last = spans.last, now.unix - last.1 <= SecretaryState.presentWithin else {
      return false
    }
    var seconds = 0.0
    var next = last.1
    for (a, b) in spans.reversed() {
      if next - b >= 1800 { break }
      seconds += b - a
      if seconds >= Double(minutes) * 60 { return true }
      next = a
    }
    return false
  }

  public static func readyToPresent(_ db: Database, now: Date) throws -> Bool {
    guard try WakingPeriods.mode(db) == .adaptive else { return true }
    let habits = try read(db, now: now)
    guard try settled(db, now: now, minutes: habits.settleMinutes) else { return false }
    let band = Daydream.hour(now) / 4 * 4
    if habits.avoidHours.contains(band) { return false }
    // Wait briefly for a well-supported decision window, but never
    // postpone an entire day because of an inferred preference.
    let hour = now.timeIntervalSince(TodayReader.dayStart(for: now)) / 3600
    if !habits.preferredHours.contains(band),
      habits.preferredHours.contains(where: { Double($0) > hour && Double($0) - hour <= 1 })
    {
      return false
    }
    return true
  }

  /// Silence is a reason to space repeats, never evidence of a negative preference.
  static func cooldowns(_ db: Database, now: Date) throws -> Set<String> {
    let rows = try Row.fetchAll(
      db,
      sql: """
        SELECT b.id,b.next_step_id AS step,b.end_at,c.at,c.accepted,n.hint_by,n.hint_at,
               coalesce(c.at,b.end_at) AS moment
        FROM plan_blocks b JOIN next_steps n ON n.id=b.next_step_id
        LEFT JOIN plan_choices c ON c.block_id=b.id
        WHERE b.source <> 'user' AND n.done_at IS NULL AND n.dropped_at IS NULL
          AND coalesce(c.at,b.end_at) BETWEEN ? AND ?
        ORDER BY moment DESC
        """, arguments: [now.unix - 72 * 3600, now.unix])
    var blocked = try TodoTiming.deferredIDs(db)
    guard !rows.isEmpty else { return blocked }
    // Several revisions can contain the same slot. They are not separate
    // attempts. Count only suggestions surviving plan resolution.
    let effective = Set(
      try TodayReader.planRows(db, from: now.unix - 72 * 3600, to: now.unix).compactMap {
        $0["id"] as String?
      })
    for (id, attempts) in Dictionary(grouping: rows, by: { $0["step"] as String }) {
      var silent = 0
      var last: Double?
      for row in attempts {
        let t: Double = row["moment"]
        if (row["hint_by"] as String?) == "user", (row["hint_at"] as Double? ?? 0) >= t { break }
        if let accepted: Bool = row["accepted"] {
          if !accepted && now.unix - t < 86400 { blocked.insert(id) }
          break
        }
        guard effective.contains(row["id"] as String) else { continue }
        if last == nil { last = t }
        silent += 1
      }
      if let last, now.unix - last < (silent >= 2 ? 86400 : 21600) { blocked.insert(id) }
    }
    return blocked
  }

  static func pendingReport(_ db: Database, now: Date) throws -> Bool {
    let midnight = TodayReader.dayStart(for: now).unix
    return try Bool.fetchOne(
      db,
      sql: """
        SELECT EXISTS(SELECT 1 FROM daydream_runs r LEFT JOIN daydream_reports p ON p.id=r.report_id
            WHERE r.trigger='auto' AND r.scope_start=? AND r.scope_end=? AND r.started_at<=?
            AND (r.status='running' OR (r.status='done' AND p.id IS NOT NULL AND (p.shown_at IS NULL OR p.shown_at>?))))
        """, arguments: [midnight - 86400, midnight, now.unix, now.unix]) == true
  }
}

extension DecisionHabits {
  static func earliestDraft(_ rules: PlanCheck.Rules) -> Double {
    max(rules.windowStart, rules.t0 + 5 * 3600 + 900)
  }

  /// Publishing a draft is atomic with marking the report shown. Old reports
  /// and manual runs without this flag already have their schedules.
  static func publishDraft(_ db: Database, reportID: String, now: Date) throws {
    guard
      let row = try Row.fetchOne(
        db,
        sql: """
          SELECT r.id,s.output_json,r.started_at FROM daydream_runs r JOIN daydream_steps s ON s.run_id=r.id
          JOIN daydream_reports p ON p.id=r.report_id WHERE r.report_id=? AND p.shown_at IS NULL
          AND r.status='done' AND s.step='plan'
          """, arguments: [reportID]),
      let json: String = row["output_json"], let plan = try? JSON.decode(PlanStepOutput.self, json),
      plan.awaitingPresentation == true, let day = plan.planDay, day == DayKey.string(for: now)
    else { return }
    let dayEnd = TodayReader.dayStart(for: now).unix + 86400
    let existing = try TodayReader.planRows(db, from: now.unix, to: dayEnd)
    var occupied = existing.map { TodayReader.Interval($0["start_at"], $0["end_at"]) }
    var used = Set(existing.compactMap { $0["next_step_id"] as String? })
    let blocked = try cooldowns(db, now: now)
    let active = Set(
      try String.fetchAll(
        db,
        sql:
          "SELECT id FROM spheres WHERE status='active' AND id NOT IN (SELECT sphere_id FROM project_briefs WHERE waiting <> '')"
      ))
    let runID: String = row["id"]
    let t0 = dayEnd - 86400
    var cursor = ceil((now.unix + 900) / 300) * 300
    for block in plan.final.sorted(by: { $0.start < $1.start }) {
      guard let a = PlanCheck.seconds(block.start), let b = PlanCheck.seconds(block.end),
        b - a >= 900,
        block.sphere_id.isEmpty ? block.next_step_id != nil : active.contains(block.sphere_id)
      else { continue }
      var flexible = true
      if let step = block.next_step_id {
        guard !used.contains(step), !blocked.contains(step),
          let item = try Row.fetchOne(
            db,
            sql:
              "SELECT sphere_id,hint_by,hint_at FROM next_steps WHERE id=? AND done_at IS NULL AND dropped_at IS NULL",
            arguments: [step]),
          ((item["sphere_id"] as String?) ?? "") == block.sphere_id
        else { continue }
        flexible = (item["hint_by"] as String?) != "user"
        if !flexible, (item["hint_at"] as Double? ?? 0) > (row["started_at"] as Double) { continue }
      }
      let length = b - a
      var start = max(cursor, t0 + a)
      for slot in occupied.sorted(by: { $0.start < $1.start })
      where slot.end > start && slot.start < start + length {
        start = ceil(slot.end / 300) * 300
      }
      guard start + length <= dayEnd, flexible || start == t0 + a else { continue }
      let d = Derivation(
        kind: "plan", producer: .daydream, promptVersion: DaydreamPlan.promptVersion,
        scopeStart: start, scopeEnd: start + length, createdAt: now, note: "daydream:" + runID)
      try d.insert(db)
      try db.execute(
        sql: """
          INSERT INTO plan_blocks(id,derivation_id,day,start_at,end_at,sphere_id,source,title,is_focus,next_step_id,suggested,reason)
          VALUES (?,?,?,?,?,?,'daydream',?,?,?,1,?)
          """,
        arguments: [
          IDs.new(), d.id, day, start, start + length,
          block.sphere_id.isEmpty ? nil : block.sphere_id,
          block.title, block.is_focus, block.next_step_id, start > t0 + a ? "晨报打开后，顺延到空档" : "晨报建议",
        ])
      cursor = start + length
      occupied.append(.init(start, cursor))
      if let step = block.next_step_id { used.insert(step) }
    }
  }
}
