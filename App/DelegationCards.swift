import MDACore
import SwiftUI

struct SkydiveSettings: View {
  let board: SkydiveBoard
  var body: some View {
    Section("Skydive 委托") {
      Toggle("同步本机可见任务", isOn: Binding(get: { board.enabled }, set: board.enable))
      if board.enabled {
        Text(board.status + " · \(board.tasks.count) 项").foregroundStyle(.secondary)
        Toggle("用 AI 归入工作线", isOn: Binding(get: { board.useAI }, set: board.automatic))
        if let issue = board.issue { Text(issue).foregroundStyle(Theme.warning) }
      }
      Text("只读同步今天和未结束的委托。开启 AI 后，任务标题、创建时间与工作线名称会发送到所选模型，按现有规则归档。关闭同步后停止应用协助时间。不会读取录音或对话正文。")
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
  }
}

private func duration(_ seconds: Double) -> String {
  seconds < 60 ? "\(Int(seconds.rounded())) 秒" : Fmt.minutes(seconds)
}

@MainActor private func phaseTint(_ phase: Delegation.Phase) -> Color {
  switch phase {
  case .active, .success: Theme.success
  case .paused, .unknown: Theme.warning
  default: Theme.dim
  }
}

struct DelegationBadge: View {
  let board: SkydiveBoard
  let card: SphereCard
  var body: some View {
    let related = board.tasks.filter { $0.line == card.id && !$0.phase.ended }
    if !related.isEmpty || card.assistedSeconds > 0 {
      Button {
        board.filter = card.id
        board.showing = true
      } label: {
        HStack(spacing: 3) {
          Image(systemName: "paperplane.fill")
          if !related.isEmpty { Text("\(related.count)项") }
          if card.assistedSeconds > 0 { Text("协助 " + duration(card.assistedSeconds)) }
        }.fixedSize().font(Theme.font(.caption))
      }.buttonStyle(.plain).foregroundStyle(
        related.contains { $0.phase == .active } ? Theme.success : Theme.dim
      )
      .widgetHelp("查看 Skydive 委托 · 协助时间已包含在本工作线内")
    }
  }
}

struct SkydiveStrip: View {
  let board: SkydiveBoard
  var body: some View {
    let live = board.tasks.filter { !$0.phase.ended }
    let front = board.primary(for: nil)
    Button {
      board.filter = nil
      board.showing.toggle()
    } label: {
      HStack(spacing: 5) {
        Image(systemName: board.showing ? "chevron.left" : "paperplane.fill")
        Text(board.showing ? "工作线" : "委托 \(live.count)").fixedSize()
        if let front, !board.showing {
          Text(front.displayTitle).widgetContent().lineLimit(1).truncationMode(.middle)
          Spacer(minLength: 0)
          Text(front.status(at: Date()).label).foregroundStyle(phaseTint(front.status(at: Date())))
            .fixedSize()
        } else {
          Spacer(minLength: 0)
          Text(
            board.showing
              ? "Skydive · " + board.status : (board.tasks.isEmpty ? board.status : "查看今天的委托")
          ).foregroundStyle(Theme.dim)
        }
        if !board.showing { Image(systemName: "chevron.right") }
      }.font(Theme.font(.caption, .semibold)).foregroundStyle(Theme.ink)
        .padding(.horizontal, 8).frame(height: 24).background(
          Theme.chip, in: RoundedRectangle(cornerRadius: 7))
    }.buttonStyle(.plain)
  }
}

struct DelegationList: View {
  let board: SkydiveBoard
  let snap: TodaySnapshot
  @State private var history = false
  @State private var expanded = Set<String>()
  private var names: [String: String] {
    Dictionary(
      uniqueKeysWithValues: snap.active.map { ($0.id, $0.name) }
        + snap.shelved.map { ($0.id, $0.name) })
  }
  var body: some View {
    let tasks = board.tasks.filter { board.filter == nil || board.filter == $0.line }
    let open = tasks.filter { !$0.phase.ended && $0.temporary == nil }
    let done = tasks.filter { $0.phase.ended && $0.temporary == nil }
    let groups = Dictionary(grouping: tasks.filter { $0.temporary != nil }, by: { $0.temporary! })
    let titles = groups.keys.sorted {
      (groups[$0]?.first?.created ?? 0) < (groups[$1]?.first?.created ?? 0)
    }
    ScrollView {
      LazyVStack(alignment: .leading, spacing: WidgetGrid.cardGap) {
        if let f = board.filter {
          HStack {
            Text(names[f] ?? "工作线").widgetContent().lineLimit(1)
            Spacer()
            Button("全部委托") { board.filter = nil }.buttonStyle(MiniButton(color: Theme.dim))
          }
        }
        if let issue = board.issue {
          HStack {
            Text(issue).foregroundStyle(Theme.warning)
            Spacer()
            Button("重试") { board.retry() }.buttonStyle(.plain)
          }
        }
        if tasks.isEmpty { Text("暂无可显示的委托").foregroundStyle(Theme.faint).padding(.vertical, 8) }
        ForEach(open) { item in row(item) }
        ForEach(titles, id: \.self) { title in
          if let items = groups[title],
            let primary = items.first(where: { $0.phase == .active }) ?? items.first(where: {
              $0.phase == .queued
            }) ?? items.last
          {
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                Text("临时").foregroundStyle(Theme.warning)
                let ids = Set(items.map(\.id))
                let seconds = snap.runs.filter { $0.candidateID.map(ids.contains) == true }.reduce(
                  0.0
                ) { $0 + $1.end - $1.start }
                if seconds > 0 {
                  Text("候选 " + duration(seconds)).monospacedDigit().foregroundStyle(Theme.dim)
                }
                Text(title).font(Theme.font(.title, .semibold)).lineLimit(1).widgetContent()
                Spacer()
                menu(primary, group: true)
              }
              Button {
                if !expanded.insert(title).inserted { expanded.remove(title) }
              } label: {
                HStack {
                  Text(
                    "\(items.count) 项 · "
                      + (items.contains { $0.phase == .paused } && primary.phase.ended
                        ? "含暂停" : primary.status(at: snap.now).label)
                  ).fixedSize()
                  Text(primary.displayTitle).lineLimit(1).widgetContent()
                  Spacer()
                  Image(systemName: expanded.contains(title) ? "chevron.up" : "chevron.down")
                }
              }.buttonStyle(.plain).foregroundStyle(Theme.dim)
              if expanded.contains(title) { ForEach(items) { item in row(item) } }
            }.padding(9).background(Theme.card, in: RoundedRectangle(cornerRadius: Space.card))
          }
        }
        if !done.isEmpty {
          Button {
            history.toggle()
          } label: {
            HStack {
              Image(systemName: history ? "chevron.down" : "chevron.right")
              Text("已结束 \(done.count)")
              Spacer()
            }
          }.buttonStyle(.plain).foregroundStyle(Theme.dim)
          if history || board.filter != nil { ForEach(done.reversed()) { item in row(item) } }
        }
        if !tasks.isEmpty {
          Text("状态来自 Skydive。候选时长归线后才计入该项目。协助为连续关联事件间的在场估计，已含在工作线时间内。").foregroundStyle(Theme.faint)
            .fixedSize(horizontal: false, vertical: true)
        }
      }.font(Theme.font(.caption)).foregroundStyle(Theme.ink)
    }.scrollBounceBehavior(.basedOnSize).frame(minHeight: WidgetGrid.cardHeight).layoutPriority(3)
  }
  private func row(_ item: Delegation) -> some View {
    let status = item.status(at: snap.now)
    let seconds = snap.runs.filter { $0.candidateID == item.id }.reduce(0.0) {
      $0 + $1.end - $1.start
    }
    let color =
      item.line.flatMap { id in
        snap.active.first { $0.id == id }.map { Theme.sphere($0.colorToken) }
      } ?? Theme.faint
    return VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text(item.displayTitle).font(Theme.font(.body, .semibold)).widgetContent().lineLimit(2)
        Spacer(minLength: 0)
        menu(item, group: false)
      }
      HStack(spacing: 6) {
        Text(status.label).foregroundStyle(phaseTint(status)).fixedSize()
        Text(item.line.flatMap { names[$0] } ?? (item.manual ? "不归线" : "未归线")).widgetContent()
          .lineLimit(1)
        Spacer(minLength: 0)
        if seconds > 0 { Text((item.line == nil ? "候选 " : "协助 ") + duration(seconds)) }
      }
      HStack {
        Text(Fmt.hm(Date(timeIntervalSince1970: item.created)) + " 创建")
        if let t = item.activity { Text(Fmt.hm(Date(timeIntervalSince1970: t)) + " 最近关联活动") }
      }.foregroundStyle(Theme.faint)
    }.font(Theme.font(.caption)).padding(.vertical, 7).padding(.horizontal, 10)
      .background(Theme.card).overlay(alignment: .leading) {
        Rectangle().fill(color).frame(width: 3)
      }
      .clipShape(RoundedRectangle(cornerRadius: Space.card))
  }
  private func menu(_ item: Delegation, group: Bool) -> some View {
    Menu {
      ForEach(snap.active) { c in Button(c.name) { board.assign(item, to: c.id, group: group) } }
      if !snap.shelved.isEmpty {
        Menu("已搁置") {
          ForEach(snap.shelved) { c in Button(c.name) { board.assign(item, to: c.id, group: group) }
          }
        }
      }
      Divider()
      if group || !item.title.isEmpty {
        Button(snap.active.count < SphereStore.maxActive ? "新建工作线" : "新建并搁置") {
          board.assign(item, to: nil, create: true, group: group)
        }
      }
      Button("不归线") { board.assign(item, to: nil, group: group) }
    } label: {
      Text(group ? "整组归入" : "归入")
    }.menuStyle(.button).menuIndicator(.hidden)
      .buttonStyle(MiniButton(color: Theme.dim)).fixedSize()
  }
}
