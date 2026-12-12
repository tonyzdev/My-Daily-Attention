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
            if model.backend == .codex && !model.codexOK { Chip(text: "Codex 异常", color: Theme.now).help(model.codexStatus) }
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
        .background(Capsule().fill(Color.white.opacity(0.07)))
    }
}

struct RightColumn: View {
    let model: AppModel
    let snap: TodaySnapshot
    @AppStorage("widget.barLegendSeen") private var legendSeen = false
    /// Bottom edge of the visible part of the card list (for the "下面还有 N 条" cue).
    @State private var cardFrames: [String: CGRect] = [:]
    @GestureState private var moveTarget: String?
    @State private var visibleCards: Set<String> = []
    @State private var scrollBottom: CGFloat = .infinity
    /// Natural heights of the scrolling parts, so each takes no more than its content.
    @State private var cardsH: CGFloat = 0
    @State private var checksH: CGFloat = 0
    var body: some View {
        // Record of the viewed day (follows the left timeline); proposals, checks, shelf and paste box are "now".
        let day = model.timelineSnapshot(today: snap)
        let off = model.viewOffset
        let cards = off == 0 ? model.orderedCards(day.active) : Self.cards(day: day, off: off)
        let current = off == 0 ? cards.first(where: { $0.isCurrent }) : nil
        let untouched = off == 0 ? [] : day.active.filter { c in !cards.contains { $0.id == c.id } }
        // An archived line's undo sits in its old slot for a few seconds, then the slot collapses.
        // Any day: on another day (or for a step whose card isn't in view) the slot goes to the top of the list.
        let slot: (index: Int, color: String, offer: AppModel.UndoOffer)? = {
            guard let u = model.undo else { return nil }
            switch u.place {
            case let .card(i, color): return (off == 0 ? min(i, cards.count) : 0, color, u)
            case let .step(id):
                return cards.contains { $0.doneSteps.contains { $0.id == id } } ? nil : (0, "s3", u)
            case let .line(id):   // right under the line's card, where its 认领 row was
                guard let j = cards.firstIndex(where: { $0.id == id }) else { return (0, "s3", u) }
                return (j + 1, cards[j].colorToken, u)
            }
        }()
        let rows = cards.count + (slot == nil ? 0 : 1)
        // Cards whose middle is below the visible part of the list (the undo slot isn't a card). Derived on every
        // render, so it is right after a card is archived even though the scroll position didn't move.
        let pitch = WidgetGrid.cardHeight + WidgetGrid.cardGap
        let below = (0..<rows).filter { $0 != slot?.index && CGFloat($0) * pitch + WidgetGrid.cardHeight / 2 > scrollBottom + 0.5 }.count
        // Two groups and one gap between them: stats → cards → checks/proposals at the top; folds → log → paste box
        // at the bottom. An open fold list grows upward into the gap.
        VStack(alignment: .leading, spacing: Space.s3) {
            let stats = off > 0 ? ["—", "—", "—"]
                : [Fmt.hours(day.stats.atComputerSeconds), Fmt.minutes(day.stats.longestRunSeconds), "\(day.stats.switches)"]
            HStack(spacing: Space.s2) {
                StatTile(value: stats[0], label: "在电脑前")
                StatTile(value: stats[1], label: "最长连续段")
                StatTile(value: stats[2], label: "工作线切换")
            }
            // Digits roll to the new value (day switch, or the live minute ticking over), rolling the way the day moved.
            .contentTransition(.numericText(countsDown: model.lastShift < 0))
            .animation(Motion.settle, value: stats)
            ScrollViewReader { proxy in
                VStack(alignment: .leading, spacing: Space.s2) {
                    HStack(spacing: Space.s2) {
                        Text(off == 0 ? "活跃工作线 \(cards.count)/\(SphereStore.maxActive)" : off > 0 ? "排了计划的工作线 \(cards.count)" : "这天的工作线 \(cards.count)")
                            .fixedSize().foregroundStyle(Theme.faint)
                        if below > 0 { Text("下面还有 \(below) 条").foregroundStyle(Theme.faint) }
                        Spacer(minLength: 0)
                        if let current, !visibleCards.contains(current.id) {
                            Button {
                                withAnimation(Motion.settle) { proxy.scrollTo(current.id, anchor: .center) }
                            } label: {
                                HStack(spacing: Space.s1) {
                                    Text(current.name).truncationMode(.middle)
                                    Image(systemName: "arrow.up.right")
                                }
                            }
                            .buttonStyle(.plain).foregroundStyle(Theme.sphere(current.colorToken))
                            .help("定位当前工作线 · \(current.name)")
                            .accessibilityLabel("定位当前工作线，\(current.name)")
                        }
                    }
                    .font(Theme.font(.caption)).lineLimit(1)
                    if !legendSeen, !cards.isEmpty {
                        // First use: what the bar means (replaces the old "计划 ┃ 实际" header).
                        BarLegend { legendSeen = true }.padding(.leading, WidgetGrid.textX)   // on the 220 line, above the bars
                    }
                    // More than three: the list shows half of the fourth card, so it's plain there's more below.
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: WidgetGrid.cardGap) {
                            // One scale for every card: the day's largest actual or plan.
                            let scale = cards.map { max($0.actualSeconds, $0.plannedSeconds) }.max() ?? 0
                            ForEach(Array(cards.enumerated()), id: \.element.id) { i, card in
                                if let slot, slot.index == i { UndoSlotRow(offer: slot.offer, color: slot.color) { model.performUndo(slot.offer.id) } }
                                SphereCardView(model: model, card: card, isToday: off == 0, scale: scale, appearIndex: i,
                                               frames: cardFrames, moveTarget: $moveTarget)
                                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("workLines")) } action: { frame in
                                        cardFrames[card.id] = frame
                                    }
                                    .overlay {
                                        if moveTarget == card.id {
                                            RoundedRectangle(cornerRadius: Space.card)
                                                .strokeBorder(Theme.ink.opacity(0.75), lineWidth: 1)
                                                .allowsHitTesting(false)
                                        }
                                    }
                                    .id(card.id)
                                    .onScrollVisibilityChange(threshold: 0.75) { visible in
                                        if visible { visibleCards.insert(card.id) }
                                        else { visibleCards.remove(card.id) }
                                    }
                                    .onDisappear { visibleCards.remove(card.id); cardFrames[card.id] = nil }
                                    // One after another, from the side the timeline slid in from.
                                    .modifier(StaggerIn(index: i, from: model.lastShift))
                                // Earlier time of today that may be this line's (suggested; nothing moves without 认领).
                                if off == 0, let sug = snap.claims.first(where: { $0.sphereId == card.id }) {
                                    ClaimRow(model: model, suggestion: sug, lineName: card.name, color: Theme.sphere(card.colorToken))
                                        .padding(.top, -Space.s1)   // 4 from its card, not the 8 between cards
                                        .transition(.opacity)
                                }
                            }
                            if let slot, slot.index == cards.count { UndoSlotRow(offer: slot.offer, color: slot.color) { model.performUndo(slot.offer.id) } }
                            if !untouched.isEmpty {
                                Text((off > 0 ? "没排计划：" : "那天没碰：") + untouched.map(\.name).joined(separator: "、"))
                                    .font(Theme.font(.caption)).foregroundStyle(Theme.faint).lineLimit(2)
                            }
                        }
                        .coordinateSpace(name: "workLines")
                        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: cards)
                        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: slot?.offer.id)
                        .id(off)   // a new day is a new list: its cards enter (staggered) instead of morphing in place
                        .background(WindowDragArea()).movesWindow()   // inside the scroll view, the outer drag area can't be reached
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.containerSize.height } action: { _, b in scrollBottom = b }
                    .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, h in cardsH = h }
                    .modifier(FadesOverflow())
                    // Natural height, growing into all the free space above the bottom group; scrolls only when the
                    // window can't fit every card. In a short window it gives way last.
                    .frame(minHeight: min(cardsH, WidgetGrid.cardHeight), maxHeight: cardsH)
                }
            }
            .layoutPriority(3)   // on the stack the column sees: cards give way last
            if off == 0, snap.active.isEmpty {
                Text(snap.proposed.isEmpty ? "还没有活跃工作线。粘贴内容后，AI 会提议工作线，由你确认。" : "还没有活跃工作线。确认下面 AI 提议的线后，它会出现在这里。")
                    .font(Theme.font(.body)).foregroundStyle(Theme.faint)
            }
            Spacer(minLength: 0)   // the only blank area in the column
            // Checks and proposals sit with the bottom group (above the shelf). Natural height while there's room; in a short window they scroll (after the log
            // has given up rows) so the paste box is never cut.
            let due = off == 0 ? snap.upcoming.filter { $0.kind == "remind" && (model.isDemo ? $0.due <= snap.now : model.dueReminderIDs.contains($0.id)) } : []
            if !due.isEmpty || !snap.checks.isEmpty || !snap.proposed.isEmpty {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: Space.s3) {
                        if !due.isEmpty { DueRemindersCard(model: model, reminders: due, now: snap.now) }
                        ForEach(snap.checks) { CheckRow(model: model, check: $0) }
                        if !snap.proposed.isEmpty { ProposalPager(model: model, proposals: snap.proposed) }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, h in checksH = h }
                .modifier(FadesOverflow())
                .frame(minHeight: min(checksH, 48), maxHeight: checksH)
                .layoutPriority(2)
            }
            ShelfBar(model: model, snap: snap, isToday: off == 0)
                .layoutPriority(1)   // an open list takes the gap; past that it scrolls (≥ 2 rows) before the log shrinks
            CaptureArea(model: model, snap: snap, day: day, isToday: off == 0)
                .layoutPriority(1.5)   // the log gives up rows before checks scroll; the paste box itself never shrinks
        }
        .padding(Space.margin)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Today: the active lines. Another day: every line that had plan, activity or a ticked step that day
    /// (incl. since-shelved or completed ones), most time first; planned-but-untouched lines stay (that's the mismatch).
    static func cards(day: TodaySnapshot, off: Int) -> [SphereCard] {
        if off == 0 { return day.active }
        let all = (day.active + day.dayLines).filter { $0.plannedSeconds > 0 || $0.actualSeconds > 0 || !$0.doneSteps.isEmpty }
        return all.sorted { off > 0 ? $0.plannedSeconds > $1.plannedSeconds : ($0.actualSeconds, $0.plannedSeconds) > ($1.actualSeconds, $1.plannedSeconds) }
    }
}

