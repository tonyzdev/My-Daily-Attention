import AppKit
import MDACore
import SwiftUI

/// Pass a single summary from the list's presentation policy. nil hides the row.
enum ProjectCardProgress {
    case waiting(String), next(String, String), done(DoneStep)
    case custom(AnyView)


}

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
    @Binding var expanded: Bool
    let progress: ProjectCardProgress?
    @Environment(\.blurWidgetContent) private var masked
    @State private var droppedChild: SphereCard?
    private var canGroup: Bool {
        isToday && card.status == "active" && card.children.isEmpty && card.inactiveChildren.isEmpty
    }

    private func target(at point: CGPoint) -> String? {
        frames.first { $0.key != card.id && model.lineOrder.displayed.contains($0.key) && $0.value.insetBy(dx: 0, dy: -WidgetGrid.cardGap / 2).contains(point) }?.key
    }

    @State private var hovering = false
    @State private var menuID: ObjectIdentifier?
    @State private var dropTarget = false
    /// Renaming in place (right-click → 改名): Enter or clicking away saves, Esc cancels.
    @State private var renaming = false
    @State private var newName = ""
    @State private var editingBrief = false
    @State private var newFollow = false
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
        ProjectCardLayout(header: {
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
                    if canGroup {
                        title.draggable("child:\(card.id)") { Text(masked ? "子项目" : card.name) }
                            .help("拖动名称到顶层卡片可归入项目")
                    } else { title }
                }
                if !renaming {
                    Spacer(minLength: 0)
                    if isToday, card.parentID == nil { reorderHandle }
                }
            }
        }, progress: progressRow) {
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
            .overlay(alignment: .leading) {
                if !renaming, !card.children.isEmpty {
                    disclosureButton
                        .offset(x: WidgetGrid.branchX - WidgetGrid.nameX - 11)
                }
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: card.doneSteps)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: card.nextStepID)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: undoneStep?.id)
        .animation(Motion.settle, value: card.actualSeconds)   // the bar grows and the numbers roll as time accrues
        .padding(.leading, WidgetGrid.nameX)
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
        .popover(isPresented: $newFollow) { NewFollowUp(model:model,card:card) }
        .popover(isPresented: $editingBrief) { BriefEditor(model: model, card: card) }
        .contextMenu { cardActions }
        .alert("归入项目？", isPresented: Binding(get: { droppedChild != nil }, set: { if !$0 { droppedChild = nil } }),
               presenting: droppedChild) { child in
            Button("归入") { model.setParent(child.id, parentID: card.id); expanded = true }
            Button("取消", role: .cancel) {}
        } message: { child in
            Text(masked ? "归入后会汇总历史用时，可随时移出。" : "将「\(child.name)」归入「\(card.name)」并汇总历史用时。可随时移出。")
        }
        .dropDestination(for: String.self) { ids, _ in
            guard isToday, card.parentID == nil, let value = ids.first else { return false }
            if value.hasPrefix("child:") {
                let id = String(value.dropFirst("child:".count))
                guard id != card.id, let child = model.snapshot?.allActiveCards.first(where: { $0.id == id }),
                      child.parentID != card.id, child.children.isEmpty, child.inactiveChildren.isEmpty else { return false }
                droppedChild = child
                return true
            }
            guard value.hasPrefix("sphere:") else { return false }
            model.activateSphere(String(value.dropFirst("sphere:".count)), replacing: card.id)
            return true
        } isTargeted: { dropTarget = isToday && card.parentID == nil && $0 }
    }

    private var disclosureButton: some View {
        let action = expanded ? "收起子项目" : "展开子项目"
        return Button { withAnimation(Motion.settle) { expanded.toggle() } } label: {
            Image(systemName: expanded ? "minus.circle" : "plus.circle")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(Theme.sphere(card.colorToken))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(action)
        .accessibilityValue("\(card.children.count) 个子项目")
        .help(action)
    }

    private var progressRow: AnyView? {
        let color = Theme.sphere(card.colorToken)
        if isToday, let step = undoneStep, let offer = model.undo {
            return AnyView(DoneStepRow(step: step, color: color, offer: offer) { model.performUndo(offer.id) })
        }
        switch progress {
        case .waiting(let text):
            return AnyView(Button("等待 · " + text) { editingBrief = true }.buttonStyle(.plain).widgetHelp(text).widgetContent())
        case .next(let id, let text):
            return AnyView(StepRow(model: model, stepID: id, text: text, color: color).id(id))
        case .done(let step):
            return AnyView(DoneStepRow(step: step, color: color))
        case .custom(let row): return AnyView(row.widgetContent())
        case nil: return nil
        }
    }

    private var title: some View {
        Text(card.name).widgetContent().font(Theme.font(.title, .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
            .accessibilityLabel(Text("当前工作线，\(card.name)"), isEnabled: isToday && card.isCurrent)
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
        if isToday && !masked && card.status == "active" { Button("新建跟进…"){newFollow=true} }
        if isToday && model.skydive.enabled {
            Button("查看关联委托…") { model.skydive.filter = card.id; model.skydive.showing = true }
        }
        if canGroup, let roots = model.snapshot?.active, roots.contains(where: { $0.id != card.id && $0.id != card.parentID }) {
            Menu("归入项目") {
                ForEach(roots.enumerated(), id: \.element.id) { index, root in
                    if root.id != card.id && root.id != card.parentID {
                        Button(masked ? "工作线 \(index + 1)" : root.name) { model.setParent(card.id, parentID: root.id) }
                    }
                }
            }
        }
        if isToday, card.parentID != nil {
            Button("移出父项目") { model.setParent(card.id, parentID: nil) }
        }
        if isToday, !card.inactiveChildren.isEmpty {
            Menu("移出已搁置或完成的子项目") {
                ForEach(card.inactiveChildren.keys.sorted().enumerated(), id: \.element) { index, id in
                    Button(masked ? "子项目 \(index + 1)" : card.inactiveChildren[id] ?? "") { model.setParent(id, parentID: nil) }
                }
            }
        }
        if isToday, card.parentID == nil {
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
        if isToday, !masked, let snap = model.snapshot {
            let related = RelatedNotes.matches(snap, card: card)
            if !related.isEmpty {
                Menu("相关收藏 · \(related.count)") {
                    ForEach(related) { item in
                        Menu(item.title) {
                            if let text = item.text {
                                Button("复制原文") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(text, forType: .string)
                                }
                            }
                            Button("归入当前项目") { model.fileEntry(item.id, to: card.id) }
                        }
                    }
                }
            }
        }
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
        let parts = card.children.isEmpty ? [] : ["直接投入  \(Fmt.minutes(card.directSeconds))"] +
            card.children.map { "\($0.name)  \(Fmt.minutes($0.actualSeconds))" }
        let assist = card.assistedSeconds > 0 ? ["其中 Skydive 协助  \(Fmt.minutes(card.assistedSeconds))"] : []
        let claimed = card.claimedSeconds > 0 ? ["其中追溯  \(Fmt.minutes(card.claimedSeconds))"] : []
        let extra = hasOverrun ? ["超出计划  " + Fmt.hours(card.actualSeconds - card.plannedSeconds)] : []
        ViewThatFits(in: .horizontal) {
            numbers(showOverrun: true).fixedSize(horizontal: true, vertical: false)
            numbers(showOverrun: false)
        }
        .widgetHelp((extra + parts + assist + claimed).joined(separator: "\n"))
    }

    private var hasOverrun: Bool {
        card.plannedSeconds > 0 && card.actualSeconds - card.plannedSeconds >= 180
    }

    private func numbers(showOverrun: Bool) -> some View {
        HStack(spacing: 0) {
            if card.plannedSeconds > 0 { Text("计划 \(Fmt.hours(card.plannedSeconds)) · ") }
            Text(card.children.isEmpty ? "估计 " : "合计 ")
            Text(card.parentID == nil ? Fmt.hours(card.actualSeconds) : Fmt.minutes(card.actualSeconds)).foregroundStyle(Theme.dim)
            if showOverrun && hasOverrun {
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
