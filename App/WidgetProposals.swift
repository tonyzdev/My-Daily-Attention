import AppKit
import MDACore
import SwiftUI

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
            Text(title).widgetContent().font(Theme.font(.title, .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
            VStack(alignment: .leading, spacing: Space.s1) {
                Text("依据：" + check.evidence).widgetContent().font(Theme.font(.caption)).foregroundStyle(Theme.faint).lineLimit(2)
                HStack(spacing: Space.s1) {
                    if check.kind == "stale" {
                        Button("在等") { model.answerCheck(check, .waiting) }.buttonStyle(MiniButton(color: Theme.dim))
                    }
                    Button("还在做") { model.answerCheck(check, .ongoing) }.buttonStyle(MiniButton(color: Theme.dim))
                    Button("搁置") { model.answerCheck(check, .shelved) }.buttonStyle(MiniButton(color: Theme.dim))
                    Spacer()
                    Button("完成归档") { model.answerCheck(check, .completed) }.buttonStyle(MiniButton(color: Theme.success))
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
    private var suggestedParent: SphereCard? {
        guard let id = proposal.suggestedParentID else { return nil }
        return model.snapshot?.active.first { $0.id == id }
    }
    var body: some View {
        BarredRow(color: Theme.warning) {
            HStack(spacing: Space.s1) {
                if editing {
                    TextField("线名", text: $name).textFieldStyle(.plain).font(Theme.font(.title, .semibold))
                        .padding(.horizontal, Space.s1)
                        .background(RoundedRectangle(cornerRadius: Space.bar).fill(Theme.inset))
                        .onSubmit { if suggestedParent == nil { model.confirmSphere(proposal.id, name: name) } }
                } else {
                    Text(proposal.name).widgetContent().font(Theme.font(.title, .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
                }
                Text("AI 提议的新线").font(Theme.font(.caption)).foregroundStyle(Theme.warning).fixedSize()
                Spacer(minLength: 0)
                if total > 1 {
                    Button { onStep(-1) } label: { Image(systemName: "chevron.left") }.buttonStyle(MiniButton(color: Theme.dim))
                    Text("\(position)/\(total)").font(Theme.font(.caption)).monospacedDigit().foregroundStyle(Theme.dim).fixedSize()
                    Button { onStep(1) } label: { Image(systemName: "chevron.right") }.buttonStyle(MiniButton(color: Theme.dim))
                }
            }
            VStack(alignment: .leading, spacing: Space.s1) {
                if let r = proposal.reproposal {
                    Text(r).widgetContent().font(Theme.font(.caption)).foregroundStyle(Theme.dim).lineLimit(1)
                }
                if !proposal.evidence.isEmpty {
                    Text("依据：" + proposal.evidence.joined(separator: " · ")).widgetContent().font(Theme.font(.caption)).foregroundStyle(Theme.faint).lineLimit(1)
                }
                if let parent = suggestedParent {
                    HStack(spacing: Space.s1) {
                        Text("建议归入「\(parent.name)」").widgetContent().font(Theme.font(.caption))
                            .foregroundStyle(Theme.dim).lineLimit(1)
                        Spacer(minLength: 0)
                        Button("确认归入") {
                            model.confirmSphere(proposal.id, name: editing ? name : nil, parentID: parent.id)
                        }.buttonStyle(MiniButton(color: Theme.warning)).fixedSize()
                    }
                }
                HStack(spacing: Space.s1) {
                    Button("不要") { model.rejectSphere(proposal.id) }.buttonStyle(MiniButton(color: Theme.faint))
                        .help("这次不要；之后有足够多的新活动时可能再提")
                    Button("别再提") { model.rejectSphere(proposal.id, forever: true) }.buttonStyle(MiniButton(color: Theme.faint))
                        .help("不要，以后相近的名字也不再提议")
                    Button(editing ? (suggestedParent == nil ? "确认改名" : "独立创建") : "改名") {
                        if editing { model.confirmSphere(proposal.id, name: name) } else { name = proposal.name; editing = true }
                    }.buttonStyle(MiniButton(color: Theme.dim))
                    Spacer()
                    if !editing { Button(suggestedParent == nil ? "确认" : "独立创建") { model.confirmSphere(proposal.id, name: nil) }.buttonStyle(MiniButton(color: Theme.warning)) }
                }
            }
            .padding(.leading, WidgetGrid.textX - WidgetGrid.nameX)
        }
    }
}
