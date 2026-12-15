import Foundation
import GRDB

/// Local join keys and timestamps never enter model input. Each thread stays in
/// its directly bound workspace, even when projects share a parent or title.
public struct ProjectContext: Sendable {
  struct Turn: Sendable, Equatable {
    let at: Date
    let text: String
    var recordID: String? = nil
    var explanation: String? = nil
  }
  struct Thread: Sendable {
    let line: String
    let id: String
    let turns: [Turn]
  }
  private let threads: [Thread]
  private let sourceIndex: [String: [String: [Origin]]]
  private let records: [String: [Turn]]
  private let names: [String: String]
  private let now: Date
  private let activities: [ProjectProgress]

  // Discard the entire line rather than forwarding a partially redacted credential.
  static let unsafe = try! NSRegularExpression(
    pattern:
      #"(?i)[/\\`@]|://|(?:password|token|bearer|secret|api[ _-]?key|private[ _-]?key|cookie|密钥|口令|密码|验证码)|[a-z0-9_+\-]{20,}|\d{7,}|(?:\d{1,3}\.){3}\d{1,3}"#
  )
  public static func safe(_ s: String) -> Bool {
    !s.isEmpty && !s.contains(where: \.isNewline)
      && unsafe.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) == nil
  }
  static func excerpt(_ text: String) -> String? { passages(text)?.lead }

  /// A lead often names the topic but the explanation comes later in the same
  /// reply. Keep at most one additional passage; never join separate replies.
  static func passages(_ text: String) -> (lead: String, explanation: String?)? {
    var fenced = false
    var lead: String?
    var candidate: String?
    var best = 0
    for line in text.prefix(4096).split(whereSeparator: \.isNewline).prefix(32) {
      let value = line.trimmingCharacters(in: .whitespacesAndNewlines)
      if value.hasPrefix("```") || value.hasPrefix("~~~") {
        fenced.toggle()
        continue
      }
      guard !fenced, !value.hasPrefix(">"), !value.hasPrefix("\""), !value.hasPrefix("{"),
        !value.hasPrefix("|"), value.count >= 6, safe(value)
      else { continue }
      let clean = value.replacingOccurrences(of: "**", with: "")
      guard let first = lead else {
        lead = String(clean.prefix(96))
        continue
      }
      guard !value.hasPrefix("#"), !value.hasPrefix("-"), !value.hasPrefix("▌") else { continue }
      let parts = value.components(separatedBy: "**")
      let emphasis = parts.count >= 3 ? parts[1] : ""
      let marked = (10...64).contains(emphasis.count)
      let passage = marked ? emphasis : clean
      // Do not pass a highlighted statistic or heading as an explanation.
      guard (10...80).contains(passage.count), !first.contains(passage),
        let last = passage.last, "。？！.?!".contains(last),
        passage.contains(where: { "，,。；;：:".contains($0) && $0 != last })
          || terms(first).intersection(terms(passage)).count >= 2
      else { continue }
      // A version, time or statistic found only in an unrelated closing
      // paragraph cannot be treated as the reason for the opening observation.
      let numbers = passage.split(whereSeparator: { !$0.isNumber })
      let sourceNumbers = Set(first.split(whereSeparator: { !$0.isNumber }))
      guard numbers.allSatisfy(sourceNumbers.contains) else { continue }
      let overlap = terms(first).intersection(terms(passage)).count
      guard marked || overlap >= 2 else { continue }
      let score = (marked ? 8 : 0) + min(6, overlap)
      if score > best {
        best = score
        candidate = passage
      }
    }
    guard let lead else { return nil }
    return (lead, candidate)
  }

  public struct Memory: Sendable {
    fileprivate let items: [String: [Turn]]
    public static func read(_ db: Database, at: Date) throws -> Self {
      let rows = try Row.fetchAll(
        db,
        sql: """
          WITH facts AS (
            SELECT id,sphere_id,kind,body,at FROM project_history
              WHERE kind IN ('progress','decision','blocker') AND retired_at IS NULL
            UNION ALL SELECT id,sphere_id,'step',text,done_at FROM next_steps WHERE done_at IS NOT NULL
            UNION ALL SELECT NULL,sphere_id,'goal',goal,updated_at FROM project_briefs
          ), ranked AS (
            SELECT *,row_number() OVER(PARTITION BY sphere_id,kind ORDER BY at DESC, body) AS n
            FROM facts WHERE at <= ? AND length(trim(body)) > 0
          ) SELECT * FROM ranked WHERE n<=2 ORDER BY at DESC,kind,body
          """, arguments: [at.unix])
      var items = [String: [Turn]]()
      for row in rows {
        guard let line = row["sphere_id"] as String?,
          let kind = ProjectMemory.Kind(rawValue: row["kind"]),
          let text = row["body"] as String?, ProjectContext.safe(text)
        else { continue }
        // An old completed errand is rarely relevant to the next task on a broad line.
        if kind == .step && at.unix - (row["at"] as Double) > 48 * 3600 { continue }
        items[line, default: []].append(
          .init(
            at: Date(timeIntervalSince1970: row["at"]),
            text: kind.label + " · " + String(text.prefix(120)), recordID: row["id"]))
      }
      return .init(items: items)
    }
  }

  public init(
    day: TodaySnapshot, events: [AgentActivity], bindings: [String: String],
    previous: [TimelineBlock] = [], memory: Memory? = nil
  ) {
    let cutoff = day.now
    now = cutoff
    let paths = Dictionary(uniqueKeysWithValues: day.hierarchy.choices.map { ($0.id, $0.path) })
    names = paths
    activities = (previous + day.actual).reversed().compactMap { b in
      guard b.end <= cutoff, cutoff.timeIntervalSince(b.end) <= 48 * 3600,
        b.sphereId != nil, let title = b.title, Self.safe(title),
        let f = ProjectProgress.observations([b], names: paths).first
      else { return nil }
      return f
    }
    var history = [String: [Turn]]()
    for item in day.projectMemory where item.time <= cutoff && Self.safe(item.detail) {
      history[item.line, default: []].append(.init(at: item.time, text: item.text))
    }
    records = memory?.items ?? history
    threads = events.compactMap { event in
      guard let line = bindings[event.folder], paths[line] != nil else { return nil }
      let turns = event.contextTurns.filter {
        $0.at <= cutoff && cutoff.timeIntervalSince($0.at) <= 48 * 3600
      }
      return turns.isEmpty ? nil : Thread(line: line, id: event.id, turns: turns)
    }
    // Compute once per context refresh, outside per-card body updates.
    var index = [String: [String: [Origin]]]()
    func insert(_ turn: Turn, line: String, source: String, note: String?) {
      let fingerprint = ProjectRecall.hash(
        (try? JSON.string([source, String(turn.at.unix.bitPattern), turn.text])) ?? turn.text)
      index[line, default: [:]][turn.text, default: []].append(
        Origin(hash: fingerprint, noteID: note, time: turn.at, explanation: turn.explanation))
    }
    for thread in threads {
      for turn in thread.turns { insert(turn, line: thread.line, source: thread.id, note: nil) }
    }
    for (line, list) in records {
      for turn in list {
        insert(turn, line: line, source: turn.recordID ?? "note", note: turn.recordID)
      }
    }
    sourceIndex = index
  }

  // Source identity stays local. Identical wording in another session cannot
  // revive a removed citation. The lookup also works when retrieval order changes.
  struct Origin: Sendable {
    let hash: String
    let noteID: String?
    let time: Date
    let explanation: String?
  }
  func origins(for item: ProjectProgress) -> [String: Origin] {
    sourceIndex[item.line, default: [:]].compactMapValues { candidates in
      let matching = candidates.filter { $0.time <= item.time }
      // A repeated sentence is not a unique citation.
      return matching.count == 1 ? matching.first : nil
    }
  }

  /// No time adjacency alone can bind an item. Overlap only retrieves candidates.
  static func terms(_ text: String) -> Set<String> {
    let lower = text.lowercased()
    var terms = Set(
      lower.split { !$0.isASCII || !$0.isLetter && !$0.isNumber }
        .filter { $0.count >= 2 }.map(String.init))
    for part in lower.split(whereSeparator: { $0.isASCII || !$0.isLetter }) {
      for pair in zip(part, part.dropFirst()) { terms.insert(String(pair.0) + String(pair.1)) }
    }
    return terms
  }
  private func snippets(
    line: String?, query: String, at: Date, session: String? = nil, includeReasons: Bool = false
  ) -> [String] {
    let keys = Self.terms(query)
    var hits = [(Int, Date, String, String)]()
    for thread in threads where line == nil || line == thread.line {
      guard let name = names[thread.line], Self.safe(name) else { continue }
      let past = thread.turns.filter { $0.at <= at && at.timeIntervalSince($0.at) <= 86400 }
      let scores = past.map { keys.intersection(Self.terms($0.text)).count }
      let peak = scores.lastIndex(of: scores.max() ?? 0) ?? 0
      let turns = past.suffix(from: max(0, peak - 1)).prefix(3)
      guard let last = turns.last else { continue }
      let content = turns.map(\.text).joined(separator: " → ")
      let common = keys.intersection(Self.terms(content)).count
      let same = session == "agent:" + thread.id
      let specific = keys.intersection(Self.terms(name)).count
      guard
        same || (common >= 2 && (specific > 0 || common * 3 >= keys.count))
          || (common >= 1
            && (specific > 0
              || (at.timeIntervalSince(last.at) < 900 && (line != nil || keys.count <= 4))))
      else { continue }
      var excerpt = content
      // Only append an explanation after a reply has independently matched.
      // An incidental word in the extra text must not create a new candidate.
      if includeReasons,
        let best = turns.last(where: { !keys.isDisjoint(with: Self.terms($0.text)) }),
        let why = best.explanation
      {
        excerpt += "（同一条回复的补充：" + why + "）"
      }
      hits.append(
        (same ? Int.max : common, last.at, thread.id, "「" + name + "」同一会话回复（由早到晚）：" + excerpt))
    }
    return hits.sorted { ($0.0, $0.1, $0.2) > ($1.0, $1.1, $1.2) }.prefix(line == nil ? 6 : 2).map {
      $0.3
    }
  }
  private func memory(line: String?, at: Date) -> [String] {
    records.keys.sorted().flatMap { id -> [String] in
      guard line == nil || id == line, let name = names[id], Self.safe(name) else { return [] }
      return records[id, default: []].filter { $0.at <= at }.prefix(5).map {
        "「" + name + "」已确认：" + String($0.text.prefix(140))
      }
    }
  }
  private func nearby(_ text: String, at: Date, line: String?) -> [String] {
    let keys = Self.terms(text)
    return Array(
      activities.lazy.filter { f in
        f.time <= at && at.timeIntervalSince(f.time) <= 7200 && (line == nil || line == f.line)
          && f.detail != text
          && keys.intersection(Self.terms(f.detail)).count >= (line == nil ? 2 : 1)
      }.prefix(2).compactMap { f in
        guard let name = self.names[f.line], Self.safe(name) else { return nil }
        return "「" + name + "」此前活动推测：" + f.detail
      })
  }
  /// Only independently anchored workspace or memory evidence may promote an
  /// unmatched task. A repeated activity guess cannot create its own proof.
  func candidates(for task: Delegation) -> [String: [String]] {
    let at = min(now, Date(timeIntervalSince1970: task.changed))
    let keys = Self.terms(task.title)
    var result = [String: [String]]()
    let unique = Dictionary(grouping: names.values, by: { $0 })
    for (id, name) in names.sorted(by: { $0.key < $1.key })
    where Self.safe(name) && unique[name]?.count == 1 {
      let direct = memory(line: id, at: at).filter { keys.intersection(Self.terms($0)).count >= 2 }
      let replies = snippets(line: id, query: task.title, at: at, includeReasons: true)
      if !direct.isEmpty || !replies.isEmpty {
        result[name] = Array((direct + replies).prefix(2))
      }
    }
    return result
  }
  public func digest(_ item: ProjectProgress) -> [String] {
    let at = min(now, item.time)
    let replies = snippets(line: item.line, query: item.detail, at: at, session: item.id)
    let specific = Self.terms(item.detail).subtracting(Self.terms(names[item.line] ?? ""))
    // Matching solely on a project name is insufficient to append a new topic.
    return memory(line: item.line, at: at)
      + replies.filter {
        item.id.hasPrefix("agent:") || !specific.isDisjoint(with: Self.terms($0))
      }
  }
  func repeatedInference(_ item: ProjectProgress) -> Bool {
    !nearby(item.detail, at: min(now, item.time), line: item.line).isEmpty
  }

}

