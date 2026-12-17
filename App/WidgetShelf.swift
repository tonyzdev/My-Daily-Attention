import AppKit
import MDACore
import SwiftUI

/// One segment of the shelf bar: "搁置 1 ›". Count in a badge, a chevron that turns down when open.
struct FoldLabel: View {
    let title: String
    let count: Int
    let isOpen: Bool
    var dot: Color? = nil
    var body: some View {
        HStack(spacing: 2) {
            if let dot { Circle().fill(dot).frame(width: 4, height: 4) }
            Text(title).fixedSize()
            Text(count > 99 ? "99+" : "\(count)").font(Theme.num(.caption, .medium))
                .monospacedDigit().fixedSize()
        }
        .padding(.horizontal, 2)
        .minimumScaleFactor(0.85)
        .font(Theme.font(.caption))
        .foregroundStyle(isOpen ? Theme.ink : (count > 0 ? Theme.dim : Theme.faint))
        .frame(maxWidth: .infinity).frame(height: 24)
        .background(Capsule().fill(isOpen ? Theme.selection : Theme.card))
        .modifier(HoverHighlight())
        .contentShape(Capsule())
    }
}

/// How a paste's intents read in one word ("待办·提醒").
enum IntentText {
    static func label(_ raw: [String]) -> String? {
        if raw == ["question"] { return "历史记录" }
        let xs = raw.compactMap(QuickTidy.Intent.init(rawValue:))
        guard !xs.isEmpty else { return nil }
        // "在做" alongside something else says nothing extra.
        let shown = xs.count > 1 ? xs.filter { $0 != .log } : xs
        return shown.prefix(2).map(\.label).joined(separator: "·")
    }
    @MainActor static func color(_ raw: [String]) -> Color {
        let xs = Set(raw.compactMap(QuickTidy.Intent.init(rawValue:)))
        if xs.contains(.remind) || xs.contains(.deadline) { return Theme.warning }
        if xs.contains(.todo) { return Theme.success }
        if xs.contains(.inquiry) || xs.contains(.preference) { return Theme.accent }
        return Theme.dim
    }
}

struct ShelfRows: View {
    @Environment(\.blurWidgetContent) private var masked
    let model: AppModel
    let snap: TodaySnapshot
    let open: ShelfBar.Open

