import SwiftUI
import MDACore

/// Both the report and the widget act on the live schedule, never a frozen report row.
struct DecisionBar: View {
    let model: AppModel
    let snap: TodaySnapshot
    @State private var expanded = false
    @State private var offer: FollowUpSlot?
    private struct Refresh:Equatable {
        let minute:Int
        let plans:[TimelineBlock]
        let todos:[TodoItem]
        let quiet:Bool
    }
    private var quiet:Bool {
        snap.focus != nil || model.projects.quiet || model.recordingPaused || model.blurWidgetContent
    }
    private var waiting:TodoItem? {
        guard !quiet,let offer,offer.start>snap.now,
          snap.todos.contains(where:{$0.id==offer.step && !$0.isDeferred}) else{return nil}
        return snap.todos.first{$0.id==offer.waitingStep && $0.followUp?.state == .waiting}
    }
    private var blocks: [TimelineBlock] {
        snap.plan.filter { $0.end > snap.now && !$0.stepDone }
    }

    private var suggestion: ConversationSuggestion? {
        guard snap.focus == nil, !model.projects.quiet, !model.aiPaused, !model.recordingPaused, !model.blurWidgetContent else { return nil }
        return model.digests.suggestions.first { snap.now.timeIntervalSince($0.at) <= 172800 }
    }
    private var follow: TodoItem? {
        guard snap.focus == nil else {return nil}
        return snap.todos.filter { $0.followUp?.requiresAttention == true }
          .sorted { ($0.followUp?.updated ?? .distantPast) < ($1.followUp?.updated ?? .distantPast) }.first
    }
    var body: some View {
        HStack(spacing: Space.s2) {
            if let todo=follow,let watch=todo.followUp {
                Text(watch.proposedChange != nil ? "待更改" : watch.state == .ready ? "待处理" : watch.state.label).foregroundStyle(Theme.warning).fixedSize()
                Text(todo.text).widgetContent().lineLimit(1).widgetHelp(watch.evidence ?? watch.condition)
                Spacer(minLength:0)
                FollowUpButton(model:model,todo:todo,label:watch.state == .proposed ? "核对":"处理")
            } else if let todo=waiting,let offer {
                Text("空档可做").foregroundStyle(Theme.dim).fixedSize()
                Text(Fmt.hm(offer.start)+" · "+offer.text).widgetContent().lineLimit(1)
                Spacer(minLength:0)
                FollowUpButton(model:model,todo:todo,label:"查看")
            } else if let b = blocks.first {
                PlanChoice(model: model, block: b, now: snap.now)
            } else if let todo = snap.todos.first(where: { $0.timing == .clarify }), let question = todo.timingDetail {
                Text("待补充").foregroundStyle(Theme.dim).fixedSize()
                Text(todo.text + " · " + question).widgetContent().lineLimit(1).widgetHelp(question)
                Spacer(minLength: 0)
                RetimeButton(todo: todo) { model.retimeTodo(todo.id, when: $0) }
            } else if let suggestion {
                ConversationOffer(model:model, item:suggestion).id(suggestion.id)
            } else if let todo = snap.todos.first(where: { !$0.isDeferred && snap.briefs[$0.sphereId ?? ""]?.waiting.isEmpty != false }) {
                Text(todo.awaitingReplan ? (model.aiPaused ? "AI 已暂停" : "待 AI 排程") : todo.hintByUser ? "暂未排入" : "待办")
                    .foregroundStyle(Theme.dim).fixedSize()
                Text(todo.text).widgetContent().lineLimit(1).widgetHelp(todo.text)
                Spacer(minLength: 0)
                Button("完成") { model.completeStep(todo.id, text: todo.text) }.buttonStyle(MiniButton(color: Theme.ink))
                RetimeButton(todo: todo) { model.retimeTodo(todo.id, when: $0) }
            } else {
                Text("暂无安排").foregroundStyle(Theme.dim)
                Spacer()
            }
            if blocks.count > 1 || ((follow != nil || waiting != nil) && !blocks.isEmpty) {
                Button("全部 \(blocks.count)") { expanded.toggle(); if expanded { model.countUsage(.expandPlan) } }
                    .buttonStyle(MiniButton(color: Theme.dim))
                    .popover(isPresented: $expanded) {
                        SchedulePopover(model: model, blocks: blocks, now: snap.now)
                            .presentationBackground(Theme.glass)
                    }
            }
        }
        .font(Theme.font(.body)).foregroundStyle(Theme.ink)
        .padding(.horizontal, Space.margin).frame(height: WidgetGrid.band)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
        .task(id:Refresh(minute:Int(snap.now.timeIntervalSince1970/60),plans:snap.plan,todos:snap.todos,quiet:quiet)) {
            guard !quiet, let core=model.core, snap.todos.contains(where:{$0.followUp?.state == .waiting}) else {offer=nil;return}
            let snapshot=snap
            let fresh=try? await core.db.writer.read { try FollowUpSlot.opportunity($0,day:snapshot,now:snapshot.now) }
            if !Task.isCancelled {offer=fresh}
        }
    }
}

