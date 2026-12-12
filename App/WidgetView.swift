import AppKit
import MDACore
import SwiftUI

/// Widget grid (528 wide): window radius 20; left timeline 176 incl. the 1pt divider; top bar 40; one shared
/// 32pt header band under it; right column with a 12 margin on all sides → content x 188…516 (width 328).
/// Right-column keylines: 188 frame edge / colour bar, 200 line name / icon, 220 text and progress bar, 516 right edge.
enum WidgetGrid {
    static let leftColumn: CGFloat = 176      // incl. divider
    static let topBar: CGFloat = 40
    static let band: CGFloat = 32
    /// Offsets inside the right column's content (x = 188 + offset).
    static let nameX: CGFloat = 12            // 200
    static let textX: CGFloat = 32            // 220
    static let icon: CGFloat = 16
    /// Cards: three fixed rows (name / next step or empty / progress), 60 high, 8 apart → pitch 68.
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
        .environment(\.colorScheme, .dark)
        .scrollIndicators(.never)   // no scroll bars anywhere in the widget; trackpad / wheel still scroll
        // The window frame animates (WidgetPanel); the content crossfades with it instead of cutting.
        .animation(.easeInOut(duration: 0.25), value: model.isCollapsed)
        .onChange(of: model.isCollapsed, initial: true) { _, v in onCollapseChange(v) }
    }
}

struct WidgetView: View {
    let model: AppModel
    let snap: TodaySnapshot

    var body: some View {
        VStack(spacing: 0) {
            TopBar(model: model, snap: snap)
            HeaderBand(model: model, snap: snap)
            if model.viewOffset == 0 {
                if let h = model.projects.hint, model.widgetVisible, snap.focus == nil {
                    ProjectHintBar(model: model, hint: h, snap: snap)
                } else { DecisionBar(model: model, snap: snap) }
            }
            HStack(spacing: 0) {
                DayTimeline(model: model, today: snap)
                    .frame(width: WidgetGrid.leftColumn - 1)
                Rectangle().fill(Theme.line).frame(width: 1)
                RightColumn(model: model, snap: snap)
            }
        }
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
            if model.isDemo { Chip(text: "示例数据", color: Theme.dim) }
            Spacer(minLength: 0)
            Button { model.presentSubtitles?() } label: {
                if model.recording {
                    let n = model.recordingNow
                    Chip(text: "记录中" + (n.map { " · " + $0.app } ?? ""), color: Theme.dim, dotColor: Theme.now)
                } else {
                    Chip(text: "未记录 · 字幕", color: Theme.dim)
                }
            }
            .buttonStyle(.plain)
            .help(model.recordingNow.map { "正在记录：\($0.app)" + ($0.detail.map { "\n" + $0 } ?? "") + "\n点击查看今天的字幕" } ?? "点击查看今天的字幕")
            if snap.untidied > 0 { Chip(text: "待处理 \(snap.untidied)", color: Theme.sphere("s4")) }
            if let d = model.daydream, d.status == "running" {
                Chip(text: "日梦中 · \(d.stepTitle)", color: Theme.sphere("s1"))
            } else if let r = model.report {
                Button { model.presentReport?() } label: {
                    Chip(text: r.day == snap.day ? "今日日梦 ›" : "昨日日梦 ›", color: r.shownAt == nil ? Theme.ink : Theme.dim)
                }.buttonStyle(.plain)
            }
            if !model.codexOK { Chip(text: "codex 异常", color: Theme.now).help(model.codexStatus) }
        }
        .padding(.horizontal, Space.margin)
        .frame(height: WidgetGrid.topBar)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
        .background(WindowDragArea()).movesWindow()
    }
}

