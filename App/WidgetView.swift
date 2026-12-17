import AppKit
import MDACore
import SwiftUI

/// Widget grid (528 wide): window radius 20; left timeline 176 incl. the 1pt divider; top bar 40; one shared
/// 32pt decision band under it; right column with a 12 margin on all sides → content x 188…516 (width 328).
/// Right-column keylines: 188 frame edge / colour bar, 200 line name / icon, 220 text and progress bar, 516 right edge.
enum WidgetGrid {
    static let leftColumn: CGFloat = 176      // incl. divider
    static let topBar: CGFloat = 40
    static let band: CGFloat = 32
    /// Offsets inside the right column's content (x = 188 + offset).
    static let nameX: CGFloat = 12            // 200
    static let textX: CGFloat = 32            // 220
    /// Shared axis of the disclosure control and the child connectors, inside the existing bar inset.
    static let branchX: CGFloat = 16.5
    static let icon: CGFloat = 16
    /// Fallback before measurement and the height of an undo slot. All project cards reserve the status row.
    static let cardHeight: CGFloat = 60
    static let cardGap: CGFloat = 8
    static let cardsShown = 3
    /// Right-hand numbers on a card ("计划 1h · 实际 1.8h +0.8h"), fixed so every bar has the same width.
    static let numbersWidth: CGFloat = 148
}

struct WidgetRoot: View {
    let model: AppModel
    let onCollapseChange: (Bool) -> Void

    var body: some View {
        Group {
            if let snap = model.snapshot {
                if model.isCollapsed, let f = snap.focus {
                    MiniView(focus: f, now: snap.now) { model.focusExpandedOverride = f.start }
                        .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .topLeading)))
                } else {
                    WidgetView(model: model, snap: snap)
                        .transition(.opacity.combined(with: .scale(scale: 1.02, anchor: .topLeading)))
                }
            } else {
                VStack { Text(model.lastError ?? "加载中…").foregroundStyle(Theme.dim) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(GlassBackground(tint: NSColor(Theme.glass), opacity: ThemeStore.shared.bgOpacity, blur: ThemeStore.shared.bgBlur))
        // The window shape is the container shape: elements touching its edge use ConcentricRectangle.
        .containerShape(RoundedRectangle(cornerRadius: Space.window, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: Space.window, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Space.window, style: .continuous).strokeBorder(Theme.line))
        .environment(\.blurWidgetContent, model.blurWidgetContent)
        .environment(\.colorScheme, Theme.scheme)
        .tint(Theme.accent)
        .onChange(of: Theme.scheme, initial: true) { _, scheme in
            NSApp.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        }
        .scrollIndicators(.never)   // no scroll bars anywhere in the widget; trackpad / wheel still scroll
        // The window frame animates (WidgetPanel); the content crossfades with it instead of cutting.
        .animation(.easeInOut(duration: 0.25), value: model.isCollapsed)
        .onChange(of: model.isCollapsed, initial: true) { _, v in onCollapseChange(v) }
    }
}

struct WidgetView: View {
    @State private var selected: String?
    let model: AppModel
    let snap: TodaySnapshot

    var body: some View {
        let day = model.timelineSnapshot(today: snap)
        let off = model.viewOffset
        let cards = off == 0 ? model.orderedCards(day.active) : WidgetLineList.cards(day: day, off: off)
        VStack(spacing: 0) {
            TopBar(model: model, snap: snap)
            if model.viewOffset == 0 {
                if let h = model.projects.hint, model.widgetVisible, snap.focus == nil {
                    ProjectHintBar(model: model, hint: h, snap: snap)
                } else { DecisionBar(model: model, snap: snap) }
            }
            HStack(spacing: 0) {
                DayTimeline(model: model, today: snap, cards: cards, selected: selected)
                    .frame(width: WidgetGrid.leftColumn - 1)
                Rectangle().fill(Theme.line).frame(width: 1)
                RightColumn(model: model, snap: snap, cards: cards, selected: $selected)
            }
        }
        .onChange(of: day.dayStart) { selected = nil }
        .onChange(of: off) { selected = nil }
        // Press and drag anywhere that isn't a control to move the widget (buttons, fields, cards' menus keep working).
        .background(WindowDragArea()).movesWindow()
        .overlay(alignment: .bottomTrailing) { ResizeGrip().frame(width: 16, height: 16) }
        .onDrop(of: PasteReader.dropTypes, isTargeted: Binding(get: { model.dropTargeted }, set: { model.dropTargeted = $0 })) { providers in
            PasteReader.items(from: providers) { items in Task { await model.ingest(items, source: "drop") } }
            return true
        }
    }
}