/// "▭ 计划  ▬ 实际 · 知道了": shown until dismissed.
struct BarLegend: View {
    let onDismiss: () -> Void
    var body: some View {
        HStack(spacing: Space.s1) {
            RoundedRectangle(cornerRadius: 3).strokeBorder(Color.white.opacity(0.45), lineWidth: 1).frame(width: 16, height: 8)
            Text("计划")
            RoundedRectangle(cornerRadius: 2).fill(Theme.dim).frame(width: 16, height: 4).padding(.leading, Space.s1)
            Text("实际")
            Spacer(minLength: 0)
            Button("知道了", action: onDismiss).buttonStyle(MiniButton(color: Theme.faint))
        }
        .font(Theme.font(.caption)).foregroundStyle(Theme.faint)
    }
}

/// Only transient offers get a countdown. The clock belongs to the action, so
/// moving between the card and the fallback row cannot restart the animation.
private struct TimedUndoButton: View {
    let offer: AppModel.UndoOffer
    let tint: Color
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button("撤销", action: action)
            .buttonStyle(MiniButton(color: Theme.ink))
            .overlay {
                TimelineView(.animation(minimumInterval: reduceMotion ? 1 : max(1.0 / 30, offer.seconds / 180))) { _ in
                    let remaining = offer.fractionRemaining
                    let rim = Capsule(style: .circular).inset(by: 0.75)
                    ZStack {
                        rim.stroke(tint.opacity(0.2), lineWidth: 1)
                        rim.trim(from: 0, to: remaining)
                            .stroke(tint, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                        if !reduceMotion && remaining > 0 {
                            rim.trim(from: max(0, remaining - 0.045), to: remaining)
                                .stroke(.white, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                                .shadow(color: tint, radius: 2)
                        }
                    }
                    .transaction { $0.animation = nil }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .padding(.trailing, Space.margin)
    }
}

/// An archived line's card slot for the few seconds its undo is offered: same 60pt box and 4pt bar at 188,
/// "「杂务」已完成并归档" at 200, 撤销 inset from the right. When the offer lapses the slot collapses.
struct UndoSlotRow: View {
    let offer: AppModel.UndoOffer
    let color: String
    let action: () -> Void
    var body: some View {
        let c = Theme.sphere(color)
        HStack(spacing: Space.s1) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(c.opacity(0.8)).frame(width: WidgetGrid.icon)
            Text(offer.text).foregroundStyle(Theme.dim).lineLimit(1)
            Spacer(minLength: Space.s2)
            TimedUndoButton(offer: offer, tint: c, action: action)
        }
        .font(Theme.font(.body))
        .padding(.leading, WidgetGrid.nameX)
        .frame(maxWidth: .infinity, minHeight: WidgetGrid.cardHeight, maxHeight: WidgetGrid.cardHeight)
        .background(c.opacity(0.06))
        .overlay(alignment: .leading) { Rectangle().fill(c.opacity(0.4)).frame(width: 4) }
        .clipShape(RoundedRectangle(cornerRadius: Space.card, style: .continuous))
        .transition(.opacity)
    }
}

/// A row framed like a line card: 4pt colour bar at 188, title at 200, details at 220.
struct BarredRow<Content: View>: View {
    let color: Color
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: Space.s1) { content() }
            .padding(.leading, WidgetGrid.nameX).padding(.trailing, Space.s2).padding(.vertical, Space.s2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.06))
            .overlay(alignment: .leading) { Rectangle().fill(color.opacity(0.8)).frame(width: 4) }
            .clipShape(RoundedRectangle(cornerRadius: Space.card, style: .continuous))
    }
}

