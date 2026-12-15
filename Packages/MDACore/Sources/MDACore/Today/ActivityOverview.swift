import Foundation

/// Two independent breakdowns of the same actual intervals. Only IDs on the
/// displayed cards may supply a color, even when a historical slot was reused.
public struct ActivityOverview: Sendable {
  public enum Tone: Equatable, Sendable {
    case line(String)
    case otherLine, communication, upkeep, leisure, unknown, away
  }
  /// Shared by the card's progress bar and the timeline. Saturates at 30 minutes.
  public static func runOpacity(_ seconds: TimeInterval) -> Double {
    0.34 + 0.66 * min(1, max(0, seconds) / 1800)
  }

  public struct Span: Sendable {
    public let start: Date
    public var end: Date
    public let tone: Tone
    public let corrected: Bool
    public fileprivate(set) var opacity: Double = 1
  }
  public private(set) var byLine = [String: TimeInterval]()
  public private(set) var byKind = [ActivityKind: TimeInterval]()
  public private(set) var other: TimeInterval = 0
  public private(set) var unlinked: TimeInterval = 0
  public private(set) var spans = [Span]()

  public init(actual: [TimelineBlock], cardIDs: Set<String>, streaks: [Streak] = [], parents: [String: String] = [:]) {
    for b in actual where b.lane == .actual && b.end > b.start {
      let duration = b.end.timeIntervalSince(b.start)
      let kind: ActivityKind =
        b.isAway
        ? .away
        : b.sphereId == Leisure.id
          ? .leisure : b.activityKind ?? (b.sphereId == nil ? .unknown : .project)
      byKind[kind, default: 0] += duration
      let tone: Tone
      if kind == .away {
        tone = .away
      } else if let id = b.sphereId, id != Leisure.id {
        if cardIDs.contains(id) {
          byLine[id, default: 0] += duration
          tone = .line(id)
        } else {
          other += duration
          tone = .otherLine
        }
      } else {
        unlinked += duration
        switch kind {
        case .communication: tone = .communication
        case .upkeep: tone = .upkeep
        case .leisure: tone = .leisure
        default: tone = .unknown
        }
      }
      let corrected = b.source == "user"
      if let last = spans.last, last.end == b.start, last.tone == tone, last.corrected == corrected
      {
        spans[spans.count - 1].end = b.end
      } else {
        spans.append(Span(start: b.start, end: b.end, tone: tone, corrected: corrected))
      }
    }

    // The timeline and streaks are chronological. Use the whole streak's
    // duration on both sides of a brief interruption without filling its gap.
    var i = 0
    for j in spans.indices {
      let span = spans[j]
      switch span.tone {
      case .line(let id):
        while i < streaks.count && streaks[i].end <= span.start { i += 1 }
        if i < streaks.count, streaks[i].sphereId == (parents[id] ?? id),
          streaks[i].start <= span.start, streaks[i].end >= span.end {
          spans[j].opacity = Self.runOpacity(streaks[i].end.timeIntervalSince(streaks[i].start))
        } else {
          spans[j].opacity = Self.runOpacity(span.end.timeIntervalSince(span.start))
        }
      case .otherLine: spans[j].opacity = 0.70
      case .communication: spans[j].opacity = 0.55
      case .upkeep: spans[j].opacity = 0.66
      case .leisure: spans[j].opacity = 0.70
      case .unknown: spans[j].opacity = 0.25
      case .away: break
      }
    }
  }
}
