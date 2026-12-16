import MDACore
import ServiceManagement
import SwiftUI

struct DashboardSettings: View {
    @Bindable var model: AppModel
    let widget: WidgetController
    let page: DashboardPage
    let navigation: DashboardNavigation
    @State private var theme = ThemeStore.shared
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?

    var body: some View {
        Form {
            switch page {
            case .record:
                Section("记录") {
                    login
                    recordSettings
                }
                if !model.isDemo { SkydiveSettings(board:model.skydive) }
                Section("系统权限") {
                    permissions
                    if let error = model.shotError { Note(text: error, color: Theme.error) }
                }
                Section("操作") {
                    Row("记录字幕") { Button("查看字幕") { model.presentSubtitles?() } }
                    Row("剪贴板") {
                        Button("添加剪贴板内容") { Task { await model.pasteFromPasteboard() } }
                    }
                    if let error = model.inboxError { Note(text: error, color: Theme.error) }
                }
            case .ai:
                ConnectionSettings(model:model)
                Section("项目现状") {
                    Toggle("用 AI 提炼卡片上的现状", isOn: Binding(get:{ model.digests.enabled },set:{ model.digests.enable($0); model.skydive.restart() })).disabled(model.isDemo)
                    Text("仅在内容变化时发送项目名、已确认进展、待办和活动摘要到所选模型。已允许 AI 归线的 Skydive 委托仅使用标题。默认不发送本地会话，不发送录音。关闭后仍显示本机记录。").font(.caption).foregroundStyle(.secondary)
                    Toggle("结合项目记忆和相关会话",isOn:Binding(get:{model.digests.includeContext},set:{model.digests.allowContext($0,model:model)})).disabled(model.isDemo || !model.digests.enabled)
                    Text("额外向对应任务的模型发送已确认记录、近期活动归纳和已绑定目录下 Codex、Claude 的相关最终回复节选，用于卡片和已开启的 Skydive 归线。仅回看近 48 小时的回复，过滤路径和疑似密钥，内容仍可能涉及隐私。提取的短语和来源指纹保存在本机，可在项目记忆中查看或忘记。").font(.caption).foregroundStyle(.secondary)
                    Toggle("从 Codex 和 Claude 会话发现待跟进事项", isOn: Binding(
                        get: { model.digests.reviewEnabled },
                        set: { model.digests.allowReview($0, model:model) }
                    )).disabled(model.isDemo || !model.digests.contextual)
                    Text("仅使用内置 DeepSeek。发送已绑定项目名、已有事项、人工确认的等待条件和近 48 小时脱敏的简短本人发言与最终回复。新回复可提示进展、阻塞或待验收，验收由你确认。过滤路径、疑似密钥和工具消息，仍可能含私人信息。脱敏片段在本机滚动保留 48 小时，关闭此开关可清除片段和建议。").font(.caption).foregroundStyle(.secondary)
                    if let issue=model.digests.reviewProblem { Text(issue).foregroundStyle(Theme.warning) }
                    if let issue=model.digests.problem { Text(issue).foregroundStyle(Theme.warning) }
                }
                if model.customDefault == nil { Section("内置模型") { aiSettings } }
                Section("任务") {
                    if let issue = model.aiIssue { Note(text: issue, color: Theme.error) }
                    else if model.usingCodex { Text(model.codexStatus).foregroundStyle(Theme.dim) }
                    if model.usingCodex, let until = model.codexPausedUntil {
                        QuotaLine(model: model, until: until)
                    }
                    Row("归线") { Button("立即归线") { Task { await model.attributeNow() } } }
                    if let error = model.inboxError { Note(text: error, color: Theme.error) }
                }
            case .dream:
                Section("最近一次") {
                    Row(model.report.map { "\($0.day) 晨报" } ?? "暂无晨报") {
                        Button("查看晨报") { model.presentReport?() }.disabled(model.report == nil)
                    }
                    Row("日梦") {
                        Button("立即日梦") { Task { await model.daydreamNow() } }
                            .disabled(model.daydream?.status == "running")
                    }
                    dreamStatus
                }
                Section("日梦与作息") { daydreamSettings }
            case .widget:
                Section("显示与行为") { widgetSettings }
                Section("小组件使用指南") {
                    LabeledContent("工作线时间条") {
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 3).strokeBorder(lineWidth: 1).frame(width: 24, height: 8)
                            Text("计划")
                            RoundedRectangle(cornerRadius: 2).frame(width: 24, height: 5).padding(.leading, 10)
                            Text("实际")
                        }
                    }
                    DisclosureGroup("时间轴与工作线") {
                        Text("点击「估计」查看时间去向。彩色条与工作线卡片同色，斜纹表示离开电脑。点击卡片可单独查看这条工作线，点「恢复全览」返回。")
                    }
                    DisclosureGroup("设置跟进和提醒") {
                        Text("右键工作线新建跟进，或从已有待办点「跟进」。在待办中核对条件和来源，确认后才开始跟进。复核时间只决定何时检查条件。")
                        Text("如果原工具已经提醒，可关闭本条系统提醒，进展仍会显示在卡片上。采纳空档建议后可以撤销。")
                        Text("跟进实验时，保存批次后复制本轮回执说明，交给运行程序。未接入回执时可选择由自己确认。")
                    }
                }
            case .phone:
                if let relay = model.phone {
                    Section("手机连接") {
                        PhoneStatusLine(relay: relay)
                        PhoneSettings(relay: relay, model: model, navigation: navigation)
                    }
                } else {
                    Text(model.isDemo ? "示例模式未连接手机" : "手机服务尚未就绪")
                }
            default: EmptyView()
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .scrollContentBackground(.hidden)
        .themedPanel()
    }