/// Reminders whose time has come and that no system notification delivered (notifications off for the app),
/// all in one card: a bell header, then one 24pt row per reminder (text at 220, time, 1 小时后 / 知道了 flush right).
/// Each stays until 知道了 or 1 小时后.
struct DueRemindersCard: View {
    let model: AppModel
    let reminders: [ReminderItem]
    let now: Date
    /// Rows shown before "还有 N 条": many due at once shouldn't push everything else out of the column.
    static let shownRows = 3
    @State private var expanded = false
    var body: some View {
        let shown = expanded ? reminders : Array(reminders.prefix(Self.shownRows))
        BarredRow(color: Theme.sphere("s4")) {
            HStack(spacing: Space.s1) {
                Image(systemName: "bell").font(Theme.font(.body)).foregroundStyle(Theme.sphere("s4")).frame(width: WidgetGrid.icon)
                Text("到时间了").font(Theme.font(.title, .semibold)).foregroundStyle(Theme.ink).fixedSize()
                Text("\(reminders.count)").font(Theme.num(.caption)).foregroundStyle(Theme.dim).fixedSize()
                Spacer(minLength: Space.s2)
                if !model.notificationsAllowed {
                    // The explanation goes first when the header is short of room; the button stays.
                    ViewThatFits(in: .horizontal) {
                        Text("系统通知没开").font(Theme.font(.caption)).foregroundStyle(Theme.faint).lineLimit(1)
                        Color.clear.frame(width: 0)
                    }
                    Button("开启通知") { model.openNotificationSettings() }.buttonStyle(MiniButton(color: Theme.dim)).fixedSize()
                }
            }
            .frame(height: 16)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(shown) { r in DueReminderLine(model: model, reminder: r, now: now).transition(.opacity) }
                if reminders.count > Self.shownRows {
                    Button { withAnimation(Motion.snappy) { expanded.toggle() } } label: {
                        HStack(spacing: Space.s1) {
                            Text(expanded ? "收起" : "还有 \(reminders.count - Self.shownRows) 条")
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                                .rotationEffect(.degrees(expanded ? 180 : 0))
                        }
                        .font(Theme.font(.caption)).foregroundStyle(Theme.dim)
                        .frame(height: 20).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).pointerStyle(.link)
                }
            }
            .padding(.leading, WidgetGrid.textX - WidgetGrid.nameX)
            .animation(Motion.settle, value: reminders.map(\.id))
        }
    }
}

/// One due reminder: the text gets the room. Its time shows when it fits; 知道了 always shows, 1 小时后 appears on hover
/// (in the space the time used), so a narrow widget doesn't spend half the row on buttons.
struct DueReminderLine: View {
    let model: AppModel
    let reminder: ReminderItem
    let now: Date
    @State private var hover = false
    var body: some View {
        let when = reminder.condition ?? Fmt.when(reminder.due, now: now)
        HStack(spacing: Space.s2) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.s2) {
                    Text(reminder.text).lineLimit(1).fixedSize()
                    Text(when).font(Theme.num(.caption)).foregroundStyle(Theme.faint).lineLimit(1).fixedSize()
                }
                Text(reminder.text).lineLimit(1)
            }
            .font(Theme.font(.body)).foregroundStyle(Theme.ink)
            .help(reminder.text + " · " + when)
            Spacer(minLength: 0)
            if hover {
                Button("1 小时后") { model.snoozeReminder(reminder.id) }.buttonStyle(MiniButton(color: Theme.dim)).fixedSize()
                    .transition(.opacity)
            }
            Button("知道了") { model.acknowledgeReminder(reminder.id) }.buttonStyle(MiniButton(color: Theme.sphere("s4"))).fixedSize()
        }
        .frame(height: 24)
        .contentShape(Rectangle())
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
    }
}

