import Foundation
import GRDB

/// Quiet, local review. Never send the history excerpt to a model.
public struct FollowUpReview: Identifiable, Sendable, Equatable {
  public let id: String
  public let reason: String
  public let context: String?
  public static func items(_ db: Database, day: TodaySnapshot, now: Date) throws -> [Self] {
    let cutoff = now.addingTimeInterval(-5 * 86400)
    var result = [Self]()
    for t in day.todos where t.scheduledStart == nil {
      guard t.timing == nil || t.timing == .schedule || t.timing == .follow,
        let row = try Row.fetchOne(
          db,
          sql: """
            SELECT n.hint_at, r.until_at,
            (SELECT max(c.at) FROM plan_blocks b JOIN plan_choices c ON c.block_id=b.id WHERE b.next_step_id=n.id) last_choice
            FROM next_steps n LEFT JOIN spheres s ON n.sphere_id=s.id
            LEFT JOIN commitment_reviews r ON r.step=n.id
            WHERE n.id=? AND n.dropped_at IS NULL AND n.done_at IS NULL AND (s.status='active' OR n.sphere_id IS NULL)
            """, arguments: [t.id]), (row["until_at"] as Double? ?? 0) <= now.unix
      else { continue }
      let f = t.followUp
      if let f {
        guard f.state != .proposed, f.state != .released, f.review.map({ $0 <= now }) ?? true else {
          continue
        }
      }
      let memory = try Row.fetchOne(
        db,
        sql: """
          SELECT body,at FROM project_history WHERE sphere_id=? AND retired_at IS NULL
          AND kind IN ('progress','blocker','decision','waiting') AND at<=?
          ORDER BY at DESC LIMIT 1
          """, arguments: [t.sphereId, now.unix])
      let last = max(
        t.createdAt.unix, row["hint_at"] as Double? ?? 0, row["last_choice"] as Double? ?? 0,
        f?.updated.unix ?? 0, f?.signalAt?.unix ?? 0)
      let reason: String
      if let f, f.deferrals >= 2 {
        reason = "已推迟 \(f.deferrals) 次"
      } else if last <= cutoff.unix {
        reason = "已有 \(Int((now.unix-last)/86400)) 天未更新这条待办"
      } else {
        continue
      }
      var context = [String]()
      if let f { context.append("等待条件 · " + f.condition) }
      if let summary = f?.signalSummary { context.append(summary) }
      if let memory, let body: String = memory["body"] {
        context.append("项目记录 · " + String(body.prefix(120)))
      }
      result.append(
        .init(
          id: t.id, reason: reason, context: context.isEmpty ? nil : context.joined(separator: "\n")
        ))
    }
    return Array(result.prefix(3))
  }
  public func revisit(_ db: Database, now: Date, days: Int) throws {
    guard [1, 7].contains(days) else { throw FollowUp.Failure.invalid }
    try db.execute(
      sql: "INSERT OR REPLACE INTO commitment_reviews(step,until_at) VALUES(?,?)",
      arguments: [id, now.unix + Double(days) * 86400])
  }
}

extension FollowUpSlot {
  /// Offer a substitute only when there is a short-term gap and an existing
  /// commitment is blocked. No background writes or automatic calendar moves.
  public static func opportunity(_ db: Database, day: TodaySnapshot, now: Date) throws -> Self? {
    guard day.focus == nil, try SecretaryState.atComputer(db, now: now),
      try DecisionHabits.readyToPresent(db, now: now)
    else { return nil }
    let candidates = day.todos.filter { t in
      guard let f = t.followUp, f.state == .waiting, !f.acknowledged,
        f.proposedChange == nil, f.skipUntil.map({ $0 <= now }) ?? true
      else { return false }
      return day.plan.contains {
        $0.nextStepID == t.id && !$0.stepDone && $0.start <= now.addingTimeInterval(3600)
      } || f.signalAt != nil
    }
    guard let first = candidates.first else { return nil }
    // A recently considered alternative must not prompt another waiting
    // commitment to suggest the same thing immediately.
    guard !day.todos.contains(where: { ($0.followUp?.skipUntil ?? .distantPast) > now }) else {
      return nil
    }
    guard let slot = try preview(db, for: first.id, now: now),
      slot.start.timeIntervalSince(now) <= 1800
    else { return nil }
    return slot
  }
  public var waitingStep: String { requestStep }
}