/// 40 high; capsules 16 high, 12 from the edges.
struct TopBar: View {
    let model: AppModel
    let snap: TodaySnapshot
    var body: some View {
        HStack(spacing: Space.s2) {
            Text(Fmt.dateBar(model.viewOffset == 0 ? snap.now : model.viewedDayStart)).font(Theme.num(.body, .medium)).foregroundStyle(Theme.ink)
                .contentTransition(.numericText(value: Double(model.viewOffset)))
                .animation(.spring(response: 0.35, dampingFraction: 0.8), value: model.viewOffset)
            if model.viewOffset != 0 {
                Text(model.viewOffset == -1 ? "昨天" : model.viewOffset == 1 ? "明天 · 计划" : "\(-model.viewOffset) 天前")
                    .font(Theme.font(.caption)).foregroundStyle(Theme.dim)
                Button { model.goToday() } label: { Chip(text: "回到今天", color: Theme.ink) }.buttonStyle(.plain)
            }
            #if HIERARCHY_PREVIEW
            Chip(text: HierarchyPreview.name, color: Theme.warning).fixedSize()
            #else
            if model.isDemo { Chip(text: "示例数据", color: Theme.dim) }
            #endif
            Spacer(minLength: 0)
            #if HIERARCHY_PREVIEW
            Button("退出预览") { NSApp.terminate(nil) }.buttonStyle(.plain).font(Theme.font(.caption)).foregroundStyle(Theme.dim)
            #else
            Button { model.presentSubtitles?() } label: {
                if model.recording {
                    let n = model.recordingNow
                    Chip(text: "记录中" + (n.map { " · " + $0.app } ?? ""), color: Theme.dim, dotColor: Theme.success)
                } else {
                    Chip(text: "未记录 · 字幕", color: Theme.dim)
                }
            }
            .buttonStyle(.plain)
            .widgetHelp(model.recordingNow.map { "正在记录：\($0.app)" + ($0.detail.map { "\n" + $0 } ?? "") + "\n点击查看今天的字幕" } ?? "点击查看今天的字幕")
            #endif
            if snap.untidied > 0 { Chip(text: "待处理 \(snap.untidied)", color: Theme.warning) }
            if let d = model.daydream, d.status == "running" {
                Chip(text: "日梦中 · \(d.stepTitle)", color: Theme.accent)
            } else if let r = model.report {
                Button { model.presentReport?() } label: {
                    Chip(text: r.day == DayKey.string(for:snap.now) ? "今日日梦 ›" : WakingPeriods.nextDay(r.day) == DayKey.string(for:snap.now) ? "昨日日梦 ›" : "查看晨报 ›", color: r.shownAt == nil ? Theme.ink : Theme.dim)
                }.buttonStyle(.plain)
            }
            if model.usingCodex && !model.codexOK { Chip(text: "Codex 异常", color: Theme.error).help(model.codexStatus) }
        }
        .padding(.horizontal, Space.margin)
        .frame(height: WidgetGrid.topBar)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
        .background(WindowDragArea()).movesWindow()
    }
}

