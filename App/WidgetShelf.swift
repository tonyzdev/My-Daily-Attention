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
        .background(Capsule().fill(Color.white.opacity(isOpen ? 0.1 : 0.04)))
        .modifier(HoverHighlight())
        .contentShape(Capsule())
    }
}

/// How a paste's intents read in one word ("待办·提醒").
enum IntentText {
    static func label(_ raw: [String]) -> String? {
        let xs = raw.compactMap(QuickTidy.Intent.init(rawValue:))
        guard !xs.isEmpty else { return nil }
        // "在做" alongside something else says nothing extra.
        let shown = xs.count > 1 ? xs.filter { $0 != .log } : xs
        return shown.prefix(2).map(\.label).joined(separator: "·")
    }
    static func color(_ raw: [String]) -> Color {
        let xs = Set(raw.compactMap(QuickTidy.Intent.init(rawValue:)))
        if xs.contains(.remind) || xs.contains(.deadline) { return Theme.sphere("s4") }
        if xs.contains(.todo) { return Theme.sphere("s3") }
        if xs.contains(.question) || xs.contains(.preference) { return Theme.sphere("s2") }
        return Theme.dim
    }
}

/// One row of five segments — 搁置 / 已完成 / 收集箱 / 待办 / 提醒 — each opening its own list below
/// (one at a time). Shelved lines are paused (换上); completed are history (重新打开); the inbox holds pastes
/// with no clear line; reminders and deadlines still ahead.
struct ShelfBar: View {
    let model: AppModel
    let snap: TodaySnapshot
    var isToday = true
    enum Open: String { case none, shelved, completed, inbox, todos, reminders }
    @AppStorage("widget.shelf.open") private var open = Open.none
    var body: some View {
        // The fold row stays put just above the log; an open list sits on top of it, growing upward into the
        // column's gap, and scrolls once it would push into the cards.
        VStack(alignment: .leading, spacing: Space.s1) {
            if open != .none {
                ScrollView(.vertical) { VStack(alignment: .leading, spacing: 0) { list } }
                                        .frame(minHeight: CGFloat(min(listRows, 2)) * Self.rowH, maxHeight: CGFloat(listRows) * Self.rowH)
                    .id(open)        // switching folds swaps the list rather than morphing one into the other
                    .transition(.rise)   // rises out of the fold row it belongs to
            }
            HStack(spacing: Space.s1) {
                segment(.shelved, "搁置", snap.shelved.count, dot: snap.shelved.contains { $0.unseen > 0 } ? Theme.sphere("s4") : nil) {
                    model.markShelvedSeen()
                }
                segment(.completed, "完成", snap.completedCount)
                segment(.inbox, "收集箱", isToday ? snap.inbox.count : 0)
                segment(.todos, "待办", isToday ? snap.todos.count : 0,
                        detail: isToday ? snap.todos.compactMap(\.scheduledStart).min().map { Fmt.when($0, now: snap.now) } : nil)
                segment(.reminders, "提醒", isToday ? snap.upcoming.count : 0,
                        detail: isToday ? snap.upcoming.first.map { $0.condition ?? Fmt.when($0.due, now: snap.now) } : nil)
            }
            .lineLimit(1)
        }
        .font(Theme.font(.body)).foregroundStyle(Theme.faint)
        .onChange(of: count(open)) { _, n in if n == 0, isToday { open = .none } }   // another day: keep the choice
    }

    static let rowH: CGFloat = 24
    /// Rows the open list shows (its natural height in rows).
    private var listRows: Int {
        switch open {
        case .shelved: snap.shelved.count
        case .completed: snap.completed.count + (snap.completedCount > snap.completed.count ? 1 : 0)
        case .inbox: isToday ? snap.inbox.count : 0
        case .todos: isToday ? snap.todos.count : 0
        case .reminders: isToday ? snap.upcoming.count : 0
        case .none: 0
        }
    }

