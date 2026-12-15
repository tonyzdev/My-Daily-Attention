import AppKit
import MDACore
import SwiftUI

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
    @Binding var selected: String?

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
        let chosen = selected == card.id
        VStack(alignment: .leading, spacing: Space.s1) {
            HStack(spacing: Space.s2) {
                if renaming {
                    // ↵ or ✓ saves, Esc or ✕ cancels, a click anywhere else saves (the widget panel doesn't take the
                    // field's focus away on such a click, so it is watched for directly).
                    HStack(spacing: Space.s1) {
                        TextField("线名", text: $newName).textFieldStyle(.plain).font(Theme.font(.title, .semibold))
                            .foregroundStyle(Theme.ink)
                            .padding(.horizontal, Space.s1)
                            .background(RoundedRectangle(cornerRadius: Space.bar).fill(Theme.inset))
                            .focused($nameFocused)
                            .onSubmit { commitRename() }
                            .onExitCommand { renaming = false }
                            .onChange(of: nameFocused) { _, f in if !f, renaming { commitRename() } }
                            .onAppear { nameFocused = true }
                        Button { commitRename() } label: { Image(systemName: "checkmark").font(Theme.font(.caption, .semibold)) }
                            .buttonStyle(MiniButton(color: Theme.success)).help("保存（↵）")
                        Button { renaming = false } label: { Image(systemName: "xmark").font(Theme.font(.caption, .semibold)) }
                            .buttonStyle(MiniButton(color: Theme.faint)).help("取消（Esc）")
                    }
                    .onClickOutside { if renaming { commitRename() } }
                } else {
                    Text(card.name).widgetContent().font(Theme.font(.title, .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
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
                            .foregroundStyle(phase == .blocked ? Theme.error : Theme.warning).fixedSize()
                    }
                }
                if isToday && model.skydive.enabled {
                    DelegationBadge(board:model.skydive,card:card)
                }
                if current, let snap = model.snapshot {
                    let related = RelatedNotes.matches(snap, card: card)
                    if !related.isEmpty { RelatedNotesButton(model: model, card: card, items: related) }
                }
                if card.claimedSeconds >= 60 {
                    Text("含追溯 \(Fmt.minutes(card.claimedSeconds))").font(Theme.font(.caption)).foregroundStyle(Theme.dim)
                        .padding(.horizontal, Space.s1).background(Capsule().fill(Theme.chip))
                        .help("其中 \(Fmt.minutes(card.claimedSeconds)) 是确认这条线后，从今天早些时候认领来的（右键可撤销）")
                }
                if card.status != "active" {
                    Text(card.status == "archived" ? "已完成" : card.status == "shelved" ? "已搁置" : "待确认")
                        .font(Theme.font(.caption)).foregroundStyle(Theme.dim)
                        .padding(.horizontal, Space.s1).background(Capsule().fill(Theme.chip))
                }
                if isToday, !renaming {
                    Spacer(minLength: 0)
                    reorderHandle
                }
            }
            .frame(height: 16)
            Group {
                if isToday, let waiting = model.snapshot?.briefs[card.id]?.waiting, !waiting.isEmpty {
                    Button("等待 · " + waiting) { editingBrief = true }.buttonStyle(.plain).lineLimit(1).widgetHelp(waiting).widgetContent()
                } else if let d = undoneStep, let offer = model.undo {
                    // Just ticked: the step stays on its row with 撤销 until the offer lapses.
                    DoneStepRow(step: d, color: c, offer: offer) { model.performUndo(offer.id) }.transition(.opacity)
                } else if isToday, model.skydive.enabled, let delegated = model.skydive.primary(for:card.id),
                          (delegated.phase == .active || card.nextStep == nil) {
                    Button {
                        model.skydive.filter=card.id
                        model.skydive.showing=true
                    } label: {
                        HStack(spacing:Space.s1){
                            Text(delegated.status(at:Date()).label).fixedSize()
                            Text(delegated.displayTitle).lineLimit(1).widgetContent()
                        }.font(Theme.font(.caption)).foregroundStyle(Theme.dim)
                    }.buttonStyle(.plain).widgetHelp(delegated.displayTitle)
                } else if isToday, let step = card.nextStep, let sid = card.nextStepID {
                    StepRow(model: model, stepID: sid, text: step, color: c).id(sid)
                        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .opacity))
                } else if let d = card.doneSteps.last {
                    DoneStepRow(step: d, color: c).transition(.opacity)
                } else {
                    Text(isToday ? model.snapshot?.briefs[card.id]?.goal ?? "" : "").widgetContent()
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
        .background(dropTarget ? Theme.selection : current ? c.opacity(0.10) : .clear)
        .overlay {
            let shape = RoundedRectangle(cornerRadius: Space.card, style: .continuous)
            shape.fill(c.opacity(chosen ? 0.10 : menuID != nil ? 0.16 : hovering ? 0.045 : 0))
                .overlay(shape.strokeBorder(c.opacity(chosen ? 1 : menuID != nil ? 0.95 : hovering ? 0.35 : 0), lineWidth: 1.5))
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
        .opacity(selected != nil && !chosen ? 0.64 : (card.status == "active" || chosen ? 1 : 0.75))
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .contentShape(Rectangle())
        .gesture(TapGesture().onEnded {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { selected = chosen ? nil : card.id }
        }, isEnabled: !renaming)
        .allowsWindowActivationEvents()
        .help("最长连续 \(Fmt.minutes(card.longestRunSeconds)) · " + (isToday ? "单击高亮时间轴，再点恢复全览，右键查看项目记忆与 Agent" : "单击高亮时间轴，再点恢复全览"))
        .popover(isPresented: $editingBrief) { BriefEditor(model: model, card: card) }
        .contextMenu { cardActions }
        // Drop a shelved line here: it comes in, this one goes to the shelf.
        .dropDestination(for: String.self) { ids, _ in
            guard isToday, let id = ids.first?.replacingOccurrences(of: "sphere:", with: ""), ids.first?.hasPrefix("sphere:") == true else { return false }
            model.activateSphere(id, replacing: card.id); return true
        } isTargeted: { dropTarget = isToday && $0 }
    }

    private var reorderHandle: some View {
        Image(systemName: "line.3.horizontal")
            .font(Theme.font(.caption)).foregroundStyle(Theme.dim)
            .opacity(hovering ? 1 : 0)
            .animation(.easeOut(duration: 0.12), value: hovering)
            .frame(width: 24, height: 18).contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 3, coordinateSpace: .named("workLines"))
                    .updating(moveTarget) { value, targetID, _ in
                        targetID = target(at: value.location)
                    }
                    .onEnded { value in
                        if let id = target(at: value.location) {
                            model.moveCard(card.id,to:id,drag:true)
                        }
                    }
            )
            .help("拖到另一张卡片排序，跨组时跟随目标的置顶状态")
            .accessibilityLabel("拖动调整工作线顺序")
    }

    @ViewBuilder private var cardActions: some View {
        if isToday {
            Button(model.lineOrder.pinned.contains(card.id) ? "取消置顶" : "置顶") {
                let before=model.lineOrder
                model.lineOrder.togglePin(card.id)
                if before != model.lineOrder { model.countUsage(model.lineOrder.pinned.contains(card.id) ? .pin : .unpin) }
            }
            let ids = model.lineOrder.displayed
            if let i = ids.firstIndex(of: card.id) {
                if i > 0 { Button("上移") { model.moveCard(card.id,to:ids[i - 1],drag:false) } }
                if i + 1 < ids.count { Button("下移") { model.moveCard(card.id,to:ids[i + 1],drag:false) } }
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

    private func commitRename() {
        guard renaming else { return }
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
                            Text("可能属于这条线 · 共 \(Text(Fmt.minutes(suggestion.totalSeconds)).foregroundStyle(Theme.ink)) · \(suggestion.items.count) 段")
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
                                Text(it.place).widgetContent().foregroundStyle(Theme.dim)
                                Text(it.reason).widgetContent().foregroundStyle(Theme.faint).widgetHelp("现记在 \(it.currentlyIn)")
                                // Where it sits now, when the stretches don't all sit in the same place.
                                if mixed { Text("现记在 \(it.currentlyIn)").widgetContent().foregroundStyle(Theme.faint) }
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
                Text(" +" + Fmt.hours(card.actualSeconds - card.plannedSeconds)).foregroundStyle(Theme.warning).fontWeight(.semibold)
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
            Text("下一步：\(text)").widgetContent().font(Theme.font(.body)).foregroundStyle(ticked ? Theme.faint : Theme.dim)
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
            Text(step.text).widgetContent().font(Theme.font(.body)).strikethrough(true, color: Theme.faint).foregroundStyle(Theme.faint).lineLimit(1)
            Text(Fmt.hm(step.at) + (step.saidEntryID != nil ? " · 你说的" : "")).font(Theme.num(.caption)).foregroundStyle(Theme.faint).fixedSize()
            if let offer, let onUndo {
                Spacer(minLength: Space.s2)
                TimedUndoButton(offer: offer, tint: color, action: onUndo)
            }
        }
    }
}
