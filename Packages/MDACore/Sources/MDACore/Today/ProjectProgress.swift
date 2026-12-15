import Foundation
import GRDB

/// One observation. Execution identity, work item and project are separate:
/// moving a project or renaming a task never changes its execution identity.
public struct ProjectProgress: Equatable, Sendable, Identifiable {
  public enum Priority: Int, Sendable {
    case recovery, activity, recent, next, waiting, running, decision
  }
  public enum Destination: Equatable, Sendable {
    case project, delegation
    case dailyActivity(Chores.Breakdown)
    case followUp(String)
    case nextStep(String)
    case doneStep(String)
    case brief
  }
  public enum Actor: String, Sendable { case user, agent, external, unknown }
  public enum Phase: String, Sendable {
    case reply, answered, decision, running, queued, blocked, paused, reported, completed, next,
      waiting, observed,
      progress, resolved
    var priority: Priority {
      switch self {
      case .decision, .reply: .decision
      case .running: .running
      case .answered, .blocked, .waiting: .waiting
      case .next: .next
      case .queued, .paused, .reported, .completed, .progress, .resolved: .recent
      case .observed: .activity
      }
    }
    var prefix: String {
      switch self {
      case .answered: "你已回复"
      case .reply: "等你回复"
      case .decision: "等你决定"
      case .running: "AI 正在处理"
      case .queued: "已排队，等 AI 开始"
      case .blocked: "AI 遇到阻塞"
      case .paused: "AI 已暂停"
      case .reported: "AI 报告完成"
      case .completed: "已完成"
      case .next: "下一步"
      case .waiting: "等待"
      case .observed: "最近"
      case .progress: "进展"
      case .resolved: "已决定"
      }
    }
  }
  public let id: String
  public let line: String
  public let source: String
  public let actor: Actor
  public let nextActor: Actor
  public let phase: Phase
  public let priority: Priority
  public let time: Date
  public let detail: String
  public let text: String
  public let destination: Destination
  public let expires: Date?
  var reporter: String { destination == .delegation ? source : "AI" }
  public var needsUser: Bool { nextActor == .user && (phase == .decision || phase == .reply) }
  public init(
    line: String, id: String, source: String, phase: Phase, actor: Actor, next: Actor = .unknown,
    time: Date, detail: String, destination: Destination, expires: Date? = nil,
    recovery: Bool = false
  ) {
    self.line = line
    self.id = id
    self.source = source
    self.actor = actor
    nextActor = next
    self.phase = phase
    self.time = time
    self.detail = detail
    self.destination = destination
    self.expires = expires
    if case .dailyActivity = destination {
      self.priority = .recent
    } else {
      self.priority = recovery ? .recovery : phase.priority
    }
    let date = recovery ? String(DayKey.string(for: time).suffix(5)) + " · " : ""
    let label = recovery && phase == .observed ? source : phase.prefix
    self.text = date + label + " · " + detail
  }
  public func rendered(subject: String?, child: String?, preceding: ProjectProgress? = nil)
    -> String
  {
    let action = subject ?? detail
    let scope = child.map { " · " + $0 } ?? ""
    let when = priority == .recovery ? String(DayKey.string(for: time).suffix(5)) + " · " : ""
    if case .dailyActivity = destination { return detail + scope }
    if phase == .answered { return "你已回复，等 AI 继续" + scope }
    if phase == .reply && needsUser {
      return "等你在 " + source + " 里回复" + scope
    }
    // A session name describes its origin, not necessarily this turn.
    if id.hasPrefix("agent:") {
      if phase == .running { return "AI 正在 " + source + " 里处理这项工作" + scope }
      if phase == .paused { return source + " 的工作已中断" + scope }
      if phase == .decision && needsUser { return "等你在 " + source + " 里确认" + scope }
    }
    if phase == .decision && needsUser {
      return "等你决定，" + action + scope
    }
    if phase == .running {
      let current = (actor == .user ? "你正在" : "AI 正在") + action
      if let previous = preceding, previous.line == line, previous.phase == .completed,
        previous.time <= time, previous.detail != action, child == nil
      {
        let combined = "已完成" + previous.detail + "，" + current
        if combined.count <= 24 { return combined }
      }
      return current + scope
    }
    switch phase {
    case .paused: return "AI 已暂停「" + action + "」" + scope
    case .reported: return reporter + " 回报「" + action + "」" + scope
    case .queued: return "等 AI 开始「" + action + "」" + scope
    case .blocked: return "AI 暂时卡住了，" + action + scope
    case .observed: return (priority == .recovery ? when : "上次记录到") + action + scope
    default: break
    }
    if priority == .recovery && phase == .progress { return when + action + scope }
    return when + phase.prefix + " · " + action + scope
  }
  public static func select(
    _ items: [Self], card: String, expanded: Bool, hierarchy: SphereHierarchy,
    now: Date = .distantPast
  ) -> Self? {
    let scope: SphereScope =
      expanded || hierarchy.parents[card] != nil ? .direct(card) : .group(card)
    let ids = hierarchy.memberIDs(scope)
    var latest = [String: Self]()
    for item in items where ids.contains(item.line) && (now == .distantPast || item.time <= now) {
      if let prior = latest[item.id], prior.time > item.time { continue }
      latest[item.id] = item
    }
    return latest.values.filter {
      !$0.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && ($0.expires ?? .distantFuture) > now
    }.max {
      ($0.priority.rawValue, $0.time, $0.line == card ? 1 : 0, $0.id) < (
        $1.priority.rawValue, $1.time, $1.line == card ? 1 : 0, $1.id
      )
    }
  }
  public static func delegation(_ task: Delegation, now: Date, dayStart: Date) -> Self? {
    guard let line = task.line, !task.title.isEmpty, task.changed <= now.unix,
      task.created <= now.unix, (task.activity ?? 0) <= now.unix
    else { return nil }
    let phase: Phase
    switch task.status(at: now) {
    case .active: phase = .running
    case .success: phase = .reported
    case .paused: phase = .paused
    case .queued: phase = .queued
    case .ended, .unknown: return nil
    }
    let at = Date(timeIntervalSince1970: task.changed)
    guard phase == .running || at >= dayStart else { return nil }
    let expiration =
      phase == .running
      ? Date(timeIntervalSince1970: max(task.activity ?? 0, task.changed) + 120) : nil
    return .init(
      line: line, id: "sky:" + task.id, source: "Skydive", phase: phase, actor: .agent,
      next: phase == .running || phase == .queued ? .agent : .unknown, time: at, detail: task.title,
      destination: .delegation, expires: expiration)
  }
  public static func agent(_ event: AgentActivity, line: String, now: Date, dayStart: Date) -> Self?
  {
    guard event.time <= now else { return nil }
    if let asked = event.pendingQuestion, asked <= now, now.timeIntervalSince(asked) < 86400 {
      return .init(
        line: line, id: "agent:" + event.id, source: event.client, phase: .reply, actor: .agent,
        next: .user, time: asked, detail: event.title.isEmpty ? event.client : event.title,
        destination: .project, expires: asked.addingTimeInterval(86400))
    }
    if let answered = event.answeredAt {
      guard answered <= now, now.timeIntervalSince(answered) < 120 else { return nil }
      return .init(
        line: line, id: "agent:" + event.id, source: event.client, phase: .answered, actor: .user,
        next: .agent, time: answered, detail: event.title.isEmpty ? event.client : event.title,
        destination: .project, expires: answered.addingTimeInterval(120))
    }
    // Never turn a phrase in a recap (including a quotation or negation) into a live alert.
    // The original response remains available in the project detail.
    if event.inferredFromReply { return nil }
    let phase: Phase
    switch event.phase(at: now) {
    case .running: phase = .running
    case .decision: phase = .decision
    case .blocked: phase = .blocked
    case .completed: phase = .reported
    case .interrupted: phase = .paused
    case .stale, .ended: return nil
    }
    guard event.time >= dayStart || phase == .decision || phase == .blocked || phase == .running
    else { return nil }
    let title =
      phase == .decision || phase == .blocked || event.title.isEmpty ? event.detail : event.title
    let action = title.isEmpty ? event.title : title
    let detail = phase == .running && action.isEmpty ? "通过 " + event.client + " 处理任务" : action
    let expiration: TimeInterval = phase == .running ? 600 : 86400
    return .init(
      line: line, id: "agent:" + event.id, source: event.client, phase: phase, actor: .agent,
      next: phase == .decision ? .user : phase == .running ? .agent : .unknown, time: event.time,
      detail: detail, destination: .project,
      expires: event.time.addingTimeInterval(expiration))
  }
  /// Reuse the resolved timeline, including privacy exclusions, corrections and claims.
  /// This is a dated observation only, never evidence that an agent is still running.
  public static func previousActivity(_ db: Database, now: Date, dayStart: Date) throws -> [Self] {
    guard let period = try WakingPeriods.period(db, offset: -1, from: now),
      period.start < dayStart, period.upper <= dayStart
    else { return [] }
    let previous = try TodayReader.timeline(db, now: period.upper, period: period)
    return observations(
      previous.actual,
      names: Dictionary(
        uniqueKeysWithValues:
          previous.allSpheres.map { ($0.id, $0.name) }), before: dayStart)
  }

