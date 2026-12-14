import MDACore
import SwiftUI

extension AppModel {
    var recordingIssue: String? {
        if recordingPaused { return nil }
        if !recording { return "记录尚未启动" }
        if isDemo { return nil }
        if !permScreen { return "缺少屏幕录制权限" }
        if !permAccessibility { return "缺少辅助功能权限" }
        if permAutomation == .denied { return "自动化权限已拒绝" }
        if shotError != nil { return "最近一次截图失败" }
        return nil
    }

    var aiIssue: String? {
        if let customDefault { return customDefault.credential.flatMap { try? LocalCredential.connection($0,customDefault.baseURL).read() } == nil && customDefault.credential != nil ? "请检查自定义连接密钥" : nil }
        if backend == .deepseek {
            if deepseekKey.status == .failed { return "DeepSeek 密钥读取失败" }
            return deepseekHasKey ? nil : "未设置 DeepSeek 密钥"
        }
        if codexPausedUntil != nil { return "Codex 额度已用完" }
        return codexOK ? nil : codexStatus
    }

    var dashboardIssue: String? {
        if lastError != nil { return "操作失败，请查看详情" }
        if let recordingIssue { return recordingIssue }
        if !aiPaused, let aiIssue { return aiIssue }
        if case .failing = phone?.state { return "手机连接异常" }
        return nil
    }
}

struct DashboardOverview: View {
    @Bindable var model: AppModel
    let navigation: DashboardNavigation

