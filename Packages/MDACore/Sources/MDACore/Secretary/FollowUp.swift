import Foundation
import GRDB

/// A confirmed dependency belongs to a to-do. Its run token survives a restart,
/// but a replacement condition always gets a new token.
public struct FollowUp: Codable, Sendable, Equatable, Identifiable {
  public enum Source: String, Codable, Sendable, CaseIterable {
    case manual, step, project, experiment, delegation
    public var label: String {
      switch self {
      case .manual: "由我确认"
      case .step: "前置待办完成"
      case .project: "项目完成"
      case .experiment: "实验批次回执"
      case .delegation: "Skydive 委托"
      }
    }
  }
  public enum State: String, Codable, Sendable {
    case proposed, waiting, review, finished, failed, offline, ready, released
    public var label: String {
      switch self {
      case .proposed: "确认跟进"
      case .waiting: "等待条件"
      case .review: "待核实"
      case .finished: "等你验收"
      case .failed: "遇到阻塞"
      case .offline: "状态待核实"
      case .ready: "可以复查"
      case .released: "已解除等待"
      }
    }
  }
  public enum Action: Sendable {
    case confirm, release, cancel, acknowledge
    case snooze(Date)
  }
  public let step: String
  public var id: String { step }
  public let run: String
  public private(set) var version: String
  public let source: Source
  public let target: String?
  public let condition: String
  public let notify: Bool
  public private(set) var state: State
  public private(set) var review: Date?
  public private(set) var evidence: String?
  public private(set) var updated: Date
  public private(set) var deferrals = 0
  public private(set) var sequence = 0
  public private(set) var acknowledged = false
  private var reminder: String?
  public private(set) var checkedThrough: Date?
  public private(set) var signalSummary: String?
  private var signalHash: String?
  private var signalKind: String?
  public private(set) var signalAt: Date?
  public private(set) var originNote: String?
  public private(set) var proposedChange: String?
  static func proposeChange(_ db: Database, id: String, text: String, now: Date) throws -> Bool {
    guard var f = try load(db, id), f.state != .released else { return false }
    f.proposedChange = text
    f.version = IDs.new()
    f.updated = now
    try f.save(db)
    return true
  }
  public func skipSlot(_ db: Database, proposal: FollowUpSlot, now: Date) throws {
    guard var f = try Self.load(db, step), version == f.version, proposal.requestStep == step,
      proposal.requestVersion == version
    else { throw Failure.changed }
    f.skipUntil = now.addingTimeInterval(3600)
    f.version = IDs.new()
    try f.save(db)
  }
  public private(set) var skipUntil: Date?

  public var requiresAttention: Bool {
    proposedChange != nil || (!acknowledged && state != .waiting && state != .released)
  }
  public var summary: String {
    if proposedChange != nil { return "等你确认新的跟进条件" }
    if acknowledged, let review { return "推迟到 " + BeijingTime.iso(review) + " 再看" }
    switch state {
    case .proposed: return "等你确认跟进条件"
    case .waiting, .review: return signalSummary ?? condition
    case .failed, .finished, .offline, .ready, .released: return evidence ?? state.label
    }
  }
  public var owner: String {
    switch state {
    case .waiting: return source == .manual ? "你" : source.label
    case .released: return "待排程"
    default: return "你"
    }
  }
  public enum Failure: String, LocalizedError {
    case changed = "待办或条件已有变化，请重新查看。"
    case invalid = "请核对等待条件、目标和复核时间。"
    case cycle = "待办不能相互等待。"
    case busy = "这个空档已不可用，请重新选择。"
    public var errorDescription: String? { rawValue }
  }