extension AgentMonitor {
  /// Called only for an explicitly enabled context pass. Read recent, already
  /// identified logs with a global byte budget, independently of the hot scan.
  public func contextEvents(bindings: [String: String], now: Date) -> [AgentActivity] {
    let cutoff = now.addingTimeInterval(-48 * 3600)
    let candidates = cache.compactMap { file, entry -> (URL, AgentActivity)? in
      guard let a = entry.activity, bindings[a.folder] != nil, a.time >= cutoff else { return nil }
      return (file, a)
    }.sorted { ($0.1.time, $0.1.id) > ($1.1.time, $1.1.id) }
    var remaining = 64 * 1024 * 1024
    var counts = [String: Int]()
    var result = [AgentActivity]()
    for (file, activity) in candidates {
      guard !Task.isCancelled, remaining > 0 else { break }
      guard let line = bindings[activity.folder], counts[line, default: 0] < 3,
        let values = try? file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
        values.isSymbolicLink == false, values.isRegularFile == true,
        let handle = try? FileHandle(forReadingFrom: file)
      else { continue }
      defer { try? handle.close() }
      guard let size = try? handle.seekToEnd() else { continue }
      let count = min(Int(size), remaining, 18 * 1024 * 1024)
      remaining -= count
      guard (try? handle.seek(toOffset: size - UInt64(count))) != nil,
        let data = try? handle.read(upToCount: count)
      else { continue }
      var event = activity
      event.contextTurns = Self.turns(
        data, client: activity.client, folder: activity.folder, from: cutoff, to: now)
      if !event.contextTurns.isEmpty {
        result.append(event)
        counts[line, default: 0] += 1
      }
    }
    return result
  }

