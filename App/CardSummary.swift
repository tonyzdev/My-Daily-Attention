import MDACore
import SwiftUI

@MainActor @Observable
final class CardDigests {
  private(set) var enabled = UserDefaults.standard.bool(forKey: "card.digest.enabled")
  private(set) var includeContext = UserDefaults.standard.bool(forKey: "card.context.enabled")
  private(set) var context: ProjectContext?
  private(set) var saved = [String: ProjectRecall]()
  @ObservationIgnored private var generation = 0
  private(set) var reviewEnabled = UserDefaults.standard.bool(forKey: "conversation.review.deepseek")
  private(set) var suggestions = [ConversationSuggestion]()
  private(set) var reviewProblem: String?
  @ObservationIgnored private var reviewTask: Task<Void, Never>?
  @ObservationIgnored private var reviewTimes = [Date]()

  func allowReview(_ value: Bool, model: AppModel) {
    reviewEnabled = value
    UserDefaults.standard.set(value, forKey: "conversation.review.deepseek")
    resetContext()
    if !value, let core = model.core {
      do { try core.db.writer.write { try $0.execute(sql:"DELETE FROM conversation_reviews; DELETE FROM conversation_cursors") } }
      catch { reviewProblem = "未能清除本机建议" }
    }
    Task { await model.refresh() }
  }
  func decide(_ item: ConversationSuggestion, add: Bool, model: AppModel) throws {
    guard let core = model.core, suggestions.contains(item), reviewEnabled, contextual,
      !model.recordingPaused, !model.blurWidgetContent else { throw FollowUp.Failure.changed }
    try core.db.writer.write { try item.decide($0, add:add, now:model.now()) }
    reviewTask?.cancel()
    suggestions.removeAll { $0.id == item.id }
    Task { await model.refresh() }
  }
  private func review(_ model: AppModel, day: TodaySnapshot, bindings: [String:String]) {
    guard reviewEnabled, !model.aiPaused, let core = model.core, reviewTask == nil else { return }
    let ticket = generation
    reviewTask = Task {
      defer { if ticket == generation { reviewTask = nil } }
      @MainActor func allowed() -> Bool {
        ticket == generation && reviewEnabled && contextual && !Task.isCancelled &&
          !model.aiPaused && !model.recordingPaused && !model.blurWidgetContent &&
          model.projects.bindings == bindings
      }
      do {
        let batches = try await core.agents.conversationBatches(db:core.db,bindings:bindings,now:day.now,includeUser:true)
        var next = [ConversationSuggestion]()
        var issue: String?
        for batch in batches {
          guard allowed() else { return }
          do {
            reviewTimes.removeAll { day.now.timeIntervalSince($0) >= 3600 }
            let checks = try await core.db.writer.read {try batch.checks($0)}
            for check in checks {
              guard allowed(),reviewTimes.count<12 else{break}
              reviewTimes.append(day.now)
              try await check.run(using:core.runner,now:day.now)
            }
            if let cached = try await core.db.writer.read({ try batch.cached($0) }) {
              next += cached
              continue
            }
            reviewTimes.removeAll { day.now.timeIntervalSince($0) >= 3600 }
            guard allowed(), reviewTimes.count < 12 else { continue }
            reviewTimes.append(day.now)
            next += try await batch.review(using:core.runner,now:day.now)
          } catch { issue = "会话跟进暂不可用，请检查内置 DeepSeek 连接。" }
        }
        guard allowed() else { return }
        suggestions = next.sorted { $0.at > $1.at }
        reviewProblem = issue
      } catch { if allowed() { reviewProblem = "暂时无法读取会话跟进记录" } }
    }
  }
  func forget(_ recall: ProjectRecall, model: AppModel) {
    guard let core = model.core else { return }
    do {
      try core.db.writer.write { try recall.forget($0) }
      resetContext()
      model.projects.reload += 1
      Task { await model.refresh() }
    } catch { model.projects.problem = "未能忘记此条细节，请重试。" }
  }
  func restored(_ request: ProjectDigest.Request) -> ProjectDigest.Output? {
    guard let entry = saved[request.recallKey], !entry.forgotten else { return nil }
    return entry.restore(request)
  }
  func display(_ request: ProjectDigest.Request) -> ProjectDigest.Output? {
    if saved[request.recallKey]?.forgotten == true { return nil }
    return cache[request.revision] ?? restored(request)
      ?? request.pending(details[request.detailKey])
  }
  @ObservationIgnored private var refreshed = Date.distantPast
  @ObservationIgnored private var folders = [String: String]()
  @ObservationIgnored private var notes = [ProjectProgress]()
  @ObservationIgnored private var goals = [String: ProjectBrief]()
  @ObservationIgnored private var load: Task<Void, Never>?
  var contextual: Bool { enabled && includeContext }
  func resetContext() {
    generation += 1
    reviewTask?.cancel()
    reviewTask = nil
    suggestions = []
    reviewProblem = nil
    saved.removeAll()
    load?.cancel()
    load = nil
    context = nil
    cache.removeAll()
    details.removeAll()
    refreshed = .distantPast
  }
  func allowContext(_ value: Bool, model: AppModel) {
    includeContext = value
    UserDefaults.standard.set(value, forKey: "card.context.enabled")
    resetContext()
    model.skydive.restart()
    Task { await model.refresh() }
  }
  func updateContext(_ model: AppModel, day: TodaySnapshot, bindings: [String: String]) {
    if model.aiPaused { reviewTask?.cancel(); if !suggestions.isEmpty { suggestions = [] } }
    guard contextual, !model.isDemo, !model.recordingPaused,
      !model.blurWidgetContent, let core = model.core
    else {
      if context != nil || load != nil { resetContext() }
      return
    }
    if bindings != folders || notes != day.projectMemory || goals != day.briefs
      || refreshed < day.dayStart
    {
      resetContext()
      folders = bindings
      notes = day.projectMemory
      goals = day.briefs
    }
    guard load == nil, day.now.timeIntervalSince(refreshed) >= 120 else { return }
    refreshed = day.now
    load = Task {
      let events = await core.agents.contextEvents(bindings: bindings, now: day.now)
      let memory = try? await core.db.writer.read {
        try ProjectContext.Memory.read($0, at: day.now)
      }
      let prior = try? await core.db.writer.read { db -> [TimelineBlock] in
        guard let period = try WakingPeriods.period(db, offset: -1, from: day.now),
          period.upper <= day.dayStart
        else { return [] }
        return try TodayReader.snapshot(
          db, now: period.upper.addingTimeInterval(-1), period: period
        ).actual
      }
      guard !Task.isCancelled else { return }
      let history = try? await core.db.writer.read { try ProjectRecall.read($0) }
      guard !Task.isCancelled else { return }
      load = nil
      guard contextual, !model.recordingPaused, !model.blurWidgetContent,
        bindings == model.projects.bindings
      else { return }
      guard let history else {
        problem = "无法读取本机记忆，暂时保留原记录。"
        return
      }
      saved = Dictionary(uniqueKeysWithValues: history.map { ($0.id, $0) })
      context = ProjectContext(
        day: day, events: events, bindings: bindings, previous: prior ?? [], memory: memory)
      review(model,day:day,bindings:bindings)
      if model.skydive.useAI { model.skydive.retry() }
    }
  }
  private(set) var problem: String?
  private(set) var details = [String: ProjectDigest.Detail]()
  private(set) var cache = [String: ProjectDigest.Output]()
  @ObservationIgnored private var attempts = [String: Date]()
  func enable(_ value: Bool) {
    enabled = value
    UserDefaults.standard.set(value, forKey: "card.digest.enabled")
    if !value {
      resetContext()
      problem = nil
    }
  }
  func refine(_ request: ProjectDigest.Request, model: AppModel) async {
    let key = request.revision
    let ticket = generation
    guard request.needsModel, enabled, !model.isDemo, !model.aiPaused, cache[key] == nil,
      saved[request.recallKey]?.forgotten != true, restored(request) == nil, let core = model.core
    else { return }
    do {
      try await Task.sleep(for: .seconds(3))
      guard ticket == generation, enabled, !model.aiPaused, !model.recordingPaused,
        !model.blurWidgetContent, !Task.isCancelled
      else { return }
      let now = Date()
      attempts = attempts.filter { now.timeIntervalSince($0.value) < 3600 }
      guard attempts[key] == nil, attempts.count < 12 else { return }
      attempts[key] = now
      let output = try await request.refine(
        using: core.runner, retaining: details[request.detailKey])
      try Task.checkCancellation()
      guard ticket == generation, enabled, !model.aiPaused, !model.recordingPaused,
        !model.blurWidgetContent
      else { return }
      problem = nil
      if let record = ProjectRecall(request, output: output) {
        do {
          let written = try await core.db.writer.write { db in
            try Task.checkCancellation()
            return try record.save(db)
          }
          guard !Task.isCancelled, ticket == generation else { return }
          if written {
            saved[record.id] = record
            if record.focus != nil { model.projects.reload += 1 }
          } else {
            return
          }
        } catch {
          guard !Task.isCancelled, ticket == generation else { return }
          problem = "本次现状未能保存到本机，重启后可能需要重新提取。"
        }
      }
      if cache.count >= 96 { cache.removeAll() }
      if details.count >= 96 { details.removeAll() }
      details[request.detailKey] = output.detail
      cache[key] = output
    } catch {
      if !Task.isCancelled { problem = "现状提炼暂不可用，已显示原始依据。" }
    }
  }
}