private struct SchedulePopover: View {
    let model: AppModel
    let blocks: [TimelineBlock]
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("接下来的安排")
                .font(Theme.font(.title, .semibold))
                .padding(.vertical, Space.s3)
            Rectangle().fill(Theme.line).frame(height: 1)
            ViewThatFits(in: .vertical) {
                rows.fixedSize(horizontal: false, vertical: true)
                ScrollView { rows }.frame(height: 320)
            }
            .frame(maxHeight: 320)
        }
        .padding(.horizontal, Space.s4)
        .frame(width: 412)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(Theme.ink)
        .background(Theme.glass)
        .preferredColorScheme(Theme.scheme)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(blocks) { block in
                if block.id != blocks.first?.id { Rectangle().fill(Theme.line).frame(height: 1) }
                PlanChoice(model: model, block: block, now: now, detailed: true)
                    .padding(.vertical, Space.s3)
            }
        }
    }
}

private struct PlanChoice: View {
    let model: AppModel
    let block: TimelineBlock
    let now: Date
    var detailed = false

    private var time: String { "\(Fmt.hm(block.start))–\(Fmt.hm(block.end))" }
    private var status: String { block.suggested ? "建议" : "已确认" }

    var body: some View {
        if detailed {
            VStack(alignment: .leading, spacing: Space.s1) {
                HStack(spacing: Space.s2) {
                    Text(time).font(Theme.num(.body, .medium))
                    Text(status).font(Theme.font(.caption, .medium))
                        .foregroundStyle(Theme.sphere(block.suggested ? "s4" : "s3"))
                    Spacer(minLength: Space.s1)
                    actions.controlSize(.small)
                }
                Text(block.title ?? "安排").widgetContent().font(Theme.font(.body, .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if let reason = block.reason, !reason.isEmpty {
                    Text(reason).widgetContent().font(Theme.font(.body)).foregroundStyle(Theme.ink.opacity(0.76))
                        .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            HStack(spacing: Space.s2) {
                Text(status).foregroundStyle(block.suggested ? Theme.dim : Theme.success)
                Text(time).font(Theme.num(.caption)).fixedSize()
                Text(block.title ?? "安排").widgetContent().lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    .widgetHelp([block.title, block.reason].compactMap { $0 }.joined(separator: "\n"))
                actions
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if block.suggested {
            let accept = Button(block.isFocus && block.start <= now ? "开始专注" : "采纳") {
                model.choosePlan(block, accept: true)
            }
            if detailed { accept.buttonStyle(.borderedProminent).tint(Theme.accent) }
            else { accept.buttonStyle(MiniButton(color: Theme.ink)) }
        }
        if block.source != "user" {
            let reject = Button(block.suggested ? "跳过" : "取消安排") { model.choosePlan(block, accept: false) }
            if detailed { reject.buttonStyle(.bordered) }
            else { reject.buttonStyle(MiniButton(color: Theme.dim)) }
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
                .font(.caption).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).foregroundStyle(Theme.error) }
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
        }.padding().frame(width: 320).themedPopover().onAppear {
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
                }.padding().frame(width: 340).themedPopover()
            }
    }
}


private struct ConversationOffer: View {
    let model: AppModel
    let item: ConversationSuggestion
    @State private var open = false
    @State private var error: String?
    var body: some View {
        Text("建议跟进").foregroundStyle(Theme.dim).fixedSize()
        Text(item.title).widgetContent().lineLimit(1)
        Spacer(minLength: 0)
        Button("查看") { open = true }.buttonStyle(MiniButton(color: Theme.ink))
            .popover(isPresented: $open) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(item.project + " · " + item.client + " · " + item.at.formatted(.dateTime.month().day().hour().minute())).foregroundStyle(.secondary)
                    Text(item.title).font(.headline)
                    Text(item.condition)
                    Text((item.fromUser ? "你说过" : "助手回复") + "「" + item.evidence + "」").foregroundStyle(.secondary)
                    if let error { Text(error).foregroundStyle(Theme.error) }
                    HStack {
                        Button("忽略") { decide(false) }
                        Spacer()
                        Button("加入待办，核对条件") { decide(true) }.buttonStyle(.borderedProminent)
                    }
                }.fixedSize(horizontal:false, vertical:true).frame(width:320).padding()
            }
    }
    private func decide(_ add: Bool) {
        do { try model.digests.decide(item,add:add,model:model); open = false }
        catch { self.error = "建议已变化，请稍后再看。" }
    }
}