/// "Is this line over?" — from what the user said, or the nightly review. Nothing changes until answered.
struct CheckRow: View {
    let model: AppModel
    let check: SphereCheck
    var body: some View {
        let title = switch check.kind {
        case "said_done": "你说「\(check.sphereName)」结束了"
        case "maybe_done": "「\(check.sphereName)」看起来已经完成了？"
        default: "「\(check.sphereName)」还在进行吗？"
        }
        BarredRow(color: Theme.dim) {
            Text(title).font(Theme.font(.title, .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
            VStack(alignment: .leading, spacing: Space.s1) {
                Text("依据：" + check.evidence).font(Theme.font(.caption)).foregroundStyle(Theme.faint).lineLimit(2)
                HStack(spacing: Space.s1) {
                    if check.kind == "stale" {
                        Button("在等") { model.answerCheck(check, .waiting) }.buttonStyle(MiniButton(color: Theme.dim))
                    }
                    Button("还在做") { model.answerCheck(check, .ongoing) }.buttonStyle(MiniButton(color: Theme.dim))
                    Button("搁置") { model.answerCheck(check, .shelved) }.buttonStyle(MiniButton(color: Theme.dim))
                    Spacer()
                    Button("完成归档") { model.answerCheck(check, .completed) }.buttonStyle(MiniButton(color: Theme.sphere("s3")))
                }
            }
            .padding(.leading, WidgetGrid.textX - WidgetGrid.nameX)
        }
    }
}

/// AI proposals one at a time, "1/4" with ‹ › to page; after 确认 / 不要 the next one slides in.
struct ProposalPager: View {
    let model: AppModel
    let proposals: [ProposedSphere]
    @State private var index = 0
    var body: some View {
        let i = min(index, proposals.count - 1)
        ProposalRow(model: model, proposal: proposals[i], position: i + 1, total: proposals.count) { step in
            index = (i + step + proposals.count) % proposals.count
        }
        .id(proposals[i].id)   // a fresh row (and rename state) per proposal
        .transition(.opacity)
        .animation(.easeOut(duration: 0.15), value: proposals[i].id)
    }
}

/// AI-proposed line: exists only after the user confirms (optionally renamed).
struct ProposalRow: View {
    let model: AppModel
    let proposal: ProposedSphere
    var position = 1
    var total = 1
    var onStep: (Int) -> Void = { _ in }
    @State private var name = ""
    @State private var editing = false
    var body: some View {
        BarredRow(color: Theme.sphere("s4")) {
            HStack(spacing: Space.s1) {
                if editing {
                    TextField("线名", text: $name).textFieldStyle(.plain).font(Theme.font(.title, .semibold))
                        .padding(.horizontal, Space.s1)
                        .background(RoundedRectangle(cornerRadius: Space.bar).fill(Color.black.opacity(0.25)))
                        .onSubmit { model.confirmSphere(proposal.id, name: name) }
                } else {
                    Text(proposal.name).font(Theme.font(.title, .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
                }
                Text("AI 提议的新线").font(Theme.font(.caption)).foregroundStyle(Theme.sphere("s4")).fixedSize()
                Spacer(minLength: 0)
                if total > 1 {
                    Button { onStep(-1) } label: { Image(systemName: "chevron.left") }.buttonStyle(MiniButton(color: Theme.dim))
                    Text("\(position)/\(total)").font(Theme.font(.caption)).monospacedDigit().foregroundStyle(Theme.dim).fixedSize()
                    Button { onStep(1) } label: { Image(systemName: "chevron.right") }.buttonStyle(MiniButton(color: Theme.dim))
                }
            }
            VStack(alignment: .leading, spacing: Space.s1) {
                if let r = proposal.reproposal {
                    Text(r).font(Theme.font(.caption)).foregroundStyle(Theme.dim).lineLimit(1)
                }
                if !proposal.evidence.isEmpty {
                    Text("依据：" + proposal.evidence.joined(separator: " · ")).font(Theme.font(.caption)).foregroundStyle(Theme.faint).lineLimit(1)
                }
                HStack(spacing: Space.s1) {
                    Button("不要") { model.rejectSphere(proposal.id) }.buttonStyle(MiniButton(color: Theme.faint))
                        .help("这次不要；之后有足够多的新活动时可能再提")
                    Button("别再提") { model.rejectSphere(proposal.id, forever: true) }.buttonStyle(MiniButton(color: Theme.faint))
                        .help("不要，以后相近的名字也不再提议")
                    Button(editing ? "确认改名" : "改名") {
                        if editing { model.confirmSphere(proposal.id, name: name) } else { name = proposal.name; editing = true }
                    }.buttonStyle(MiniButton(color: Theme.dim))
                    Spacer()
                    if !editing { Button("确认") { model.confirmSphere(proposal.id, name: nil) }.buttonStyle(MiniButton(color: Theme.sphere("s4"))) }
                }
            }
            .padding(.leading, WidgetGrid.textX - WidgetGrid.nameX)
        }
    }
}

struct MiniButton: ButtonStyle {
    var color: Color
    func makeBody(configuration: Configuration) -> some View {
        Body(label: configuration.label, color: color, pressed: configuration.isPressed)
    }
    /// Hover: brighter text and fill, pointing-hand cursor, so it reads as clickable.
    private struct Body<L: View>: View {
        let label: L
        let color: Color
        let pressed: Bool
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            let on = hover && enabled
            label.font(Theme.font(.caption)).foregroundStyle(on ? Theme.ink : color)
                .padding(.horizontal, Space.s2).frame(height: 16)
                .background(Capsule().fill(Color.white.opacity(pressed ? 0.2 : on ? 0.14 : 0.07)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(on ? 0.18 : 0), lineWidth: 1))
                .contentShape(Capsule())
                .onHover { hover = $0 }
                .pointerStyle(enabled ? .link : nil)
                .animation(.easeOut(duration: 0.12), value: on)
        }
    }
}

/// Hover feedback for plain buttons (shelf segments): faint fill + pointing hand.
struct HoverHighlight: ViewModifier {
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    func body(content: Content) -> some View {
        content
            .background(Capsule().fill(Color.white.opacity(hover && enabled ? 0.06 : 0)))
            .onHover { hover = $0 }
            .pointerStyle(enabled ? .link : nil)
            .animation(.easeOut(duration: 0.12), value: hover)
    }
}

struct SectionLabel: View {
    let left: String
    var right: String?
    var body: some View {
        HStack {
            Text(left)
            Spacer()
            if let right { Text(right) }
        }
        .font(Theme.font(.caption)).foregroundStyle(Theme.faint)
    }
}

/// Stat block: radius 8, padding 8 / 12, value 20 + label 11. Shared by the widget and the morning report.
struct StatTile: View {
    /// Width of one tile in the widget's three-up row: (328 − 2 × 8) / 3.
    static let width: CGFloat = 104
    let value: String, label: String
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value).font(Theme.stat()).foregroundStyle(Theme.ink)
            Text(label).font(Theme.font(.caption)).foregroundStyle(Theme.faint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Space.s3).padding(.vertical, Space.s2)
        .background(RoundedRectangle(cornerRadius: Space.card, style: .continuous).fill(Color.white.opacity(0.04)))
    }
}

/// Fixed three rows, 60 high: name (200) / next step, else the latest ticked step, else empty (icon 200, text 220) /
/// progress bar (220) with "计划 · 估计" inset from the card edge by 12pt.
struct SphereCardView: View {
    let model: AppModel
    let card: SphereCard
    var isToday = true
    /// Seconds that fill the whole bar (shared by all cards in the list).
    var scale: Double = 0
    /// Position in the list when it entered, so its bar draws in on the same beat as the card.
    var appearIndex = 0
    let frames: [String: CGRect]
    let moveTarget: GestureState<String?>

    private func target(at point: CGPoint) -> String? {
        frames.first { $0.key != card.id && $0.value.insetBy(dx: 0, dy: -WidgetGrid.cardGap / 2).contains(point) }?.key
    }

