import AppKit
import MDACore
import SwiftUI

/// Left column: one waking period's timeline in a vertical scroll view. Scrolling past the top/bottom edge pulls
/// against the native rubber band; past a threshold the hint flips to "松手切换", and releasing switches to the
/// previous/next day (mouse wheels: keep rolling at the edge). The new day slides in from the edge it came from.
struct DayTimeline: View {
    let model: AppModel
    let today: TodaySnapshot
    let cards: [SphereCard]
    let selected: String?
    @State private var pull = DayPull.none
    @State private var showBreakdown = false
    @State private var flash: String?

    var body: some View {
        let snap = model.timelineSnapshot(today: today)
        let isToday = model.viewOffset == 0
        let ids = Set(cards.flatMap { snap.hierarchy.memberIDs(.group($0.id)) })
        let overview = ActivityOverview(actual: snap.actual, cardIDs: ids, streaks: snap.streaks, parents: snap.hierarchy.parents)
        let nowY = TimelineCanvas.y(hour: today.now.timeIntervalSince(TimelineCanvas.origin(today)) / 3600)
        VStack(spacing: 0) {
            ZStack(alignment: .leading) {
                Text("计划").frame(width: TimelineCanvas.planW).offset(x: TimelineCanvas.planX)
                Button { showBreakdown.toggle() } label: {
                    HStack(spacing: 2) {
                        Text("估计")
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                    }.frame(width: 48, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("查看活动类型与用时")
                .popover(isPresented: $showBreakdown) { ActivityBreakdown(overview: overview, cards: cards) }
                .offset(x: TimelineCanvas.actX - 8)
            }
            .font(Theme.font(.caption)).foregroundStyle(Theme.dim)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 24)
            .background(WindowDragArea()).movesWindow()
            DayScroller(contentHeight: TimelineCanvas.height(snap), scroll: model.timelineScroll, nowY: nowY,
                        canPrev: model.canGoPrevDay, canNext: model.canGoNextDay,
                        onPull: { p in if p != pull { pull = p } },
                        onSwitch: { d in Task { await model.shiftDay(d) } }) {
                TimelineCanvas(snap: snap, overview: overview, cards: cards, selected: selected, showBand: model.showBand && isToday, showWhiteLine: model.showWhiteLine, isToday: isToday)
                    .background(WindowDragArea()).movesWindow()
                    .modifier(SlideIn(from: model.lastShift))
                    .id(model.viewOffset)
            }
        }
        .overlay(alignment: .top) {
            if pull.edge < 0 { PullHint(pull: pull, target: Self.target("上一天", model.neighborDays.prev)).padding(.top, 24) }
        }
        .overlay(alignment: .bottom) {
            if pull.edge > 0 { PullHint(pull: pull, target: Self.target("下一天", model.neighborDays.next)).padding(.bottom, 12) }
        }
        .overlay {
            if let flash {
                Text(flash).font(Theme.num(.body, .semibold)).foregroundStyle(Theme.ink)
                    .padding(.horizontal, Space.s4).padding(.vertical, Space.s2)
                    .background(Capsule().fill(Theme.glass.opacity(0.96)))
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: pull)
        .onChange(of: model.viewOffset) { _, off in
            let text = Fmt.dateBar(model.viewedDayStart) + (off == 0 ? " 今天" : off == -1 ? " 昨天" : off == 1 ? " 明天" : "")
            withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { flash = text }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                if flash == text { withAnimation(.easeOut(duration: 0.25)) { flash = nil } }
            }
        }
    }
}

extension DayTimeline {
    /// "上一天 12/08": the target period's date (its wake's date), so a day that crossed midnight isn't guessed.
    static func target(_ word: String, _ day: String?) -> String {
        guard let day, let d = WakingPeriods.noon(of: day) else { return word }
        return "\(word) \(Fmt.md(d))"
    }
}

struct DayPull: Equatable {
    var edge: Int            // -1 top (previous day), +1 bottom (next day), 0 none
    var progress: CGFloat    // 1 = past the threshold
    var allowed: Bool
    static let none = DayPull(edge: 0, progress: 0, allowed: false)
}

struct PullHint: View {
    let pull: DayPull
    let target: String
    var body: some View {
        let p = min(max(pull.progress, 0), 1)
        let ready = p >= 1 && pull.allowed
        HStack(spacing: Space.s1) {
            Image(systemName: pull.edge < 0 ? "chevron.up" : "chevron.down")
                .rotationEffect(.degrees(ready ? 180 : 0))
            Text(!pull.allowed ? (pull.edge < 0 ? "没有更早的记录" : "之后还没有计划")
                 : ready ? "松手切换到 \(target)" : "继续滑动看 \(target)")
        }
        .font(Theme.font(.caption, .medium)).lineLimit(1)
        .foregroundStyle(ready ? Theme.ink : Theme.dim)
        .padding(.horizontal, Space.s2).padding(.vertical, Space.s1)
        .background(Capsule().fill(Theme.glass.opacity(0.75 + 0.25 * p)))
        .overlay(Capsule().trim(from: 0, to: pull.allowed ? p : 0).stroke(Theme.accent.opacity(0.85), lineWidth: 1.5))
        .scaleEffect(0.85 + 0.15 * p)
        .opacity(Double(min(1, p * 1.6)))
        .allowsHitTesting(false)
    }
}

/// The new day's canvas slides in from the edge it came from.
struct SlideIn: ViewModifier {
    let from: Int
    @State private var shown = false
    func body(content: Content) -> some View {
        content
            .offset(y: shown ? 0 : CGFloat(from) * 60)
            .opacity(shown || from == 0 ? 1 : 0.2)
            .onAppear { withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) { shown = true } }
    }
}