  /// Shared by today and historical cards. Never feed a day total back into
  /// project memory or let an old completed errand stand in for today's work.
  public static func cardRecords(day: TodaySnapshot, names: [String: String], isToday: Bool)
    -> [Self]
  {
    let chores = Set(names.compactMap { Chores.matches($0.value) ? $0.key : nil })
    var records =
      isToday
      ? day.projectMemory.filter {
        !($0.priority == .recovery && $0.phase == .completed && chores.contains($0.line))
      } : []
    records += observations(day.actual, names: names)
    for id in chores {
      guard let summary = Chores.Breakdown(day.actual, line: id) else { continue }
      records.append(
        Self(
          line: id, id: "chores:" + day.day + ":" + id, source: "时间线",
          phase: .observed, actor: .unknown, time: summary.last, detail: summary.summary,
          destination: .dailyActivity(summary)))
    }
    return records
  }

  public static func observations(
    _ blocks: [TimelineBlock], names: [String: String], before boundary: Date? = nil
  ) -> [Self] {
    var seen = Set<String>()
    return blocks.reversed().compactMap { block in
      guard block.source == "ai_quick" || block.source == "daydream",
        let id = block.sphereId, let name = names[id], let raw = block.title,
        block.end > block.start, block.end <= (boundary ?? .distantFuture),
        !block.isAway, block.activityKind == .project
      else { return nil }
      let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty, text != name, seen.insert(id).inserted else { return nil }
      // An interval ending precisely at midnight belongs to the day it just finished.
      let at =
        block.end == boundary ? max(block.start, block.end.addingTimeInterval(-0.001)) : block.end
      return Self(
        line: id, id: "activity:" + block.id,
        source: block.source == "daydream" ? "日梦归纳" : "即时归纳", phase: .observed,
        actor: .unknown, time: at, detail: text, destination: .project, recovery: boundary != nil)
    }
  }