    @ViewBuilder private var permissions: some View {
        Group {
            PermRow(title: "辅助功能（窗口标题）", status: model.permAccessibility ? .allowed : .unchecked,
                    pane: .accessibility) {
                ActivityRecorder.requestAccessibility()
            }
            PermRow(title: "自动化（ego lite 网址）", status: model.permAutomation, pane: .automation) {
                _ = await Task.detached { ActivityRecorder.egoAutomationStatus(ask: true) }.value
            }
            PermRow(title: "屏幕录制（截图）", status: model.permScreen ? .allowed : .unchecked,
                    pane: .screen) {
                _ = CGRequestScreenCaptureAccess()
            }
            PermRow(title: "通知（提醒）", status: model.notifier.authorized.map { $0 ? .allowed : .denied } ?? .notDetermined,
                    pane: .notifications) {
                await model.notifier.requestAuthorization()
            }
            .disabled(model.notifier.requesting)
        }
        .environment(model)
        .disabled(model.isDemo)
    }

    @ViewBuilder private var dreamStatus: some View {
        if let d = model.daydream {
            Text(d.status == "running" ? "日梦中（\(d.day)）：\(d.stepTitle)，已 \(Int(Date().timeIntervalSince(d.startedAt) / 60)) 分钟"
                 : d.status == "failed" ? "上次日梦失败（\(d.day)）：\(LLMError.displayCause(d.error ?? ""))"
                 : "上次日梦 \(d.day)，用时 \(Int((d.finishedAt ?? d.startedAt).timeIntervalSince(d.startedAt) / 60)) 分钟")
                .font(Theme.font(.caption)).foregroundStyle(d.status == "failed" ? Theme.error : Theme.dim).lineLimit(3)
        }
        if let e = model.daydreamError { Note(text: e, color: Theme.error) }
    }

    @ViewBuilder private var widgetSettings: some View {
        Row("显示小组件") { Toggle("显示小组件", isOn: $model.widgetVisible).labelsHidden().onChange(of: model.widgetVisible) { widget.show() } }
        Row("模糊小组件内容", help: "隐藏工作线标题、待办和记录，保留时间与进度。仅影响显示。") {
            Toggle("模糊小组件内容", isOn: $model.blurWidgetContent).labelsHidden()
        }
        Row("层级") {
            Picker("层级", selection: $model.layer) { ForEach(WidgetLayer.allCases) { Text($0.title).tag($0) } }
                .labelsHidden().fixedSize().onChange(of: model.layer) { widget.applyPrefs() }
        }
        Row("整体不透明度", help: "文字、色块和背景一起变淡") {
            Slider(value: $model.opacity, in: 0.3...1).frame(width: 130).onChange(of: model.opacity) { widget.applyPrefs() }
        }
        Row("背景不透明度", help: "文字和色块不变，只让背景变透明") { Slider(value: $theme.bgOpacity, in: 0...1).frame(width: 130) }
        Row("毛玻璃", help: "想完全透出桌面，把背景调到 0 并关掉毛玻璃") { Toggle("毛玻璃", isOn: $theme.bgBlur).labelsHidden() }
        Row("专注块时收起成一条") { Toggle("专注块时收起成一条", isOn: $model.collapseOnFocus).labelsHidden() }
        Row("蓝带（满 14 天后显示）") { Toggle("蓝带（满 14 天后显示）", isOn: $model.showBand).labelsHidden() }
        Row("白线（连续时长）") { Toggle("白线（连续时长）", isOn: $model.showWhiteLine).labelsHidden() }
    }