// MARK: AppKit scroll view (rubber band + release detection)

struct DayScroller<Content: View>: NSViewRepresentable {
    var contentHeight: CGFloat
    var scroll: TimelineScroll
    var nowY: CGFloat
    var canPrev: Bool
    var canNext: Bool
    var onPull: (DayPull) -> Void
    var onSwitch: (Int) -> Void
    @ViewBuilder var content: () -> Content

    @MainActor final class Coordinator {
        var host: NSHostingView<AnyView>?
        var lastToken = -1
        var observer: NSObjectProtocol?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PullScrollView {
        let sv = PullScrollView()
        sv.drawsBackground = false
        sv.hasVerticalScroller = false   // scrolls without a visible bar, like the rest of the widget
        sv.scrollerStyle = .overlay
        sv.autohidesScrollers = true
        sv.verticalScrollElasticity = .allowed
        sv.horizontalScrollElasticity = .none
        let host = NSHostingView(rootView: AnyView(content()))
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 176, height: contentHeight)
        host.autoresizingMask = [.width]
        sv.documentView = host
        sv.contentView.postsBoundsChangedNotifications = true
        context.coordinator.observer = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: sv.contentView, queue: .main) { [weak sv] _ in
            MainActor.assumeIsolated { sv?.boundsChanged() }
        }
        context.coordinator.host = host
        return sv
    }

    func updateNSView(_ sv: PullScrollView, context: Context) {
        sv.canPrev = canPrev; sv.canNext = canNext
        sv.onPull = onPull; sv.onSwitch = onSwitch
        guard let host = context.coordinator.host else { return }
        host.rootView = AnyView(content())
        let w = max(sv.contentSize.width, 1)
        if host.frame.height != contentHeight || host.frame.width != w {
            host.frame = NSRect(x: 0, y: 0, width: w, height: contentHeight)
        }
        if scroll.token != context.coordinator.lastToken {
            context.coordinator.lastToken = scroll.token
            let kind = scroll.kind, ny = nowY
            DispatchQueue.main.async { sv.scrollTo(kind, nowY: ny) }
        }
    }

    static func dismantleNSView(_ sv: PullScrollView, coordinator: Coordinator) {
        if let o = coordinator.observer { NotificationCenter.default.removeObserver(o) }
    }
}

final class PullScrollView: NSScrollView {
    /// Trackpad: rubber-band overscroll needed (points). Mouse wheel: line deltas rolled at the edge.
    static let threshold: CGFloat = 32
    static let wheelThreshold: CGFloat = 4

    var canPrev = true, canNext = true
    var onPull: ((DayPull) -> Void)?
    var onSwitch: ((Int) -> Void)?

    private var armed = 0          // edge currently past the threshold
    private var released = 0       // released while armed: switch once the bounce settles
    private var wheelAccum: CGFloat = 0
    private var wheelEdge = 0
    private var wheelAt = Date.distantPast
    private var cooldownUntil = Date.distantPast

    /// (distance scrolled from the top, overscroll at top, overscroll at bottom)
    private func metrics() -> (fromTop: CGFloat, top: CGFloat, bottom: CGFloat, maxFromTop: CGFloat) {
        guard let doc = documentView else { return (0, 0, 0, 0) }
        let b = contentView.bounds, h = doc.frame.height
        let fromTop = contentView.isFlipped ? b.minY : h - b.maxY
        let maxFromTop = max(0, h - b.height)
        return (fromTop, max(0, -fromTop), max(0, fromTop - maxFromTop), maxFromTop)
    }

    private func allowed(_ edge: Int) -> Bool { edge < 0 ? canPrev : canNext }

    func boundsChanged() {
        let m = metrics()
        if released != 0 {
            if max(m.top, m.bottom) < 1 { let d = released; released = 0; fire(d) }
            return
        }
        guard wheelAccum == 0 else { return }
        if m.top > 0 { publish(-1, m.top / Self.threshold) }
        else if m.bottom > 0 { publish(1, m.bottom / Self.threshold) }
        else { armed = 0; onPull?(.none) }
    }