@MainActor
extension ProjectCardProgress {
  static func candidates(model: AppModel, day: TodaySnapshot, isToday: Bool) -> [ProjectProgress] {
    var result = [ProjectProgress]()
    let roots = isToday ? day.active : day.active + day.dayLines
    let cards = roots.flatMap { [$0] + $0.children }
    for card in cards {
      if let done = card.doneSteps.max(by: { $0.at < $1.at }) {
        result.append(
          .init(
            line: card.id, id: "step:" + done.id, source: "待办", phase: .completed, actor: .unknown,
            time: done.at, detail: done.text, destination: .doneStep(done.id)))
      }
      guard isToday else { continue }
      if let brief = day.briefs[card.id], !brief.waiting.isEmpty {
        result.append(
          .init(
            line: card.id, id: "brief:" + card.id, source: "项目等待项", phase: .waiting,
            actor: .unknown, time: .distantPast, detail: brief.waiting, destination: .brief))
      }
      if let step = card.nextStep, let id = card.nextStepID {
        result.append(
          .init(
            line: card.id, id: "step:" + id, source: "待办", phase: .next, actor: .unknown,
            time: .distantPast, detail: step, destination: .nextStep(id)))
      }
    }
    let names = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0.name) })
    result += ProjectProgress.cardRecords(day: day, names: names, isToday: isToday)
    guard isToday else { return result }
    for todo in day.todos {
      guard let f=todo.followUp,let line=todo.sphereId,f.state != .released else {continue}
      let text=f.summary
      result.append(.init(line:line,id:"watch:"+f.step,source:"跟进",phase:f.requiresAttention ? .decision:.waiting,actor:.unknown,next:f.requiresAttention ? .user:.unknown,time:f.updated,detail:text,destination:.followUp(f.step)))
    }
    if model.skydive.enabled {
      result += model.skydive.tasks.compactMap {
        ProjectProgress.delegation($0, now: day.now, dayStart: day.dayStart)
      }
    }
    for event in model.projects.events {
      guard let line = model.projects.bindings[event.folder],
        let fact = ProjectProgress.agent(event, line: line, now: day.now, dayStart: day.dayStart)
      else { continue }
      result.append(fact)
    }
    return result
  }

  static func summary(
    _ card: SphereCard, model: AppModel, day: TodaySnapshot, candidates: [ProjectProgress],
    expanded: Bool, isToday: Bool
  ) -> Self? {
    guard
      let item = ProjectProgress.select(
        candidates, card: card.id, expanded: expanded, hierarchy: day.hierarchy, now: day.now)
    else { return nil }
    let child = card.children.first { $0.id == item.line }
    let prefix = child.map { $0.name + " · " } ?? ""
    switch item.destination {
    case .followUp(let id):
      if let todo=day.todos.first(where:{$0.id==id}),let f=todo.followUp {
        let text=prefix+f.summary
        return .custom(AnyView(FollowUpButton(model:model,todo:todo,label:text,inline:true)))
      }
      return nil
    case .dailyActivity(let summary):
      return .custom(AnyView(ChoreActivityLine(summary: summary, prefix: prefix)))
    case .nextStep(let id): return .next(id, prefix + item.detail)
    case .brief where child == nil: return .waiting(item.detail)
    case .doneStep(let id) where child == nil:
      if let step = card.doneSteps.first(where: { $0.id == id }) { return .done(step) }
    default: break
    }
    if !isToday {
      return .custom(
        AnyView(
          Text(item.rendered(subject: nil, child: child?.name)).font(Theme.font(.caption))
            .foregroundStyle(Theme.dim)))
    }
    let facts = candidates.filter {
      if case .dailyActivity = $0.destination { return false }
      if case .followUp = $0.destination { return false }
      return $0.line == item.line && ($0.expires ?? .distantFuture) > day.now
    }
    return .custom(
      AnyView(
        StatusLine(
          model: model, selected: item, child: child?.name, name: child?.name ?? card.name,
          facts: facts, links: day.matterLinks[item.line] ?? [:]
        ).id(item.id)))
  }
}

