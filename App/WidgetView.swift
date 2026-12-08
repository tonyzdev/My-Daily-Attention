import AppKit
import MDACore
import SwiftUI

struct WidgetRoot: View {
    let model: AppModel
    let onCollapseChange: (Bool) -> Void

    var body: some View {
        Group {
            if let snap = model.snapshot {
                if model.isCollapsed, let f = snap.focus {
                    MiniView(focus: f, now: snap.now) { model.focusExpandedOverride = f.start }
                } else {
                    WidgetView(model: model, snap: snap)
                }
            } else {
                VStack { Text(model.lastError ?? "加载中…").foregroundStyle(Theme.dim) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(GlassBackground(tint: NSColor(Theme.glass), opacity: ThemeStore.shared.bgOpacity, blur: ThemeStore.shared.bgBlur))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.line))
        .environment(\.colorScheme, .dark)
        .onChange(of: model.isCollapsed, initial: true) { _, v in onCollapseChange(v) }
    }
}

struct WidgetView: View {
    let model: AppModel
    let snap: TodaySnapshot

    var body: some View {
        VStack(spacing: 0) {
            TopBar(model: model, snap: snap)
            Divider().overlay(Theme.line)
            HStack(spacing: 0) {
                DayTimeline(model: model, today: snap)
                    .frame(width: 176)
                Rectangle().fill(Theme.line).frame(width: 1)
                RightColumn(model: model, snap: snap)
            }
        }
        // Press and drag anywhere that isn't a control to move the widget (buttons, fields, cards' menus keep working).
        .background(WindowDragArea()).movesWindow()
        .overlay(alignment: .bottomTrailing) { ResizeGrip().frame(width: 14, height: 14) }
        .onDrop(of: PasteReader.dropTypes, isTargeted: nil) { providers in
            PasteReader.items(from: providers) { items in Task { await model.ingest(items, source: "drop") } }
            return true
        }
    }
}

struct TopBar: View {
    let model: AppModel
    let snap: TodaySnapshot
    var body: some View {
        HStack(spacing: 8) {
            Text(Fmt.dateBar(model.viewOffset == 0 ? snap.now : model.viewedDayStart)).font(Theme.num(.body))
                .contentTransition(.numericText(value: Double(model.viewOffset)))
                .animation(.spring(response: 0.35, dampingFraction: 0.8), value: model.viewOffset)
            if model.viewOffset != 0 {
                Text(model.viewOffset == -1 ? "昨天" : model.viewOffset == 1 ? "明天 · 计划" : "\(-model.viewOffset) 天前")
                    .font(Theme.font(.caption)).foregroundStyle(Theme.dim)
                Button { model.goToday() } label: { Chip(text: "回到今天", color: Theme.ink) }.buttonStyle(.plain)
            }
            if model.isDemo { Chip(text: "示例数据", color: Theme.dim) }
            Spacer()
            Button { model.presentSubtitles?() } label: {
                if model.recording {
                    let n = model.recordingNow
                    Chip(text: "● 记录中" + (n.map { " · " + $0.app } ?? ""), color: Theme.dim, dotColor: Theme.now)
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
        .font(Theme.font(.body)).foregroundStyle(Theme.dim)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(WindowDragArea()).movesWindow()
    }
}

struct Chip: View {
    let text: String
    var color: Color
    var dotColor: Color?
    var body: some View {
        Group {
            if let dotColor, text.hasPrefix("● ") {
                (Text("● ").foregroundStyle(dotColor) + Text(text.dropFirst(2)).foregroundStyle(color))
            } else {
                Text(text).foregroundStyle(color)
            }
        }
        .font(Theme.font(.caption)).lineLimit(1)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Capsule().fill(Color.white.opacity(0.07)))
    }
}

struct RightColumn: View {
    let model: AppModel
    let snap: TodaySnapshot
    var body: some View {
        // Record of the viewed day (follows the left timeline); proposals, checks, shelf and paste box are "now".
        let day = model.timelineSnapshot(today: snap)
        let off = model.viewOffset
        let cards = Self.cards(day: day, off: off)
        let untouched = off == 0 ? [] : day.active.filter { c in !cards.contains { $0.id == c.id } }
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                SectionLabel(left: off == 0 ? "今天到目前为止（记录值）" : off > 0 ? "\(Fmt.dateBar(day.dayStart)) · 计划" : "\(Fmt.dateBar(day.dayStart)) 的记录值")
                HStack(spacing: 6) {
                    StatTile(value: off > 0 ? "—" : Fmt.hours(day.stats.atComputerSeconds), label: "在电脑前")
                    StatTile(value: off > 0 ? "—" : Fmt.minutes(day.stats.longestRunSeconds), label: "最长连续段")
                    StatTile(value: off > 0 ? "—" : "\(day.stats.switches)", label: "工作线切换")
                }
            }
            .contentTransition(.numericText())
            SectionLabel(left: off == 0 ? "活跃工作线 \(snap.active.count)/\(SphereStore.maxActive)" : off > 0 ? "排了计划的工作线 \(cards.count)" : "这天的工作线 \(cards.count)",
                         right: "计划 ┃ 实际").padding(.bottom, -6)
            // Up to 10 lines: the cards scroll when they don't fit.
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 10) {
                    // One scale for every card: the day's largest actual or plan.
                    let scale = cards.map { max($0.actualSeconds, $0.plannedSeconds) }.max() ?? 0
                    ForEach(cards) { c in
                        VStack(alignment: .leading, spacing: 4) {
                            SphereCardView(model: model, card: c, isToday: off == 0, scale: scale)
                            // Earlier time of today that may be this line's (suggested, never moved without 认领).
                            if off == 0, let sug = snap.claims.first(where: { $0.sphereId == c.id }) {
                                ClaimRow(model: model, suggestion: sug, lineName: c.name, color: Theme.sphere(c.colorToken))
                                    .transition(.opacity)
                            }
                        }
                    }
                    if !untouched.isEmpty {
                        Text((off > 0 ? "没排计划：" : "那天没碰：") + untouched.map(\.name).joined(separator: "、"))
                            .font(Theme.font(.caption)).foregroundStyle(Theme.faint).lineLimit(2)
                    }
                }
                .animation(.spring(response: 0.35, dampingFraction: 0.85), value: cards)
                .background(WindowDragArea()).movesWindow()   // inside the scroll view, the outer drag area can't be reached
            }
            .scrollIndicators(.automatic)
            .frame(maxHeight: cards.count > 3 ? .infinity : nil)
            .fixedSize(horizontal: false, vertical: cards.count <= 3)
            .layoutPriority(1)
            if off == 0, snap.active.isEmpty {
                Text(snap.proposed.isEmpty ? "还没有活跃工作线。粘贴内容后，AI 会提议工作线，由你确认。" : "还没有活跃工作线。确认下面 AI 提议的线后，它会出现在这里。")
                    .font(Theme.font(.body)).foregroundStyle(Theme.faint)
            }
            ForEach(snap.checks) { CheckRow(model: model, check: $0) }
            ForEach(snap.proposed) { ProposalRow(model: model, proposal: $0) }
            ParkedLine(model: model, snap: snap)
            if off == 0, !snap.inbox.isEmpty || !snap.upcoming.isEmpty { InboxLine(model: model, snap: snap) }
            Spacer(minLength: 0)
            if let u = model.undo {
                UndoBar(offer: u) { model.performUndo() }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            CaptureArea(model: model, snap: snap, day: day, isToday: off == 0)
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: model.undo?.id)
        .padding(.horizontal, 12).padding(.top, 12)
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

struct UndoBar: View {
    let offer: AppModel.UndoOffer
    let action: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.sphere("s3"))
            Text(offer.text).foregroundStyle(Theme.ink).lineLimit(1)
            Spacer(minLength: 4)
            Button("撤销", action: action).buttonStyle(MiniButton(color: Theme.ink))
        }
        .font(Theme.font(.body))
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Capsule().fill(Color.black.opacity(0.45)))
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
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(Theme.font(.title, .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
            Text("依据：" + check.evidence).font(Theme.font(.caption)).foregroundStyle(Theme.faint).lineLimit(2)
            HStack(spacing: 5) {
                if check.kind == "stale" {
                    Button("在等") { model.answerCheck(check, .waiting) }.buttonStyle(MiniButton(color: Theme.dim))
                }
                Button("还在做") { model.answerCheck(check, .ongoing) }.buttonStyle(MiniButton(color: Theme.dim))
                Button("搁置") { model.answerCheck(check, .shelved) }.buttonStyle(MiniButton(color: Theme.dim))
                Spacer()
                Button("完成归档") { model.answerCheck(check, .completed) }.buttonStyle(MiniButton(color: Theme.sphere("s3")))
            }
        }
        .padding(.leading, 9).padding(.trailing, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.sphere("s3").opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
    }
}

