import AppKit
import MDACore
import SwiftUI

/// The morning report ("日梦晨报"): a normal floating window, opened automatically the first time the user is
/// back at the computer after a nightly daydream, or from the widget chip / menu.
@MainActor
final class ReportController {
    private var panel: NSPanel?
    let model: AppModel
    init(model: AppModel) { self.model = model }

    func show() {
        guard let rep = model.report else { return }
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 720),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
            // No .fullSizeContentView: the content sits below the title bar, so scrolled text never runs under the
            // title and the traffic lights. The transparent title bar shows the window colour, so it still looks seamless.
            p.titlebarAppearsTransparent = true
            p.appearance = NSAppearance(named: .darkAqua)
            p.isFloatingPanel = true
            p.level = .floating
            p.hidesOnDeactivate = false
            p.isReleasedWhenClosed = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.backgroundColor = NSColor(Theme.glass)
            p.contentViewController = NSHostingController(rootView: ReportView(model: model))
            p.center()
            panel = p
        }
        panel?.title = "日梦晨报 · \(rep.day)"
        NSApp.activate()
        panel?.makeKeyAndOrderFront(nil)
        model.markReportShown()
        SelfTest.log("report_window shown day=\(rep.day) window=\(panel?.windowNumber ?? -1)")
    }

    var windowNumber: Int? { panel?.isVisible == true ? panel?.windowNumber : nil }
}

struct ReportView: View {
    @Bindable var model: AppModel
    @State private var answer = ""
    @State private var showTrace = false
    @State private var details = false

    var body: some View {
        if let stored = model.report {
            let r = stored.report
            ScrollView {
                VStack(alignment: .leading, spacing: Space.s6) {
                    header(r)
                    if let snap = model.snapshot { DecisionBar(model: model, snap: snap) }
                    if !r.mismatch.isEmpty { findings(r) }
                    if let q = r.question { question(q, stored.answers) }
                    DisclosureGroup("查看对账和最初建议", isExpanded: $details) {
                        Block("按工作线对账", note: "生成时的快照 · 活动归属由 AI 估计") { LineTable(rows: r.rows) }
                        patterns(r)
                        if !r.adjustments.isEmpty || !r.plan.isEmpty { tomorrow(r) }
                        if !r.suggestions.isEmpty {
                            Block("建议") {
                                VStack(alignment: .leading, spacing: Space.s2) {
                                    ForEach(Array(r.suggestions.enumerated()), id: \.offset) { _, s in
                                        Bullet(icon: "lightbulb", color: Theme.sphere("s4"), text: s)
                                    }
                                }
                            }
                        }
                        if let checks = r.lineChecks, !checks.isEmpty {
                            Block("工作线状态", note: "在小组件里回答；不回答就什么都不变") {
                                VStack(alignment: .leading, spacing: Space.s2) {
                                    ForEach(Array(checks.enumerated()), id: \.offset) { _, c in
                                        Bullet(icon: "questionmark.circle", color: Theme.sphere("s3"), text: c)
                                    }
                                }
                            }
                        }
                    }
                    trace(r)
                }
                .padding(.horizontal, Space.s6).padding(.top, Space.s4).padding(.bottom, Space.s6)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .background(Theme.glass)
            .environment(\.colorScheme, .dark)
            .frame(minWidth: 520, minHeight: 460)
        } else {
            Text("还没有晨报").foregroundStyle(Theme.dim).frame(width: 480, height: 300)
        }
    }

    // MARK: Sections

    private func header(_ r: MorningReport) -> some View {
        VStack(alignment: .leading, spacing: Space.s4) {
            VStack(alignment: .leading, spacing: Space.s1) {
                Text("\(Self.md(r.day)) 复盘" + (r.isCalendarDay ? "（按日历日）" : "")).font(Theme.font(.display, .bold)).foregroundStyle(Theme.ink)
                Text("生成于 \(Fmt.hm(Date(timeIntervalSince1970: r.generatedAt))) · 用时 \(Int(r.wallSeconds) / 60) 分 \(Int(r.wallSeconds) % 60) 秒 · \(r.trigger == "auto" ? "自动" : "手动")")
                    .font(Theme.font(.caption)).foregroundStyle(Theme.faint)
            }
            // Same tiles as the widget: 104 wide (the widget's (328 − 2 × 8) / 3), 8 apart, radius 8.
            HStack(spacing: Space.s2) {
                StatTile(value: Fmt.hours(Double(r.atComputerMin) * 60), label: "在电脑前").frame(width: StatTile.width)
                StatTile(value: "\(r.longestMin)m", label: "最长连续段").frame(width: StatTile.width)
                StatTile(value: "\(r.switches)", label: "工作线切换").frame(width: StatTile.width)
                if r.unattributedMin > 0 { StatTile(value: "\(r.unattributedMin)m", label: "未归属").frame(width: StatTile.width) }
            }
        }
    }

    private func findings(_ r: MorningReport) -> some View {
        VStack(alignment: .leading, spacing: Space.s3) {
            if !r.mismatch.isEmpty {
                VStack(alignment: .leading, spacing: Space.s2) {
                    Text("昨日回顾").font(Theme.font(.caption, .semibold)).foregroundStyle(Theme.now)
                    Text(r.mismatch).font(Theme.font(.title, .medium)).foregroundStyle(Theme.ink)
                        .lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.leading, Space.s4).padding([.vertical, .trailing], Space.s3).frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.now.opacity(0.08))
                .overlay(alignment: .leading) { Rectangle().fill(Theme.now).frame(width: 4) }
                .clipShape(RoundedRectangle(cornerRadius: Space.card, style: .continuous))
            }
        }
    }