private struct ChoreActivityLine: View {
  let summary: Chores.Breakdown
  let prefix: String
  @Environment(\.blurWidgetContent) private var masked
  @State private var showing = false
  var body: some View {
    let text = prefix + summary.summary
    Button {
      showing = true
    } label: {
      Text(text).font(Theme.font(.caption)).lineLimit(1).minimumScaleFactor(0.9).foregroundStyle(
        Theme.dim)
    }
    .buttonStyle(.plain).widgetHelp(text).disabled(masked).accessibilityHidden(masked)
    .onChange(of: masked) { _, value in if value { showing = false } }
    .popover(isPresented: $showing) {
      if !masked {
        VStack(alignment: .leading, spacing: 10) {
          Text("杂务时间分布").font(.headline)
          ForEach(summary.categories, id: \.title) { row($0) }
          if !summary.activities.isEmpty {
            Divider()
            Text("其中，工具维护与杂务包括").font(.caption).foregroundStyle(.secondary)
            ScrollView {
              VStack(spacing: 8) { ForEach(summary.activities, id: \.title) { row($0) } }
            }.frame(height: min(190, CGFloat(summary.activities.count) * 28))
          }
          if summary.hasPrivateActivity {
            Text("隐私应用只统计时长，不显示聊天内容。").font(.caption).foregroundStyle(.secondary)
          }
        }.padding(14).frame(width: 320).themedPopover()
      }
    }
  }
  func row(_ entry: Chores.Breakdown.Entry) -> some View {
    HStack {
      Text(entry.title).lineLimit(1).help(entry.title)
      Spacer()
      Text(Chores.Breakdown.duration(entry.seconds)).monospacedDigit().fixedSize()
    }
  }
}

