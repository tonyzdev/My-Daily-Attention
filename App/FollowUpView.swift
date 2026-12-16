import AppKit
import MDACore
import SwiftUI

struct FollowUpButton: View {
  let model: AppModel
  let todo: TodoItem
  var label: String? = nil
  var inline = false
  @State private var showing = false
  @Environment(\.blurWidgetContent) private var masked
  var body: some View {
    let text = label ?? todo.followUp?.state.label ?? "跟进"
    let color = todo.followUp?.requiresAttention == true ? Theme.warning : Theme.dim
    Group {
      if inline {
        Button {
          showing = true
        } label: {
          Text(text).font(Theme.font(.caption)).lineLimit(1).foregroundStyle(color)
        }
        .buttonStyle(.plain).widgetHelp(text)
      } else {
        Button(text) { showing = true }.buttonStyle(MiniButton(color: color))
      }
    }
    .disabled(masked)
    .onChange(of: masked) { _, value in if value { showing = false } }
    .popover(isPresented: $showing) {
      if !masked {
        FollowUpPanel(model: model, todo: todo).id(todo.id)
      }
    }
  }
}

private struct FollowUpPanel: View {
  let model: AppModel
  let todo: TodoItem
  @Environment(\.dismiss) private var dismiss
  @State private var source: FollowUp.Source
  @State private var target: String
  @State private var condition: String
  @State private var review: Date
  @State private var needsReview: Bool
  @State private var notify: Bool
  @State private var editing: Bool
  @State private var error: String?
  @State private var slot: FollowUpSlot?
  @State private var copied = false
  @State private var context: String?