    @ViewBuilder private var login: some View {
        Row("开机自启") {
            if loginStatus == .requiresApproval {
                Button("前往系统设置允许") { SMAppService.openSystemSettingsLoginItems() }
            } else {
                Toggle("开机自启", isOn: Binding(get: { loginStatus == .enabled }, set: { on in
                    let service = SMAppService.mainApp
                    do {
                        if on { try service.register() } else { try service.unregister() }
                        loginError = nil
                    } catch { loginError = error.localizedDescription }
                    loginStatus = service.status
                })).labelsHidden()
            }
        }
        .disabled(model.isDemo)
        .onAppear { loginStatus = SMAppService.mainApp.status }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginStatus = SMAppService.mainApp.status
        }
        if let loginError { Note(text: loginError, color: Theme.error) }
    }

    @ViewBuilder private var recordSettings: some View {
        Row("截图间隔") {
            Picker("截图间隔", selection: $model.shotInterval) { Text("10 秒").tag(10.0); Text("30 秒").tag(30.0) }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
        }
        VStack(alignment: .leading, spacing: Space.s1) {
            Text("不截图的 App")
            TextField("不截图的 App", text: $model.shotExcluded, prompt: Text("输入 Bundle ID，多个用逗号分隔")).labelsHidden().textFieldStyle(.roundedBorder)
        }
        Text("密码管理器、银行支付类 App 和无痕窗口默认不截。").font(Theme.font(.caption)).foregroundStyle(Theme.dim)
    }

    @ViewBuilder private var aiSettings: some View {
        if model.usingCodex {
            Row("快速档", help: "归线、整理粘贴、认领检查") { ModelField(placeholder: ModelConfig.defaultFast.model, text: $model.fastModel) }
            Row("日梦档", help: "夜里的日梦") { ModelField(placeholder: ModelConfig.defaultDeep.model, text: $model.deepModel) }
        } else {
            Row("快速档", help: "归线、整理粘贴、认领检查；不开思考") { ModelField(placeholder: DeepSeekBackend.defaultModel, text: $model.dsFastModel) }
            Row("日梦档", help: "夜里的日梦；开思考") { ModelField(placeholder: DeepSeekBackend.defaultModel, text: $model.dsDeepModel) }
            CredentialLink(navigation: navigation, credential: model.deepseekKey)
            Text("用 DeepSeek 时，窗口标题、网址、截图的 OCR 文字和本机抓取的网页正文会发给 DeepSeek。快速档用 Flash 时还会发送选中的关键帧和收集箱图片，日梦档用 Flash 时会发送代表性截图。图片均压缩后发送。Pro 只接收文字。")
                .font(Theme.font(.caption)).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func interval(_ label: String, value: Binding<Int>, in range: ClosedRange<Int>, step: Int = 1) -> some View {
        HStack(spacing: 8) {
            Text(label).monospacedDigit()
            Stepper(label, value: value, in: range, step: step).labelsHidden()
        }
    }

    @ViewBuilder private var daydreamSettings: some View {
        Row("自动日梦") { Toggle("自动日梦", isOn: $model.ddEnabled).labelsHidden() }
        Row("一天按", help: "自然日按北京时间零点切换，智能模式从本机记录学习常用时段。旧版清醒期使用离开时长切分。") {
            Picker("一天按", selection: $model.dayBoundary) { Text("自然日 · 智能").tag(DayBoundaryMode.adaptive); Text("自然日 · 定时").tag(DayBoundaryMode.calendar); Text("旧版清醒期").tag(DayBoundaryMode.waking) }
                .labelsHidden().fixedSize()
        }
        if model.dayBoundary == .waking {
            Row("旧版离开阈值", help: "达到这个时长的离开会被当成候选睡眠，用来切分一天") {
                interval("\(Fmt.hours(Double(model.minSleepMinutes) * 60))", value: $model.minSleepMinutes, in: 60...360, step: 30)
            }
        }
        Row("睡醒后提醒", help: "「睡醒后提醒我…」在醒来、回到电脑前这么久之后才提醒（刚醒时不打扰）") {
            interval("在电脑前 \(model.afterWakeMinutes) 分钟后", value: $model.afterWakeMinutes, in: ReminderPolicy.afterWakeRange, step: 5)
        }
        if model.dayBoundary == .adaptive {
            Text("离开电脑不会结束今天。零点后趁你离开时复盘昨天，也可以在上午恢复使用后补做。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Row("复盘等待") {
                interval("离开 \(model.ddAwayMinutes) 分钟", value:$model.ddAwayMinutes,in:15...120,step:15)
            }.disabled(!model.ddEnabled)
            DeskRhythmNote(model:model)
        } else if model.dayBoundary == .waking {
            Row("入睡后复盘", help: "醒着 6 小时以上、离开这么久就开始日梦复盘") {
                interval("离开 \(model.ddSleepAwayMinutes) 分钟", value: $model.ddSleepAwayMinutes, in: 30...240, step: 15)
            }
            .disabled(!model.ddEnabled)
            Row("说了去睡后", help: "说了要去睡觉、又离开电脑这么久，也开始复盘") {
                interval("离开 \(model.ddAwayMinutes) 分钟", value: $model.ddAwayMinutes, in: 15...120, step: 15)
            }
            .disabled(!model.ddEnabled)
        } else {
            Row("最早开始") { interval("\(model.ddAfterHour):00", value: $model.ddAfterHour, in: 18...23) }
                .disabled(!model.ddEnabled)
            Row("离开电脑满") { interval("\(model.ddAwayMinutes) 分钟", value: $model.ddAwayMinutes, in: 15...120, step: 15) }
                .disabled(!model.ddEnabled)
        }
    }
}

// MARK: - AI backends

/// "Codex 额度用完，12/12 16:52 恢复 · 现在重试" with a manual retry.
struct QuotaLine: View {
    let model: AppModel
    let until: Date
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: "hourglass")
                Text("Codex 额度用完，\(until.monthDayHM) 恢复").lineLimit(1)
                Spacer(minLength: 4)
                Button(model.probing ? "重试中…" : "现在重试") { Task { await model.retryCodex() } }
                    .buttonStyle(DashboardButtonStyle(color: Theme.accent, inset: 4)).disabled(model.probing)
            }
            .foregroundStyle(Theme.warning)
            Text(model.probeNote ?? "AI 任务排队等待，恢复后自动补做").foregroundStyle(Theme.dim).lineLimit(1)
            Text("可在 AI 模型里切到 DeepSeek").foregroundStyle(Theme.faint).lineLimit(1)
        }
        .font(.callout)
    }
}

