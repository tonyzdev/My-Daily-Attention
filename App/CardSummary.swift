import MDACore
import SwiftUI

@MainActor
extension ProjectCardProgress {
  /// Called once per list update. Individual cards do not inspect backend state.
  static func candidates(model: AppModel, day: TodaySnapshot, isToday: Bool) -> [ProjectProgress] {
    var result = [ProjectProgress]()
    let roots = isToday ? day.active : day.active + day.dayLines
    for card in roots.flatMap({ [$0] + $0.children }) {
      if let done = card.doneSteps.last {
        result.append(
          .init(
            line: card.id, priority: .recent, time: done.at,
            text: "已完成 · " + done.text, destination: .doneStep(done.id)))
      }
      guard isToday else { continue }
      if let brief = day.briefs[card.id], !brief.waiting.isEmpty {
        result.append(
          .init(
            line: card.id, priority: .waiting, time: .distantPast,
            text: brief.waiting, destination: .brief))
      }
      if let step = card.nextStep, let id = card.nextStepID {
        result.append(
          .init(
            line: card.id, priority: .next, time: .distantPast,
            text: step, destination: .nextStep(id)))
      }
    }
    // Use a recorded activity description only when it carries information
    // beyond the title. This fallback never implies the task is complete.
    var seen = Set<String>()
    let names = Dictionary(
      uniqueKeysWithValues: roots.flatMap { [$0] + $0.children }.map { ($0.id, $0.name) })
    for block in day.actual.reversed()
    where block.source == "ai_quick" || block.source == "daydream" {
      guard let id = block.sphereId, let name = names[id], let text = block.title,
        !text.isEmpty, text != name, !block.isAway, block.activityKind == .project,
        !seen.contains(id)
      else { continue }
      seen.insert(id)
      result.append(
        .init(
          line: id, priority: .activity, time: block.end, text: "最近 · " + text,
          destination: .project))
    }
    guard isToday else { return result }
    if model.skydive.enabled {
      for task in model.skydive.tasks {
        guard let line = task.line, !task.title.isEmpty else { continue }
        let state = task.status(at: day.now)
        let priority: ProjectProgress.Priority
        switch state {
        case .active: priority = .running
        case .queued: priority = .next
        case .paused: priority = .recent
        case .success: priority = .recent
        case .unknown, .ended: continue
        }
        let at = Date(timeIntervalSince1970: task.changed)
        guard priority != .recent || at >= day.dayStart else { continue }
        let label = state == .active ? "Skydive 执行中" : state.label
        result.append(
          .init(
            line: line, priority: priority, time: at, text: label + " · " + task.title,
            destination: .delegation))
      }
    }
    for event in model.projects.events {
      guard let line = model.projects.bindings[event.folder] else { continue }
      let phase = event.phase(at: day.now)
      let priority: ProjectProgress.Priority
      switch phase {
      case .decision, .blocked: priority = .decision
      case .running: priority = .running
      case .completed: priority = .recent
      default: continue
      }
      guard event.time >= day.dayStart || priority == .decision else { continue }
      let title = event.title.isEmpty ? event.detail : event.title
      guard !title.isEmpty else { continue }
      result.append(
        .init(
          line: line, priority: priority, time: event.time,
          text: event.client + " · " + phase.label + " · " + title, destination: .project))
    }
    return result
  }

  static func summary(
    _ card: SphereCard, model: AppModel, day: TodaySnapshot,
    candidates: [ProjectProgress], expanded: Bool, isToday: Bool
  ) -> Self? {
    guard
      let item = ProjectProgress.select(
        candidates, card: card.id, expanded: expanded, hierarchy: day.hierarchy)
    else { return nil }
    let child = card.children.first { $0.id == item.line }
    let prefix = child.map { $0.name + " · " } ?? ""
    let owner = child ?? card
    switch item.destination {
    case .nextStep(let id): return .next(id, prefix + item.text)
    case .doneStep(let id):
      if let done = owner.doneSteps.first(where: { $0.id == id }), child == nil {
        return .done(done)
      }
    case .brief where child == nil: return .waiting(item.text)
    default: break
    }
    let title = prefix + (item.destination == .brief ? "等待 · " : "") + item.text
    if !isToday {
      return .custom(AnyView(Text(title).font(Theme.font(.caption)).foregroundStyle(Theme.dim)))
    }
    let view = Button {
      if item.destination == .delegation {
        model.skydive.filter = item.line
        model.skydive.showing = true
      } else {
        model.projects.show(model, sphere: item.line)
      }
    } label: {
      Text(title).font(Theme.font(.caption)).lineLimit(1).truncationMode(.tail)
        .foregroundStyle(item.priority == .decision ? Theme.warning : Theme.dim)
    }.buttonStyle(.plain).widgetHelp(title)
    return .custom(AnyView(view))
  }
}