/// AI-proposed line: exists only after the user confirms (optionally renamed).
struct ProposalRow: View {
    let model: AppModel
    let proposal: ProposedSphere
    @State private var name = ""
    @State private var editing = false
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("AI 提议新工作线").font(Theme.font(.caption)).foregroundStyle(Theme.sphere("s4"))
                Spacer()
                Button("不要") { model.rejectSphere(proposal.id) }.buttonStyle(MiniButton(color: Theme.faint))
                Button(editing ? "确认改名" : "改名") {
                    if editing { model.confirmSphere(proposal.id, name: name) } else { name = proposal.name; editing = true }
                }.buttonStyle(MiniButton(color: Theme.dim))
                if !editing { Button("确认") { model.confirmSphere(proposal.id, name: nil) }.buttonStyle(MiniButton(color: Theme.sphere("s4"))) }
            }
            if editing {
                TextField("线名", text: $name).textFieldStyle(.plain).font(Theme.font(.title, .semibold))
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.25)))
                    .onSubmit { model.confirmSphere(proposal.id, name: name) }
            } else {
                Text(proposal.name).font(Theme.font(.title, .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
            }
            if !proposal.evidence.isEmpty {
                Text("依据：" + proposal.evidence.joined(separator: " · ")).font(Theme.font(.caption)).foregroundStyle(Theme.faint).lineLimit(1)
            }
        }
        .padding(.leading, 9).padding(.trailing, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.sphere("s4").opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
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
                .padding(.horizontal, 6).padding(.vertical, 1.5)
                .background(Capsule().fill(Color.white.opacity(pressed ? 0.2 : on ? 0.14 : 0.07)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(on ? 0.18 : 0), lineWidth: 1))
                .contentShape(Capsule())
                .onHover { hover = $0 }
                .pointerStyle(enabled ? .link : nil)
                .animation(.easeOut(duration: 0.12), value: on)
        }
    }
}