private struct ModelField: View {
    let placeholder: String
    @Binding var text: String
    var body: some View { TextField("模型名称", text: $text, prompt: Text(placeholder)).labelsHidden().textFieldStyle(.roundedBorder).frame(width: 225) }
}

private struct CredentialLink: View {
    let navigation: DashboardNavigation
    let credential: Credential
    var body: some View {
        Row(credential.title) {
            Text(credential.status.rawValue).foregroundStyle(Theme.dim)
            Button("管理…") { navigation.push(.credentials) }.buttonStyle(DashboardButtonStyle(color: Theme.accent, inset: 4))
        }
    }
}

// MARK: - Phone relay

/// "手机：已连接 · 上次收到 12:03" on the phone settings page.
private struct PhoneStatusLine: View {
    let relay: PhoneRelay
    var body: some View {
        let (icon, text, bad): (String, String, Bool) = switch relay.state {
        case .connected: ("iphone", "手机：已连接" + (relay.lastReceived.map { " · 上次收到 \(Fmt.hm($0))" } ?? ""), false)
        case .connecting: ("iphone", "手机：连接中…", false)
        case .failing(let why): ("iphone.slash", "手机：\(why)，稍后重试", true)
        case .off: ("iphone.slash", "手机：未设置", false)
        }
        HStack(spacing: 4) { Image(systemName: icon); Text(text).lineLimit(1) }
            .font(.caption).foregroundStyle(bad ? Theme.warning : Theme.dim)
    }
}

/// Relay address (settings) and token (local credential, value hidden).
private struct PhoneSettings: View {
    @Bindable var relay: PhoneRelay
    let model: AppModel
    let navigation: DashboardNavigation
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("中转地址")
            TextField("中转地址", text: $relay.relayURL, prompt: Text("https://….vercel.app")).labelsHidden().textFieldStyle(.roundedBorder)
        }
        CredentialLink(navigation: navigation, credential: model.relayToken)
        Text("手机上把截图、文字、链接发到这个地址，会像粘贴一样进来。").font(.caption).foregroundStyle(Theme.dim)
    }
}

// MARK: - Pieces