    @State private var hovering = false
    @State private var menuID: ObjectIdentifier?
    @State private var dropTarget = false
    /// Renaming in place (right-click → 改名): Enter or clicking away saves, Esc cancels.
    @State private var renaming = false
    @State private var newName = ""
    @State private var editingBrief = false
    @FocusState private var nameFocused: Bool
    /// A step of this card whose undo is on offer right now.
    var undoneStep: DoneStep? {
        guard case let .step(id) = model.undo?.place else { return nil }
        return card.doneSteps.first { $0.id == id }
    }
    var body: some View {
        let c = Theme.sphere(card.colorToken)
        let current = isToday && card.isCurrent
        VStack(alignment: .leading, spacing: Space.s1) {
            HStack(spacing: Space.s2) {
                if renaming {
                    // ↵ or ✓ saves, Esc or ✕ cancels, a click anywhere else saves (the widget panel doesn't take the
                    // field's focus away on such a click, so it is watched for directly).
                    HStack(spacing: Space.s1) {
                        TextField("线名", text: $newName).textFieldStyle(.plain).font(Theme.font(.title, .semibold))
                            .foregroundStyle(Theme.ink)
                            .padding(.horizontal, Space.s1)
                            .background(RoundedRectangle(cornerRadius: Space.bar).fill(Color.black.opacity(0.25)))
                            .focused($nameFocused)
                            .onSubmit { commitRename() }
                            .onExitCommand { renaming = false }
                            .onChange(of: nameFocused) { _, f in if !f, renaming { commitRename() } }
                            .onAppear { nameFocused = true }
                        Button { commitRename() } label: { Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)) }
                            .buttonStyle(MiniButton(color: Theme.sphere("s3"))).help("保存（↵）")
                        Button { renaming = false } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)) }
                            .buttonStyle(MiniButton(color: Theme.faint)).help("取消（Esc）")
                    }
                    .onClickOutside { if renaming { commitRename() } }
                } else {
                    Text(card.name).font(Theme.font(.title, .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
                        .accessibilityLabel(Text("当前工作线，\(card.name)"), isEnabled: current)
                }
                if isToday, !renaming {
                    if model.lineOrder.pinned.contains(card.id) {
                        Image(systemName: "pin.fill").font(.caption2).foregroundStyle(Theme.dim).help("已置顶")
                    }
                    if let phase = model.projects.events.first(where: {
                        model.projects.bindings[$0.folder] == card.id && ($0.phase == .decision || $0.phase == .blocked)
                    })?.phase {
                        Text(phase.label).font(Theme.font(.caption))
                            .foregroundStyle(phase == .blocked ? Theme.now : Theme.sphere("s4")).fixedSize()
                    }
                }
                if current, let snap = model.snapshot {
                    let related = RelatedNotes.matches(snap, card: card)
                    if !related.isEmpty { RelatedNotesButton(model: model, card: card, items: related) }
                }
                if card.claimedSeconds >= 60 {
                    Text("含追溯 \(Fmt.minutes(card.claimedSeconds))").font(Theme.font(.caption)).foregroundStyle(Theme.dim)
                        .padding(.horizontal, Space.s1).background(Capsule().fill(Color.white.opacity(0.07)))
                        .help("其中 \(Fmt.minutes(card.claimedSeconds)) 是确认这条线后，从今天早些时候认领来的（右键可撤销）")
                }
                if card.status != "active" {
                    Text(card.status == "archived" ? "已完成" : card.status == "shelved" ? "已搁置" : "待确认")
                        .font(Theme.font(.caption)).foregroundStyle(Theme.dim)
                        .padding(.horizontal, Space.s1).background(Capsule().fill(Color.white.opacity(0.07)))
                }
                if isToday, !renaming {
                    Spacer(minLength: 0)
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 11)).foregroundStyle(Theme.dim)
                        .frame(width: 24, height: 18).contentShape(Rectangle())
                        .highPriorityGesture(
                            DragGesture(minimumDistance: 3, coordinateSpace: .named("workLines"))
                                .updating(moveTarget) { value, targetID, _ in
                                    targetID = target(at: value.location)
                                }
                                .onEnded { value in
                                    if let id = target(at: value.location) {
                                        model.lineOrder.move(card.id, to: id)
                                    }
                                }
                        )
                        .help("拖到另一张卡片排序，跨组时跟随目标的置顶状态")
                        .accessibilityLabel("拖动调整工作线顺序")
                }
            }
            .frame(height: 16)
            Group {
                if isToday, let waiting = model.snapshot?.briefs[card.id]?.waiting, !waiting.isEmpty {
                    Button("等待 · " + waiting) { editingBrief = true }.buttonStyle(.plain).lineLimit(1).help(waiting)
                } else if let d = undoneStep, let offer = model.undo {
                    // Just ticked: the step stays on its row with 撤销 until the offer lapses.
                    DoneStepRow(step: d, color: c, offer: offer) { model.performUndo(offer.id) }.transition(.opacity)
                } else if isToday, let step = card.nextStep, let sid = card.nextStepID {
                    StepRow(model: model, stepID: sid, text: step, color: c).id(sid)
                        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .opacity))
                } else if let d = card.doneSteps.last {
                    DoneStepRow(step: d, color: c).transition(.opacity)
                } else {
                    Text(isToday ? model.snapshot?.briefs[card.id]?.goal ?? "" : "")
                        .font(Theme.font(.caption)).foregroundStyle(Theme.dim).lineLimit(1)
                }
            }
            .frame(height: 16)
            HStack(spacing: Space.s2) {
                PlanActualBar(planned: card.plannedSeconds, actual: card.actualSeconds, runs: card.runSeconds,
                              scale: max(scale, card.actualSeconds, card.plannedSeconds), color: c)
                    .modifier(DrawIn(delay: Motion.delay(appearIndex)))
                CardNumbers(card: card)
                    .contentTransition(.numericText())
                    .frame(width: WidgetGrid.numbersWidth, alignment: .trailing)
                    .padding(.trailing, Space.margin)
            }
            .padding(.leading, WidgetGrid.textX - WidgetGrid.nameX)
            .frame(height: 12)
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: card.doneSteps)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: card.nextStepID)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: undoneStep?.id)
        .animation(Motion.settle, value: card.actualSeconds)   // the bar grows and the numbers roll as time accrues
        .padding(.leading, WidgetGrid.nameX).padding(.vertical, Space.s1)
        .frame(maxWidth: .infinity, minHeight: WidgetGrid.cardHeight, maxHeight: WidgetGrid.cardHeight, alignment: .topLeading)
        .background(dropTarget ? Theme.sphere("s4").opacity(0.18) : current ? c.opacity(0.10) : .clear)
        .overlay {
            let shape = RoundedRectangle(cornerRadius: Space.card, style: .continuous)
            shape.fill(c.opacity(menuID != nil ? 0.16 : hovering ? 0.045 : 0))
                .overlay(shape.strokeBorder(c.opacity(menuID != nil ? 0.95 : hovering ? 0.35 : 0), lineWidth: 1.5))
                .allowsHitTesting(false)
                .animation(.easeOut(duration: 0.12), value: hovering)
                .animation(.easeOut(duration: 0.12), value: menuID)
        }
        .onHover { hovering = $0 }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { note in
            guard hovering, menuID == nil, let menu = note.object as? NSMenu else { return }
            menuID = ObjectIdentifier(menu)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { note in
            guard let menu = note.object as? NSMenu, menuID == ObjectIdentifier(menu) else { return }
            menuID = nil
        }
        .overlay(alignment: .leading) { Rectangle().fill(c).frame(width: 4) }
        .clipShape(RoundedRectangle(cornerRadius: Space.card, style: .continuous))
        .opacity(card.status == "active" ? 1 : 0.75)
        .contentShape(Rectangle())
        .gesture(TapGesture().onEnded {
            model.projects.show(model, sphere: card.id)
        }, isEnabled: isToday && !renaming)
        .allowsWindowActivationEvents()
        .help("最长连续 \(Fmt.minutes(card.longestRunSeconds)) · " + (isToday ? "单击查看工作线与 Agent，右键更多操作" : "右键更多操作"))
        .popover(isPresented: $editingBrief) { BriefEditor(model: model, card: card) }
        .contextMenu {
            if isToday {
                Button(model.lineOrder.pinned.contains(card.id) ? "取消置顶" : "置顶") {
                    model.lineOrder.togglePin(card.id)
                }
                let ids = model.lineOrder.displayed
                if let i = ids.firstIndex(of: card.id) {
                    if i > 0 { Button("上移") { model.lineOrder.move(card.id, to: ids[i - 1]) } }
                    if i + 1 < ids.count { Button("下移") { model.lineOrder.move(card.id, to: ids[i + 1]) } }
                }
            }
            if isToday { Button("项目记忆与 Agent…") { model.projects.show(model, sphere: card.id) } }
            if isToday { Button("目标与等待…") { editingBrief = true } }
            Button("改名") { newName = card.name; renaming = true }
            if card.status == "active" || card.status == "shelved" {
                Button("完成这条线（归档）") { model.completeSphere(card.id, name: card.name) }
            }
            if card.status == "active" { Button("搁置这条线") { model.shelveSphere(card.id) } }
            if isToday, card.claimedSeconds > 0 { Button("撤销追溯的 \(Fmt.minutes(card.claimedSeconds))") { model.undoClaim(sphereID: card.id, name: card.name) } }
        }
        // Drop a shelved line here: it comes in, this one goes to the shelf.
        .dropDestination(for: String.self) { ids, _ in
            guard isToday, let id = ids.first?.replacingOccurrences(of: "sphere:", with: ""), ids.first?.hasPrefix("sphere:") == true else { return false }
            model.activateSphere(id, replacing: card.id); return true
        } isTargeted: { dropTarget = isToday && $0 }
    }
    private func commitRename() {
        renaming = false
        let n = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty, n != card.name { model.renameSphere(card.id, to: n) }
    }
}

