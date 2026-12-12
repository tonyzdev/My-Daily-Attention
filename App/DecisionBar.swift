import SwiftUI
import MDACore

/// Both the report and the widget act on the live schedule, never a frozen report row.
struct DecisionBar: View {
    let model: AppModel
    let snap: TodaySnapshot
    @State private var expanded = false
    private var blocks: [TimelineBlock] {
        snap.plan.filter { $0.end > snap.now && !$0.stepDone }
    }

    var body: some View {
        HStack(spacing: Space.s2) {
            if let b = blocks.first {
                PlanChoice(model: model, block: b, now: snap.now)
            } else if let todo = snap.todos.first(where: { snap.briefs[$0.sphereId ?? ""]?.waiting.isEmpty != false }) {
                Text("待办").foregroundStyle(Theme.dim)
                Text(todo.text).lineLimit(1).help(todo.text)
                Spacer(minLength: 0)
                Button("完成") { model.completeStep(todo.id, text: todo.text) }.buttonStyle(MiniButton(color: Theme.ink))
                RetimeButton { model.retimeTodo(todo.id, when: $0) }
            } else {
                Text("暂无安排").foregroundStyle(Theme.dim)
                Spacer()
            }
            if blocks.count > 1 {
                Button("全部 \(blocks.count)") { expanded.toggle() }
                    .buttonStyle(MiniButton(color: Theme.dim))
                    .popover(isPresented: $expanded) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: Space.s3) {
                                Text("接下来的安排").font(Theme.font(.title, .semibold))
                                ForEach(blocks) { b in
                                    Divider()
                                    PlanChoice(model: model, block: b, now: snap.now)
                                    if let reason = b.reason, !reason.isEmpty {
                                        Text(reason).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }.padding()
                        }.frame(width: 458, height: 292).environment(\.colorScheme, .dark)
                    }
            }
        }
        .font(Theme.font(.body)).foregroundStyle(Theme.ink)
        .padding(.horizontal, Space.margin).frame(height: WidgetGrid.band)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

private struct PlanChoice: View {
    let model: AppModel
    let block: TimelineBlock
    let now: Date

    var body: some View {
        HStack(spacing: Space.s2) {
            Text(block.suggested ? "建议" : "已确认")
                .foregroundStyle(block.suggested ? Theme.dim : Theme.sphere("s3"))
            Text("\(Fmt.hm(block.start))–\(Fmt.hm(block.end))").font(Theme.num(.caption)).fixedSize()
            Text(block.title ?? "安排").lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                .help([block.title, block.reason].compactMap { $0 }.joined(separator: "\n"))
            if block.suggested {
                Button(block.isFocus && block.start <= now ? "开始专注" : "采纳") { model.choosePlan(block, accept: true) }
                    .buttonStyle(MiniButton(color: Theme.ink))
            }
            if block.source != "user" {
                Button(block.suggested ? "跳过" : "取消安排") { model.choosePlan(block, accept: false) }
                    .buttonStyle(MiniButton(color: Theme.dim))
            }
        }
    }
}

struct BriefEditor: View {
    let model: AppModel
    let card: SphereCard
    @Environment(\.dismiss) private var dismiss
    @State private var goal = ""
    @State private var waiting = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s3) {
            Text(card.name).font(.headline)
            TextField("当前目标", text: $goal, axis: .vertical).lineLimit(1...4)
            TextField("在等谁或什么结果？", text: $waiting, axis: .vertical).lineLimit(1...4)
            Text("填写等待项后暂停这条线的自动排程，保留已确认安排。清空等待项即可恢复。目标和等待项会提供给排程模型。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") {
                    guard let core = model.core else { return }
                    let brief = ProjectBrief(goal: goal, waiting: waiting)
                    let time = model.now()
                    do {
                        try core.db.writer.write { try brief.save($0, sphere: card.id, now: time) }
                        Task { await model.refresh() }
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding().frame(width: 320).onAppear {
            let brief = model.snapshot?.briefs[card.id]
            goal = brief?.goal ?? ""
            waiting = brief?.waiting ?? ""
        }
    }
}

struct RelatedNotesButton: View {
    let model: AppModel
    let card: SphereCard
    let items: [InboxRow]
    @State private var open = false
    var body: some View {
        Button("相关收藏 · \(items.count)") { open.toggle() }
            .buttonStyle(MiniButton(color: Theme.dim))
            .popover(isPresented: $open) {
                VStack(alignment: .leading, spacing: Space.s3) {
                    Text("收集箱里可能相关的内容").font(.headline)
                    ForEach(items) { item in
                        Divider()
                        Text(item.title).font(.body.bold())
                        if let text = item.text {
                            Text(text).lineLimit(4).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Button("复制原文") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(text, forType: .string)
                            }
                        }
                        Button("归入当前工作线") { model.fileEntry(item.id, to: card.id); open = false }
                    }
                }.padding().frame(width: 340)
            }
    }
}