/// "Label …… control" on one line.
private struct Row<C: View>: View {
    let title: String
    var help: String?
    @ViewBuilder let control: C
    init(_ title: String, help: String? = nil, @ViewBuilder control: () -> C) { self.title = title; self.help = help; self.control = control() }
    var body: some View {
        HStack {
            Text(title).fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: Space.s2)
            control
        }
        .frame(minHeight: 24)
        .help(help ?? "")
    }
}

private struct Note: View {
    let text: String, color: Color
    var body: some View { Text(text).font(Theme.font(.caption)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true) }
}

private struct PermRow: View {
    @Environment(AppModel.self) private var model
    let title: String
    let status: PermissionStatus
    let pane: PermissionPane
    let request: @MainActor () async -> Void
    @State private var requesting = false
    @State private var attempted = false
    @State private var openFailed = false
    private var repair: ScreenPermissionRepair { model.screenRepair }

    var body: some View {
        let ok = status == .allowed
        VStack(alignment: .leading, spacing: Space.s1) {
            HStack {
                Image(systemName: ok ? "checkmark.circle" : "exclamationmark.circle")
                    .foregroundStyle(ok ? Theme.dim : Theme.warning)
                Text(title)
                Spacer()
                Text(status.label).foregroundStyle(Theme.dim)
                switch status.action(attempted: attempted || (pane == .screen && repair.outcome != nil)) {
                case .request:
                    Button(requesting ? "请求中…" : "请求授权") {
                        requesting = true
                        Task {
                            await request()
                            model.refreshPermissions()
                            attempted = true
                            requesting = false
                        }
                    }.disabled(requesting)
                case .settings:
                    Button("系统设置") { openFailed = !pane.open() }
                case .refresh:
                    Button("刷新") { model.refreshPermissions() }
                case nil: EmptyView()
                }
            }
            .buttonStyle(DashboardButtonStyle(color: Theme.accent, inset: 4))
            .disabled(pane == .screen && repair.running)
            if !ok && pane == .screen {
                HStack {
                    Text("系统开关已开，重启后仍未允许？")
                        .font(Theme.font(.caption)).foregroundStyle(Theme.dim)
                    Spacer(minLength: Space.s1)
                    Button(repair.running ? "修复中…" : "修复录屏权限") {
                        guard !model.isDemo, !requesting, !repair.running else { return }
                        Task {
                            await repair.repair()
                            attempted = true
                            openFailed = false
                            model.refreshPermissions()
                        }
                    }
                    .buttonStyle(DashboardButtonStyle(color: Theme.accent, inset: 4))
                    .fixedSize()
                    .disabled(requesting || repair.running)
                }
                if repair.outcome == .failed {
                    Note(text: "重置失败。请在系统设置中移除本应用的录屏条目，再点「＋」添加当前应用。", color: Theme.error)
                } else if repair.outcome == .requested {
                    Note(text: "请在系统设置中开启录屏，按提示退出并重新打开本应用。", color: Theme.dim)
                } else {
                    Note(text: "修复只会清除本应用的录屏授权并重新申请，仍需你手动允许。", color: Theme.dim)
                }
            }
            if !ok && openFailed {
                Note(text: "无法打开设置，请手动前往系统设置开启。", color: Theme.error)
            } else if !ok && (pane != .screen || repair.outcome == nil) && attempted && status.action(attempted: true) == .settings {
                Note(text: "若系统未弹窗，请在系统设置中允许 My Daily Attention。", color: Theme.dim)
            }
        }
        .font(.callout)
        .onChange(of: status) { _, _ in
            attempted = false
            openFailed = false
        }
    }
}

private struct DeskRhythmNote: View {
    let model: AppModel
    @State private var note = ""
    @State private var message = ""
    var body: some View {
        VStack(alignment:.leading,spacing:6) {
        Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            .task(id:model.snapshot?.day) {
                guard let core = model.core else {return}
                let now = model.now()
                note = (try? await core.db.writer.read { try DeskRhythm.read($0,now:now).description }) ?? "暂时无法读取用机规律"
            }
        Text("睡醒提醒会等到有可靠的返回迹象。作息不规律时，可手动开始计时。").font(.callout).foregroundStyle(.secondary)
        Button("我睡醒了，开始计时") {
            guard let core = model.core else {return}
            do {
                try core.db.writer.write { try DeskRhythm.markReturn($0,at:model.now()) }
                message = "已记录，按实际使用电脑的分钟数计时"
                Task { await model.refresh() }
            } catch {message = "未能记录，请重试"}
        }.disabled(!message.isEmpty && message.hasPrefix("已记录"))
        if !message.isEmpty {Text(message).font(.caption)}
        }
    }
}