/// "之前 10:20–11:05 在飞书「增长组」，可能属于这条线 · 共 42m · 认领 / 不要", under the line's card. Same keylines as a
/// card: chevron in the 200 column, text on the 220 line, buttons flush with 516; spacing and type from the grid.
/// Expands to the individual stretches (time · place · reason), also on 220.
struct ClaimRow: View {
    let model: AppModel
    let suggestion: ClaimSuggestion
    let lineName: String
    let color: Color
    @State private var open = CommandLine.arguments.contains("--demo-claim-open")   // demo screenshots only
    var body: some View {
        let places = Set(suggestion.items.map(\.place)).count
        VStack(alignment: .leading, spacing: Space.s1) {
            HStack(alignment: .center, spacing: Space.s2) {
                Button { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } } label: {
                    HStack(alignment: .firstTextBaseline, spacing: Space.s1) {
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                            .rotationEffect(.degrees(open ? 90 : 0)).frame(width: WidgetGrid.icon)
                        VStack(alignment: .leading, spacing: 0) {
                            Text("之前 \(Fmt.hm(suggestion.start))–\(Fmt.hm(suggestion.end)) 在\(suggestion.mainPlace)\(places > 1 ? " 等 \(places) 处" : "")")
                                .font(Theme.font(.body)).foregroundStyle(Theme.ink).lineLimit(1)
                            (Text("可能属于这条线 · 共 ") + Text(Fmt.minutes(suggestion.totalSeconds)).foregroundStyle(Theme.ink)
                             + Text(" · \(suggestion.items.count) 段"))
                                .lineLimit(1)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(open ? "收起" : "展开看每一段")
                Spacer(minLength: Space.s1)
                Button("不要") { model.dismissClaim(suggestion) }.buttonStyle(MiniButton(color: Theme.faint))
                Button("认领") { model.claim(suggestion, lineName: lineName) }.buttonStyle(MiniButton(color: Theme.ink))
            }
            if open {
                // Every stretch on one full line, in aligned columns; a row wider than the card scrolls sideways.
                let mixed = Set(suggestion.items.map(\.currentlyIn)).count > 1
                ScrollView(.horizontal) {
                    Grid(alignment: .leading, horizontalSpacing: Space.s2, verticalSpacing: Space.s1) {
                        ForEach(suggestion.items, id: \.start) { it in
                            GridRow {
                                Text("\(Fmt.hm(Date(timeIntervalSince1970: it.start)))–\(Fmt.hm(Date(timeIntervalSince1970: it.end)))")
                                    .font(Theme.num(.caption)).foregroundStyle(Theme.dim)
                                Text(it.place).foregroundStyle(Theme.dim)
                                Text(it.reason).foregroundStyle(Theme.faint).help("现记在 \(it.currentlyIn)")
                                // Where it sits now, when the stretches don't all sit in the same place.
                                if mixed { Text("现记在 \(it.currentlyIn)").foregroundStyle(Theme.faint) }
                            }
                            .lineLimit(1).fixedSize()
                        }
                    }
                    .padding(.trailing, Space.s2)
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .padding(.leading, WidgetGrid.textX - WidgetGrid.nameX)
            }
        }
        .font(Theme.font(.caption)).foregroundStyle(Theme.dim)
        .padding(.leading, WidgetGrid.nameX).padding(.trailing, Space.s2).padding(.vertical, Space.s2)
        .frame(maxWidth: .infinity, alignment: .leading)
        // A tint only, no frame: it reads as belonging to the card above without boxing it in.
        .background(RoundedRectangle(cornerRadius: Space.card, style: .continuous).fill(color.opacity(0.08)))
    }
}

/// "计划 1h · 实际 1.8h +0.8h": overrun is said in words.
struct CardNumbers: View {
    let card: SphereCard
    var body: some View {
        HStack(spacing: 0) {
            if card.plannedSeconds > 0 { Text("计划 \(Fmt.hours(card.plannedSeconds)) · ") }
            Text("估计 ")
            Text(Fmt.hours(card.actualSeconds)).foregroundStyle(Theme.dim)
            if card.plannedSeconds > 0, card.actualSeconds - card.plannedSeconds >= 180 {
                Text(" +" + Fmt.hours(card.actualSeconds - card.plannedSeconds)).foregroundStyle(Theme.now).fontWeight(.semibold)
            }
        }
        .font(Theme.num(.caption)).foregroundStyle(Theme.faint).lineLimit(1)
    }
}

/// An open next step: click the circle → it fills with a tick, the text is struck through, then it is completed
/// (an undo bar appears for a few seconds). Icon in the 200 column, text at 220.
struct StepRow: View {
    let model: AppModel
    let stepID: String
    let text: String
    let color: Color
    @State private var ticked = false
    @State private var hover = false
    var body: some View {
        HStack(spacing: Space.s1) {
            Button {
                guard !ticked else { return }
                withAnimation(.spring(response: 0.25, dampingFraction: 0.6)) { ticked = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { model.completeStep(stepID, text: text) }
            } label: {
                Image(systemName: ticked ? "checkmark.circle.fill" : "circle")
                    .font(Theme.font(.body))
                    .foregroundStyle(ticked ? color : hover ? Theme.ink : Theme.faint)
                    .scaleEffect(ticked ? 1.15 : 1)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: WidgetGrid.icon, height: WidgetGrid.icon).contentShape(Rectangle())
            }
            .buttonStyle(.plain).onHover { hover = $0 }.help("做完了，勾掉")
            Text("下一步：\(text)").font(Theme.font(.body)).foregroundStyle(ticked ? Theme.faint : Theme.dim)
                .strikethrough(ticked, color: Theme.faint).lineLimit(1)
        }
    }
}

struct DoneStepRow: View {
    let step: DoneStep
    let color: Color
    var offer: AppModel.UndoOffer? = nil
    var onUndo: (() -> Void)? = nil
    var body: some View {
        HStack(spacing: Space.s1) {
            Image(systemName: "checkmark.circle.fill").font(Theme.font(.body)).foregroundStyle(color.opacity(0.8))
                .frame(width: WidgetGrid.icon, height: WidgetGrid.icon)
            Text(step.text).font(Theme.font(.body)).strikethrough(true, color: Theme.faint).foregroundStyle(Theme.faint).lineLimit(1)
            Text(Fmt.hm(step.at) + (step.saidEntryID != nil ? " · 你说的" : "")).font(Theme.num(.caption)).foregroundStyle(Theme.faint.opacity(0.8)).fixedSize()
            if let offer, let onUndo {
                Spacer(minLength: Space.s2)
                TimedUndoButton(offer: offer, tint: color, action: onUndo)
            }
        }
    }
}

/// Plan vs actual on the list's shared scale. Actual is one continuous bar made of the line's stretches in
/// time order: the longer a stretch ran unbroken, the more solid its colour (fragments are faint). Each
/// stretch holds its colour over its middle 40% and blends into the next. Plan is an outline box 2pt outside
/// the bar, so its corner is concentric with the bar's (4 + 2 = 6).
struct PlanActualBar: View {
    let planned: Double, actual: Double, runs: [Double], scale: Double, color: Color
    /// A stretch this long (or longer) is drawn fully opaque.
    static let solidRunMinutes: Double = 30
    static func opacity(_ seconds: Double) -> Double { 0.18 + 0.82 * min(1, seconds / 60 / solidRunMinutes) }
    static let height: CGFloat = 8

    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let unit = scale > 0 ? w / scale : 0
            ZStack(alignment: .leading) {
                if actual > 0 {
                    // A sliver stays visible as a short bar, not a dot.
                    let aw = min(w, max(4, actual * unit))
                    RoundedRectangle(cornerRadius: min(Space.bar, aw / 2))
                        .fill(LinearGradient(stops: stops, startPoint: .leading, endPoint: .trailing))
                        .frame(width: aw, height: Self.height)
                }
                if planned > 0 {
                    RoundedRectangle(cornerRadius: Space.bar + 2)
                        .strokeBorder(Color.white.opacity(0.45), lineWidth: 1)
                        .frame(width: max(Space.s3, min(w, planned * unit)), height: Self.height + 4)
                }
            }
            .frame(height: g.size.height)
        }
        .frame(height: Self.height + 4)
    }

    private var stops: [Gradient.Stop] {
        let total = runs.reduce(0, +)
        guard total > 0, runs.count > 1 else {
            let c = color.opacity(Self.opacity(runs.first ?? actual))
            return [.init(color: c, location: 0), .init(color: c, location: 1)]
        }
        var x = 0.0, out: [Gradient.Stop] = []
        for r in runs {
            let c = color.opacity(Self.opacity(r))
            out.append(.init(color: c, location: (x + r * 0.3) / total))
            out.append(.init(color: c, location: (x + r * 0.7) / total))
            x += r
        }
        return out
    }
}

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

/// Show only whole entries inline. All recent entries remain available in the popover.
struct CaptureArea: View {
    let model: AppModel
    let snap: TodaySnapshot
    /// The viewed day: its pasted material is listed; the box always pastes into today.
    var day: TodaySnapshot
    var isToday = true
    @State private var showRecent = false
    @State private var draft = ""
    @FocusState private var boxFocused: Bool
    @State private var boxHover = false