/// One 32pt band across both columns, so their first rows line up: lane names on the left, the right
/// column's heading on the right.
struct HeaderBand: View {
    let model: AppModel
    let snap: TodaySnapshot
    var body: some View {
        let off = model.viewOffset
        let day = model.timelineSnapshot(today: snap)
        HStack(spacing: 0) {
            ZStack(alignment: .leading) {
                Text("计划").frame(width: TimelineCanvas.planW).offset(x: TimelineCanvas.planX)
                Text("估计").frame(width: TimelineCanvas.actW).offset(x: TimelineCanvas.actX)
            }
            .frame(width: WidgetGrid.leftColumn - 1, alignment: .leading)
            Rectangle().fill(Theme.line).frame(width: 1)
            Text(off == 0 ? "今天 · 已确认 / 推测投入" : off > 0 ? "\(Fmt.dateBar(day.dayStart)) · 计划" : "\(Fmt.dateBar(day.dayStart)) · 已确认 / 推测投入")
                .padding(.horizontal, Space.margin)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(Theme.font(.caption)).foregroundStyle(Theme.faint).lineLimit(1)
        .frame(height: WidgetGrid.band)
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
        .background(Capsule().fill(Color.white.opacity(0.07)))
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
}

/// Paste log and paste box. Rows: a 28pt time column + 4 gap, so the text (and a question's answer under
/// it) starts on the 220 line.
struct CaptureArea: View {
    let model: AppModel
    let snap: TodaySnapshot
    /// The viewed day: its pasted material is listed; the box always pastes into today.
    var day: TodaySnapshot
    var isToday = true
    @State private var pulse = false
    @State private var draft = ""
    @State private var logH: CGFloat = 0
    @FocusState private var boxFocused: Bool
    @State private var boxHover = false
    static let timeW: CGFloat = WidgetGrid.textX - Space.s1
    var body: some View {
        VStack(alignment: .leading, spacing: Space.s1) {
            Rectangle().fill(Theme.line).frame(height: 1).padding(.horizontal, -Space.margin).padding(.bottom, Space.s2)
            // The log keeps the newest rows in view and gives up older ones when the window is short.
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: Space.s1) {
                    if !isToday, day.recent.isEmpty {
                        Text("这天没有粘贴的内容").font(Theme.font(.caption)).foregroundStyle(Theme.faint)
                    }
                    ForEach(day.recent.reversed()) { r in
                        HStack(spacing: Space.s1) {
                            // Condensed digits so "15:06" fits the 28pt column and the text lands on 220.
                            Text(Fmt.hm(r.at)).font(Theme.num(.caption).width(.condensed)).foregroundStyle(Theme.faint)
                                .lineLimit(1).frame(width: Self.timeW, alignment: .leading)
                            if let d = r.completed.first {
                                // "贡献数据邮件已回复" ticked off a step: say which one, offer undo today.
                                (Text(Image(systemName: "checkmark")).fontWeight(.semibold) + Text(" 完成「\(d.text)」")).foregroundStyle(Theme.sphere("s3")).lineLimit(1)
                                Spacer(minLength: Space.s1)
                                if isToday, r.completed.count == 1 {
                                    Button("撤销") { model.reopenStep(d.id) }.buttonStyle(MiniButton(color: Theme.faint))
                                }
                            } else {
                                if let label = IntentText.label(r.intents) {
                                    Text(label).foregroundStyle(IntentText.color(r.intents)).fixedSize()
                                }
                                if let n = r.sphereName {
                                    Text("→「\(n)」\(r.sphereStatus == "proposed" ? "（待确认）" : "")").foregroundStyle(Theme.dim).lineLimit(1).fixedSize()
                                } else if r.inInbox {
                                    Text("→ 收集箱").foregroundStyle(Theme.dim).fixedSize()
                                } else if r.intents.isEmpty {
                                    Text("→ 未归线").foregroundStyle(Theme.dim).fixedSize()
                                }
                                Text(r.title).foregroundStyle(Theme.faint).lineLimit(1)
                                if let t = r.remindAt { (Text(Image(systemName: "bell")) + Text(" \(Fmt.when(t, now: snap.now))")).foregroundStyle(Theme.sphere("s4")).fixedSize() }
                                if let t = r.dueAt { Text("截止 \(Fmt.when(t, now: snap.now))").foregroundStyle(Theme.now.opacity(0.85)).fixedSize() }
                                if !r.contentRead { Text("未读到内容").foregroundStyle(Theme.now.opacity(0.8)).fixedSize() }
                            }
                        }
                        .font(Theme.font(.caption))
                        if let a = r.answer {
                            // A question gets its answer right under it, on the 220 line.
                            Text(a).font(Theme.font(.caption)).foregroundStyle(Theme.ink.opacity(0.85))
                                .fixedSize(horizontal: false, vertical: true).padding(.leading, WidgetGrid.textX)
                        }
                    }
                    if snap.untidied > 0 {
                        HStack(spacing: Space.s1) {
                            Circle().fill(Theme.sphere("s4")).frame(width: 8, height: 8).opacity(pulse ? 0.3 : 1)
                                .onAppear { withAnimation(.easeInOut(duration: 0.7).repeatForever()) { pulse = true } }
                                .frame(width: Self.timeW, alignment: .leading)
                            Text(snap.tidyRunning ? "\(snap.untidied) 条 → 快速整理中" : "\(snap.untidied) 条待整理（停止粘贴 20 秒后开始）")
                                .font(Theme.font(.caption)).foregroundStyle(Theme.dim)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.bottom)
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, h in logH = h }
            .frame(maxHeight: logH)
            if let e = model.inboxError { Text(e).font(Theme.font(.caption)).foregroundStyle(Theme.now).lineLimit(2) }
            // A soft block with no border: a touch lighter when focused, a grip and ↵ appear; a drag tints it.
            let dropping = model.dropTargeted
            let active = boxFocused || !draft.isEmpty
            HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
                Text("⋮⋮").font(Theme.font(.caption)).tracking(-2).foregroundStyle(Theme.faint)
                    .opacity(active && !dropping ? 1 : 0)
                ZStack(alignment: .topLeading) {
                    if dropping {
                        Text("松开以收下").font(Theme.font(.body)).foregroundStyle(Theme.ink)
                    }
                    TextField(isToday ? "输入或粘贴，如「刚才 10 分钟算休息」" : "粘贴到今天…", text: $draft, axis: .vertical)
                        .textFieldStyle(.plain).lineLimit(1...4)
                        .font(Theme.font(.body)).foregroundStyle(Theme.ink)
                        .focused($boxFocused)
                        .opacity(dropping ? 0 : 1)
                }
                Text("↵").font(Theme.font(.caption)).foregroundStyle(Theme.faint)
                    .opacity(!draft.isEmpty && !dropping ? 1 : 0)
            }
                .padding(.leading, Space.s1).padding(.trailing, Space.s3).padding(.vertical, Space.s2 + 1)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(dropping ? Theme.sphere("s1").opacity(0.14) : Color.white.opacity(active ? 0.07 : boxHover ? 0.055 : 0.04)))
                .contentShape(Rectangle())
                .onTapGesture { boxFocused = true }
                .onHover { boxHover = $0 }
                .animation(.easeOut(duration: 0.15), value: active)
                .animation(.easeOut(duration: 0.15), value: dropping)
                .padding(.top, Space.s1)
                .onSubmit {
                    let t = draft
                    do {
                        let corrected = isToday ? try model.applyCorrection(t) : false
                        if !corrected {
                            Task { await model.ingest([.text(t)], source: "typed") }
                        }
                        draft = ""
                    } catch { model.inboxError = error.localizedDescription }
                }
        }
    }
}

/// Collapsed widget during a focus block: 12 margin, 11 / 13 / 11 type, 4pt progress capsule.
struct MiniView: View {
    let focus: FocusBlockState
    let now: Date
    let onExpand: () -> Void
    var body: some View {
        let total = focus.end.timeIntervalSince(focus.start)
        let left = max(0, focus.end.timeIntervalSince(now))
        VStack(alignment: .leading, spacing: Space.s1) {
            Text("专注中 · \(focus.sphereName) · 还剩 \(Int((left / 60).rounded())) 分钟")
                .font(Theme.font(.caption)).foregroundStyle(Theme.dim).lineLimit(1)
            Text(focus.title ?? focus.sphereName).font(Theme.font(.body, .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
            if let s = focus.nextStep {
                Text("下一步（你写的）：\(s)").font(Theme.font(.caption)).foregroundStyle(Theme.dim).lineLimit(1)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.07))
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
