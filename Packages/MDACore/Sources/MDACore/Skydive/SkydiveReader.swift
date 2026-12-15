import CryptoKit
import Foundation
import GRDB

public struct Delegation: Equatable, Sendable, Identifiable {
  public enum Phase: String, Sendable {
    case active, queued, paused, success, ended, unknown
    public var label: String {
      switch self {
      case .active: "执行中"
      case .queued: "排队中"
      case .paused: "已暂停"
      case .success: "报告成功"
      case .ended: "已结束"
      case .unknown: "待核实"
      }
    }
    public var ended: Bool { self == .success || self == .ended }
  }
  public let id: String
  public let number: Int64
  public let title: String
  public let created: Double
  public let changed: Double
  public let phase: Phase
  public var activity: Double?
  public var line: String?
  public var temporary: String?
  public var manual = false
  public var displayTitle: String { title.isEmpty ? "委托 #\(number)" : title }
  public func status(at now: Date) -> Phase {
    if phase == .active && now.timeIntervalSince1970 - max(changed, activity ?? 0) > 120 {
      return .unknown
    }
    return phase
  }
}

public struct SkydiveFrame: Sendable {
  public let source: String
  public let tasks: [Delegation]
  public let events: [Event]
  public var since: Double = 0
  public struct Event: Sendable {
    let at: Double
    let task: String?
  }
}

/// Optional, read-only adapter for the local macOS task store. Never read a
/// request body, transcript, ciphertext or media. No dependency on the network.
public actor SkydiveReader {
  public enum Failure: Error { case incompatible, unavailable, ambiguous }
  private var connection: DatabaseQueue?
  private var identity: String?
  private var version: Int64?
  private var cursor: Int64 = 0
  private var dayStart: Double?
  private var latest = [String: Double]()
  private let directory: URL
  public init(
    directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      "Library/Application Support/com.openai.sky.dive/Tasks")
  ) {
    self.directory = directory
  }

  static func open(_ url: URL) throws -> DatabaseQueue {
    var cfg = Configuration()
    cfg.readonly = true
    cfg.busyMode = .timeout(0.08)
    cfg.prepareDatabase { db in
      try db.execute(sql: "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON")
    }
    let queue = try DatabaseQueue(path: url.path, configuration: cfg)
    try queue.read { db in
      guard try Int.fetchOne(db, sql: "PRAGMA user_version") == 4,
        try Int.fetchOne(
          db,
          sql:
            "SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('tasks','history_items','history_session')"
        ) == 3
      else { throw Failure.incompatible }
    }
    return queue
  }
  private func resolve(pid: Int32) throws -> (String, DatabaseQueue) {
    let fm = FileManager.default
    let folders = try fm.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
    var found: [(String, DatabaseQueue)] = []
    for dir in folders {
      let url = dir.appendingPathComponent("primary.sqlite3")
      guard url.resolvingSymlinksInPath().standardizedFileURL == url.standardizedFileURL,
        let info = try? fm.attributesOfItem(atPath: url.path),
        info[.type] as? FileAttributeType == .typeRegular,
        let inode = info[.systemFileNumber] as? NSNumber
      else { continue }
      let key = "\(url.path):\(inode)"
      let queue: DatabaseQueue
      if key == identity, let connection { queue = connection } else { queue = try Self.open(url) }
      if try queue.read({
        try Int32.fetchOne($0, sql: "SELECT writer_pid FROM history_session WHERE singleton=1")
      }) == pid {
        found.append((key, queue))
      }
    }
    guard found.count == 1, let item = found.first else {
      throw found.isEmpty ? Failure.unavailable : Failure.ambiguous
    }
    return item
  }

  public func poll(
    pid: Int32, since: Double, until: Double = Date().timeIntervalSince1970, force: Bool = false,
    eventFloor: Double = 0
  ) throws -> SkydiveFrame? {
    let (key, queue) = try resolve(pid: pid)
    if key != identity || since != dayStart {
      dayStart = since
      connection = queue
      identity = key
      version = nil
      cursor = 0
      latest = [:]
    }
    let src = SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }
      .joined()
    let prev = version
    let last = cursor
    let read = try queue.read { db -> (Int64, Int64, [Delegation], [SkydiveFrame.Event])? in
      let v = try Int64.fetchOne(db, sql: "PRAGMA data_version")
      guard let v, force || prev != v else { return nil }
      guard
        try Int32.fetchOne(db, sql: "SELECT writer_pid FROM history_session WHERE singleton=1")
          == pid
      else { throw Failure.unavailable }
      let confirmed =
        try Int.fetchOne(db, sql: "SELECT confirmed FROM history_session WHERE singleton=1") == 1
      let rows = try Row.fetchAll(
        db,
        sql: """
          SELECT id,json_extract(record,'$.title') title,json_extract(record,'$.state') state,
            json_extract(record,'$.created') born,json_extract(record,'$.changed') changed,
            json_extract(record,'$.reason') reason FROM tasks
          WHERE json_type(record,'$.hidden')='false' AND json_extract(record,'$.source')='spoken_summary'
          ORDER BY born,id
          """)
      var tasks = [Delegation]()
      var ids = [Int64: String]()
      for row in rows {
        guard let num = Int64.fromDatabaseValue(row["id"]),
          let born = Double.fromDatabaseValue(row["born"]),
          let state = String.fromDatabaseValue(row["state"]), born.isFinite, born <= until
        else { continue }
        let title = String.fromDatabaseValue(row["title"]) ?? ""
        let phase: Delegation.Phase
        switch (state, String.fromDatabaseValue(row["reason"])) {
        case ("active", _): phase = confirmed ? .active : .unknown
        case ("queued", _): phase = .queued
        case ("done", "paused"): phase = .paused
        case ("done", "success"): phase = .success
        case ("done", _): phase = .ended
        default: phase = .unknown
        }
        let changed = Double.fromDatabaseValue(row["changed"]) ?? born
        guard max(changed, born) >= since || !phase.ended else { continue }
        let id = "\(src)-\(num)-\(born.bitPattern)"
        ids[num] = id
        tasks.append(
          Delegation(
            id: id, number: num, title: String(title.prefix(180)), created: born, changed: changed,
            phase: phase))
      }
      let events = try Row.fetchAll(
        db,
        sql: """
          SELECT rowid,created,json_extract(record,'$.task_ids') ids FROM history_items
          WHERE rowid>? AND created>=? AND created<=? AND kind IN ('command','command_result') ORDER BY rowid
          """, arguments: [last, max(since, eventFloor), until])
      var points = [SkydiveFrame.Event]()
      var next = last
      for row in events {
        guard let t = Double.fromDatabaseValue(row["created"]),
          let n = Int64.fromDatabaseValue(row["rowid"])
        else { throw Failure.incompatible }
        next = n
        let refs = try JSON.decode([Int64].self, String.fromDatabaseValue(row["ids"]) ?? "[]")
        let visible = Set(refs.compactMap { ids[$0] })
        points.append(.init(at: t, task: visible.count == 1 ? visible.first : nil))
      }
      return (v, next, tasks, points)
    }
    guard let (v, next, items, events) = read else { return nil }
    version = v
    cursor = next
    for e in events { if let id = e.task { latest[id] = max(latest[id] ?? 0, e.at) } }
    var tasks = items
    for i in tasks.indices { tasks[i].activity = latest[tasks[i].id] }
    return SkydiveFrame(source: src, tasks: tasks, events: events, since: since)
  }
}
