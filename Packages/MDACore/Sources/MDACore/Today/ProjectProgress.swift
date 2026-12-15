import Foundation

/// Sources describe evidence and an action. The same selector applies to every card.
public struct ProjectProgress: Equatable, Sendable {
  public enum Priority: Int, Sendable {
    case activity, recent, next, waiting, running, decision
  }
  public enum Destination: Equatable, Sendable {
    case project, delegation
    case nextStep(String)
    case doneStep(String)
    case brief
  }
  public let line: String
  public let priority: Priority
  public let time: Date
  public let text: String
  public let destination: Destination
  public init(line: String, priority: Priority, time: Date, text: String, destination: Destination)
  {
    self.line = line
    self.priority = priority
    self.time = time
    self.text = text
    self.destination = destination
  }
  public static func select(
    _ items: [Self], card: String, expanded: Bool, hierarchy: SphereHierarchy
  ) -> Self? {
    let scope: SphereScope =
      expanded || hierarchy.parents[card] != nil ? .direct(card) : .group(card)
    let ids = hierarchy.memberIDs(scope)
    return items.filter {
      ids.contains($0.line) && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    .max {
      ($0.priority.rawValue, $0.time, $0.line == card ? 1 : 0, $0.line, $0.text)
        < ($1.priority.rawValue, $1.time, $1.line == card ? 1 : 0, $1.line, $1.text)
    }
  }
}