    @ViewBuilder private var list: some View {
        switch open {
        case .shelved:
            ForEach(snap.shelved) { s in
                row {
                    Text(s.name).foregroundStyle(Theme.dim).lineLimit(1)
                    if s.unseen > 0 { Text("新 \(s.unseen)").font(Theme.font(.caption)).foregroundStyle(Theme.sphere("s4")) }
                    Spacer()
                    if snap.active.count < SphereStore.maxActive {
                        Button("换上") { model.activateSphere(s.id, replacing: nil) }.buttonStyle(MiniButton(color: Theme.dim))
                    } else {
                        Menu {
                            ForEach(snap.active) { a in Button("换下「\(a.name)」") { model.activateSphere(s.id, replacing: a.id) } }
                        } label: { Text("换上") }
                        .menuStyle(.button).buttonStyle(MiniButton(color: Theme.dim)).menuIndicator(.hidden).fixedSize()
                    }
                }
                .draggable("sphere:\(s.id)") { Text(s.name).font(Theme.font(.body)).padding(Space.s1) }
            }
        case .completed:
            ForEach(snap.completed) { c in
                row {
                    Text(Fmt.md(c.completedAt)).font(Theme.num(.caption)).foregroundStyle(Theme.faint).fixedSize()
                    Text(c.name).foregroundStyle(Theme.dim).lineLimit(1)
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
                    Text(e.title).foregroundStyle(Theme.dim).lineLimit(1).help(e.text ?? e.title)
                    Spacer()
                    if !snap.active.isEmpty {
                        Menu {
                            ForEach(snap.active) { a in Button(a.name) { model.fileEntry(e.id, to: a.id) } }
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
                    Text(t.scheduledStart.map { Fmt.when($0, now: snap.now) } ?? t.whenHint ?? "未排")
                        .font(Theme.num(.caption)).foregroundStyle(t.suggested ? Theme.dim : Theme.faint).lineLimit(1).fixedSize()
                    if t.suggested { Text("建议").font(Theme.font(.caption)).foregroundStyle(Theme.faint).fixedSize() }
                    Text(t.text).foregroundStyle(Theme.dim).lineLimit(1)
                        .help([t.sphereName ?? "未归线", t.reason.map { "安排理由：\($0)" }, t.hintByUser ? t.whenHint.map { "你说：\($0)" } : nil]
                            .compactMap { $0 }.joined(separator: "\n"))
                    Spacer()
                    RetimeButton { model.retimeTodo(t.id, when: $0) }
                    Button("不做") { model.dropTodo(t.id, text: t.text) }.buttonStyle(MiniButton(color: Theme.faint))
                }
            }
        case .reminders:
            ForEach(snap.upcoming) { r in
                row {
                    Text(r.kind == "deadline" ? "截止" : "提醒").font(Theme.font(.caption))
                        .foregroundStyle(r.kind == "deadline" ? Theme.now.opacity(0.85) : Theme.sphere("s4")).fixedSize()
                    Text(r.condition ?? Fmt.when(r.due, now: snap.now)).font(Theme.num(.caption)).foregroundStyle(Theme.dim).fixedSize()
                    if let h = r.held { Text(h == "focus" ? "专注中，稍后" : "等你回来").font(Theme.font(.caption)).foregroundStyle(Theme.faint).fixedSize() }
                    Text(r.text).foregroundStyle(Theme.dim).lineLimit(1)
                    Spacer()
                    Button("取消") { model.cancelReminder(r.id) }.buttonStyle(MiniButton(color: Theme.faint))
                }
            }
        case .none:
            EmptyView()
        }
    }

    private func count(_ o: Open) -> Int {
        switch o {
        case .shelved: snap.shelved.count
        case .completed: snap.completedCount
        case .inbox: isToday ? snap.inbox.count : 0
        case .todos: isToday ? snap.todos.count : 0
        case .reminders: isToday ? snap.upcoming.count : 0
        case .none: 1
        }
    }

    private func segment(_ o: Open, _ title: String, _ n: Int, dot: Color? = nil, detail: String? = nil, onOpen: (() -> Void)? = nil) -> some View {
        Button {
            withAnimation(Motion.snappy) { open = open == o ? .none : o }
            if open == o { onOpen?() }
        } label: {
            FoldLabel(title: title, count: n, isOpen: open == o, dot: dot)
        }
        .help(detail.map { "下一个 \($0)" } ?? "")
        .buttonStyle(.plain).disabled(n == 0)
    }

    /// List rows: text at the 220 line, controls flush with 516.
    private func row<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        HStack(spacing: Space.s2) { c() }.frame(height: Self.rowH).padding(.leading, WidgetGrid.textX)
    }
}