  static func turns(_ data: Data, client: String, folder: String, from: Date, to: Date)
    -> [ProjectContext.Turn]
  {
    let decoder = JSONDecoder()
    var result = [ProjectContext.Turn]()
    let marker = Data((client == "Codex" ? "\"task_complete\"" : "\"end_turn\"").utf8)
    let newline = Data([10])
    var cursor = data.startIndex
    while cursor < data.endIndex, let found = data.range(of: marker, in: cursor..<data.endIndex) {
      let lo =
        data.range(of: newline, options: .backwards, in: cursor..<found.lowerBound)?.upperBound
        ?? cursor
      let hi =
        data.range(of: newline, in: found.upperBound..<data.endIndex)?.lowerBound ?? data.endIndex
      cursor = hi + 1
      guard hi - lo < 262144 else { continue }
      let bytes = data[lo..<hi]
      guard let line = try? decoder.decode(AgentLog.Line.self, from: Data(bytes)),
        line.isMeta != true, line.isSidechain != true, line.isApiErrorMessage != true,
        let time = line.timestamp.flatMap(AgentLog.date), time >= from, time <= to
      else { continue }
      let text: String?
      if client == "Codex", line.type == "event_msg", line.payload?.type == "task_complete" {
        text = line.payload?.last_agent_message
      } else if client == "Claude", line.type == "assistant", line.cwd == folder,
        line.message?.stop_reason == "end_turn"
      {
        text = line.message?.content?.filter { $0.type == "text" }.compactMap(\.text).joined(
          separator: "\n")
      } else {
        continue
      }
      guard let text, let snippet = ProjectContext.passages(text), result.last?.text != snippet.lead
      else { continue }
      result.append(.init(at: time, text: snippet.lead, explanation: snippet.explanation))
    }
    return Array(result.suffix(32))
  }
}
