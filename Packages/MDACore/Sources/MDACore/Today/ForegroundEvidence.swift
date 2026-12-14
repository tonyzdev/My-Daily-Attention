import Foundation
import GRDB

/// Only foreground facts and explicit corrections may teach this index.
/// Never use a previous model decision as a workspace anchor.
struct ForegroundEvidence {
  static let wechat = "com.tencent.xinWeChat"
  struct Hit {
    let line: String
    let source: String
  }
  private(set) var codex = [String: Hit]()
  private var lessons = [String: [(at: Double, line: String?)]]()

  static func chatKey(_ bundle: String, _ title: String) -> String? {
    guard LarkNavigation.isLark(bundle) || bundle == wechat, title.hasPrefix("会话：") else {
      return nil
    }
    let name = ActivityKinds.normalized(String(title.dropFirst(3)))
    return name.isEmpty ? nil : bundle + "|" + name
  }

  func correctedChat(_ bundle: String, _ title: String, at: Double) -> String? {
    guard let key = Self.chatKey(bundle, title), let examples = lessons[key] else { return nil }
    let prior = examples.filter { $0.at < at && at - $0.at <= 30 * 86400 }.suffix(3)
    guard prior.count >= 2, let id = prior.last?.line, prior.allSatisfy({ $0.line == id }) else {
      return nil
    }
    return id
  }

  // The dashboard refreshes much more frequently than foreground evidence
  // changes. Cache only derived IDs, scoped to a database and its append cursors.
  private final class Cache: @unchecked Sendable {
    struct Entry {
      weak var db: Database?
      let key: String
      let result: [String: Hit]
    }
    private let lock = NSLock()
    private var entries = [Entry]()
    func get(_ db: Database, _ key: String) -> [String: Hit]? {
      lock.lock()
      defer { lock.unlock() }
      return entries.first { $0.db === db && $0.key == key }?.result
    }
    func put(_ db: Database, _ key: String, _ result: [String: Hit]) {
      lock.lock()
      defer { lock.unlock() }
      entries.removeAll { $0.db == nil || ($0.db === db && $0.key == key) }
      entries.insert(Entry(db: db, key: key, result: result), at: 0)
      entries = Array(entries.prefix(6))
    }
  }
  private static let cache = Cache()

  init(_ db: Database, from: Double, to: Double, spheres: [Sphere], excluded: Set<String>) throws {
    let valid = Set(spheres.filter { $0.status == .active || $0.status == .shelved }.map(\.id))
    let edits = try Row.fetchAll(
      db,
      sql: """
        SELECT d.id,d.created_at,r.sphere_id,r.start_at,r.end_at,a.app_bundle_id,a.window_title,a.app_name
        FROM derivations d JOIN attributed_runs r ON r.derivation_id=d.id
        JOIN activity_segments a ON a.start_at<=r.start_at AND a.end_at>=r.end_at
        WHERE d.kind='attribution' AND d.producer='user' AND d.created_at>=? AND d.created_at<?
          AND NOT EXISTS (SELECT 1 FROM undone_corrections WHERE batch=d.note)
          AND a.window_title LIKE '会话：%' ORDER BY d.created_at DESC,d.rowid DESC
        """, arguments: [from - 30 * 86400, to])
    var seen = Set<String>()
    for row in edits {
      guard !excluded.contains(row["app_name"] ?? ""),
        let key = Self.chatKey(row["app_bundle_id"] ?? "", row["window_title"] ?? ""),
        seen.insert("\(row["start_at"] as Double)/\(row["end_at"] as Double)").inserted
      else { continue }
      let id: String? = row["sphere_id"]
      lessons[key, default: []].append(
        (row["created_at"], id.flatMap { valid.contains($0) ? $0 : nil }))
    }

    for key in lessons.keys { lessons[key]?.reverse() }
    let revision =
      try String.fetchOne(
        db,
        sql: """
          SELECT json_array(
            (SELECT id FROM activity_segments WHERE app_bundle_id=? AND start_at<? ORDER BY rowid DESC LIMIT 1),
            (SELECT id FROM screenshots WHERE app_bundle_id=? AND captured_at<? AND ocr_text IS NOT NULL ORDER BY rowid DESC LIMIT 1),
            (SELECT id FROM derivations WHERE producer='rule' AND note=? ORDER BY rowid DESC LIMIT 1))
          """,
        arguments: [CodexWorkspace.bundle, to, CodexWorkspace.bundle, to, CodexReplay.version])
      ?? ""
    let cacheKey = try JSON.string([[String(from), revision], valid.sorted(), excluded.sorted()])
    if let prior = Self.cache.get(db, cacheKey) {
      codex = prior
      return
    }
    let segments = try SegmentRow.fetchAll(
      db,
      sql: """
        SELECT * FROM activity_segments WHERE app_bundle_id=? AND end_at>? AND start_at<?
        AND event NOT IN ('idle','locked') ORDER BY start_at
        """, arguments: [CodexWorkspace.bundle, from, to])
    guard !segments.isEmpty else { return }
    let records = try CodexReplay.annotated(db, segments)
    guard
      records.contains(where: { $0.codexSphere != nil && !excluded.contains($0.app_name ?? "") })
    else {
      Self.cache.put(db, cacheKey, [:])
      return
    }
    let shots = try Row.fetchCursor(
      db,
      sql: """
        SELECT id,captured_at,window_title,ocr_text FROM screenshots WHERE app_bundle_id=?
        AND captured_at>=? AND captured_at<? AND ocr_text IS NOT NULL ORDER BY captured_at
        """, arguments: [CodexWorkspace.bundle, from, to])
    var shot = try shots.next()?.copy()
    var pane = PaneIndex()
    var previous: SegmentRow?
    var anchor: (String, Double)?
    for segment in records {
      defer { previous = segment }
      let end = segment.end_at
      guard !excluded.contains(segment.app_name ?? ""), let title = segment.window_title,
        !title.isEmpty
      else {
        anchor = nil
        continue
      }
      if segment.event != "continue" || previous?.end_at != segment.start_at
        || previous?.window_title != title
      {
        anchor = nil
      }
      let direct = segment.codexSphere.flatMap { valid.contains($0) ? $0 : nil }
      var matches = Set<String>()
      var topics = Set<String>()
      while let row = shot, (row["captured_at"] as Double) < end {
        shot = try shots.next()?.copy()
        let at: Double = row["captured_at"]
        guard at >= segment.start_at, (row["window_title"] as String?) == title else { continue }
        let features = PaneIndex.features(id: row["id"], text: row["ocr_text"])
        if let direct {
          pane.observe(title: title, hashes: features.lines, at: at, line: direct)
          pane.teach(features.words, line: direct, segment: segment.id)
        } else if let id = pane.match(title: title, hashes: features.lines, at: at) {
          matches.insert(id)
        } else if let id = pane.topic(features.words) {
          topics.insert(id)
        }
      }
      if let direct {
        codex[segment.id] = Hit(line: direct, source: CodexReplay.source)
        anchor = (direct, end)
      } else {
        if let (line, at) = anchor, end - at <= 120 { matches.insert(line) }
        if matches.count == 1, let line = matches.first {
          codex[segment.id] = Hit(line: line, source: "codex_continuity")
        } else if matches.count > 1 {
          anchor = nil
        } else if topics.count == 1, let line = topics.first {
          codex[segment.id] = Hit(line: line, source: "codex_topic")
        }
      }
    }
    Self.cache.put(db, cacheKey, codex)
  }
}