  init(model: AppModel, todo: TodoItem) {
    self.model = model
    self.todo = todo
    let watch = todo.followUp
    _editing = State(initialValue: watch == nil || watch?.state == .proposed)
    _source = State(initialValue: watch?.source ?? .manual)
    _target = State(initialValue: watch?.target ?? "")
    _condition = State(initialValue: watch?.condition ?? todo.timingDetail ?? todo.whenHint ?? "")
    _review = State(
      initialValue: watch?.review ?? todo.reviewAt ?? model.now().addingTimeInterval(86400))
    _needsReview = State(
      initialValue: watch?.review != nil || todo.reviewAt != nil || watch == nil
        || watch?.state == .proposed)
    _notify = State(initialValue: watch?.notify ?? true)
  }
  private var choices: [(String, String)] {
    guard let snapshot = model.snapshot else { return [] }
    switch source {
    case .step:
      return snapshot.todos.filter { $0.id != todo.id }.map {
        ($0.id, ($0.sphereName ?? "未归线") + " · " + $0.text)
      }
    case .project:
      return snapshot.hierarchy.choices.filter { $0.id != todo.sphereId }.map { ($0.id, $0.path) }
    case .delegation:
      return model.skydive.tasks.filter { !$0.phase.ended || $0.id == target }.map {
        ($0.id, "#\($0.number) " + $0.displayTitle)
      }
    default: return []
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(todo.text).font(.headline).lineLimit(3)
      Text(todo.sphereName ?? "未归线").font(.caption).foregroundStyle(.secondary)
      if let raw = todo.originalRequest, raw != condition {
        Text("原话 · " + raw).lineLimit(3).font(.caption).foregroundStyle(.secondary)
      }
      if let start = todo.scheduledStart {
        Text((todo.suggested ? "当前建议 " : "保留已确认安排 ") + BeijingTime.iso(start)).font(.caption)
      }
      Divider()
      if editing { editor } else if let watch = todo.followUp { status(watch) }
      if let error { Text(error).font(.caption).foregroundStyle(Theme.error) }
    }.padding(15).frame(width: 356).fixedSize(horizontal: false, vertical: true).themedPopover()
      .task(id: todo.followUp?.version) {
        slot = nil
        guard let core = model.core, let watch = todo.followUp, watch.state != .released,
          watch.state != .proposed
        else { return }
        let id = todo.id
        let now = model.now()
        let allowed=model.digests.reviewEnabled && model.digests.contextual && !model.recordingPaused
        context=try? await core.db.writer.read{try watch.context($0,now:now,allowSession:allowed)}
        let candidate = try? await core.db.writer.read {
          try FollowUpSlot.preview($0, for: id, now: now)
        }
        if !Task.isCancelled { slot = candidate }
      }
  }
  @ViewBuilder private var editor: some View {
    TextField("要等什么条件？", text: $condition, axis: .vertical).lineLimit(1...3).textFieldStyle(
      .roundedBorder)
    Picker("依据", selection: $source) {
      ForEach(FollowUp.Source.allCases, id: \.self) { kind in
        if kind != .delegation || model.skydive.enabled { Text(kind.label).tag(kind) }
      }
    }.onChange(of: source) { _, _ in target = "" }
    if source == .experiment {
      TextField("批次名称", text: $target).textFieldStyle(.roundedBorder)
    } else if source != .manual {
      Picker("等待对象", selection: $target) {
        Text("请选择").tag("")
        ForEach(choices, id: \.0) { pair in Text(pair.1).tag(pair.0) }
      }
    }
    Toggle("到时复核", isOn: $needsReview)
    if needsReview {
      DatePicker("复核时间", selection: $review, displayedComponents: [.date, .hourAndMinute])
    }
    Toggle("发送系统提醒", isOn: $notify)
    HStack {
      Button("返回") {
        if todo.followUp?.state == .proposed || todo.followUp == nil {
          dismiss()
        } else {
          editing = false
        }
      }
      if let f = todo.followUp, f.state == .proposed { Button("不跟进") { act(f, .cancel) } }
      Spacer()
      Button(todo.followUp == nil || todo.followUp?.state == .proposed ? "确认跟进" : "替换原条件") {
        bind()
      }
      .buttonStyle(.borderedProminent)
      .disabled(
        condition.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          || (source != .manual && target.isEmpty))
    }
  }
  @ViewBuilder private func status(_ f: FollowUp) -> some View {
    Text(f.summary).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
    if let context {
      Text(context).font(.caption).foregroundStyle(.secondary).lineLimit(4)
    }
    if let target = f.target {
      Text(
        f.source.label + " · "
          + (f.source == .experiment ? target : choices.first { $0.0 == target }?.1 ?? "原记录已结束或不可用")
      ).font(.caption)
    }
    if let change = f.proposedChange {
      Text("待核对的更改 · " + change).foregroundStyle(Theme.warning)
      Button("核对新条件") {
        condition = change
        editing = true
      }
    }
    if f.summary != f.condition {
      Text("原条件 · " + f.condition).font(.caption).foregroundStyle(.secondary)
    }
    if let review = f.review { Text("下次复核 " + BeijingTime.iso(review)).font(.caption) }
    if f.deferrals > 1 { Text("已推迟 \(f.deferrals) 次，可更改条件或暂停跟进。").font(.caption) }
    if f.source == .experiment && f.state != .released && f.state != .ready && f.state != .failed {
      Button(copied ? "说明已复制" : "复制本轮回执说明") { copyReceipt(f) }
    }
    if f.state != .released, let slot {
      Divider()
      Text(slot.step == todo.id ? "建议安排" : "空档可做").font(.caption).foregroundStyle(.secondary)
      Text(slot.text + " · " + Fmt.hm(slot.start) + "–" + Fmt.hm(slot.end)).lineLimit(2)
      Text(slot.reason + "，不移动已有安排。").font(.caption).foregroundStyle(.secondary)
      HStack {
        Button("采纳安排") { accept(slot) }.buttonStyle(.borderedProminent)
        Button("保留原计划") { slotDismissed() }
      }.controlSize(.small)
    }
    Divider()
    HStack {
      if f.state == .ready {
        Button("已复查") {
          model.completeStep(todo.id, text: todo.text)
          dismiss()
        }
      } else if f.source == .manual && f.state != .released || f.state == .finished {
        Button(f.state == .finished ? "验收通过" : "条件已满足") { act(f, .confirm) }.buttonStyle(
          .borderedProminent)
      }
      if f.state != .released {
        Button("一小时后") { act(f, .snooze(model.now().addingTimeInterval(3600))) }
      }
      Spacer()
      Menu("更多") {
        if f.state == .ready { Button("交给自动排程") { act(f, .release) } }
        if f.requiresAttention { Button("知道了，收起提示") { act(f, .acknowledge) } }
        Button("更改条件或重新绑定") { editing = true }
        Button("取消跟进，保留待办") { act(f, .cancel) }
      }.fixedSize()
      Button("关闭") { dismiss() }
    }.controlSize(.small)
  }
  private func slotDismissed() {
    guard let f = todo.followUp, let slot, let core = model.core else { return }
    do {
      try core.db.writer.write { try f.skipSlot($0, proposal: slot, now: model.now()) }
      self.slot = nil
      model.countUsage(.skip)
      Task { await model.refresh() }
    } catch { self.error = error.localizedDescription }
  }
  private func finish() {
    Task { await model.refresh() }
    dismiss()
  }
  private func bind() {
    guard let core = model.core else { return }
    let time = model.now()
    do {
      let link = try core.db.writer.write { db in
        try FollowUp.bind(
          db, step: todo.id, expected: todo.followUp?.version, source: source,
          target: source == .manual ? nil : target, condition: condition,
          review: needsReview ? review : nil, notify: notify, now: time)
      }
      if link.source == .experiment {
        editing = false
        Task { await model.refresh() }
      } else {
        finish()
      }
    } catch { self.error = error.localizedDescription }
  }
  private func act(_ f: FollowUp, _ action: FollowUp.Action) {
    guard let core = model.core else { return }
    let time = model.now()
    do {
      let changed = try core.db.writer.write { try f.act($0, action, now: time) }
      if case .release = action, let changed {
        model.offerUndo("已允许排程", at: .card(index: 0, color: "s1")) { [weak model] in
          do { try core.db.writer.write { try changed.undoRelease($0, now: Date()) } } catch {
            model?.inboxError = error.localizedDescription
          }
          Task { await model?.refresh() }
        }
      }
      finish()
    } catch { self.error = error.localizedDescription }
  }
  private func accept(_ proposal: FollowUpSlot) {
    guard let core = model.core else { return }
    let time = model.now()
    do {
      let result = try core.db.writer.write { try proposal.accept($0, now: time) }
      model.offerUndo("已安排「" + proposal.text + "」", at: .card(index: 0, color: "s1")) {
        [weak model] in
        do { try core.db.writer.write { try result.undo($0, now: Date()) } } catch {
          model?.inboxError = error.localizedDescription
        }
        Task { await model?.refresh() }
      }
      model.countUsage(.accept)
      finish()
    } catch { self.error = error.localizedDescription }
  }
  private func copyReceipt(_ f: FollowUp) {
    do {
      let sample = try f.receiptTemplate()
      let board = NSPasteboard.general
      board.clearContents()
      board.setString(
        "仅在本轮实际产出可复查结果后，把以下 JSON 原子写入 " + f.receiptURL.path
          + "。只结束未确认结果用 finished，失败用 failed，断线用 offline；新事件递增 sequence。\n" + sample,
        forType: .string)
      copied = true
    } catch { self.error = error.localizedDescription }
  }
}