  static func load(_ db: Database, _ id: String) throws -> Self? {
    guard
      let json = try String.fetchOne(
        db, sql: "SELECT payload FROM follow_ups WHERE step=?", arguments: [id])
    else { return nil }
    return try JSON.decode(Self.self, json)
  }
  static func active(_ db: Database) throws -> [Self] {
    try String.fetchAll(
      db,
      sql: """
        SELECT f.payload FROM follow_ups f JOIN next_steps n ON n.id=f.step
        LEFT JOIN spheres s ON s.id=n.sphere_id
        WHERE n.done_at IS NULL AND n.dropped_at IS NULL AND (n.sphere_id IS NULL OR s.status!='archived')
        """
    ).map { try JSON.decode(Self.self, $0) }
  }
  private static func openStep(_ db: Database, _ id: String) throws -> Row {
    guard
      let row = try Row.fetchOne(
        db,
        sql: """
          SELECT n.* FROM next_steps n LEFT JOIN spheres s ON s.id=n.sphere_id
          WHERE n.id=? AND n.done_at IS NULL AND n.dropped_at IS NULL AND (n.sphere_id IS NULL OR s.status!='archived')
          """, arguments: [id])
    else { throw Failure.changed }
    return row
  }
  private func save(_ db: Database) throws {
    try db.execute(
      sql: """
        INSERT INTO follow_ups(step,payload,reminder) VALUES (?,?,?)
        ON CONFLICT(step) DO UPDATE SET payload=excluded.payload,reminder=excluded.reminder
        """, arguments: [step, try JSON.string(self), reminder])
    guard try Self.load(db, step) == self else { throw Failure.changed }
  }
  private mutating func clearNotification(_ db: Database, now: Date) throws {
    if let reminder {
      try db.execute(
        sql: "UPDATE reminders SET cancelled_at=? WHERE id=? AND cancelled_at IS NULL",
        arguments: [now.unix, reminder])
      self.reminder = nil
    }
  }
  private mutating func transition(
    _ db: Database, _ phase: State, why: String, now: Date, alert: Bool = true
  ) throws {
    try clearNotification(db, now: now)
    updated = now
    version = IDs.new()
    state = phase
    evidence = why
    acknowledged = false
    if phase != .offline { review = nil }
    if notify && alert && requiresAttention {
      let key = "follow-" + version
      let stepRow = try Self.openStep(db, step)
      let message = phase.label + " · " + (stepRow["text"] as String)
      try db.execute(
        sql:
          "INSERT INTO reminders(id,kind,text,due_at,sphere_id,created_at) VALUES (?,'remind',?,?,?,?)",
        arguments: [key, message, now.unix, stepRow["sphere_id"] as String?, now.unix])
      reminder = key
    }
    try save(db)
  }

  /// Entry points for a confirmed note or a manually entered commitment.
  /// Nothing can fire until the owner has chosen and confirmed the dependency.
  @discardableResult public static func create(
    _ db: Database, line: String, title: String, condition: String, noteID: String? = nil, now: Date
  ) throws -> Self {
    let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty,
      try Bool.fetchOne(
        db, sql: "SELECT EXISTS(SELECT 1 FROM spheres WHERE id=? AND status='active')",
        arguments: [line]) == true
    else { throw Failure.invalid }
    if let noteID {
      guard
        try Bool.fetchOne(
          db,
          sql:
            "SELECT EXISTS(SELECT 1 FROM project_history WHERE id=? AND sphere_id=? AND retired_at IS NULL AND kind IN ('decision','progress','blocker'))",
          arguments: [noteID, line]) == true
      else { throw Failure.changed }
    }
    let step = IDs.new()
    try db.execute(
      sql: "INSERT INTO next_steps(id,sphere_id,text,created_at) VALUES(?,?,?,?)",
      arguments: [step, line, name, now.unix])
    var f = try bind(
      db, step: step, expected: nil, source: .manual, target: nil, condition: condition,
      review: nil, notify: true, now: now, proposal: true)
    f.originNote = noteID
    try f.save(db)
    return f
  }

