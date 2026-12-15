import AppKit
import MDACore
import SwiftUI

struct RightColumn: View {
    let model: AppModel
    let snap: TodaySnapshot
    let cards: [SphereCard]
    @Binding var selected: String?
    @State private var checksH: CGFloat = 0
    var body: some View {
        // Record of the viewed day (follows the left timeline); proposals, checks, shelf and paste box are "now".
        let day = model.timelineSnapshot(today: snap)
        let off = model.viewOffset
        // Two groups and one gap between them: stats → cards → checks/proposals at the top; folds → log → paste box
        // at the bottom. An open fold list grows upward into the gap.
        VStack(alignment: .leading, spacing: Space.s3) {
            stats(day: day, offset: off)
            WidgetLineList(model: model, snap: snap, day: day, off: off, cards: cards, selected: $selected)
            if off == 0, snap.active.isEmpty {
                Text(snap.proposed.isEmpty ? "还没有活跃工作线。粘贴内容后，AI 会提议工作线，由你确认。" : "还没有活跃工作线。确认下面 AI 提议的线后，它会出现在这里。")
                    .font(Theme.font(.body)).foregroundStyle(Theme.faint)
            }
            Spacer(minLength: 0)   // the only blank area in the column
            prompts(offset: off)
            ShelfBar(model: model, snap: snap, isToday: off == 0)
                .layoutPriority(1)   // an open list takes the gap; past that it scrolls (≥ 2 rows) before the log shrinks
            CaptureArea(model: model, snap: snap, day: day, isToday: off == 0)
                .layoutPriority(1.5)   // the log gives up rows before checks scroll; the paste box itself never shrinks
        }
        .onChange(of: off) { _,_ in model.skydive.showing = false }
        .popover(isPresented: Binding(get: {model.skydive.showing}, set: {model.skydive.showing=$0})) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("委托记录").font(Theme.font(.title, .semibold))
                    Spacer()
                    Text(model.skydive.status).foregroundStyle(Theme.dim)
                    Button("关闭") {model.skydive.showing=false}.buttonStyle(.plain)
                }
                DelegationList(board:model.skydive,snap:snap)
            }.padding(14).frame(width:360,height:420).themedPopover()
        }
        .padding(Space.margin)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func stats(day: TodaySnapshot, offset off: Int) -> some View {
        let stats = off > 0 ? ["—", "—", "—"]
            : [Fmt.hours(day.stats.atComputerSeconds), Fmt.minutes(day.stats.longestRunSeconds), "\(day.stats.switches)"]
        return HStack(spacing: Space.s2) {
            StatTile(value: stats[0], label: "在电脑前")
            StatTile(value: stats[1], label: "最长连续段")
            StatTile(value: stats[2], label: "工作线切换")
        }
        // Digits roll to the new value (day switch, or the live minute ticking over), rolling the way the day moved.
        .contentTransition(.numericText(countsDown: model.lastShift < 0))
        .animation(Motion.settle, value: stats)
    }

    @ViewBuilder
    private func prompts(offset off: Int) -> some View {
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
    }
}

struct WidgetLineList: View {
    let model: AppModel
    let snap: TodaySnapshot
    let day: TodaySnapshot
    let off: Int
    let cards: [SphereCard]
    @Binding var selected: String?
    @AppStorage("widget.barLegendSeen") private var legendSeen = false
    @State private var cardFrames: [String: CGRect] = [:]
    @GestureState private var moveTarget: String?
    @State private var viewport = CardViewport()
    /// Natural heights of the scrolling parts, so each takes no more than its content.
    @State private var cardsH: CGFloat = 0
    @State private var viewportHeight: CGFloat = 0
    @State private var expanded = Set<String>()
    @State private var priorDay: Date?
    @State private var priorActivity: [ProjectProgress] = []
    private var recoveryDay: Date? {
        off == 0 && !model.isDemo && !model.recordingPaused ? day.dayStart : nil
    }

    private func expansion(_ card: SphereCard) -> Binding<Bool> {
        Binding(get: { expanded.contains(card.id) }, set: { open in
            if open {
                expanded.insert(card.id)
            } else {
                expanded.remove(card.id)
                if card.children.contains(where: { $0.id == selected }) { selected = card.id }
            }
        })
    }

