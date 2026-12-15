import CryptoKit
import Foundation
import GRDB

/// Local-only derived memory. A card's text, phase and next actor are never
/// persisted. Recover the syntax from the current title and recheck the source.
public struct ProjectRecall: Sendable, Identifiable {
  public let id: String
  public let line: String
  public let at: Date
  public let focus: String?
  public var forgotten: Bool { payload == nil }
  private let sky: String?
  private let payload: Payload?

  private struct Payload: Codable, Sendable {
    let note: String?
    let taskRevision: String?
    let kind: CardAction.Output.Kind
    let verbCount: Int
    let reversed: Bool
    let contextHash: String
    let explanationHash: String?
    let citation: String?
    let quoteOffset: Int
    let quoteCount: Int
    let merge: [Int]
  }

  static func hash(_ s: String) -> String {
    SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
  }
  private static func parts(_ request: ProjectDigest.Request) -> [String] {
    (request.input.context ?? []).compactMap {
      $0.split(separator: "：", maxSplits: 1).last.map(String.init)
    }
    .flatMap { $0.components(separatedBy: " → ") }
  }
  private static func alphabet(_ object: String, _ focus: String) -> [Character] {
    Array(object + focus + " 的与和中里、（）()")
  }
  private init(id: String, line: String, at: Date, sky: String?, focus: String?, payload: Payload?)
  {
    self.id = id
    self.line = line
    self.at = at
    self.sky = sky
    self.focus = focus
    self.payload = payload
  }

  public init?(_ request: ProjectDigest.Request, output: ProjectDigest.Output) {
    guard request.needsModel, request.input.context != nil,
      let item = request.evidence.first, let frame = output.frame,
      item.destination == .delegation || item.phase == .observed,
      ProjectContext.safe(item.detail), item.detail.count <= 300,
      (try? CardAction().validate(frame, for: request.input)) != nil
    else { return nil }
    let text = item.detail.filter { !$0.isWhitespace }
    let verb = frame.verb.filter { !$0.isWhitespace }
    var proof: String?
    var note: String?
    var offset = 0
    var count = 0
    var merge = [Int]()
    if let detail = output.detail {
      guard request.supports(detail), ProjectContext.safe(detail.focus),
        detail.focus.count <= 32, detail.quote.contains(detail.focus),
        let body = Self.parts(request).first(where: { $0.contains(detail.quote) }),
        let range = body.range(of: detail.quote)
      else { return nil }
      guard let origin = request.origins[body] else { return nil }
      proof = origin.hash
      note = origin.noteID
      offset = body.distance(from: body.startIndex, to: range.lowerBound)
      count = detail.quote.count
      let alphabet = Self.alphabet(frame.object, detail.focus)
      merge = detail.merged.compactMap { alphabet.firstIndex(of: $0) }
      if merge.count != detail.merged.count { merge = [] }
    }
    let payload = Payload(
      note: note,
      taskRevision: item.id.hasPrefix("sky:") ? SkydiveStore.revision(item.detail) : nil,
      kind: frame.kind, verbCount: verb.count, reversed: !text.hasPrefix(verb),
      contextHash: Self.hash((try? JSON.string(request.input.context)) ?? ""),
      explanationHash: output.detail?.explanation.map(Self.hash), citation: proof,
      quoteOffset: offset, quoteCount: count, merge: merge)
    self.init(
      id: request.recallKey, line: item.line, at: item.time,
      sky: item.id.hasPrefix("sky:") ? String(item.id.dropFirst(4)) : nil,
      focus: output.detail?.focus, payload: payload)
  }