    private func summary(_ r: TidiedItem) -> Text {
        if let step = r.completed.first {
            return Text("✓ 完成「\(step.text)」").foregroundColor(Theme.sphere("s3"))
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
        if let t = r.remindAt { append("  提醒 \(Fmt.when(t, now: snap.now))", Theme.sphere("s4")) }
        if let t = r.dueAt { append("  截止 \(Fmt.when(t, now: snap.now))", Theme.now) }
        if !r.contentRead { append("  未读到内容", Theme.now) }
        return Text(text)
    }

    private func row(_ r: TidiedItem, detailed: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
            Text(Fmt.hm(r.at)).font(Theme.num(.caption)).foregroundStyle(Theme.dim).fixedSize()
            VStack(alignment: .leading, spacing: Space.s1) {
                summary(r)
                if let answer = r.answer {
                    Text(answer).foregroundStyle(Theme.sphere("s1"))
                }
            }
            .lineLimit(detailed ? nil : 1)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if isToday, r.completed.count == 1, let step = r.completed.first {
                Button("撤销") { model.reopenStep(step.id) }.buttonStyle(MiniButton(color: Theme.dim))
            }
        }
        .font(Theme.font(detailed ? .body : .caption))
        .foregroundStyle(Theme.ink.opacity(0.85))
    }

