import SwiftUI
import MDACore

@MainActor @Observable
final class UsageReview {
    private(set) var book = UsageBook()
    private(set) var enabled = false
    private(set) var error: String?
    @ObservationIgnored private var panel: NSPanel?
    @ObservationIgnored private var visits = WidgetVisits()
    @ObservationIgnored var visibleCards = Set<String>()
    @ObservationIgnored private var openedHint: String?
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private let writes = DispatchQueue(label: "MDA.usage", qos: .utility)
    @ObservationIgnored private var revision = 0
    private let url = AppPaths.supportDir.appendingPathComponent("usage-counts-v1.json")
    private let key = "usage.local.enabled"

    func load(demo: Bool) {
        guard !demo, !loaded else { return }
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                book = try JSONDecoder().decode(UsageBook.self, from: Data(contentsOf: url))
            }
            loaded = true
            enabled = UserDefaults.standard.bool(forKey: key)
            if book.trim(at: Date()) { save() }
        } catch { self.error = "无法读取本机统计，已停止计数。原文件已保留。" }
    }

    func resetSession() {
        visits = WidgetVisits()
        openedHint = nil
    }

    func setEnabled(_ value: Bool) {
        guard loaded else { return }
        resetSession()
        enabled = value
        UserDefaults.standard.set(value, forKey: key)
    }

    func flush() { writes.sync {} }

    func clear() {
        revision += 1
        flush()
        do {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            book = UsageBook()
            resetSession()
            error = nil
            loaded = true
            enabled = UserDefaults.standard.bool(forKey: key)
        } catch { self.error = "无法清空本机统计。" }
    }

    private func save() {
        // Avoid disk I/O in the widget mouse-down path. Serial writes keep clear
        // and shutdown ordered even if several actions arrive together.
        revision += 1
        let ticket = revision
        writes.async { [weak self, book, url] in
            let failure: String?
            do {
                try JSONEncoder().encode(book).write(to: url, options: .atomic)
                failure = nil
            } catch { failure = "无法保存使用统计，本次计数暂存于内存。" }
            Task { @MainActor in
                guard let self, self.revision == ticket else { return }
                self.error = failure
            }
        }
    }

    func hintPresented(_ model: AppModel) {
        openedHint = nil
        record(model, [.badge])
    }

    func record(_ model: AppModel, _ events: [UsageBook.Event]) {
        guard enabled, !model.isDemo, !model.recordingPaused, !events.isEmpty else { return }
        book.record(events, at: Date())
        save()
    }

    func widgetInteraction(_ model: AppModel) {
        guard enabled, !model.isDemo, !model.recordingPaused, !model.isCollapsed,
              model.viewOffset == 0, let snap = model.snapshot else { return }
        let current = snap.active.first(where: \.isCurrent)
        let visible = visibleCards.isEmpty ? nil : current.map { visibleCards.contains($0.id) }
        let plan = snap.plan.first { $0.end > snap.now && !$0.stepDone }
        let events = visits.interact(at: Date(), currentID: current?.id, currentVisible: visible, plan: plan?.suggested == true,
                                     hint: model.projects.hint != nil && snap.focus == nil)
        record(model, events)
    }

    func locate(_ model: AppModel, id: String) {
        guard enabled, !model.isDemo, !model.recordingPaused else { return }
        visits.locate(id, at: Date())
        record(model, [.locate])
    }

    func cardVisible(_ model: AppModel, id: String) {
        visibleCards.insert(id)
        guard enabled, !model.isDemo, !model.recordingPaused, model.viewOffset == 0, !model.isCollapsed,
              model.snapshot?.active.first(where: \.isCurrent)?.id == id else { return }
        let now = Date()
        var events: [UsageBook.Event] = []
        if visits.becameVisible(id, at: now) { events.append(.returnedToView) }
        if visits.located(id, at: now) { events.append(.located) }
        record(model, events)
    }

    func projectOpened(_ model: AppModel, viaHint id: String?, fromCard: Bool) {
        guard enabled, !model.isDemo, !model.recordingPaused else { return }
        if let id {
            guard openedHint != id else { return }
            openedHint = id
            record(model, [.openHint])
        } else { record(model, [fromCard ? .openCard : .openMenu]) }
    }

    func show(_ model: AppModel) {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0,y: 0,width: 530,height: 630),
                            styleMask: [.titled,.closable,.resizable], backing: .buffered, defer: false)
            p.title = "使用回顾"
            p.isReleasedWhenClosed = false
            p.hidesOnDeactivate = false
            p.contentViewController = NSHostingController(rootView: UsageWindow(model: model, review: self))
            p.center()
            panel = p
        }
        NSApp.activate()
        panel?.makeKeyAndOrderFront(nil)
        SelfTest.log("usage_window=\(panel?.windowNumber ?? -1)")
    }
}