/// Hover feedback for plain text buttons (fold toggles): faint fill + pointing hand.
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
        .font(Theme.font(.caption)).tracking(0.8).foregroundStyle(Theme.faint)
    }
}

struct StatTile: View {
    let value: String, label: String
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value).font(Theme.stat()).foregroundStyle(Theme.ink)
            Text(label).font(Theme.font(.caption)).foregroundStyle(Theme.faint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 7).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.04)))
    }
}

struct SphereCardView: View {
    let model: AppModel
    let card: SphereCard
    var isToday = true
    /// Seconds that fill the whole bar (shared by all cards in the list).
    var scale: Double = 0
    @State private var dropTarget = false
    var body: some View {
        let c = Theme.sphere(card.colorToken)
        let current = isToday && card.isCurrent
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(card.name).font(Theme.font(.title, .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
                if current { Text("● 现在").font(Theme.font(.caption)).foregroundStyle(Theme.now) }
                if card.claimedSeconds >= 60 {
                    Text("含追溯 \(Fmt.minutes(card.claimedSeconds))").font(Theme.font(.caption)).foregroundStyle(Theme.dim)
                        .padding(.horizontal, 5).padding(.vertical, 1).background(Capsule().fill(Color.white.opacity(0.07)))
                        .help("其中 \(Fmt.minutes(card.claimedSeconds)) 是确认这条线后，从今天早些时候认领来的（右键可撤销）")
                }
                if card.status != "active" {
                    Text(card.status == "archived" ? "已完成" : card.status == "shelved" ? "已搁置" : "待确认")
                        .font(Theme.font(.caption)).foregroundStyle(Theme.dim)
                        .padding(.horizontal, 5).padding(.vertical, 1).background(Capsule().fill(Color.white.opacity(0.07)))
                }
            }
            // Ticked on this day (today: the last two, so "done" stays visible instead of the card looking empty).
            ForEach(isToday ? Array(card.doneSteps.prefix(2)) : card.doneSteps) { d in
                DoneStepRow(step: d, color: c)
                    .transition(.asymmetric(insertion: .opacity, removal: .opacity))
            }
            if isToday, let step = card.nextStep, let sid = card.nextStepID {
                StepRow(model: model, stepID: sid, text: step, color: c).id(sid)
                    .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .opacity))
            }
            HStack(spacing: 6) {
                // Fixed-width labels on both sides so every card's track is the same width (shared scale).
                Text(card.plannedSeconds > 0 ? Fmt.hours(card.plannedSeconds) : "—").frame(width: 26, alignment: .leading)
                PlanActualBar(planned: card.plannedSeconds, actual: card.actualSeconds, runs: card.runSeconds,
                              scale: max(scale, card.actualSeconds, card.plannedSeconds), color: c)
                HStack(spacing: 0) {
                    Text(Fmt.hours(card.actualSeconds))
                    // Overrun is said in words, not colour.
                    if card.plannedSeconds > 0, card.actualSeconds - card.plannedSeconds >= 180 {
                        Text(" +" + Fmt.hours(card.actualSeconds - card.plannedSeconds)).foregroundStyle(Theme.now).fontWeight(.semibold)
                    }
                    Text(" · 最长 \(Fmt.minutes(card.longestRunSeconds))")
                }
                .lineLimit(1).fixedSize().frame(width: 122, alignment: .trailing)
            }
            .font(Theme.font(.caption)).foregroundStyle(Theme.faint)
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: card.doneSteps)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: card.nextStepID)
        .padding(.leading, 9).padding(.trailing, 8).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(dropTarget ? Theme.sphere("s4").opacity(0.18) : current ? c.opacity(0.10) : .clear)
        .clipShape(UnevenRoundedRectangle(bottomTrailingRadius: 8, topTrailingRadius: 8))
        .overlay(alignment: .leading) { Rectangle().fill(c).frame(width: 3) }
        .opacity(card.status == "active" ? 1 : 0.75)
        .contextMenu {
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
}