    private func publish(_ edge: Int, _ p: CGFloat) {
        let ok = allowed(edge)
        if ok, p >= 1, armed != edge {
            armed = edge
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        } else if p < 1, armed == edge {
            armed = 0
        }
        onPull?(DayPull(edge: edge, progress: p, allowed: ok))
    }

    private func fire(_ d: Int) {
        armed = 0; wheelAccum = 0; wheelEdge = 0
        cooldownUntil = Date().addingTimeInterval(0.6)
        onPull?(.none)
        onSwitch?(d)
    }

    override func scrollWheel(with e: NSEvent) {
        super.scrollWheel(with: e)
        guard Date() >= cooldownUntil, released == 0 else { return }
        if e.phase == .ended {
            if armed != 0 {
                released = armed
                if max(metrics().top, metrics().bottom) < 1 { let d = released; released = 0; fire(d) }
            }
            return
        }
        // Discrete mouse wheel (no gesture phases, no rubber band): keep rolling at the edge.
        guard e.phase == [], e.momentumPhase == [], !e.hasPreciseScrollingDeltas else { return }
        let m = metrics()
        let dy = e.scrollingDeltaY
        let edge = dy > 0 && m.fromTop <= 0.5 ? -1 : dy < 0 && m.fromTop >= m.maxFromTop - 0.5 ? 1 : 0
        guard edge != 0 else { wheelAccum = 0; return }
        if edge != wheelEdge || Date().timeIntervalSince(wheelAt) > 0.8 { wheelAccum = 0 }
        wheelEdge = edge; wheelAt = Date()
        wheelAccum += max(1, abs(dy))
        let p = wheelAccum / Self.wheelThreshold
        if p >= 1, allowed(edge) { fire(edge); return }
        onPull?(DayPull(edge: edge, progress: p, allowed: allowed(edge)))
        let stamp = wheelAt
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self, self.wheelAt == stamp else { return }
            self.wheelAccum = 0; self.onPull?(.none)
        }
    }

    func scrollTo(_ kind: TimelineScroll.Kind, nowY: CGFloat, attempt: Int = 0) {
        guard let doc = documentView else { return }
        let visH = contentView.bounds.height
        if visH < 20, attempt < 10 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.scrollTo(kind, nowY: nowY, attempt: attempt + 1) }
            return
        }
        let maxFromTop = max(0, doc.frame.height - visH)
        let fromTop: CGFloat = switch kind {
        case .top: 0
        case .bottom: maxFromTop
        case .now: min(max(nowY - visH * 0.45, 0), maxFromTop)
        }
        let y = contentView.isFlipped ? fromTop : maxFromTop - fromTop
        contentView.scroll(to: NSPoint(x: 0, y: y))
        reflectScrolledClipView(contentView)
    }
}

private struct ActivityBreakdown: View {
    let overview: ActivityOverview
    let cards: [SphereCard]
    @State private var byKind = false

    private func icon(_ kind: ActivityKind) -> String {
        switch kind {
        case .project: "folder"
        case .communication: "bubble.left.and.bubble.right"
        case .upkeep: "wrench.and.screwdriver"
        case .leisure: "moon"
        case .unknown: "questionmark.circle"
        case .away: "line.diagonal"
        }
    }

    private func row(_ name: String, _ seconds: Double, icon: String = "", color: Color? = nil) -> some View {
        HStack(spacing: 9) {
            if let color {
                Circle().fill(color).frame(width: 9, height: 9).frame(width: 17)
                Text(name).widgetContent().lineLimit(1).truncationMode(.middle)
            } else {
                Image(systemName: icon).foregroundStyle(.secondary).frame(width: 17)
                Text(name)
            }
            Spacer(minLength: 6)
            Text(seconds > 0 && seconds < 60 ? "不足 1 分钟" : Fmt.minutes(seconds))
                .monospacedDigit().foregroundStyle(.secondary).fixedSize()
        }.frame(minHeight: 22)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("这一天的时间去向").font(.headline)
            Picker("统计方式", selection: $byKind) {
                Text("按工作线").tag(false)
                Text("按活动类型").tag(true)
            }.labelsHidden().pickerStyle(.segmented)
            if byKind {
                ForEach(ActivityKind.allCases, id: \.self) { kind in
                    row(kind.label, overview.byKind[kind] ?? 0, icon: icon(kind))
                }
            } else {
                ForEach(cards) { card in
                    row(card.name, card.actualSeconds, color: Theme.sphere(card.colorToken))
                }
                if overview.other > 0 { row("其他工作线", overview.other, icon: "rectangle.stack") }
                row("未关联工作线", overview.unlinked, icon: "minus")
            }
            Divider()
            Text(byKind ? "按活动性质统计。项目中的沟通也可能计入日常沟通，两种视图的用时不相加。"
                 : "只统计在电脑前的时间。颜色与右侧卡片一致，没有对应卡片的时间以灰阶显示。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(16).frame(width: 292)
    }
}