  /// All mutations run in the caller's write transaction, including updating
  /// the existing scheduling gate and withdrawing any obsolete notification.
  @discardableResult public static func bind(
    _ db: Database, step: String, expected: String?, source: Source,
    target: String?, condition: String, review: Date?, notify: Bool, now: Date,
    proposal: Bool = false
  ) throws -> Self {
    let row = try openStep(db, step)
    var prior = try load(db, step)
    guard prior?.version == expected else { throw Failure.changed }
    let text = condition.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, review.map({ $0 > now }) ?? true else { throw Failure.invalid }
    switch source {
    case .manual: guard target == nil else { throw Failure.invalid }
    case .step:
      guard var next = target else { throw Failure.invalid }
      _ = try openStep(db, next)
      var visited: Set<String> = [step]
      while true {
        guard visited.insert(next).inserted else { throw Failure.cycle }
        guard let parent = try load(db, next), parent.source == .step, let linked = parent.target
        else { break }
        next = linked
      }
    case .project:
      guard let target, target != (row["sphere_id"] as String?),
        try Bool.fetchOne(
          db,
          sql: "SELECT EXISTS(SELECT 1 FROM spheres WHERE id=? AND status IN ('active','shelved'))",
          arguments: [target]) == true
      else { throw Failure.invalid }
    case .experiment:
      guard let target, !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        target.count <= 100
      else { throw Failure.invalid }
    case .delegation:
      guard let target,
        try Bool.fetchOne(
          db, sql: "SELECT EXISTS(SELECT 1 FROM sky_links WHERE id=? AND visible=1)",
          arguments: [target]) == true
      else { throw Failure.invalid }
    }
    try prior?.clearNotification(db, now: now)
    var f = Self(
      step: step, run: IDs.new(), version: IDs.new(), source: source, target: target,
      condition: text, notify: notify,
      state: proposal ? .proposed : .waiting, review: review, updated: now)
    f.originNote = prior?.originNote
    f.checkedThrough = now
    try db.execute(
      sql: """
        INSERT INTO todo_intents(step,revision,raw,said,state,explanation,review) VALUES (?,?,?,?,'follow',?,?)
        ON CONFLICT(step) DO UPDATE SET revision=excluded.revision,state='follow',explanation=excluded.explanation,
          review=excluded.review,dependency=NULL
        """, arguments: [step, f.version, text, now.unix, text, review?.unix])
    try db.execute(
      sql: "UPDATE next_steps SET when_hint=?, hint_by='user',hint_at=? WHERE id=?",
      arguments: [text, now.unix, step])
    try f.save(db)
    return f
  }

  @discardableResult public func act(_ db: Database, _ action: Action, now: Date) throws -> Self? {
    _ = try Self.openStep(db, step)
    guard var f = try Self.load(db, step), f.version == version else { throw Failure.changed }
    try f.clearNotification(db, now: now)
    f.version = IDs.new()
    f.updated = now
    switch action {
    case .cancel:
      try db.execute(sql: "DELETE FROM follow_ups WHERE step=?", arguments: [step])
      try db.execute(
        sql:
          "UPDATE todo_intents SET state='manual',revision=?,review=NULL,dependency=NULL,explanation='已取消跟进，等待手动安排' WHERE step=?",
        arguments: [f.version, step])
      return nil
    case .confirm:
      guard state != .proposed && state != .released && state != .ready else {
        throw Failure.changed
      }
      guard source == .manual || state == .finished else { throw Failure.invalid }
      try f.transition(db, .ready, why: "你已确认条件满足", now: now, alert: false)
    case .release:
      guard state == .ready else { throw Failure.changed }
      if source == .step || source == .project {
        guard try dependencyMet(db, now: now) else { throw Failure.changed }
      }
      try f.transition(db, .released, why: evidence ?? "条件满足", now: now, alert: false)
      try db.execute(
        sql:
          "UPDATE todo_intents SET state='schedule',revision=?,explanation=?,review=NULL WHERE step=?",
        arguments: [f.version, f.evidence, step])
      try db.execute(
        sql: "UPDATE next_steps SET when_hint='条件已满足，可安排',hint_at=?,hint_by='user' WHERE id=?",
        arguments: [now.unix, step])
    case .acknowledge:
      f.proposedChange = nil
      guard state != .proposed else { throw Failure.invalid }
      f.acknowledged = true
    case .snooze(let until):
      guard until > now, state != .released, state != .proposed else { throw Failure.invalid }
      f.acknowledged = true
      f.review = until
      f.deferrals += 1
    }
    try f.save(db)
    return f
  }

  public func undoRelease(_ db: Database, now: Date) throws {
    guard var f = try Self.load(db, step), f.state == .released, f.version == version else {
      throw Failure.changed
    }
    _ = try Self.openStep(db, step)
    try f.hold(db, now: now)
    try f.transition(db, .ready, why: evidence ?? "条件满足", now: now, alert: false)
  }
  private func hold(_ db: Database, now: Date) throws {
    try db.execute(
      sql: "UPDATE todo_intents SET state='follow',revision=? WHERE step=?",
      arguments: [IDs.new(), step])
    try db.execute(
      sql: "UPDATE next_steps SET hint_at=?,hint_by='user',when_hint=? WHERE id=?",
      arguments: [now.unix, condition, step])
  }