/// "之前 10:20–11:05 在飞书「增长组」，可能属于这条线（共 42m）· 认领 / 不要". Expands to the individual stretches.
struct ClaimRow: View {
    let model: AppModel
    let suggestion: ClaimSuggestion
    let lineName: String
    let color: Color
    @State private var open = CommandLine.arguments.contains("--demo-claim-open")   // demo screenshots only
    var body: some View {
        let places = Set(suggestion.items.map(\.place)).count
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 6) {
                Button { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                            .rotationEffect(.degrees(open ? 90 : 0))
                        VStack(alignment: .leading, spacing: 1) {
                            Text("之前 \(Fmt.hm(suggestion.start))–\(Fmt.hm(suggestion.end)) 在\(suggestion.mainPlace)\(places > 1 ? " 等 \(places) 处" : "")")
                                .lineLimit(1)
                            (Text("可能属于这条线 · 共 ") + Text(Fmt.minutes(suggestion.totalSeconds)).foregroundStyle(Theme.ink)
                             + Text(" · \(suggestion.items.count) 段"))
                                .lineLimit(1)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(open ? "收起" : "展开看每一段")
                Spacer(minLength: 2)
                Button("不要") { model.dismissClaim(suggestion) }.buttonStyle(MiniButton(color: Theme.faint))
                Button("认领") { model.claim(suggestion, lineName: lineName) }.buttonStyle(MiniButton(color: Theme.ink))
            }
            if open {
                ForEach(suggestion.items, id: \.start) { it in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(Fmt.hm(Date(timeIntervalSince1970: it.start)))–\(Fmt.hm(Date(timeIntervalSince1970: it.end)))")
                            .font(Theme.num(.caption)).foregroundStyle(Theme.dim).fixedSize()
                        Text(it.place).foregroundStyle(Theme.dim).lineLimit(1).fixedSize()
                        Text(it.reason).foregroundStyle(Theme.faint).lineLimit(1).help("现记在 \(it.currentlyIn)")
                        Spacer(minLength: 2)
                        // Where it sits now, when the stretches don't all sit in the same place.
                        if Set(suggestion.items.map(\.currentlyIn)).count > 1 {
                            Text("现记在 \(it.currentlyIn)").foregroundStyle(Theme.faint).lineLimit(1).fixedSize()
                        }
                    }
                    .padding(.leading, 12)
                }
            }
        }
        .font(Theme.font(.caption)).foregroundStyle(Theme.dim)
        .padding(.leading, 9).padding(.trailing, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(color.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(color.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
    }
}

/// An open next step: click the circle → it fills with a tick, the text is struck through, then it is completed
/// (an undo bar appears for a few seconds).
struct StepRow: View {
    let model: AppModel
    let stepID: String
    let text: String
    let color: Color
    @State private var ticked = false
    @State private var hover = false
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Button {
                guard !ticked else { return }
                withAnimation(.spring(response: 0.25, dampingFraction: 0.6)) { ticked = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { model.completeStep(stepID, text: text) }
            } label: {
                Image(systemName: ticked ? "checkmark.circle.fill" : "circle")
                    .font(Theme.font(.title))
                    .foregroundStyle(ticked ? color : hover ? Theme.ink : Theme.faint)
                    .scaleEffect(ticked ? 1.15 : 1)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 16, height: 16).contentShape(Rectangle())
            }
            .buttonStyle(.plain).onHover { hover = $0 }.help("做完了，勾掉")
            Text("下一步：\(text)").font(Theme.font(.body)).foregroundStyle(ticked ? Theme.faint : Theme.dim)
                .strikethrough(ticked, color: Theme.faint).lineLimit(2)
        }
    }
}