    private func recentRows(_ count: Int) -> some View {
        VStack(alignment: .leading, spacing: Space.s1) {
            ForEach(day.recent.prefix(count).reversed()) { item in
                row(item, detailed: false)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var history: some View {
        Button { showRecent.toggle() } label: {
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
            .presentationBackground(Theme.glass).preferredColorScheme(.dark)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s1) {
            Rectangle().fill(Theme.line).frame(height: 1).padding(.horizontal, -Space.margin)
            if !day.recent.isEmpty {
                ViewThatFits(in: .vertical) {
                    recentRows(day.recent.count)
                    if day.recent.count > 2 { recentRows(2) }
                    if day.recent.count > 1 { recentRows(1) }
                    Color.clear.frame(height: 0)
                }
            } else if !isToday {
                Text("这天没有粘贴的内容").font(Theme.font(.caption)).foregroundStyle(Theme.dim)
            }
            if let e = model.inboxError { Text(e).font(Theme.font(.caption)).foregroundStyle(Theme.now).lineLimit(2) }
            let dropping = model.dropTargeted
            let active = boxFocused || !draft.isEmpty
            HStack(spacing: Space.s1) {
                if !day.recent.isEmpty { history }
                HStack(spacing: Space.s1) {
                    Image(systemName: "square.and.pencil").font(.caption).foregroundStyle(Theme.dim)
                    TextField(isToday ? "输入或粘贴…" : "粘贴到今天…", text: $draft, axis: .vertical)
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
                    .fill(dropping ? Theme.sphere("s1").opacity(0.14) : Color.white.opacity(active ? 0.08 : boxHover ? 0.06 : 0.035)))
                .contentShape(Rectangle())
                .onTapGesture { boxFocused = true }
                .onHover { boxHover = $0 }
                .help("输入或粘贴，如「刚才 10 分钟算休息」")
                .onSubmit(submit)
                if snap.untidied > 0 {
                    Text(snap.tidyRunning ? "整理中 \(snap.untidied)" : "待整理 \(snap.untidied)")
                        .font(Theme.font(.caption)).foregroundStyle(Theme.sphere("s4")).fixedSize()
                        .help("停止粘贴 20 秒后开始整理")
                }
            }
        }
    }

    private func submit() {
        let t = draft
        guard !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do {
            let corrected = isToday ? try model.applyCorrection(t) : false
            if !corrected { Task { await model.ingest([.text(t)], source: "typed") } }
            draft = ""
        } catch { model.inboxError = error.localizedDescription }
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

// MARK: AppKit bridges

struct GlassBackground: NSViewRepresentable {
    var tint: NSColor
    var opacity: Double
    var blur: Bool
    /// container → [frosted effect view (hidden when blur is off), tint layer at `opacity`]
    func makeNSView(context: Context) -> NSView {
        let box = NSView()
        let fx = NSVisualEffectView()
        fx.material = .hudWindow
        fx.blendingMode = .behindWindow
        fx.state = .active
        fx.appearance = NSAppearance(named: .darkAqua)
        fx.autoresizingMask = [.width, .height]
        let t = NSView()
        t.wantsLayer = true
        t.autoresizingMask = [.width, .height]
        box.addSubview(fx); box.addSubview(t)
        updateNSView(box, context: context)
        return box
    }
    func updateNSView(_ box: NSView, context: Context) {
        box.subviews.first?.isHidden = !blur
        box.subviews.last?.layer?.backgroundColor = tint.withAlphaComponent(opacity).cgColor
    }
}

extension View {
    /// Press and drag on anything that isn't a control (text, numbers, tiles, cards, the timeline) moves the
    /// window. Controls inside (buttons, menus, fields, draggable rows) keep their own gestures: a child's
    /// gesture wins over this one. WindowDragArea behind still covers the empty gaps.
    func movesWindow() -> some View {
        modifier(MovesWindow())
    }
}

/// Moves the window by the pointer's travel in screen coordinates (WindowDragGesture doesn't move this
/// borderless non-activating panel).
struct MovesWindow: ViewModifier {
    @State private var start: (window: NSWindow, origin: NSPoint, mouse: NSPoint)?
    func body(content: Content) -> some View {
        content.contentShape(Rectangle()).gesture(
            DragGesture(minimumDistance: 3, coordinateSpace: .global)
                .onChanged { _ in
                    let m = NSEvent.mouseLocation
                    if start == nil, let w = NSApp.currentEvent?.window ?? NSApp.windows.first(where: { $0 is WidgetPanel }) {
                        start = (w, w.frame.origin, m)
                    }
                    guard let s = start else { return }
                    s.window.setFrameOrigin(NSPoint(x: s.origin.x + m.x - s.mouse.x, y: s.origin.y + m.y - s.mouse.y))
                }
                .onEnded { _ in start = nil })
    }
}

/// Drag the borderless panel from non-interactive areas.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
        override var mouseDownCanMoveWindow: Bool { true }
    }
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Bottom-right resize handle (keeps top-left corner fixed).
struct ResizeGrip: NSViewRepresentable {
    final class GripView: NSView {
        private var startFrame = NSRect.zero
        private var startMouse = NSPoint.zero
        override func mouseDown(with event: NSEvent) {
            startFrame = window?.frame ?? .zero
            startMouse = NSEvent.mouseLocation
        }
        override func mouseDragged(with event: NSEvent) {
            guard let w = window else { return }
            let p = NSEvent.mouseLocation
            let dw = p.x - startMouse.x, dh = startMouse.y - p.y
            let width = max(w.minSize.width, startFrame.width + dw)
            let height = max(w.minSize.height, startFrame.height + dh)
            w.setFrame(NSRect(x: startFrame.minX, y: startFrame.maxY - height, width: width, height: height), display: true)
        }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.white.withAlphaComponent(0.18).setStroke()
            for i in 1...2 {
                let p = NSBezierPath()
                let o = CGFloat(i) * 4
                p.move(to: NSPoint(x: bounds.maxX - o - 2, y: 2)); p.line(to: NSPoint(x: bounds.maxX - 2, y: o + 2))
                p.stroke()
            }
        }
    }
    func makeNSView(context: Context) -> NSView { GripView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// 改时间: say when in your own words ("下午出门前", "等回复后"); the secretary re-plans with it.
struct RetimeButton: View {
    let submit: (String) -> Void
    @State private var open = false
    @State private var text = ""
    var body: some View {
        Button("改时间") { open = true }.buttonStyle(MiniButton(color: Theme.dim))
            .popover(isPresented: $open, arrowEdge: .bottom) {
                HStack(spacing: Space.s2) {
                    TextField("什么时候做？", text: $text).textFieldStyle(.roundedBorder).frame(width: 180)
                        .onSubmit { send() }
                    Button("好", action: send).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(Space.s3)
            }
    }
    private func send() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        submit(t); text = ""; open = false
    }
}


extension View {
    /// Calls `action` when the mouse goes down in this window outside this view (the click still goes through).
    func onClickOutside(_ action: @escaping () -> Void) -> some View { modifier(ClickOutside(action: action)) }
}

private struct ClickOutside: ViewModifier {
    let action: () -> Void
    @State private var frame: CGRect = .zero
    @State private var monitor: Any?
    func body(content: Content) -> some View {
        content
            .background(GeometryReader { g in
                Color.clear.onAppear { frame = g.frame(in: .global) }.onChange(of: g.frame(in: .global)) { _, f in frame = f }
            })
            .onAppear {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { e in
                    guard let w = e.window, let cv = w.contentView else { return e }
                    // SwiftUI's global space is the content view, top-left origin; the event's is bottom-left.
                    let p = CGPoint(x: e.locationInWindow.x, y: cv.bounds.height - e.locationInWindow.y)
                    if !frame.contains(p) { DispatchQueue.main.async { action() } }
                    return e
                }
            }
            .onDisappear { if let m = monitor { NSEvent.removeMonitor(m) }; monitor = nil }
    }
}