  public struct Receipt: Codable, Sendable {
    public enum Status: String, Codable, Sendable { case finished, ready, failed, offline }
    public let run: String
    public let batch: String
    public let sequence: Int
    public let status: Status
    public init(run: String, batch: String, sequence: Int, status: Status) {
      self.run = run
      self.batch = batch
      self.sequence = sequence
      self.status = status
    }
  }
  public var receiptURL: URL {
    AppPaths.supportDir.appendingPathComponent("FollowUps", isDirectory: true)
      .appendingPathComponent(run + ".json")
  }
  public func receiptTemplate() throws -> String {
    guard source == .experiment, let target else { throw Failure.invalid }
    try FileManager.default.createDirectory(
      at: receiptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    return try JSON.string(
      Receipt(run: run, batch: target, sequence: max(1, sequence + 1), status: .ready))
  }
  public func readReceipt() -> Receipt? {
    guard source == .experiment, UUID(uuidString: run) != nil,
      let info = try? receiptURL.resourceValues(forKeys: [
        .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey,
      ]),
      info.isRegularFile == true, info.isSymbolicLink == false, (info.fileSize ?? Int.max) <= 8192,
      let handle = try? FileHandle(forReadingFrom: receiptURL)
    else { return nil }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: 8193), data.count <= 8192 else { return nil }
    return try? JSONDecoder().decode(Receipt.self, from: data)
  }

  private func dependencyMet(_ db: Database, now: Date) throws -> Bool {
    let sql =
      source == .step
      ? "SELECT done_at FROM next_steps WHERE id=? AND dropped_at IS NULL AND done_entry_id IS NULL"
      : "SELECT completed_at FROM spheres WHERE id=?"
    guard let completed = try Double.fetchOne(db, sql: sql, arguments: [target]) else {
      return false
    }
    return completed <= now.unix
  }

  /// Events can arrive out of order. A run that failed or delivered a result
  /// is terminal; retrying needs a newly confirmed binding.
  public static func reconcile(
    _ db: Database, now: Date, receipts: [Receipt] = [], tasks: [Delegation]? = nil
  ) throws {
    for original in try active(db) where original.state != .proposed {
      var f = original
      if f.source == .step || f.source == .project {
        if try f.dependencyMet(db, now: now) {
          if f.state != .released && f.state != .ready {
            try f.transition(db, .ready, why: f.source == .step ? "前置待办已完成" : "依赖项目已完成", now: now)
            continue
          }
        } else if f.state == .ready || f.state == .released {
          try f.hold(db, now: now)
          try f.transition(db, .waiting, why: "前置完成已撤销，继续等待", now: now, alert: false)
          continue
        }
      }
      if f.state != .released && f.state != .ready && f.state != .failed {
        if f.source == .experiment,
          let receipt = receipts.filter({
            $0.run == f.run && $0.batch == f.target && $0.sequence > f.sequence
              && $0.sequence < Int.max
          }).max(by: { $0.sequence < $1.sequence })
        {
          f.sequence = receipt.sequence
          if (receipt.status == .offline && f.state == .offline)
            || (receipt.status == .finished && f.state == .finished)
          {
            try f.save(db)
            continue
          }
          switch receipt.status {
          case .ready:
            try f.transition(db, .ready, why: "批次「" + receipt.batch + "」已产出结果，待复查", now: now)
          case .finished: try f.transition(db, .finished, why: "运行已结束，结果仍需核实", now: now)
          case .failed:
            try f.transition(db, .failed, why: "批次「" + receipt.batch + "」失败，请检查", now: now)
          case .offline: try f.transition(db, .offline, why: "实验连接中断，等待核实", now: now)
          }
          continue
        }
        if f.source == .delegation, let tasks {
          let task = tasks.first { $0.id == f.target }
          let phase = task?.status(at: now)
          if (phase == .active || phase == .queued) && f.state == .offline {
            f.state = .waiting
            f.evidence = "委托已恢复，继续等待"
            f.version = IDs.new()
            try f.save(db)
          }
          if phase == .success && f.state != .finished {
            try f.transition(db, .finished, why: "执行方报告完成，等你验收", now: now)
            continue
          }
          if (phase == nil || phase == .unknown || phase == .ended || phase == .paused)
            && f.state != .offline && f.state != .finished
          {
            try f.transition(db, .offline, why: "委托已暂停或状态不可用", now: now, alert: false)
            continue
          }
        }
      }
      if let review = f.review, review <= now, f.state != .released {
        f.review = nil
        try f.transition(
          db, f.state == .waiting ? .review : f.state, why: f.evidence ?? "到了复核时间，请核实条件", now: now)
      }
    }
  }
}