private struct StatusLine: View {
  let model: AppModel
  let selected: ProjectProgress
  let child: String?
  let name: String
  let facts: [ProjectProgress]
  let links: [String: String]
  @Environment(\.blurWidgetContent) private var masked
  @State private var show = false
  @State private var issue: String?
  private func permitted(_ fact: ProjectProgress) -> Bool {
    if fact.id.hasPrefix("agent:") { return false }
    if fact.priority == .recovery && !(model.digests.contextual && fact.phase == .observed) {
      return false
    }
    if fact.destination == .delegation { return model.skydive.useAI }
    return true
  }
  private var request: ProjectDigest.Request? {
    guard model.digests.enabled, !model.isDemo, !model.recordingPaused, !masked,
      permitted(selected), ProjectContext.safe(name), ProjectContext.safe(selected.detail)
    else { return nil }
    let others = facts.filter { permitted($0) && ProjectContext.safe($0.detail) }
    let contextual =
      model.digests.contextual
      && (selected.phase == .observed || selected.destination == .delegation)
    if contextual && model.digests.context == nil { return nil }
    guard contextual || selected.detail.count > 16 || others.count > 1 else { return nil }
    return ProjectDigest.Request(
      project: name, selected: selected, others: others,
      context: contextual ? model.digests.context : nil)
  }
  var body: some View {
    let batch = request
    let output = batch.flatMap { model.digests.display($0) }
    let related = facts.filter { fact in
      fact.id != selected.id && links[selected.id] != nil && links[fact.id] == links[selected.id]
    }
    let previous = related.filter { $0.phase == .completed }.max { $0.time < $1.time }
    let title =
      batch?.title(output, child: child, preceding: previous)
      ?? selected.rendered(subject: nil, child: child, preceding: previous)
    let nearby = batch?.nearbyReply(for: output)
    let fullText =
      output?.detail?.explanation.map { title + "\n" + $0 }
      ?? nearby.map { title + "\n同一工作区的近期原话（待核实）\n" + ($0.explanation ?? $0.lead) }
      ?? title
    Button {
      show = true
    } label: {
      Text(title).font(Theme.font(.caption)).lineLimit(1).minimumScaleFactor(0.92).truncationMode(
        .tail
      )
      .foregroundStyle(selected.needsUser ? Theme.warning : Theme.dim)
    }.buttonStyle(.plain).widgetHelp(fullText).disabled(masked)
      .accessibilityHidden(masked)
      .task(id: model.aiPaused ? nil : batch?.revision) {
        if let batch { await model.digests.refine(batch, model: model) }
      }
      .onChange(of: masked) { _, value in if value { show = false } }
      .popover(isPresented: $show) {
        if !masked {
          VStack(alignment: .leading, spacing: 10) {
            Text(name).font(.headline)
            if selected.id.hasPrefix("agent:") {
              Text(title).fixedSize(horizontal: false, vertical: true)
              if let session = model.projects.events.first(where: {
                "agent:" + $0.id == selected.id
              }), !session.title.isEmpty {
                Text("会话 · " + session.title).font(.caption).foregroundStyle(.secondary)
              }
            } else {
              Text(selected.text).fixedSize(horizontal: false, vertical: true)
            }
            Text(
              selected.source
                + (selected.time == .distantPast ? "" : " · " + BeijingTime.iso(selected.time))
            ).font(.caption).foregroundStyle(.secondary)
            if selected.phase == .reported {
              Text("完成状态由执行方提供，尚未独立验收。").font(.caption).foregroundStyle(.secondary)
            }
            if let nearby {
              Text("同一工作区的近期原话（待核实）").font(.caption).foregroundStyle(.secondary)
              Text(nearby.lead).fixedSize(horizontal: false, vertical: true)
              if let extra = nearby.explanation {
                Text(extra).fixedSize(horizontal: false, vertical: true)
              }
            }
            if let explanation = output?.detail?.explanation {
              Text("当时关注的问题").font(.caption).foregroundStyle(.secondary)
              Text(explanation).fixedSize(horizontal: false, vertical: true)
            }
            if nearby == nil, let output, output.detail != nil, !output.evidence.isEmpty {
              Text("参考片段 · " + output.evidence).font(.caption).foregroundStyle(.secondary)
            }
            if let issue { Text(issue).foregroundStyle(Theme.warning) }
            if facts.count > 1 {
              Divider()
              Text(related.isEmpty ? "同一项目的其他记录" : "同一事项另有 " + String(related.count) + " 条记录").font(
                .caption
              ).foregroundStyle(.secondary)
              ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                  ForEach(related + facts.filter { $0.id != selected.id && !related.contains($0) })
                  { fact in
                    let joined = links[selected.id] != nil && links[selected.id] == links[fact.id]
                    let suggested =
                      output?.related.contains(where: { batch?.evidence[$0].id == fact.id }) == true
                    HStack {
                      Text(fact.text).lineLimit(2).help(fact.text)
                      Spacer()
                      Button(joined ? "拆开" : suggested ? "建议归为一件" : "同一事项") {
                        link(fact, joined: joined)
                      }.fixedSize()
                    }
                  }
                }
              }.frame(height: min(155, CGFloat(facts.count - 1) * 46))
            }
            HStack {
              Button(selected.destination == .delegation ? "查看委托" : "项目记忆与 Agent") {
                show = false
                if selected.destination == .delegation {
                  model.skydive.filter = selected.line
                  model.skydive.focusedTask = selected.id
                  model.skydive.showing = true
                } else {
                  model.projects.show(model, sphere: selected.line)
                }
              }
              Spacer()
              Button("关闭") { show = false }
            }
          }.padding(14).frame(width: 340).themedPopover()
        }
      }
  }
  private func link(_ other: ProjectProgress, joined: Bool) {
    guard let core = model.core else { return }
    do {
      try core.db.writer.write { db in
        if joined {
          try ProjectMatter.separate(db, other)
        } else {
          try ProjectMatter.join(db, selected, other)
        }
      }
      Task { await model.refresh() }
    } catch { issue = "未保存关联，请重试" }
  }
}