struct DoneStepRow: View {
    let step: DoneStep
    let color: Color
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "checkmark.circle.fill").font(Theme.font(.body)).foregroundStyle(color.opacity(0.8)).frame(width: 16)
            Text(step.text).strikethrough(true, color: Theme.faint).foregroundStyle(Theme.faint).lineLimit(1)
            Text(Fmt.hm(step.at) + (step.saidEntryID != nil ? " · 你说的" : "")).font(Theme.num(.caption)).foregroundStyle(Theme.faint.opacity(0.8)).fixedSize()
        }
        .font(Theme.font(.caption))
    }
}

/// Plan vs actual on the list's shared scale. Actual is one continuous bar made of the line's stretches in
/// time order: the longer a stretch ran unbroken, the more solid its colour (fragments are faint). Each
/// stretch holds its colour over its middle 40% and blends into the next. Plan is a thin outline box.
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
                    // A sliver stays visible as a short square-ended bar, not a dot.
                    let aw = min(w, max(3, actual * unit))
                    RoundedRectangle(cornerRadius: aw < 10 ? 1 : 3)
                        .fill(LinearGradient(stops: stops, startPoint: .leading, endPoint: .trailing))
                        .frame(width: aw, height: Self.height)
                }
                if planned > 0 {
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(Color.white.opacity(0.45), lineWidth: 1.2)
                        .frame(width: max(4, min(w, planned * unit)), height: Self.height + 4)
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

/// "搁置 1 ›    已完成 2 ›": two separate toggles. Shelved lines are paused (换上 brings one back);
/// completed lines are history (重新打开 undoes a completion).
/// One fold toggle: "搁置 [1] ›". Count in a badge, one chevron that turns down when open,
/// and the open one is highlighted, so it's clear which list is showing.
struct FoldLabel: View {
    let title: String
    let count: Int
    let isOpen: Bool
    var note: String? = nil
    var noteColor: Color = Theme.faint
    var body: some View {
        HStack(spacing: 5) {
            Text(title)
            Text("\(count)").font(Theme.num(.caption, .medium))
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Capsule().fill(Color.white.opacity(isOpen ? 0.14 : 0.07)))
            if let note { Text(note).font(Theme.font(.caption)).foregroundStyle(noteColor) }
            if count > 0 {
                // Only the rotation is animated: a view-wide .animation also animated the badge and chevron's
                // position when the list opening pushed this row up, so they trailed behind the text.
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    .animation(.easeOut(duration: 0.15)) { $0.rotationEffect(.degrees(isOpen ? 90 : 0)) }
            }
        }
        .foregroundStyle(isOpen ? Theme.ink : (count > 0 ? Theme.dim : Theme.faint))
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Capsule().fill(Color.white.opacity(isOpen ? 0.06 : 0)))
        .modifier(HoverHighlight())
        .contentShape(Capsule())
    }
}