    private func patterns(_ r: MorningReport) -> some View {
        VStack(alignment: .leading, spacing: Space.s3) {
            ForEach(Array(r.patterns.enumerated()), id: \.offset) { _, p in
                VStack(alignment: .leading, spacing: Space.s2) {
                    HStack(spacing: Space.s2) {
                        Text("可能的规律").font(Theme.font(.caption, .semibold)).foregroundStyle(Theme.sphere("s1"))
                        Tag(text: "第 \(p.occurrences) 次出现")
                    }
                    Text(p.statement).font(Theme.font(.body)).foregroundStyle(Theme.ink)
                        .lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                }
                .padding(Space.s3).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Space.card, style: .continuous).fill(Color.white.opacity(0.04)))
            }
        }
    }

    /// "25:30" (the plan's clock past midnight) → "次日 01:30".
    static func clock(_ s: String) -> String {
        guard let sec = PlanCheck.seconds(s), sec >= 86_400 else { return s }
        return "次日 " + PlanCheck.hhmm(sec - 86_400)
    }

    private func tomorrow(_ r: MorningReport) -> some View {
        Block("\(Self.md(r.tomorrow)) 的原始建议", note: "仅供回顾，查看晨报不会自动采纳") {
            VStack(alignment: .leading, spacing: Space.s3) {
                if !r.plan.isEmpty {
                    // Past midnight a time reads "次日 01:30": the column widens so it stays on one line.
                    let timeW: CGFloat = r.plan.contains { Self.clock($0.start).hasPrefix("次日") || Self.clock($0.end).hasPrefix("次日") } ? 176 : 100
                    VStack(spacing: 0) {
                        ForEach(Array(r.plan.enumerated()), id: \.offset) { i, b in
                            HStack(alignment: .firstTextBaseline, spacing: Space.s3) {
                                Text("\(Self.clock(b.start))–\(Self.clock(b.end))").font(Theme.num(.body)).foregroundStyle(Theme.dim)
                                    .lineLimit(1).frame(width: timeW, alignment: .leading)
                                VStack(alignment: .leading, spacing: Space.s1) {
                                    HStack(spacing: Space.s2) {
                                        Text(b.sphere).font(Theme.font(.body, .semibold)).foregroundStyle(Theme.ink)
                                        if b.is_focus { Tag(text: "专注", color: Theme.sphere("s1")) }
                                    }
                                    Text(b.title).font(Theme.font(.caption)).foregroundStyle(Theme.dim)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, Space.s3).padding(.vertical, Space.s2)
                            if i < r.plan.count - 1 { Rectangle().fill(Theme.line).frame(height: 1).padding(.leading, Space.s3) }
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: Space.card, style: .continuous).fill(Color.white.opacity(0.04)))
                }
                if !r.adjustments.isEmpty {
                    VStack(alignment: .leading, spacing: Space.s2) {
                        Text("为什么这样排").font(Theme.font(.caption, .medium)).foregroundStyle(Theme.faint)
                        ForEach(Array(r.adjustments.enumerated()), id: \.offset) { _, a in
                            Bullet(icon: "arrow.turn.down.right", color: Theme.faint, text: a)
                        }
                    }
                }
            }
        }
    }

    private func question(_ q: String, _ answers: [String]) -> some View {
        Block("一个问题") {
            VStack(alignment: .leading, spacing: Space.s3) {
                Text(q).font(Theme.font(.title, .medium)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
                ForEach(answers, id: \.self) { a in
                    HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
                        Image(systemName: "checkmark.bubble").foregroundStyle(Theme.sphere("s3"))
                        Text(a).foregroundStyle(Theme.dim)
                    }.font(Theme.font(.body))
                }
                HStack(spacing: Space.s2) {
                    TextField(answers.isEmpty ? "回答（可选，下次日梦会读）" : "补充回答", text: $answer)
                        .textFieldStyle(.plain).font(Theme.font(.body))
                        .padding(.horizontal, Space.s3).padding(.vertical, Space.s2)
                        // Inset 12 inside a radius-8 card would go below zero: the field keeps the minimum 4.
                        .background(RoundedRectangle(cornerRadius: Space.bar, style: .continuous).fill(Color.black.opacity(0.2)))
                        .overlay(RoundedRectangle(cornerRadius: Space.bar, style: .continuous).strokeBorder(Theme.line))
                    Button("提交") { model.answerQuestion(q, answer); answer = "" }
                        .disabled(answer.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(Space.s3).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Space.card, style: .continuous).fill(Color.white.opacity(0.04)))
        }
    }

    private func trace(_ r: MorningReport) -> some View {
        DisclosureGroup(isExpanded: $showTrace) {
            VStack(alignment: .leading, spacing: Space.s1) {
                ForEach(Array(r.trace.enumerated()), id: \.offset) { _, t in
                    Text(t).font(Theme.font(.caption)).foregroundStyle(Theme.dim).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(r.calls, id: \.id) { c in
                    Text("\(c.task) · \(c.model) · \(Int(c.seconds)) 秒 · \(c.status)")
                        .font(Theme.num(.caption)).foregroundStyle(Theme.faint)
                }
                if let dir = r.archiveDir {
                    Button("打开调用存档（输入、提示词、输出）") { NSWorkspace.shared.open(URL(fileURLWithPath: dir)) }.font(Theme.font(.caption))
                }
            }.padding(.top, Space.s2)
        } label: {
            Text("决策过程").font(Theme.font(.caption, .medium)).foregroundStyle(Theme.faint)
        }
    }

    static func md(_ day: String) -> String { String(day.suffix(5)).replacingOccurrences(of: "-", with: "/") }

    // MARK: Pieces

    struct Block<C: View>: View {
        let title: String
        var note: String?
        @ViewBuilder let content: C
        init(_ title: String, note: String? = nil, @ViewBuilder content: () -> C) { self.title = title; self.note = note; self.content = content() }
        var body: some View {
            VStack(alignment: .leading, spacing: Space.s3) {
                HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
                    Text(title).font(Theme.font(.title, .semibold)).foregroundStyle(Theme.ink)
                    if let note { Text(note).font(Theme.font(.caption)).foregroundStyle(Theme.faint) }
                }
                content
            }
        }
    }

    struct Tag: View {
        let text: String
        var color: Color = Theme.dim
        var body: some View {
            Text(text).font(Theme.font(.caption)).foregroundStyle(color)
                .padding(.horizontal, Space.s2).frame(height: 16)
                .background(Capsule().fill(color.opacity(0.14)))
        }
    }

    struct Bullet: View {
        let icon: String, color: Color, text: String
        var body: some View {
            HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
                Image(systemName: icon).font(Theme.font(.caption)).foregroundStyle(color).frame(width: 16)
                Text(text).font(Theme.font(.body)).foregroundStyle(Theme.ink).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// One row per line: name (+ status tag), a bar of actual time against the day's largest, numbers right-aligned.
    struct LineTable: View {
        let rows: [MorningReport.Row]
        var body: some View {
            let maxMin = Double(max(rows.map { max($0.actual_min, $0.planned_min) }.max() ?? 1, 1))
            let anyPlan = rows.contains { $0.planned_min > 0 }
            Grid(alignment: .leading, horizontalSpacing: Space.s4, verticalSpacing: 0) {
                GridRow {
                    Text("工作线")
                    Text("")
                    Text("计划").gridColumnAlignment(.trailing)
                    Text("实际").gridColumnAlignment(.trailing)
                    Text("最长").gridColumnAlignment(.trailing)
                    Text("切走").gridColumnAlignment(.trailing)
                }
                .font(Theme.font(.caption)).foregroundStyle(Theme.faint).padding(.bottom, Space.s2)
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    Rectangle().fill(Theme.line).frame(height: 1).gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        HStack(spacing: Space.s2) {
                            Text(row.name).foregroundStyle(row.status == "leisure" ? Theme.dim : Theme.ink).lineLimit(1)
                            if let t = Self.tag(row.status) { Tag(text: t) }
                        }
                        Bar(actual: Double(row.actual_min) / maxMin, planned: anyPlan ? Double(row.planned_min) / maxMin : nil)
                            .frame(minWidth: 60, maxWidth: .infinity)
                        Text(row.planned_min > 0 ? Fmt.hours(Double(row.planned_min) * 60) : "—").foregroundStyle(Theme.faint)
                        Text(Fmt.hours(Double(row.actual_min) * 60)).foregroundStyle(Theme.ink).fontWeight(.medium)
                        Text(row.longest_min > 0 ? "\(row.longest_min)m" : "—").foregroundStyle(Theme.dim)
                        Text(row.switch_aways > 0 ? "\(row.switch_aways)" : "—").foregroundStyle(Theme.dim)
                    }
                    .font(Theme.num(.body)).padding(.vertical, Space.s2)
                }
            }
        }
        static func tag(_ status: String) -> String? {
            switch status { case "shelved": "搁置"; case "archived": "已完成"; case "proposed": "待确认"; default: nil }
        }
    }

    struct Bar: View {
        let actual: Double
        var planned: Double?
        var body: some View {
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.06))
                    Capsule().fill(Theme.sphere("s1").opacity(0.75)).frame(width: max(actual > 0 ? 4 : 0, g.size.width * actual))
                    if let planned, planned > 0 {
                        Rectangle().fill(Theme.ink.opacity(0.7)).frame(width: 1.5, height: 9).offset(x: min(g.size.width - 1.5, g.size.width * planned))
                    }
                }
                .frame(height: 4).frame(maxHeight: .infinity)
            }
            .frame(height: 12)
        }
    }
}