struct NewFollowUp: View {
  let model: AppModel
  let card: SphereCard
  var note: ProjectMemory.Note?
  @Environment(\.dismiss) private var dismiss
  @Environment(\.blurWidgetContent) private var masked
  @State private var title = ""
  @State private var condition = ""
  @State private var error: String?
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("跟进 · " + card.name).font(.headline)
      TextField("接下来要做什么？", text: $title)
      TextField("等什么条件？", text: $condition, axis: .vertical).lineLimit(1...4)
      if let error { Text(error).foregroundStyle(Theme.error) }
      HStack {
        Button("取消") { dismiss() }
        Spacer()
        Button("存为待确认") {
          guard let core = model.core else { return }
          do {
            try core.db.writer.write { db in
              _ = try FollowUp.create(
                db, line: card.id, title: title, condition: condition, noteID: note?.id,
                now: model.now())
            }
            Task { await model.refresh() }
            dismiss()
          } catch { self.error = error.localizedDescription }
        }.disabled(masked || title.isEmpty || condition.isEmpty)
      }
    }.textFieldStyle(.roundedBorder).padding(14).frame(width: 328).themedPopover()
      .onAppear { condition = note?.text ?? "" }
      .onChange(of: masked) { _, value in if value { dismiss() } }
  }
}