    private var paused: Bool { model.recordingPaused || model.aiPaused }
    private var tone: Color { model.dashboardIssue != nil || model.counts.isEmpty || model.activity == nil || paused ? Theme.warning : Theme.success }
    private var headline: String {
        if model.dashboardIssue != nil || model.counts.isEmpty || model.activity == nil { return "需要检查" }
        if model.recordingPaused && model.aiPaused { return "记录与 AI 已暂停" }
        if model.recordingPaused { return "记录已暂停" }
        if model.aiPaused { return "AI 已暂停" }
        return "运行正常"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("My Daily Attention").font(Theme.font(.body, .semibold))
                Spacer()
                if model.isDemo { Text("示例数据").font(.caption).foregroundStyle(Theme.dim) }
                Button {
                    model.refreshPermissions()
                    model.refreshCodexHealth()
                    Task { await model.refresh(); await model.refreshCounts() }
                } label: {
                    TimelineView(.everyMinute) { _ in
                        Text(Fmt.hm(model.now())).monospacedDigit().font(.callout)
                    }
                }
                .buttonStyle(DashboardButtonStyle()).keyboardShortcut("r").help("刷新运行状态（⌘R）")
                .accessibilityLabel("刷新运行状态")
            }.padding(.horizontal, 20).frame(height: 37)
            Spacer(minLength: 4)
            // Vector version of the small menu glyph, with the same translucent lower stem.
            HStack(spacing: 5) {
                Circle().frame(width: 10, height: 10)
                Capsule().frame(width: 11, height: 42).opacity(0.36)
                    .overlay(alignment: .top) { Capsule().frame(height: 30) }
            }
            .frame(height: 54).foregroundStyle(tone).accessibilityHidden(true)
            Text(headline).font(Theme.font(.headline, .semibold)).padding(.top, 5)
            TimelineView(.everyMinute) { _ in
                Text(subtitle).font(.callout).foregroundStyle(Theme.dim)
                    .lineLimit(1).truncationMode(.tail).help(model.lastError ?? subtitle)
            }.padding(.top, 6).padding(.horizontal, 18)
            Spacer(minLength: 15)
            metrics
            Spacer(minLength: 8)
            VStack(spacing: 0) {
                service(.record, "记录与截图", model.recordingIssue ?? "每 \(Int(model.shotInterval)) 秒截图一次",
                        warning: model.recordingIssue != nil) {
                    control("记录与截图", paused: $model.recordingPaused)
                }
                Divider()
                service(.ai, "AI 处理", model.aiIssue ?? aiDetail, warning: model.aiIssue != nil) {
                    control("AI 处理", paused: $model.aiPaused)
                }
                Divider()
                phoneRow
            }.padding(.horizontal, 24)
            Spacer(minLength: 8)
            Divider()
            HStack {
                Button { navigation.push(.settings) } label: { Label("设置", systemImage: "gearshape") }
                Spacer()
                Button { navigation.push(.actions) } label: {
                    Label(model.projects.hint == nil ? "更多操作" : "更多操作 · 有新动态",
                          systemImage: model.projects.hint == nil ? "ellipsis" : "bell.badge")
                }
            }
            .buttonStyle(DashboardButtonStyle()).font(.callout)
            .padding(.horizontal, 20).frame(height: 46)
        }
        .background {
            RadialGradient(colors: [tone.opacity(0.17), .clear], center: UnitPoint(x: 0.5, y: 0.15),
                           startRadius: 0, endRadius: 230).ignoresSafeArea()
        }
    }

    private var subtitle: String {
        if let issue = model.dashboardIssue { return issue }
        if model.activity == nil || model.counts.isEmpty { return "统计暂不可用" }
        guard let last = model.activity?.attribution else { return "暂无已完成的归线" }
        let minutes = Int(model.now().timeIntervalSince(last) / 60)
        let suffix = minutes < 1 ? "刚刚" : minutes < 60 ? "\(minutes) 分钟前" : ""
        return "上次归线　" + Fmt.when(last, now: model.now()) + (suffix.isEmpty ? "" : "　·　" + suffix)
    }

    private var metrics: some View {
        HStack(spacing: 0) {
            metric("保留截图", model.counts["shots_kept"]).help("今日重复跳过 \(model.counts["shots_dup"] ?? 0) 张")
            Divider()
            metric("AI 调用", model.counts["llm_calls_today"])
                .help("今日含失败和重试 · Codex \(model.counts["llm_codex_today"] ?? 0) · DeepSeek \(model.counts["llm_deepseek_today"] ?? 0)")
            Divider()
            metric("上传图片", model.counts["images_today"]).help("今日随 AI 调用上传的图片")
            Divider()
            metric("当前排队", model.activity?.waiting).help("不含执行中的任务")
        }
        .frame(height: 42).padding(.vertical, 15)
        .background(Theme.ink.opacity(0.045), in: .rect(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Theme.ink.opacity(0.06)))
        .padding(.horizontal, 22)
    }

    private func metric(_ label: String, _ value: Int?) -> some View {
        VStack(spacing: 4) {
            Text(value.map(String.init) ?? "—").font(Theme.stat()).lineLimit(1).minimumScaleFactor(0.7)
            Text(label).font(Theme.font(.caption)).foregroundStyle(Theme.dim)
        }.frame(maxWidth: .infinity).accessibilityElement(children: .combine)
    }

    private func control(_ title: String, paused: Binding<Bool>) -> some View {
        Toggle(title, isOn: Binding(get: { !paused.wrappedValue }, set: { paused.wrappedValue = !$0 }))
            .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Theme.success)
            .help((paused.wrappedValue ? "恢复" : "暂停") + title)
    }

    private func service<Control: View>(_ page: DashboardPage, _ title: String, _ detail: String,
                                      warning: Bool = false, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 10) {
            Button { navigation.push(page) } label: {
                HStack(spacing: 12) {
                    Image(systemName: page == .record ? "record.circle" : page.icon)
                        .font(.system(size: 16)).frame(width: 19).foregroundStyle(Theme.ink.opacity(0.82))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(Theme.font(.body, .medium))
                        Text(detail).font(Theme.font(.caption)).lineLimit(1)
                            .foregroundStyle(warning ? Theme.warning : Theme.dim)
                    }
                    Spacer()
                    if warning { Image(systemName: "chevron.right").foregroundStyle(Theme.dim) }
                }.contentShape(Rectangle())
            }.buttonStyle(DashboardButtonStyle(color: Theme.ink, inset: 5)).help(detail + " · 打开" + page.rawValue)
            control()
        }.frame(height: 56)
    }

    private var aiDetail: String {
        if let c = model.customDefault { return c.title + " · " + c.fast }
        if model.backend == .deepseek { return "DeepSeek · " + model.dsFastModel }
        return model.isDemo ? "Codex · 示例模式" : model.codexStatus
    }

    private var phoneRow: some View {
        let relay = model.phone
        let (status, color, detail): (String, Color, String) = switch relay?.state {
        case .connected: ("已连接", Theme.success, relay?.lastReceived.map { "上次接收 " + Fmt.when($0, now: model.now()) } ?? "等待接收")
        case .connecting: ("连接中", Theme.dim, "手机中转")
        case .failing(let why): ("重试中", Theme.warning, why)
        case .off: ("未设置", Theme.dim, "设置中转地址与口令")
        case nil: ("未启用", Theme.dim, model.isDemo ? "示例模式未连接手机" : "手机服务尚未就绪")
        }
        return service(.phone, "手机", detail) {
            Button { navigation.push(.phone) } label: {
                HStack(spacing: 6) {
                    Circle().frame(width: 6, height: 6)
                    Text(status)
                }.font(.callout).foregroundStyle(color)
            }.buttonStyle(DashboardButtonStyle(color: color, inset: 5)).help("管理手机连接")
        }
    }
}