/// 16 high capsule, 11pt.
struct Chip: View {
    let text: String
    var color: Color
    var dotColor: Color?
    var body: some View {
        Group {
            if let dotColor {
                HStack(spacing: Space.s1) {
                    Circle().fill(dotColor).frame(width: 6, height: 6)
                    Text(text).foregroundStyle(color)
                }
            } else {
                Text(text).foregroundStyle(color)
            }
        }
        .font(Theme.font(.caption)).lineLimit(1)
        .padding(.horizontal, Space.s2)
        .frame(height: 16)
        .background(Capsule().fill(Theme.chip))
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
                ScrollView(.vertical) { VStack(alignment: .leading, spacing: 0) { ShelfRows(model: model, snap: snap, open: open) } }
                    .frame(minHeight: CGFloat(min(listRows, 2)) * Self.rowH, maxHeight: CGFloat(listRows) * Self.rowH)
                    .id(open)        // switching folds swaps the list rather than morphing one into the other
                    .transition(.rise)   // rises out of the fold row it belongs to
            }
            HStack(spacing: Space.s1) {
                segment(.shelved, "搁置", snap.shelved.count, dot: snap.shelved.contains { $0.unseen > 0 } ? Theme.warning : nil) {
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
        .widgetHelp(detail.map { "下一个 \($0)" } ?? "")
        .buttonStyle(.plain).disabled(n == 0)
    }
}

/// Only new captures get a brief receipt. Opening or browsing a day never replays it.
struct CaptureArea: View {
    let model: AppModel
    let snap: TodaySnapshot
    /// The viewed day: its pasted material is listed; the box always pastes into today.
    var day: TodaySnapshot
    var isToday = true
    @State private var showRecent = false
    @State private var receiptID: String?
    @Environment(\.blurWidgetContent) private var masked
    @State private var draft = ""
    @FocusState private var boxFocused: Bool
    @State private var boxHover = false

    private func summary(_ r: TidiedItem) -> Text {
        if let step = r.completed.first {
            return Text("✓ 完成「\(step.text)」").foregroundColor(Theme.success)
        }
        var text = AttributedString()
        func append(_ value: String, _ color: Color) {
            var part = AttributedString(value)
            part.foregroundColor = color
            text.append(part)
        }
        if let label = IntentText.label(r.intents) {
            append("\(label)  ", IntentText.color(r.intents))
        }
        if let name = r.sphereName {
            append("→ \(name)\(r.sphereStatus == "proposed" ? "（待确认）" : "")  ", Theme.dim)
        } else if r.inInbox || r.intents.isEmpty {
            append(r.inInbox ? "→ 收集箱  " : "→ 未归线  ", Theme.dim)
        }
        text.append(AttributedString(r.title))
        if let t = r.remindAt { append("  提醒 \(Fmt.when(t, now: snap.now))", Theme.warning) }
        if let t = r.dueAt { append("  截止 \(Fmt.when(t, now: snap.now))", Theme.error) }
        if !r.contentRead { append("  未读到内容", Theme.error) }
        return Text(text)
    }

    private func row(_ r: TidiedItem, detailed: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
            Text(Fmt.hm(r.at)).font(Theme.num(.caption)).foregroundStyle(Theme.dim).fixedSize()
            VStack(alignment: .leading, spacing: Space.s1) {
                summary(r).widgetContent()
                if detailed, let original = r.originalText, original != r.title {
                    Text(original).widgetContent().foregroundStyle(Theme.dim)
                }
            }
            .lineLimit(detailed ? nil : 1)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if isToday, let c = r.correction {
                Button("确认前\(c.minutes)分钟归入\(c.label)") {
                    do { try model.applyCorrection(r) } catch { model.inboxError = error.localizedDescription }
                }.buttonStyle(MiniButton(color: Theme.dim)).widgetContent()
            }
            if isToday, r.completed.count == 1, let step = r.completed.first {
                Button("撤销") { model.reopenStep(step.id) }.buttonStyle(MiniButton(color: Theme.dim))
            }
        }
        .font(Theme.font(detailed ? .body : .caption))
        .foregroundStyle(Theme.ink.opacity(0.85))
    }