  public func restore(_ request: ProjectDigest.Request) -> ProjectDigest.Output? {
    guard let payload, id == request.recallKey, request.needsModel, request.input.context != nil,
      let item = request.evidence.first, item.line == line, item.detail.count <= 300,
      ProjectContext.safe(item.detail)
    else { return nil }
    let text = item.detail.trimmingCharacters(in: .whitespaces)
    let chars = text.filter { !$0.isWhitespace }
    guard (0...chars.count).contains(payload.verbCount) else { return nil }
    let split = payload.reversed ? chars.count - payload.verbCount : payload.verbCount
    var index = text.startIndex
    var remaining = split
    while index < text.endIndex && remaining > 0 {
      if !text[index].isWhitespace { remaining -= 1 }
      index = text.index(after: index)
    }
    let a = String(text[..<index]).trimmingCharacters(in: .whitespaces)
    let b = String(text[index...]).trimmingCharacters(in: .whitespaces)
    let frame = CardAction.Output(
      kind: payload.kind, verb: payload.reversed ? b : a, object: payload.reversed ? a : b)
    guard (try? CardAction().validate(frame, for: request.input)) != nil else { return nil }
    var detail: ProjectDigest.Detail?
    if let focus {
      guard ProjectContext.safe(focus), let hash = payload.citation,
        let body = request.origins.first(where: { $0.value.hash == hash })?.key,
        (0...body.count).contains(payload.quoteOffset),
        payload.quoteCount > 0, payload.quoteCount <= body.count - payload.quoteOffset
      else { return nil }
      let quote = String(body.dropFirst(payload.quoteOffset).prefix(payload.quoteCount))
      guard quote.contains(focus) else { return nil }
      let alphabet = Self.alphabet(frame.object, focus)
      guard payload.merge.count <= 100, payload.merge.allSatisfy(alphabet.indices.contains) else {
        return nil
      }
      let proposed = String(payload.merge.map { alphabet[$0] })
      let merged = ProjectDigest.Detail.combine(frame.object, focus: focus, proposed: proposed)
      let explanation = request.origins[body]?.explanation.flatMap {
        Self.hash($0) == payload.explanationHash ? $0 : nil
      }
      detail = .init(
        key: request.detailKey, focus: focus, quote: quote, object: frame.object, merged: merged,
        explanation: explanation)
    } else {
      // New evidence must still get a chance to add a detail to a bare title.
      guard payload.contextHash == Self.hash((try? JSON.string(request.input.context)) ?? "") else {
        return nil
      }
    }
    let subject = frame.phrase(for: item.phase, focus: detail?.merged)
    return .init(
      subject: subject ?? item.detail, evidence: subject == nil ? "" : detail?.quote ?? item.detail,
      related: [], detail: detail, frame: frame)
  }

  @discardableResult public func save(_ db: Database) throws -> Bool {
    guard let payload else { return false }
    if let sky {
      guard
        try Bool.fetchOne(
          db,
          sql:
            "SELECT EXISTS(SELECT 1 FROM sky_links WHERE id=? AND line=? AND visible=1 AND revision=?)",
          arguments: [sky, line, payload.taskRevision]) == true
      else { return false }
    }
    if let note = payload.note,
      try Bool.fetchOne(
        db,
        sql: "SELECT EXISTS(SELECT 1 FROM project_history WHERE id=? AND retired_at IS NOT NULL)",
        arguments: [note]) == true
    {
      return false
    }
    try db.execute(
      sql: """
        INSERT INTO project_recall(key,line,sky,at,focus,payload,note_id) VALUES (?,?,?,?,?,?,?)
        ON CONFLICT(key) DO UPDATE SET focus=excluded.focus,payload=excluded.payload,at=excluded.at,note_id=excluded.note_id
        WHERE project_recall.payload IS NOT NULL AND (project_recall.focus IS NULL OR excluded.focus IS NOT NULL)
        """, arguments: [id, line, sky, at.unix, focus, try JSON.string(payload), payload.note])
    return db.changesCount > 0
  }

  public static func read(_ db: Database, line: String? = nil) throws -> [Self] {
    let sql =
      "SELECT * FROM project_recall" + (line == nil ? "" : " WHERE line=? AND focus IS NOT NULL")
      + " ORDER BY at DESC,key"
    return try Row.fetchAll(db, sql: sql, arguments: line.map { [$0] } ?? []).compactMap { row in
      let encoded: String? = row["payload"]
      let value = encoded.flatMap { try? JSON.decode(Payload.self, $0) }
      guard encoded == nil || value != nil else { return nil }
      return Self(
        id: row["key"], line: row["line"], at: Date(timeIntervalSince1970: row["at"]),
        sky: row["sky"], focus: row["focus"], payload: value)
    }
  }

  /// A tombstone prevents a late model reply or the next refresh undoing Forget.
  public func forget(_ db: Database) throws {
    try db.execute(
      sql: "UPDATE project_recall SET focus=NULL,payload=NULL,note_id=NULL WHERE key=? AND line=?",
      arguments: [id, line])
  }
}

extension ProjectDigest.Request {
  public var recallKey: String {
    let item = evidence[0]
    return ProjectRecall.hash(
      (try? JSON.string(["v1", item.line, item.id, item.detail])) ?? detailKey)
  }
}
