import Foundation
import GRDB

/// An explicit preview. No schedule is written until the user accepts the same slot.
public struct FollowUpSlot: Equatable, Sendable {
  public let step: String
  public let text: String
  public let start: Date
  public let end: Date
  public let reason: String
  let requestStep: String
  let requestVersion: String
  let line: String?
  let version: String?
  let hint: Double?
  let deadline: Double?

  public static func preview(_ db: Database, for target: String, now: Date) throws -> Self? {
    let state = try SecretaryState.compute(db, now: now)
    guard state.currentBlock?.isFocus != true else { return nil }
    let current = try FollowUp.load(db, target)
    guard let current, current.state != .proposed, current.proposedChange == nil,
      current.skipUntil.map({ $0 <= now }) ?? true
    else { return nil }
    let alternate = current.state != .ready && current.state != .released
    let blocked = try DecisionHabits.cooldowns(db, now: now)
    let plans = try TodayReader.planRows(db, from: now.unix, to: state.planningEnd)
    let occupied = plans.map { TodayReader.Interval($0["start_at"], $0["end_at"]) }
    let booked = Set(plans.compactMap { $0["next_step_id"] as String? })
    let candidates = try Row.fetchAll(
      db,
      sql: """
        SELECT n.id,n.text,n.sphere_id,n.hint_at,n.created_at,n.estimate_min,
          (SELECT min(due_at) FROM reminders r WHERE r.entry_id=n.source_entry_id AND r.kind='deadline' AND cancelled_at IS NULL) deadline
        FROM next_steps n LEFT JOIN spheres s ON s.id=n.sphere_id
        WHERE n.done_at IS NULL AND n.dropped_at IS NULL AND (n.sphere_id IS NULL OR s.status='active')
          AND NOT EXISTS(SELECT 1 FROM project_briefs b WHERE b.sphere_id=n.sphere_id AND b.waiting<>'')
        ORDER BY deadline IS NULL,deadline,n.created_at,n.id
        """)
    var choices = [Self]()
    for row in candidates {
      let step: String = row["id"]
      guard alternate ? step != target : step == target, !booked.contains(step) else { continue }
      let watch = try FollowUp.load(db, step)
      guard !blocked.contains(step) || (!alternate && watch?.state == .ready) else { continue }
      // A free-form timing constraint needs the normal AI re-plan, never guess its meaning here.
      if watch == nil && (row["hint_at"] as Double?) != nil { continue }
      let duration = Double(max(15, row["estimate_min"] as Int? ?? 25)) * 60
      let deadline: Double? = row["deadline"]
      guard duration <= 14400 else { continue }
      for gap in state.freeGaps {
        let free = TodayReader.subtract(.init(gap.start.unix, gap.end.unix), occupied)
        if let start = free.lazy.compactMap({ range -> Double? in
          let begin = ceil(max(range.start, now.unix + 60) / 300) * 300
          guard begin + duration <= min(range.end, deadline ?? .greatestFiniteMagnitude) else {
            return nil
          }
          return begin
        }).first {
          let why =
            (alternate ? "原事项仍在等待，改用空档处理另一件事" : "条件已满足，安排复查")
            + " · 预计 " + String(Int(duration / 60)) + " 分钟"
            + (deadline.map { " · 截止 " + BeijingTime.iso(Date(timeIntervalSince1970: $0)) } ?? "")
          choices.append(
            Self(
              step: step, text: row["text"], start: Date(timeIntervalSince1970: start),
              end: Date(timeIntervalSince1970: start + duration), reason: why, requestStep: target,
              requestVersion: current.version, line: row["sphere_id"], version: watch?.version,
              hint: row["hint_at"], deadline: deadline))
          break
        }
      }
    }
    return choices.min { a, b in
      (a.deadline ?? .greatestFiniteMagnitude, a.start, a.end) < (
        b.deadline ?? .greatestFiniteMagnitude, b.start, b.end
      )
    }
  }

  public struct Applied: Sendable {
    let id: String
    let at: Date
    let released: FollowUp?
    public func undo(_ db: Database, now: Date) throws {
      guard
        try Bool.fetchOne(
          db,
          sql: "SELECT EXISTS(SELECT 1 FROM plan_choices WHERE block_id=? AND accepted=1 AND at=?)",
          arguments: [id, at.unix]) == true
      else { throw FollowUp.Failure.changed }
      try PlanAcks.choose(db, blockID: id, accept: false, at: now)
      try released?.undoRelease(db, now: now)
    }
  }
  public func accept(_ db: Database, now: Date) throws -> Applied {
    guard try FollowUp.load(db, requestStep)?.version == requestVersion, now <= start,
      let row = try Row.fetchOne(
        db,
        sql: """
          SELECT n.text,n.sphere_id,n.hint_at,n.estimate_min,
          (SELECT min(due_at) FROM reminders r WHERE r.entry_id=n.source_entry_id AND r.kind='deadline' AND cancelled_at IS NULL) deadline
          FROM next_steps n LEFT JOIN spheres s ON s.id=n.sphere_id
          WHERE n.id=? AND n.done_at IS NULL AND n.dropped_at IS NULL AND (n.sphere_id IS NULL OR s.status='active')
            AND NOT EXISTS (SELECT 1 FROM project_briefs b WHERE b.sphere_id=n.sphere_id AND b.waiting<>'')
          """, arguments: [step]), (row["text"] as String) == text,
      (row["sphere_id"] as String?) == line,
      (row["hint_at"] as Double?) == hint,
      (row["deadline"] as Double?) == deadline,
      end.timeIntervalSince(start) == Double(max(15, row["estimate_min"] as Int? ?? 25)) * 60
    else { throw FollowUp.Failure.changed }
    let state = try SecretaryState.compute(db, now: now)
    guard state.currentBlock?.isFocus != true,
      state.freeGaps.contains(where: { $0.start <= start && $0.end >= end }),
      try !TodayReader.planRows(db, from: now.unix, to: state.planningEnd).contains(where: { r in
        (r["next_step_id"] as String?) == step
          || ((r["start_at"] as Double) < end.unix && (r["end_at"] as Double) > start.unix)
      })
    else { throw FollowUp.Failure.busy }
    let watch = try FollowUp.load(db, step)
    guard watch?.version == version,
      try watch?.state == .ready || !DecisionHabits.cooldowns(db, now: now).contains(step)
    else { throw FollowUp.Failure.changed }
    let released = watch?.state == .ready ? try watch?.act(db, .release, now: now) : nil
    guard
      try Replan.suggest(
        db, stepID: step, sphereID: line, title: text, start: start, end: end, reason: reason,
        version: "follow.v1", callID: nil, now: now),
      let id = try String.fetchOne(
        db,
        sql:
          "SELECT id FROM plan_blocks WHERE next_step_id=? AND start_at=? ORDER BY rowid DESC LIMIT 1",
        arguments: [step, start.unix])
    else { throw FollowUp.Failure.busy }
    try PlanAcks.choose(db, blockID: id, accept: true, at: now)
    guard
      try TodayReader.planRows(db, from: start.unix, to: end.unix).contains(where: {
        ($0["id"] as String) == id && ($0["accepted"] as Bool?) == true
      })
    else { throw FollowUp.Failure.busy }
    return Applied(id: id, at: now, released: released)
  }
}