struct ParkedLine: View {
    let model: AppModel
    let snap: TodaySnapshot
    private enum Open { case none, shelved, completed }
    @State private var open = Open.none
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Rectangle().fill(Theme.line).frame(height: 1).padding(.bottom, 3)
            HStack(spacing: 8) {
                Button {
                    open = open == .shelved ? .none : .shelved
                    if open == .shelved { model.markShelvedSeen() }
                } label: {
                    let unseen = snap.shelved.reduce(0) { $0 + $1.unseen }
                    FoldLabel(title: "搁置", count: snap.shelved.count, isOpen: open == .shelved,
                              note: unseen > 0 ? "新 \(unseen)" : nil, noteColor: Theme.sphere("s4"))
                }
                .buttonStyle(.plain).disabled(snap.shelved.isEmpty)
                Button { open = open == .completed ? .none : .completed } label: {
                    FoldLabel(title: "已完成", count: snap.completedCount, isOpen: open == .completed)
                }
                .buttonStyle(.plain).disabled(snap.completedCount == 0)
            }
            .lineLimit(1)
            if open == .shelved {
                ForEach(snap.shelved) { s in
                    HStack(spacing: 6) {
                        Text(s.name).foregroundStyle(Theme.dim).lineLimit(1)
                        if s.unseen > 0 { Text("\(s.unseen)").foregroundStyle(Theme.sphere("s4")).font(Theme.num(.caption)) }
                        Spacer()
                        if snap.active.count < SphereStore.maxActive {
                            Button("换上") { model.activateSphere(s.id, replacing: nil) }.buttonStyle(MiniButton(color: Theme.dim))
                        } else {
                            Menu("换上") {
                                ForEach(snap.active) { a in Button("换下「\(a.name)」") { model.activateSphere(s.id, replacing: a.id) } }
                            }
                            .menuStyle(.borderlessButton).fixedSize().font(Theme.font(.caption))
                        }
                    }
                    .padding(.leading, 10)
                    .draggable("sphere:\(s.id)") { Text(s.name).font(Theme.font(.body)).padding(4) }
                }
            }
            if open == .completed {
                ForEach(snap.completed) { c in
                    HStack(spacing: 6) {
                        Text(Fmt.md(c.completedAt)).font(Theme.num(.caption)).foregroundStyle(Theme.faint).fixedSize()
                        Text(c.name).foregroundStyle(Theme.dim).lineLimit(1)
                        Spacer()
                        Button("重新打开") { model.reopenSphere(c.id) }.buttonStyle(MiniButton(color: Theme.faint))
                    }
                    .padding(.leading, 10)
                }
                if snap.completedCount > snap.completed.count {
                    Text("只列最近 \(snap.completed.count) 条").font(Theme.font(.caption)).foregroundStyle(Theme.faint).padding(.leading, 10)
                }
            }
        }
        .font(Theme.font(.body)).foregroundStyle(Theme.faint)
        .onChange(of: snap.shelved.isEmpty) { _, empty in if empty, open == .shelved { open = .none } }
        .onChange(of: snap.completedCount) { _, n in if n == 0, open == .completed { open = .none } }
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

/// "收集箱 2 · 提醒 1 ›": pastes with no clear line, and reminders/deadlines still ahead.
struct InboxLine: View {
    let model: AppModel
    let snap: TodaySnapshot
    @AppStorage("widget.inbox.open") private var open = false
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { open.toggle() } label: {
                HStack(spacing: 8) {
                    FoldLabel(title: "收集箱", count: snap.inbox.count, isOpen: open)
                    if !snap.upcoming.isEmpty {
                        Text("提醒 \(snap.upcoming.count)" + (snap.upcoming.first.map { " · 下一个 \(Fmt.when($0.due, now: snap.now))" } ?? ""))
                            .foregroundStyle(Theme.faint)
                    }
                }
                .lineLimit(1).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                ForEach(snap.upcoming) { r in
                    HStack(spacing: 6) {
                        Text(r.kind == "deadline" ? "截止" : "⏰").foregroundStyle(r.kind == "deadline" ? Theme.now.opacity(0.85) : Theme.sphere("s4"))
                        Text(Fmt.when(r.due, now: snap.now)).font(Theme.num(.caption)).foregroundStyle(Theme.dim).fixedSize()
                        Text(r.text).foregroundStyle(Theme.dim).lineLimit(1)
                        Spacer()
                        Button("取消") { model.cancelReminder(r.id) }.buttonStyle(MiniButton(color: Theme.faint))
                    }
                    .padding(.leading, 10)
                }
                ForEach(snap.inbox) { e in
                    HStack(spacing: 6) {
                        if let l = IntentText.label(e.intents) { Text(l).foregroundStyle(IntentText.color(e.intents)).fixedSize() }
                        Text(e.title).foregroundStyle(Theme.dim).lineLimit(1).help(e.text ?? e.title)
                        Spacer()
                        if !snap.active.isEmpty {
                            Menu {
                                ForEach(snap.active) { a in Button(a.name) { model.fileEntry(e.id, to: a.id) } }
                            } label: {
                                Text("归到…").font(Theme.font(.caption))
                            }
                            .menuStyle(.button).buttonStyle(MiniButton(color: Theme.dim)).menuIndicator(.hidden).fixedSize()
                        }
                        Button("清掉") { model.fileEntry(e.id, to: nil) }.buttonStyle(MiniButton(color: Theme.faint))
                    }
                    .padding(.leading, 10)
                }
            }
        }
        .font(Theme.font(.body)).foregroundStyle(Theme.faint)
    }
}

