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
                            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .utilityWindow], backing: .buffered, defer: false)
            p.titlebarAppearsTransparent = true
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

    var body: some View {
        if let stored = model.report {
            let r = stored.report
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("日梦晨报").font(Theme.font(.display, .semibold)).foregroundStyle(Theme.ink)
                        Text("复盘 \(r.day) · 生成于 \(Fmt.hm(Date(timeIntervalSince1970: r.generatedAt))) · 用时 \(Int(r.wallSeconds) / 60) 分 \(Int(r.wallSeconds) % 60) 秒 · \(r.trigger == "auto" ? "自动" : "手动")")
                            .font(Theme.font(.body)).foregroundStyle(Theme.dim)
                    }

                    Section("按工作线对账（记录值）") {
                        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                            GridRow {
                                ForEach(["工作线", "计划", "实际", "最长连续", "切走"], id: \.self) { Text($0).foregroundStyle(Theme.dim) }
                            }
                            ForEach(Array(r.rows.enumerated()), id: \.offset) { _, row in
                                GridRow {
                                    Text(row.name + (row.status == "shelved" ? "（搁置）" : row.status == "archived" ? "（已归档）" : row.status == "proposed" ? "（待确认）" : ""))
                                    Text(row.planned_min > 0 ? Fmt.hours(Double(row.planned_min) * 60) : "—")
                                    Text(Fmt.hours(Double(row.actual_min) * 60))
                                    Text(row.longest_min > 0 ? "\(row.longest_min)m" : "—")
                                    Text(row.switch_aways > 0 ? "\(row.switch_aways)" : "—")
                                }.monospacedDigit()
                            }
                        }
                        .font(Theme.font(.title)).foregroundStyle(Theme.ink)
                        Text("在电脑前 \(Fmt.hours(Double(r.atComputerMin) * 60)) · 最长连续 \(r.longestMin)m · 切换 \(r.switches) 次" + (r.unattributedMin > 0 ? " · 未归属 \(r.unattributedMin)m" : ""))
                            .font(Theme.font(.body)).foregroundStyle(Theme.dim)
                    }

                    Para(label: "错位：", text: r.mismatch)
                    ForEach(Array(r.patterns.enumerated()), id: \.offset) { _, p in
                        Para(label: "模式（第 \(p.occurrences) 次出现）：", text: p.statement)
                    }

                    if !r.adjustments.isEmpty || !r.plan.isEmpty {
                        Section("\(Self.md(r.tomorrow)) 的调整与计划") {
                            ForEach(Array(r.adjustments.enumerated()), id: \.offset) { _, a in
                                Text("· " + a).font(Theme.font(.title)).foregroundStyle(Theme.ink)
                            }
                            ForEach(Array(r.plan.enumerated()), id: \.offset) { _, b in
                                HStack(spacing: 8) {
                                    Text("\(b.start)–\(b.end)").font(Theme.num(.body)).foregroundStyle(Theme.dim)
                                    Text(b.sphere).foregroundStyle(Theme.ink)
                                    Text(b.title).foregroundStyle(Theme.dim)
                                    if b.is_focus { Text("专注").font(Theme.font(.caption)).padding(.horizontal, 5).background(Capsule().fill(Color.white.opacity(0.1))) }
                                }.font(Theme.font(.title))
                            }
                            Text("计划已写进时间轴的计划轨（来源：日梦）；你拖动改过的块不会被覆盖。").font(Theme.font(.caption)).foregroundStyle(Theme.faint)
                        }
                    }

                    if !r.suggestions.isEmpty {
                        Section("建议") {
                            ForEach(Array(r.suggestions.enumerated()), id: \.offset) { _, s in
                                HStack(alignment: .top, spacing: 6) {
                                    Text("建议").font(Theme.font(.caption)).foregroundStyle(Theme.blockText)
                                        .padding(.horizontal, 5).background(Capsule().fill(Theme.sphere("s4")))
                                    Text(s).font(Theme.font(.title)).foregroundStyle(Theme.ink)
                                }
                            }
                        }
                    }

                    if let checks = r.lineChecks, !checks.isEmpty {
                        Section("工作线状态") {
                            ForEach(Array(checks.enumerated()), id: \.offset) { _, c in
                                Text(c).font(Theme.font(.title)).foregroundStyle(Theme.ink)
                            }
                            Text("在小组件里回答：完成归档、搁置，或者还在做。不回答就什么都不变。").font(Theme.font(.caption)).foregroundStyle(Theme.faint)
                        }
                    }

                    if let q = r.question {
                        Section("一个问题") {
                            Text(q).font(Theme.font(.title)).foregroundStyle(Theme.ink)
                            ForEach(stored.answers, id: \.self) { a in Text("你的回答：" + a).font(Theme.font(.body)).foregroundStyle(Theme.dim) }
                            HStack {
                                TextField("回答（可选，下次日梦会读）", text: $answer).textFieldStyle(.roundedBorder).font(Theme.font(.title))
                                Button("提交") { model.answerQuestion(q, answer); answer = "" }.disabled(answer.trimmingCharacters(in: .whitespaces).isEmpty)
                            }
                        }
                    }

                    DisclosureGroup(isExpanded: $showTrace) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(r.trace.enumerated()), id: \.offset) { _, t in
                                Text("▸ " + t).font(Theme.num(.body)).foregroundStyle(Theme.ink).textSelection(.enabled)
                            }
                            ForEach(r.calls, id: \.id) { c in
                                Text("  \(c.task) · \(c.model) · \(Int(c.seconds)) 秒 · \(c.status) · \(c.id.prefix(8))")
                                    .font(Theme.num(.caption)).foregroundStyle(Theme.dim)
                            }
                            if let dir = r.archiveDir {
                                Button("打开调用存档（输入、提示词、输出）") { NSWorkspace.shared.open(URL(fileURLWithPath: dir)) }.font(Theme.font(.body))
                            }
                        }.padding(.top, 4)
                    } label: {
                        Text("决策过程（完整保存，可展开）").font(Theme.font(.title, .medium)).foregroundStyle(Theme.dim)
                    }
                }
                .padding(20).padding(.top, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Theme.glass)
            .frame(minWidth: 480, minHeight: 420)
        } else {
            Text("还没有晨报").foregroundStyle(Theme.dim).frame(width: 480, height: 300)
        }
    }

    static func md(_ day: String) -> String { String(day.suffix(5)).replacingOccurrences(of: "-", with: "/") }

    struct Section<C: View>: View {
        let title: String
        @ViewBuilder let content: C
        init(_ title: String, @ViewBuilder content: () -> C) { self.title = title; self.content = content() }
        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(Theme.font(.body, .medium)).foregroundStyle(Theme.dim)
                content
            }
        }
    }

    struct Para: View {
        let label: String, text: String
        var body: some View {
            (Text(label).fontWeight(.semibold) + Text(text)).font(Theme.font(.title)).foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