/// Match multiple distinct, long lines of an already identified main pane.
/// Local hashes expire, never leave the process and cannot recursively teach.
struct PaneIndex {
  final class Features: Sendable {
    let lines: Set<Int>, words: Set<Int>
    init(text: String) {
      var hashes = Set<Int>()
      var terms = Set<Int>()
      for region in OCRLayout.decode(text) where region.title == OCRLayout.main {
        for line in region.lines {
          let value = line.lowercased().filter { $0.isLetter || $0.isNumber }
          guard value.count >= 18 else { continue }
          hashes.insert(value.hashValue)
          for term in ProjectVocabulary.terms(line) where term.count >= 6 {
            terms.insert(term.hashValue)
          }
        }
      }
      lines = hashes
      words = terms
    }
  }
  private final class Cache: @unchecked Sendable {
    let values = NSCache<NSString, Features>()
    init() { values.countLimit = 2048 }
  }
  private static let cache = Cache()
  static func features(id: String, text: String) -> Features {
    if let saved = cache.values.object(forKey: id as NSString) { return saved }
    let result = Features(text: text)
    cache.values.setObject(result, forKey: id as NSString)
    return result
  }
  // Learn distinctive vocabulary only from independent, verified foreground
  // intervals. Overlap across projects makes a term ineligible.
  private var vocabulary = [Int: [String: Set<String>]]()
  private var projects = Set<String>()
  mutating func teach(_ words: Set<Int>, line: String, segment: String) {
    projects.insert(line)
    for term in words { vocabulary[term, default: [:]][line, default: []].insert(segment) }
  }
  func topic(_ words: Set<Int>) -> String? {
    guard projects.count >= 2 else { return nil }
    var votes = [String: Int]()
    for word in words {
      guard let byLine = vocabulary[word], byLine.count == 1, let owner = byLine.first,
        owner.value.count >= 2
      else { continue }
      votes[owner.key, default: 0] += 1
    }
    guard votes.count == 1, let winner = votes.first, winner.value >= 4 else { return nil }
    return winner.key
  }
  private var owners = [String: [Int: [String: Double]]]()
  mutating func observe(title: String, hashes: Set<Int>, at: Double, line: String) {
    for hash in hashes { owners[title, default: [:]][hash, default: [:]][line] = at }
  }
  func match(title: String, hashes: Set<Int>, at: Double) -> String? {
    guard let known = owners[title], hashes.count >= 3 else { return nil }
    var scores = [String: Int]()
    for h in hashes {
      guard let candidates = known[h], candidates.count == 1, let pair = candidates.first,
        (0...1800).contains(at - pair.value)
      else { continue }
      scores[pair.key, default: 0] += 1
    }
    guard scores.count == 1, let winner = scores.first, winner.value >= 3 else { return nil }
    return winner.key
  }
}
