import Foundation

/// Ephemeral, process-local hashes of overlapping 12-character sequences in
/// assistant replies. Never serialize these or feed them to the model.
struct ReplyEvidence: Equatable, Sendable {
  let at: Date
  let hashes: Set<Int>

  init(at: Date, text: String) {
    self.at = at
    hashes = Set(Self.tokens(String(text.prefix(4096))))
  }

  static func tokens(_ text: String) -> [Int] {
    let chars = Array(
      text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    guard chars.count >= 12 else { return [] }
    return (0...(chars.count - 12)).map { start in
      var h = Hasher()
      for c in chars[start..<(start + 12)] { h.combine(c.value) }
      return h.finalize()
    }
  }

  static func coverage(_ lines: [String], hashes: Set<Int>) -> Int {
    var matched = Set<Int>()
    for line in lines {
      let tokens = tokens(line)
      var i = 0
      while i < tokens.count {
        if hashes.contains(tokens[i]) {
          matched.insert(tokens[i])
          i += 12
        } else {
          i += 1
        }
      }
    }
    return matched.count
  }
}

extension CodexWorkspace {
  /// Multiple non-overlapping matches in the foreground response pane only.
  /// A project name, sidebar hit or isolated pasted quote cannot win.
  func replyFolder(title: String, at: Date, lines: [String]) -> String? {
    guard !lines.isEmpty, let group = groups[title] else { return nil }
    var scores = [String: Int]()
    for candidate in group.candidates {
      let replies = candidate.replies.filter { (0...7200).contains(at.timeIntervalSince($0.at)) }
      guard !replies.isEmpty else { continue }
      let score = ReplyEvidence.coverage(lines, hashes: Set(replies.flatMap(\.hashes)))
      scores[candidate.folder] = max(score, scores[candidate.folder] ?? 0)
    }
    let ranked = scores.sorted { $0.value > $1.value }
    guard let best = ranked.first, best.value >= 3,
      (ranked.dropFirst().first?.value ?? 0) * 2 < best.value
    else { return nil }
    return best.key
  }
}