  static func memory(_ db: Database, at now: Date, dayStart: Date) throws -> [Self] {
    let rows = try Row.fetchAll(
      db,
      sql: """
        WITH records AS (
          SELECT id,sphere_id,kind,body,at FROM project_history
          WHERE kind IN ('progress','decision','blocker') AND retired_at IS NULL
          UNION ALL SELECT id,sphere_id,'step',text,done_at FROM next_steps WHERE done_at IS NOT NULL
        ), ranked AS (
          SELECT *,row_number() OVER(PARTITION BY sphere_id ORDER BY at DESC,id DESC) n
          FROM records WHERE at<=? AND at>=? AND length(trim(body))>0
        ) SELECT * FROM ranked WHERE n=1 AND sphere_id IS NOT NULL
        """, arguments: [now.unix, now.unix - 30 * 86400])
    return rows.compactMap { row in
      let date = Date(timeIntervalSince1970: row["at"])
      let phase: Phase
      switch row["kind"] as String {
      case "decision": phase = .resolved
      case "step":
        guard date < dayStart else { return nil }
        phase = .completed
      case "blocker": phase = .waiting
      default: phase = .progress
      }
      return Self(
        line: row["sphere_id"], id: "memory:" + (row["id"] as String), source: "项目记录", phase: phase,
        actor: .unknown, time: date, detail: row["body"], destination: .project,
        recovery: date < dayStart)
    }
  }
}
