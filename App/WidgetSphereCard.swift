import AppKit
import MDACore
import SwiftUI

/// Fixed three rows, 60 high: name (200) / next step, else the latest ticked step, else empty (icon 200, text 220) /
/// progress bar (220) with "计划 · 实际" ending at 516.
struct SphereCardView: View {
    let model: AppModel
    let card: SphereCard
    var isToday = true
    /// Seconds that fill the whole bar (shared by all cards in the list).
    var scale: Double = 0
    /// Position in the list when it entered, so its bar draws in on the same beat as the card.
    var appearIndex = 0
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
                }
                if current {
                    HStack(spacing: Space.s1) {
                        Circle().fill(Theme.now).frame(width: 6, height: 6)
                        Text("现在")
                    }
                    .font(Theme.font(.caption)).foregroundStyle(Theme.now)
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
            }
            .frame(height: 16)
            Group {
                if isToday, let waiting = model.snapshot?.briefs[card.id]?.waiting, !waiting.isEmpty {
                    Button("等待 · " + waiting) { editingBrief = true }.buttonStyle(.plain).lineLimit(1).help(waiting)
                } else if let d = undoneStep {
                    // Just ticked: the step stays on its row with 撤销 until the offer lapses.
                    DoneStepRow(step: d, color: c) { model.performUndo() }.transition(.opacity)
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
                CardNumbers(card: card).contentTransition(.numericText()).frame(width: WidgetGrid.numbersWidth, alignment: .trailing)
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
        .overlay(alignment: .leading) { Rectangle().fill(c).frame(width: 4) }
        .clipShape(RoundedRectangle(cornerRadius: Space.card, style: .continuous))
        .opacity(card.status == "active" ? 1 : 0.75)
        .help("最长连续 \(Fmt.minutes(card.longestRunSeconds))")
        .popover(isPresented: $editingBrief) { BriefEditor(model: model, card: card) }
        .contextMenu {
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
    /// Set while its undo is on offer: 撤销 flush with the card's right edge.
    var onUndo: (() -> Void)? = nil
    var body: some View {
        HStack(spacing: Space.s1) {
            Image(systemName: "checkmark.circle.fill").font(Theme.font(.body)).foregroundStyle(color.opacity(0.8))
                .frame(width: WidgetGrid.icon, height: WidgetGrid.icon)
            Text(step.text).font(Theme.font(.body)).strikethrough(true, color: Theme.faint).foregroundStyle(Theme.faint).lineLimit(1)
            Text(Fmt.hm(step.at) + (step.saidEntryID != nil ? " · 你说的" : "")).font(Theme.num(.caption)).foregroundStyle(Theme.faint.opacity(0.8)).fixedSize()
            if let onUndo {
                Spacer(minLength: Space.s2)
                Button("撤销", action: onUndo).buttonStyle(MiniButton(color: Theme.ink))
            }
        }
    }
}