extension AppModel {
    func moveCard(_ id: String, to target: String, drag: Bool) {
        let previous = lineOrder
        lineOrder.move(id, to: target)
        if previous != lineOrder { countUsage(drag ? .drag : .move) }
    }

    func countUsage(_ event: UsageBook.Event) { usage.record(self, [event]) }
}

private struct UsageWindow: View {
    let model: AppModel
    let review: UsageReview
    @State private var confirmClear = false
    @State private var habits = ""
    @State private var attribution: AttributionReview?
    typealias Event = UsageBook.Event

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Toggle("仅在本机统计", isOn: Binding(get: { review.enabled }, set: { review.setEnabled($0) }))
                    .toggleStyle(.switch).disabled(model.isDemo)
                Spacer()
                if model.recordingPaused { Text("记录已暂停").foregroundStyle(.secondary) }
                Button("清空统计…") { confirmClear = true }.disabled(model.isDemo)
                    .confirmationDialog("只清空使用次数，保留活动、项目记忆和设置。", isPresented: $confirmClear) {
                        Button("清空统计", role: .destructive) { review.clear() }
                    }
            }
            Text("开关控制本机交互计数，保留 28 天，不上传。暂停记录时同步暂停。排程另用已有的计划选择记录学习，仅向排程模型提供汇总规律。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error = review.error { Text(error).foregroundStyle(.orange) }
            Divider()
            TimelineView(.periodic(from: .now, by: 60)) { clock in
                let recent = review.book.week(ending: clock.date)
                let prior = review.book.week(ending: clock.date.addingTimeInterval(-7 * 86400))
                ScrollView {
                    VStack(alignment: .leading, spacing: 15) {
                        Text("从计划选择学到了什么").font(.title3.bold())
                        Text(habits).fixedSize(horizontal:false,vertical:true)
                            .task(id: Int(clock.date.timeIntervalSince1970 / 60)) {
                                guard let core=model.core else {return}
                                let now=model.now()
                                habits=(try? await core.db.writer.read { try DecisionHabits.read($0,now:now).explanation }) ?? "等待数据"
                                attribution=try? await core.db.writer.read { try AttributionReview.read($0,now:now) }
                            }
                        Text("归类与人工修正 · 近 28 天").font(.title3.bold())
                        if let attribution {
                            if attribution.models.isEmpty {
                                Text("暂无可对照的修正。右键字幕修正归属后，这里会对照修正前的归类记录。")
                            } else {
                                ForEach(attribution.models.keys.sorted(),id:\.self) { name in
                                    if let sample=attribution.models[name] {
                                        HStack {
                                            Text(name)
                                            Spacer()
                                            Text("\(sample.count) 条 · 不同 \(Int(sample.different.rounded())) / \(Int(sample.seconds.rounded())) 秒")
                                                .monospacedDigit()
                                        }
                                    }
                                }
                                Text("只比较曾手动修正的区间与当时最近的模型归属，排除撤销和重叠。未修正时段不计入，无法由此推算整体准确率。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } else {Text("等待本地归类记录")}
                        Text("下一步值得验证什么").font(.title3.bold())
                        Text(review.enabled || recent.activeDays > 0 ? recent.nextCheck : "打开上方开关后开始统计。不会回填之前的使用记录。").fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Text("有记录的天数").foregroundStyle(.secondary)
                            Spacer()
                            columns("近 7 天 · \(recent.activeDays) 天", "前 7 天 · \(prior.activeDays) 天")
                        }.font(.caption)
                        ForEach(groups.indices, id: \.self) { i in
                            let group = groups[i]
                            VStack(alignment: .leading, spacing: 7) {
                                Text(group.0).font(.headline)
                                ForEach(group.1.indices, id: \.self) { j in
                                    let row = group.1[j]
                                    HStack {
                                        Text(row.0)
                                        Spacer()
                                        columns(values(row.1, recent), values(row.1, prior))
                                    }.monospacedDigit()
                                }
                                Text(group.2).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }.padding(12).background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }.padding(.trailing, 6)
                }
            }
        }.padding(18).frame(minWidth: 500,minHeight: 460)
    }

    func columns(_ a: String, _ b: String) -> some View {
        HStack { Text(a).frame(width: 96,alignment: .trailing)
            Text(b).foregroundStyle(.secondary).frame(width: 96,alignment: .trailing) }
    }

    func values(_ events: [Event], _ summary: UsageBook.Summary) -> String {
        summary.activeDays == 0 ? "—" : events.map { String(summary[$0]) }.joined(separator: " / ")
    }

    let groups: [(String,[(String,[Event])],String)] = [
        ("当前工作线容易找到吗？", [
            ("开始操作今日组件", [.widgetVisit]),
            ("当前卡片在列表内可见 / 不可见", [.currentVisible,.currentOutside]),
            ("原先不可见，30 秒内露出", [.returnedToView]),
            ("点定位 / 5 秒内到达", [.locate,.located]),
            ("置顶 / 取消置顶", [.pin,.unpin]),
            ("拖动排序 / 菜单移动", [.drag,.move])
        ],"点击或滚动间隔满 1 分钟才算新一轮。仅在能判断当前线和列表位置时，与定位按钮一致，卡片露出 75% 才算可见。滚动或调整窗口都能使卡片露出，不能判断你是否看过。"),
        ("提醒来得合适吗？", [
            ("提醒展示 / 操作时有提示", [.badge,.hintAvailable]),
            ("从提醒查看 / 稍后 / 知道了", [.openHint,.later,.acknowledge]),
            ("主动反馈有用 / 打扰", [.useful,.interrupt])
        ],"一次提醒可能有多个动作。推迟、关闭和没有点击都不计为负面反馈。"),
        ("建议如何被处理？", [
            ("操作时有建议 / 展开全部", [.planAvailable,.expandPlan]),
            ("采纳 / 跳过", [.accept,.skip]),
            ("取消已确认安排 / 撤销移除", [.cancel,.restore])
        ],"操作开始时仅检查顶部第一条。后续动作可来自其他安排，不能据此计算采纳率或完成率。"),
        ("项目记忆用起来了吗？", [
            ("从工作线 / 普通菜单打开", [.openCard,.openMenu]),
            ("保存 Agent 摘录 / 手动记录", [.agentNote,.manualNote]),
            ("核实并保存 / 忽略日梦草稿", [.approvedDraft,.dismissedDraft])
        ],"只统计保存成功的记录。仅查看进度也可能有价值。"),
        ("时间归属需要多少修正？", [
            ("打开字幕 / 从字幕修正", [.subtitles,.editSubtitle]),
            ("输入框修正 / 撤销", [.editTyped,.undoTyped]),
            ("排除应用 / 恢复纳入", [.excludeApp,.includeApp])
        ],"主动修正次数会受到使用频率影响。未修正不代表归类正确。")
    ]
}