    var body: some View {
        switch open {
        case .shelved:
            ForEach(snap.shelved) { s in
                row {
                    Text(s.name).widgetContent().foregroundStyle(Theme.dim).lineLimit(1)
                    if s.unseen > 0 { Text("新 \(s.unseen)").font(Theme.font(.caption)).foregroundStyle(Theme.warning) }
                    Spacer()
                    if s.parentID != nil || snap.active.count < SphereStore.maxActive {
                        Button("换上") { model.activateSphere(s.id, replacing: nil) }.buttonStyle(MiniButton(color: Theme.dim))
                    } else {
                        Menu {
                            ForEach(snap.active.enumerated(), id: \.element.id) { i, a in
                                Button(masked ? "换下工作线 \(i + 1)" : "换下「\(a.name)」") {
                                    model.activateSphere(s.id, replacing: a.id)
                                }
                            }
                        } label: { Text("换上") }
                        .menuStyle(.button).buttonStyle(MiniButton(color: Theme.dim)).menuIndicator(.hidden).fixedSize()
                    }
                }
                .draggable("sphere:\(s.id)") { Text(s.name).widgetContent().font(Theme.font(.body)).padding(Space.s1) }
            }
        case .completed:
            ForEach(snap.completed) { c in
                row {
                    Text(Fmt.md(c.completedAt)).font(Theme.num(.caption)).foregroundStyle(Theme.faint).fixedSize()
                    Text(c.name).widgetContent().foregroundStyle(Theme.dim).lineLimit(1)
                    Spacer()
                    Button("重新打开") { model.reopenSphere(c.id) }.buttonStyle(MiniButton(color: Theme.faint))
                }
            }
            if snap.completedCount > snap.completed.count {
                row { Text("只列最近 \(snap.completed.count) 条").font(Theme.font(.caption)).foregroundStyle(Theme.faint) }
            }
        case .inbox:
            ForEach(snap.inbox) { e in
                row {
                    if let l = IntentText.label(e.intents) { Text(l).font(Theme.font(.caption)).foregroundStyle(IntentText.color(e.intents)).fixedSize() }
                    Text(e.title).widgetContent().foregroundStyle(Theme.dim).lineLimit(1).widgetHelp(e.text ?? e.title)
                    Spacer()
                    if !snap.active.isEmpty {
                        Menu {
                            ForEach(snap.allActiveCards.enumerated(), id: \.element.id) { i, a in
                                Button(masked ? "工作线 \(i + 1)" : a.name) { model.fileEntry(e.id, to: a.id) }
                            }
                        } label: { Text("归到…") }
                        .menuStyle(.button).buttonStyle(MiniButton(color: Theme.dim)).menuIndicator(.hidden).fixedSize()
                    }
                    Button("清掉") { model.fileEntry(e.id, to: nil) }.buttonStyle(MiniButton(color: Theme.faint))
                }
            }
        case .todos:
            ForEach(snap.todos) { t in
                row {
                    Circle().fill(t.colorToken.map { Theme.sphere($0) } ?? Theme.faint).frame(width: 6, height: 6)
                    Text(t.scheduledStart.map { Fmt.when($0, now: snap.now) } ?? (t.timing?.label ?? (t.awaitingReplan ? "待 AI 排程" : t.timing == .schedule ? "暂未排入" : t.whenHint ?? "未排"))).widgetContent(when: t.scheduledStart == nil && t.whenHint != nil)
                        .font(Theme.num(.caption)).foregroundStyle(t.suggested ? Theme.dim : Theme.faint).lineLimit(1).fixedSize()
                    if t.suggested { Text("建议").font(Theme.font(.caption)).foregroundStyle(Theme.faint).fixedSize() }
                    Text(t.text).widgetContent().foregroundStyle(Theme.dim).lineLimit(1)
                        .widgetHelp([t.sphereName ?? "未归线", t.timingDetail, t.reason.map { "安排理由：\($0)" }, t.hintByUser ? (t.originalRequest ?? t.whenHint).map { "你说：\($0)" } : nil]
                            .compactMap { $0 }.joined(separator: "\n"))
                    Spacer()
                    FollowUpButton(model:model,todo:t)
                    if t.followUp == nil || t.followUp?.state == .released {
                        RetimeButton(todo: t) { model.retimeTodo(t.id, when: $0) }
                    }
                    Button("不做") { model.dropTodo(t.id, text: t.text) }.buttonStyle(MiniButton(color: Theme.faint))
                }
            }
        case .reminders:
            ForEach(snap.upcoming) { r in
                row {
                    Text(r.kind == "deadline" ? "截止" : "提醒").font(Theme.font(.caption))
                        .foregroundStyle(r.kind == "deadline" ? Theme.error : Theme.warning).fixedSize()
                    Text(r.condition ?? Fmt.when(r.due, now: snap.now)).widgetContent(when: r.condition != nil).font(Theme.num(.caption)).foregroundStyle(Theme.dim).fixedSize()
                    if let h = r.held { Text(h == "focus" ? "专注中，稍后" : "等你回来").font(Theme.font(.caption)).foregroundStyle(Theme.faint).fixedSize() }
                    Text(r.text).widgetContent().foregroundStyle(Theme.dim).lineLimit(1)
                    Spacer()
                    Button("取消") { model.cancelReminder(r.id) }.buttonStyle(MiniButton(color: Theme.faint))
                }
            }
        case .none:
            EmptyView()
        }
    }

    /// List rows: text at the 220 line, controls flush with 516.
    private func row<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        HStack(spacing: Space.s2) { c() }.frame(height: ShelfBar.rowH).padding(.leading, WidgetGrid.textX)
    }
}