    var body: some View {
        let previous = priorDay != nil && recoveryDay == priorDay ? priorActivity : []
        let candidates = ProjectCardProgress.candidates(model: model, day: day, isToday: off == 0) + previous
        let rows = cards.flatMap { [$0] + (expanded.contains($0.id) ? $0.children : []) }
        let current = off == 0 ? cards.first(where: { $0.isCurrent }) : nil
        let untouched = off == 0 ? [] : day.active.filter { c in !cards.contains { $0.id == c.id } }
        // An archived line's undo sits in its old slot for a few seconds, then the slot collapses.
        // Any day: on another day (or for a step whose card isn't in view) the slot goes to the top of the list.
        let slot: (index: Int, color: String, offer: AppModel.UndoOffer)? = {
            guard let u = model.undo else { return nil }
            switch u.place {
            case let .card(i, color):
                let offset = cards.prefix(i).reduce(0) { $0 + 1 + (expanded.contains($1.id) ? $1.children.count : 0) }
                return (off == 0 ? offset : 0, color, u)
            case let .step(id):
                return rows.contains { $0.doneSteps.contains { $0.id == id } } ? nil : (0, "s3", u)
            case let .line(id):   // right under the line's card, where its 认领 row was
                guard let j = rows.firstIndex(where: { $0.id == id }) else { return (0, "s3", u) }
                return (j + 1, rows[j].colorToken, u)
            }
        }()
        let below = cardsH <= viewportHeight + 0.5 ? 0 : viewport.hiddenCards(frames: rows.compactMap { cardFrames[$0.id] })
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: Space.s2) {
                HStack(spacing: Space.s2) {
                    if let card = rows.first(where: { $0.id == selected }) {
                        Text(card.name).widgetContent().truncationMode(.middle)
                        Text(Fmt.minutes(card.actualSeconds)).monospacedDigit().foregroundStyle(Theme.sphere(card.colorToken))
                        Spacer(minLength: 0)
                        Button("恢复全览") { selected = nil }.buttonStyle(.plain).foregroundStyle(Theme.dim)
                    } else {
                        Text(off == 0 ? "活跃工作线 \(cards.count)/\(SphereStore.maxActive)" : off > 0 ? "排了计划的工作线 \(cards.count)" : "这天的工作线 \(cards.count)")
                            .fixedSize().foregroundStyle(Theme.faint)
                        if below > 0 { Text("下面还有 \(below) 条").foregroundStyle(Theme.faint) }
                        Spacer(minLength: 0)
                        if let current, viewport.needsLocator(cardFrames[current.id]) {
                            Button {
                                model.usage.locate(model, id: current.id)
                                withAnimation(Motion.settle) { proxy.scrollTo(current.id, anchor: .center) }
                            } label: {
                                HStack(spacing: Space.s1) {
                                    Text(current.name).widgetContent().truncationMode(.middle)
                                    Image(systemName: "arrow.up.right")
                                }
                            }
                            .buttonStyle(.plain).foregroundStyle(Theme.sphere(current.colorToken))
                            .widgetHelp("定位当前工作线 · \(current.name)")
                            .accessibilityLabel("定位当前工作线，\(current.name)")
                        }
                    }
                    if off == 0 && model.skydive.enabled {
                        Button("委托") { model.skydive.filter=nil; model.skydive.showing=true }
                            .buttonStyle(.plain).foregroundStyle(Theme.dim).fixedSize().help("查看全部委托与待归入事项")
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
                        ForEach(Array(rows.enumerated()), id: \.element.id) { i, card in
                            if let slot, slot.index == i { UndoSlotRow(offer: slot.offer, color: slot.color) { model.performUndo(slot.offer.id) } }
                            SphereCardView(model: model, card: card, isToday: off == 0, scale: scale, appearIndex: i,
                                           frames: cardFrames, moveTarget: $moveTarget, selected: $selected, expanded: expansion(card),
                                           progress: .summary(card, model: model, day: day, candidates: candidates, expanded: expanded.contains(card.id), isToday: off == 0))
                                .padding(.leading, card.parentID == nil ? 0 : 24)
                                .overlay(alignment: .leading) {
                                    if let parent = card.parentID {
                                        let last = i + 1 == rows.count || rows[i + 1].parentID != parent
                                        GeometryReader { geometry in
                                            Path { p in
                                                let x = WidgetGrid.branchX
                                                p.move(to: CGPoint(x: x, y: -WidgetGrid.cardGap - 3))
                                                p.addLine(to: CGPoint(x: x, y: 10))
                                                p.addQuadCurve(to: CGPoint(x: x + 5, y: 16), control: CGPoint(x: x, y: 16))
                                                p.addLine(to: CGPoint(x: 23, y: 16))
                                                if !last {
                                                    p.move(to: CGPoint(x: x, y: 10))
                                                    p.addLine(to: CGPoint(x: x, y: geometry.size.height))
                                                }
                                            }
                                            .stroke(Theme.dim.opacity(0.55), lineWidth: 1)
                                        }
                                        .allowsHitTesting(false)
                                    }
                                }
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
                                .onDisappear { cardFrames[card.id] = nil }
                                // One after another, from the side the timeline slid in from.
                                .modifier(StaggerIn(index: i, from: model.lastShift))
                            // Earlier time of today that may be this line's (suggested; nothing moves without 认领).
                            if off == 0, let sug = snap.claims.first(where: { $0.sphereId == card.id }) {
                                ClaimRow(model: model, suggestion: sug, lineName: card.name, color: Theme.sphere(card.colorToken))
                                    .padding(.top, -Space.s1)   // 4 from its card, not the 8 between cards
                                    .transition(.opacity)
                            }
                        }
                        if let slot, slot.index == rows.count { UndoSlotRow(offer: slot.offer, color: slot.color) { model.performUndo(slot.offer.id) } }
                        if !untouched.isEmpty {
                            Text((off > 0 ? "没排计划：" : "那天没碰：") + untouched.map(\.name).joined(separator: "、")).widgetContent()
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
                .onScrollGeometryChange(for: CardViewport.self) { geometry in
                    CardViewport(visible: geometry.visibleRect, contentHeight: geometry.contentSize.height)
                } action: { _, boundary in viewport = boundary }
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, h in cardsH = h }
                .onChange(of: Set(cardFrames.compactMap { id, frame in
                    (viewport.visibleFraction(of: frame) ?? 0) >= 0.75 ? id : nil
                }), initial: true) { _, visible in
                    guard off == 0 else { return }
                    let entered = visible.subtracting(model.usage.visibleCards)
                    model.usage.visibleCards = visible
                    for id in entered { model.usage.cardVisible(model, id: id) }
                }
                .modifier(FadesOverflow())
                // Natural height, growing into all the free space above the bottom group; scrolls only when the
                // window can't fit every card. In a short window it gives way last.
                .frame(minHeight: min(cardsH, rows.first.flatMap { cardFrames[$0.id]?.height } ?? WidgetGrid.cardHeight), maxHeight: cardsH)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }
            }
        }
        .onAppear {
            #if HIERARCHY_PREVIEW
            expanded = Set(cards.map(\.id))
            #else
            if CommandLine.arguments.contains("--demo-hierarchy") { expanded = Set(cards.map(\.id)) }
            #endif
        }
        .task(id: recoveryDay) {
            priorDay = nil
            priorActivity = []
            guard let start = recoveryDay, let db = model.core?.db else { return }
            let now = day.now
            // Load on entering today, not on every live snapshot or disclosure change.
            let previous = try? await db.writer.read {
                try ProjectProgress.previousActivity($0, now: now, dayStart: start)
            }
            guard !Task.isCancelled, let previous else { return }
            priorActivity = previous
            priorDay = start
        }
        .onChange(of: rows.map(\.id)) { _, ids in
            if let selected, !ids.contains(selected) { self.selected = nil }
        }
        .layoutPriority(3)   // on the stack the column sees: cards give way last
    }

    /// Today: the active lines. Another day: every line that had plan, activity or a ticked step that day
    /// (incl. since-shelved or completed ones), most time first; planned-but-untouched lines stay (that's the mismatch).
    static func cards(day: TodaySnapshot, off: Int) -> [SphereCard] {
        if off == 0 { return day.active }
        let all = (day.active + day.dayLines).filter { $0.plannedSeconds > 0 || $0.actualSeconds > 0 || !$0.doneSteps.isEmpty || $0.children.contains { !$0.doneSteps.isEmpty } }
        return all.sorted { off > 0 ? $0.plannedSeconds > $1.plannedSeconds : ($0.actualSeconds, $0.plannedSeconds) > ($1.actualSeconds, $1.plannedSeconds) }
    }
}

/// "▭ 计划  ▬ 实际 · 知道了": shown until dismissed.
struct BarLegend: View {
    let onDismiss: () -> Void
    var body: some View {
        HStack(spacing: Space.s1) {
            RoundedRectangle(cornerRadius: 3).strokeBorder(Theme.planOutline, lineWidth: 1).frame(width: 16, height: 8)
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
struct TimedUndoButton: View {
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
            Text(offer.text).widgetContent().foregroundStyle(Theme.dim).lineLimit(1)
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