extension AppDatabase {
  /// Read small user-enabled receipt files outside database transactions.
  /// Reconcile against the latest version again inside the write transaction.
  public func refreshFollowUps(now: Date, tasks: [Delegation]? = nil) async throws {
    let pending = try await writer.read { try FollowUp.active($0) }
    guard !pending.isEmpty else { return }
    let receipts = pending.compactMap { f in
      f.state == .waiting || f.state == .review || f.state == .offline || f.state == .finished
        ? f.readReceipt() : nil
    }
    try await writer.write {
      try FollowUp.reconcile($0, now: now, receipts: receipts, tasks: tasks)
    }
  }
}

extension FollowUp {
  func applySignal(
    _ db: Database, check: ConversationBatch.Check, output: FollowUpSignal.Signal, now: Date
  ) throws {
    guard var f = try Self.load(db, step), f.version == version, check.watch == f,
      source == .manual,
      let last = check.rows.last, last.at <= now,
      let line = try Self.openStep(db, step)["sphere_id"] as String?, line == check.line
    else { return }
    try FollowUpSignal().validate(
      .init(events: output.kind == .none ? [] : [output]), for: check.input)
    f.checkedThrough = last.at
    guard output.kind != .none else {
      try f.save(db)
      return
    }
    let row = check.rows[output.index]
    guard row.at > (checkedThrough ?? updated), !row.user else {
      try f.save(db)
      return
    }
    if output.kind == .progress && state == .finished {
      try f.save(db)
      return
    }
    let prefix: String
    switch output.kind {
    case .delivered: prefix = "待验收"
    case .blocked: prefix = "受阻"
    case .progress: prefix = "进行中"
    case .none: return
    }
    let same = f.signalKind == output.kind.rawValue
    f.signalKind = output.kind.rawValue
    f.signalSummary = prefix + " · " + output.summary
    f.signalHash = ProjectRecall.hash(row.thread + row.text)
    f.signalAt = row.at
    f.version = IDs.new()
    if output.kind == .progress || same {
      if output.kind == .progress && signalKind == FollowUpSignal.Kind.blocked.rawValue
        && state == .review
      {
        try f.clearNotification(db, now: now)
        f.state = .waiting
        f.evidence = nil
      } else if state == .finished {
        f.evidence = f.signalSummary
      }
      try f.save(db)
      return
    }
    let snoozed = acknowledged && (review ?? .distantPast) > now
    try f.transition(
      db, output.kind == .delivered ? .finished : .review, why: f.signalSummary!, now: now,
      alert: !snoozed)
    if snoozed {
      f.acknowledged = true
      f.review = review
      try f.save(db)
    }
  }
}

extension FollowUp {
  /// Resolve excerpts on demand so disabling conversation review or rolling
  /// past its retention window removes the text without losing the decision.
  public func context(_ db: Database, now: Date, allowSession: Bool) throws -> String? {
    guard let line = try Self.openStep(db, step)["sphere_id"] as String? else { return nil }
    var parts = [String]()
    if let originNote,
      let note = try String.fetchOne(
        db,
        sql: "SELECT body FROM project_history WHERE id=? AND sphere_id=? AND retired_at IS NULL",
        arguments: [originNote, line])
    {
      parts.append("原笔记 · " + String(note.prefix(180)))
    }
    if allowSession, let signalAt, let signalHash, now.timeIntervalSince(signalAt) <= 172800 {
      for data in try String.fetchAll(
        db, sql: "SELECT payload FROM conversation_cursors WHERE line=?", arguments: [line])
      {
        let cursor = try JSON.decode(AgentMonitor.Cursor.self, data)
        if let row = cursor.rows.first(where: {
          ProjectRecall.hash($0.thread + $0.text) == signalHash
            && abs($0.at.timeIntervalSince(signalAt)) < 0.01
        }) {
          parts.append(row.client + " · " + BeijingTime.iso(signalAt) + " · " + row.text)
          break
        }
      }
    }
    return parts.isEmpty ? nil : parts.joined(separator: "\n")
  }
}