struct CaptureArea: View {
    let model: AppModel
    let snap: TodaySnapshot
    /// The viewed day: its pasted material is listed; the box always pastes into today.
    var day: TodaySnapshot
    var isToday = true
    @State private var pulse = false
    @State private var draft = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Rectangle().fill(Theme.line).frame(height: 1).padding(.horizontal, -12).padding(.bottom, 4)
            if !isToday, day.recent.isEmpty {
                Text("这天没有粘贴的内容").font(Theme.font(.caption)).foregroundStyle(Theme.faint)
            }
            ForEach(day.recent.reversed()) { r in
                HStack(spacing: 4) {
                    Text(Fmt.hm(r.at)).font(Theme.num(.caption)).foregroundStyle(Theme.faint)
                    if let d = r.completed.first {
                        // "贡献数据邮件已回复" ticked off a step: say which one, offer undo today.
                        Text("✓ 完成「\(d.text)」").foregroundStyle(Theme.sphere("s3")).lineLimit(1)
                        Spacer(minLength: 2)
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
                        if let t = r.remindAt { Text("⏰ \(Fmt.when(t, now: snap.now))").foregroundStyle(Theme.sphere("s4")).fixedSize() }
                        if let t = r.dueAt { Text("截止 \(Fmt.when(t, now: snap.now))").foregroundStyle(Theme.now.opacity(0.85)).fixedSize() }
                        if !r.contentRead { Text("未读到内容").foregroundStyle(Theme.now.opacity(0.8)).fixedSize() }
                    }
                }
                .font(Theme.font(.caption))
                if let a = r.answer {
                    // A question gets its answer right under it.
                    Text(a).font(Theme.font(.caption)).foregroundStyle(Theme.ink.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true).padding(.leading, 40)
                }
            }
            if snap.untidied > 0 {
                HStack(spacing: 6) {
                    Circle().fill(Theme.sphere("s4")).frame(width: 6, height: 6).opacity(pulse ? 0.3 : 1)
                        .onAppear { withAnimation(.easeInOut(duration: 0.7).repeatForever()) { pulse = true } }
                    Text(snap.tidyRunning ? "\(snap.untidied) 条 → 快速整理中" : "\(snap.untidied) 条待整理（停止粘贴 20 秒后开始）")
                        .font(Theme.font(.caption)).foregroundStyle(Theme.dim)
                }
            }
            if let e = model.inboxError { Text(e).font(Theme.font(.caption)).foregroundStyle(Theme.now).lineLimit(2) }
            TextField(isToday ? "粘贴想法、链接、图片，或写「…做完了」 ⌘V" : "粘贴到今天…  ⌘V", text: $draft, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(1...4)
                .font(Theme.font(.body)).foregroundStyle(Theme.ink)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.2)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line))
                .onSubmit {
                    let t = draft; draft = ""
                    Task { await model.ingest([.text(t)], source: "typed") }
                }
        }
        .padding(.bottom, 12)
    }
}

struct MiniView: View {
    let focus: FocusBlockState
    let now: Date
    let onExpand: () -> Void
    var body: some View {
        let total = focus.end.timeIntervalSince(focus.start)
        let left = max(0, focus.end.timeIntervalSince(now))
        VStack(alignment: .leading, spacing: 4) {
            Text("专注中 · \(focus.sphereName) · 还剩 \(Int((left / 60).rounded())) 分钟")
                .font(Theme.font(.caption)).foregroundStyle(Theme.dim).lineLimit(1)
            Text(focus.title ?? focus.sphereName).font(Theme.font(.title, .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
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
        .padding(.horizontal, 14).padding(.vertical, 12)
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