    private var history: some View {
        Button { receiptID = nil; showRecent.toggle() } label: {
            Image(systemName: "clock.arrow.circlepath")
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(Theme.dim)
        .help("查看最近 \(day.recent.count) 条记录")
        .accessibilityLabel("最近记录")
        .popover(isPresented: $showRecent, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: Space.s2) {
                Text("最近记录").font(Theme.font(.title, .semibold))
                let entries = VStack(alignment: .leading, spacing: Space.s2) {
                    ForEach(day.recent) { item in
                        Divider()
                        row(item, detailed: true)
                    }
                }.textSelection(.enabled)
                ViewThatFits(in: .vertical) {
                    entries.fixedSize(horizontal: false, vertical: true)
                    ScrollView { entries }.frame(height: 280).scrollIndicators(.automatic)
                }
                .frame(maxHeight: 280)
            }
            .padding().frame(width: 400)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(Theme.ink).background(Theme.glass)
            .presentationBackground(Theme.glass).preferredColorScheme(Theme.scheme)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s1) {
            Rectangle().fill(Theme.line).frame(height: 1).padding(.horizontal, -Space.margin)
            if isToday, !masked, !showRecent, let receiptID, let item = day.recent.first(where: { $0.id == receiptID }) {
                row(item, detailed: false)
            }
            if let e = model.inboxError { Text(e).font(Theme.font(.caption)).foregroundStyle(Theme.error).lineLimit(2) }
            let dropping = model.dropTargeted
            let active = boxFocused || !draft.isEmpty
            HStack(spacing: Space.s1) {
                if !day.recent.isEmpty { history.disabled(masked) }
                HStack(spacing: Space.s1) {
                    Image(systemName: "square.and.pencil").font(.caption).foregroundStyle(Theme.dim)
                    TextField(isToday ? "随手记或粘贴…" : "粘贴到今天…", text: $draft, axis: .vertical)
                        .textFieldStyle(.plain).lineLimit(1...4)
                        .font(Theme.font(.body)).foregroundStyle(Theme.ink)
                        .focused($boxFocused)
                        .opacity(dropping ? 0 : 1)
                        .overlay(alignment: .leading) {
                            if dropping { Text("松开以收下").foregroundStyle(Theme.ink) }
                        }
                    if !draft.isEmpty && !dropping {
                        Image(systemName: "return").font(.caption).foregroundStyle(Theme.dim)
                    }
                }
                .padding(.horizontal, Space.s2).padding(.vertical, Space.s1)
                .frame(minHeight: 24)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(dropping ? Theme.selection : Theme.ink.opacity(active ? 0.08 : boxHover ? 0.06 : 0.035)))
                .contentShape(Rectangle())
                .onTapGesture { boxFocused = true }
                .onHover { boxHover = $0 }
                .help("输入或粘贴，如「刚才 10 分钟算休息」")
                .onSubmit(submit)
                if snap.untidied > 0 {
                    Text(snap.tidyRunning ? "整理中 \(snap.untidied)" : "待整理 \(snap.untidied)")
                        .font(Theme.font(.caption)).foregroundStyle(Theme.warning).fixedSize()
                        .help("停止粘贴 20 秒后开始整理")
                }
            }
        }
        .onChange(of: snap.recent.first?.id) { _, id in
            guard isToday, !masked, !showRecent, let item = snap.recent.first,
                  (0...180).contains(snap.now.timeIntervalSince(item.at)) else { receiptID = nil; return }
            receiptID = id
        }
        .onChange(of: isToday) { _, _ in receiptID = nil; showRecent = false }
        .onChange(of: masked) { _, _ in receiptID = nil; showRecent = false }
        .task(id: receiptID) {
            guard let id = receiptID else { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            if receiptID == id { receiptID = nil }
        }
    }

    private func submit() {
        let t = draft
        guard !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        Task { await model.ingest([.text(t)], source: "typed") }
        draft = ""
    }
}

/// Collapsed widget during a focus block: 12 margin, 11 / 13 / 11 type, 4pt progress capsule.
struct MiniView: View {
    @Environment(\.blurWidgetContent) private var masked
    let focus: FocusBlockState
    let now: Date
    let onExpand: () -> Void
    var body: some View {
        let total = focus.end.timeIntervalSince(focus.start)
        let left = max(0, focus.end.timeIntervalSince(now))
        VStack(alignment: .leading, spacing: Space.s1) {
            Text((masked ? "专注中" : "专注中 · \(focus.sphereName)") + " · 还剩 \(Int((left / 60).rounded())) 分钟")
                .font(Theme.font(.caption)).foregroundStyle(Theme.dim).lineLimit(1)
            Text(focus.title ?? focus.sphereName).widgetContent().font(Theme.font(.body, .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
            if let s = focus.nextStep {
                Text("下一步（你写的）：\(s)").widgetContent().font(Theme.font(.caption)).foregroundStyle(Theme.dim).lineLimit(1)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.chip)
                    Capsule().fill(Theme.sphere(focus.colorToken)).frame(width: g.size.width * (1 - left / max(total, 1)))
                }
            }
            .frame(height: 4)
        }
        .padding(Space.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(WindowDragArea()).movesWindow()
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onExpand() }
        .help("双击展开")
    }
}
