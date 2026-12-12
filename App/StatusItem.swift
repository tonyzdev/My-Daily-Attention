import AppKit
import MDACore
import ServiceManagement
import SwiftUI

/// Menu bar icon + popover (own NSStatusItem so it can be opened programmatically for checks).
@MainActor
final class StatusItemController: NSObject {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let popover = NSPopover()
    let model: AppModel
    let widget: WidgetController

    init(model: AppModel, widget: WidgetController) {
        self.model = model
        self.widget = widget
        super.init()
        // Alpha-only glyph from design/logo/final; as a template image the menu bar tints it for light and dark.
        let glyph = NSImage(named: "MenuBarIcon")
        glyph?.isTemplate = true
        glyph?.accessibilityDescription = "My Daily Attention"
        item.button?.image = glyph ?? NSImage(systemSymbolName: "timeline.selection", accessibilityDescription: "My Daily Attention")
        let normal = item.button?.image
        let alert = NSImage(systemSymbolName: "bell.badge", accessibilityDescription: "有项目动态")
        model.projects.onHint = { [weak self] active in
            self?.item.button?.image = active ? (alert ?? normal) : normal
        }
        model.projects.onHint?(model.projects.hint != nil)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: StatusMenu(model: model, widget: widget))
    }

    @objc func toggle() {
        if popover.isShown { popover.performClose(nil) } else { open() }
    }

    func open() {
        guard let b = item.button else { return }
        NSApp.activate()
        Task { await model.refreshCounts() }
        model.refreshPermissions()
        popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    var popoverWindowNumber: Int? { popover.contentViewController?.view.window?.windowNumber }
}

/// Menu bar popover. Top: state, today's numbers and the everyday actions. Settings sit in collapsed
/// sections below (remembered open/closed), each row "label … control" so everything lines up.
struct StatusMenu: View {
    @Bindable var model: AppModel
    let widget: WidgetController
    @State private var theme = ThemeStore.shared
    @State private var loginItem = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?
    @AppStorage("menu.open.widget") private var openWidget = false
    @AppStorage("menu.open.record") private var openRecord = false
    @AppStorage("menu.open.ai") private var openAI = false
    @AppStorage("menu.open.daydream") private var openDaydream = false
    @AppStorage("menu.open.phone") private var openPhone = false

    private var permsOK: Bool { model.permAccessibility && model.permScreen && model.permAutomation == "已允许" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let e = model.lastError { Note(text: e, color: .red) }
            if !permsOK { permissions }
            stats
            actions
            Button { model.projects.show(model) } label: {
                Label(model.projects.hint == nil ? "项目记忆与 Agent" : "有新动态 · 查看项目", systemImage: "rectangle.stack")
            }.buttonStyle(.borderless)
            Divider()
            VStack(spacing: Space.s1) {
                SettingsSection(title: "小组件", icon: "rectangle.on.rectangle", open: $openWidget) { widgetSettings }
                SettingsSection(title: "记录与截图", icon: "record.circle", open: $openRecord) { recordSettings }
                SettingsSection(title: "AI 模型", icon: "sparkles", open: $openAI) { aiSettings }
                SettingsSection(title: "日梦", icon: "moon.stars", open: $openDaydream) { daydreamSettings }
                if let p = model.phone { SettingsSection(title: "手机", icon: "iphone", open: $openPhone) { PhoneSettings(relay: p) } }
            }
            Divider()
            HStack {
                Button { model.presentAppearance?() } label: { Label("外观与颜色", systemImage: "paintpalette") }
                Spacer()
                Button("退出") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless).foregroundStyle(.secondary)
        }
        .toggleStyle(.switch).controlSize(.small)
        .font(Theme.font(.body))
        .padding(Space.margin).frame(width: 320)
    }

    // MARK: Top

    private var header: some View {
        VStack(alignment: .leading, spacing: Space.s2) {
            // The 示例数据 badge sits on the title's baseline (both plain text, no capsule shifting it).
            HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
                Text("My Daily Attention").font(Theme.font(.body, .semibold))
                if model.isDemo { Text("示例数据").font(Theme.font(.caption)).foregroundStyle(.secondary) }
                Spacer()
                Button { Task { await model.refresh(); await model.refreshCounts() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary).help("刷新")
            }
            // What the secretary thinks right now (computed here from the record; no AI call).
            if let s = model.secretarySummary {
                Text(s).font(Theme.font(.caption)).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack(spacing: Space.s2) {
                StatePill(on: !model.recordingPaused, onText: "记录中", offText: "记录已暂停", isOn: Binding(
                    get: { !model.recordingPaused }, set: { model.recordingPaused = !$0 }))
                    .help("⌃⌥⌘P 也可以暂停/恢复（含截图）")
                StatePill(on: !model.aiPaused, onText: "AI 运行中", offText: "AI 已暂停", isOn: Binding(
                    get: { !model.aiPaused }, set: { model.aiPaused = !$0 }))
                Spacer()
            }
            if let until = model.codexPausedUntil {
                QuotaLine(model: model, until: until)
            } else if model.backend == .deepseek {
                HStack(spacing: 4) {
                    Image(systemName: model.deepseekHasKey ? "checkmark.circle" : "exclamationmark.triangle")
                    Text(model.deepseekHasKey ? "DeepSeek · \(model.dsFastModel)" : "DeepSeek 未设置 API key，AI 任务排队等待").lineLimit(1)
                }
                .font(Theme.font(.caption)).foregroundStyle(model.deepseekHasKey ? Color.secondary : Color.orange)
            } else {
                HStack(spacing: 4) {
                    Image(systemName: model.codexOK ? "checkmark.circle" : "exclamationmark.triangle")
                    Text(model.codexStatus).lineLimit(1)
                }
                .font(Theme.font(.caption)).foregroundStyle(model.codexOK ? Color.secondary : Color.red)
            }
            if let p = model.phone, p.state != .off { PhoneStatusLine(relay: p) }
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: Space.s1) {
            Text("需要权限").font(Theme.font(.caption, .semibold)).foregroundStyle(.orange)
            PermRow(title: "辅助功能（窗口标题）", ok: model.permAccessibility, status: model.permAccessibility ? "已允许" : "未允许",
                    url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
            PermRow(title: "自动化（ego lite 网址）", ok: model.permAutomation == "已允许", status: model.permAutomation,
                    url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
            if model.permAutomation == "未询问" { Button("请求 ego lite 自动化权限") { model.requestEgoAutomation() }.font(Theme.font(.caption)) }
            PermRow(title: "屏幕录制（截图）", ok: model.permScreen, status: model.permScreen ? "已允许" : "未允许",
                    url: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        }
        .padding(Space.s3).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Space.card, style: .continuous).fill(Color.orange.opacity(0.1)))
    }

    private var stats: some View {
        HStack(spacing: Space.s2) {
            MiniStat(value: "\(model.counts["shots_kept"] ?? 0)", label: "截图", help: "今天保留 \(model.counts["shots_kept"] ?? 0) 张，重复跳过 \(model.counts["shots_dup"] ?? 0) 张")
            let isDS = model.backend == .deepseek
            let n = model.counts[isDS ? "llm_deepseek_today" : "llm_codex_today"] ?? 0
            MiniStat(value: "\(n)", label: "AI 调用", help: "今天调用 \(isDS ? "DeepSeek" : "Codex") 的次数（含失败和重试）")
            MiniStat(value: "\(model.counts["images_today"] ?? 0)", label: "上传图片", help: "今天随 AI 调用上传的图片")
            MiniStat(value: "\(model.counts["jobs_queued"] ?? 0)", label: "队列", help: "等待中的 AI 任务")
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: Space.s2) {
            Grid(horizontalSpacing: Space.s2, verticalSpacing: Space.s2) {
                GridRow {
                    ActionButton(title: "查看字幕", icon: "captions.bubble") { model.presentSubtitles?() }
                    ActionButton(title: "立即归线", icon: "arrow.triangle.branch", help: "不等 10 分钟，把还没归线的记录交给 AI") {
                        Task { await model.attributeNow() } }
                }
                GridRow {
                    ActionButton(title: "查看晨报", icon: "sun.horizon") { model.presentReport?() }.disabled(model.report == nil)
                    ActionButton(title: "立即日梦", icon: "moon.zzz") { Task { await model.daydreamNow() } }
                        .disabled(model.daydream?.status == "running")
                }
                GridRow {
                    ActionButton(title: "把剪贴板内容加进来", icon: "doc.on.clipboard") { Task { await model.pasteFromPasteboard() } }
                        .gridCellColumns(2)
                }
            }
            if let d = model.daydream {
                Text(d.status == "running" ? "日梦中（\(d.day)）：\(d.stepTitle)，已 \(Int(Date().timeIntervalSince(d.startedAt) / 60)) 分钟"
                     : d.status == "failed" ? "上次日梦失败（\(d.day)）：\(LLMError.displayCause(d.error ?? ""))"
                     : "上次日梦 \(d.day)，用时 \(Int((d.finishedAt ?? d.startedAt).timeIntervalSince(d.startedAt) / 60)) 分钟")
                    .font(Theme.font(.caption)).foregroundStyle(d.status == "failed" ? Color.red : Color.secondary).lineLimit(3)
            }
            if let e = model.daydreamError { Note(text: e, color: .red) }
        }
    }

    // MARK: Sections

    @ViewBuilder private var widgetSettings: some View {
        Row("显示小组件") { Toggle("", isOn: $model.widgetVisible).labelsHidden().onChange(of: model.widgetVisible) { widget.show() } }
        Row("层级") {
            Picker("", selection: $model.layer) { ForEach(WidgetLayer.allCases) { Text($0.title).tag($0) } }
                .labelsHidden().fixedSize().onChange(of: model.layer) { widget.applyPrefs() }
        }
        Row("整体不透明度", help: "文字、色块和背景一起变淡") {
            Slider(value: $model.opacity, in: 0.3...1).frame(width: 130).onChange(of: model.opacity) { widget.applyPrefs() }
        }
        Row("背景不透明度", help: "文字和色块不变，只让背景变透明") { Slider(value: $theme.bgOpacity, in: 0...1).frame(width: 130) }
        Row("毛玻璃", help: "想完全透出桌面，把背景调到 0 并关掉毛玻璃") { Toggle("", isOn: $theme.bgBlur).labelsHidden() }
        Row("专注块时收起成一条") { Toggle("", isOn: $model.collapseOnFocus).labelsHidden() }
        Row("蓝带（满 14 天后显示）") { Toggle("", isOn: $model.showBand).labelsHidden() }
        Row("白线（连续时长）") { Toggle("", isOn: $model.showWhiteLine).labelsHidden() }
        Row("开机自启") {
            Toggle("", isOn: $loginItem).labelsHidden().onChange(of: loginItem) { _, on in
                do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }; loginError = nil }
                catch { loginError = "\(error.localizedDescription)" }
            }
        }
        if let loginError { Note(text: loginError, color: .red) }
    }

    @ViewBuilder private var recordSettings: some View {
        Row("截图间隔") {
            Picker("", selection: $model.shotInterval) { Text("10 秒").tag(10.0); Text("30 秒").tag(30.0) }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
        }
        VStack(alignment: .leading, spacing: Space.s1) {
            Text("不截图的 App")
            TextField("bundle id，逗号分隔", text: $model.shotExcluded).textFieldStyle(.roundedBorder)
        }
        if permsOK {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.shield")
                Text("辅助功能、自动化、屏幕录制都已允许")
            }
            .font(Theme.font(.caption)).foregroundStyle(.secondary)
        }
        Text("密码管理器、银行支付类 App 和无痕窗口默认不截。").font(Theme.font(.caption)).foregroundStyle(.secondary)
    }

    @ViewBuilder private var aiSettings: some View {
        Row("使用", help: "所有 AI 任务都用这一个；切换后从下一个任务开始生效") {
            Picker("", selection: $model.backend) { Text("Codex").tag(BackendChoice.codex); Text("DeepSeek").tag(BackendChoice.deepseek) }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
        }
        if model.backend == .codex {
            Row("快速档", help: "归线、整理粘贴、认领检查") { ModelField(placeholder: ModelConfig.defaultFast.model, text: $model.fastModel) }
            Row("日梦档", help: "夜里的日梦") { ModelField(placeholder: ModelConfig.defaultDeep.model, text: $model.deepModel) }
        } else {
            Row("快速档", help: "归线、整理粘贴、认领检查；不开思考") { ModelField(placeholder: DeepSeekBackend.defaultModel, text: $model.dsFastModel) }
            Row("日梦档", help: "夜里的日梦；开思考") { ModelField(placeholder: DeepSeekBackend.defaultModel, text: $model.dsDeepModel) }
            DeepSeekKeyRow(model: model)
            Text("用 DeepSeek 时，窗口标题、网址、截图的 OCR 文字和本机抓取的网页正文会发给 DeepSeek。图片先在本机识别成文字再发。")
                .font(Theme.font(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var daydreamSettings: some View {
        Row("自动日梦") { Toggle("", isOn: $model.ddEnabled).labelsHidden() }
        Row("一天按", help: "清醒期：醒来到入睡算一天；日历日：0 点切分（回退用）") {
            Picker("", selection: $model.dayBoundary) { Text("清醒期").tag(DayBoundaryMode.waking); Text("日历日").tag(DayBoundaryMode.calendar) }
                .labelsHidden().fixedSize()
        }
        Row("离开多久算睡觉", help: "离开电脑这么久就当作睡了，用来切分一天") {
            Stepper("\(Fmt.hours(Double(model.minSleepMinutes) * 60))", value: $model.minSleepMinutes, in: 60...360, step: 30).monospacedDigit()
        }
        Row("睡醒后提醒", help: "「睡醒后提醒我…」在醒来、回到电脑前这么久之后才提醒（刚醒时不打扰）") {
            Stepper("在电脑前 \(model.afterWakeMinutes) 分钟后", value: $model.afterWakeMinutes, in: ReminderPolicy.afterWakeRange, step: 5).monospacedDigit()
        }
        if model.dayBoundary == .waking {
            Row("入睡后复盘", help: "醒着 6 小时以上、离开这么久就开始日梦复盘") {
                Stepper("离开 \(model.ddSleepAwayMinutes) 分钟", value: $model.ddSleepAwayMinutes, in: 30...240, step: 15).monospacedDigit()
            }
            .disabled(!model.ddEnabled)
            Row("说了去睡后", help: "说了要去睡觉、又离开电脑这么久，也开始复盘") {
                Stepper("离开 \(model.ddAwayMinutes) 分钟", value: $model.ddAwayMinutes, in: 15...120, step: 15).monospacedDigit()
            }
            .disabled(!model.ddEnabled)
        } else {
            Row("最早开始") { Stepper("\(model.ddAfterHour):00", value: $model.ddAfterHour, in: 18...23).monospacedDigit() }
                .disabled(!model.ddEnabled)
            Row("离开电脑满") { Stepper("\(model.ddAwayMinutes) 分钟", value: $model.ddAwayMinutes, in: 15...120, step: 15).monospacedDigit() }
                .disabled(!model.ddEnabled)
        }
    }
}

// MARK: - AI backends

/// "Codex 额度用完，12/12 16:52 恢复 · 现在重试" under the state pills.
private struct QuotaLine: View {
    let model: AppModel
    let until: Date
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: "hourglass")
                Text("Codex 额度用完，\(until.monthDayHM) 恢复").lineLimit(1)
                Spacer(minLength: 4)
                Button(model.probing ? "重试中…" : "现在重试") { Task { await model.retryCodex() } }
                    .buttonStyle(.borderless).disabled(model.probing)
            }
            .foregroundStyle(.orange)
            Text(model.probeNote ?? "AI 任务排队等待，恢复后自动补做").foregroundStyle(.secondary).lineLimit(1)
            Text("可在 AI 模型里切到 DeepSeek").foregroundStyle(.tertiary).lineLimit(1)
        }
        .font(Theme.font(.caption))
    }
}

private struct ModelField: View {
    let placeholder: String
    @Binding var text: String
    var body: some View { TextField(placeholder, text: $text).textFieldStyle(.roundedBorder).frame(width: 160) }
}

/// DeepSeek API key: Keychain only; shown as saved / not saved.
private struct DeepSeekKeyRow: View {
    @Bindable var model: AppModel
    @State private var draft = ""
    var body: some View {
        Row("DeepSeek API key") {
            if model.deepseekHasKey {
                Text("已存入钥匙串").foregroundStyle(.secondary)
                Button("更换") { model.forgetDeepSeekKey() }.buttonStyle(.borderless)
            } else {
                SecureField("粘贴 key", text: $draft).textFieldStyle(.roundedBorder).frame(width: 110)
                    .onSubmit { save() }
                Button("保存") { save() }.disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        // Pasted but not saved, then the section closes: keep it rather than drop it.
        .onDisappear { save() }
    }
    private func save() {
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        model.saveDeepSeekKey(draft); draft = ""
    }
}

// MARK: - Phone relay

/// "手机：已连接 · 上次收到 12:03" under the codex line.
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
            .font(.caption).foregroundStyle(bad ? Color.orange : Color.secondary)
    }
}

/// Relay address (settings) and token (Keychain; shown only as saved / not saved).
private struct PhoneSettings: View {
    @Bindable var relay: PhoneRelay
    @State private var draftToken = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("中转地址")
            TextField("https://….vercel.app", text: $relay.relayURL).textFieldStyle(.roundedBorder)
        }
        Row("口令") {
            if relay.hasToken {
                Text("已存入钥匙串").foregroundStyle(.secondary)
                Button("更换") { relay.forgetToken() }.buttonStyle(.borderless)
            } else {
                SecureField("粘贴口令", text: $draftToken).textFieldStyle(.roundedBorder).frame(width: 110)
                    .onSubmit { saveToken() }
                Button("保存") { saveToken() }.disabled(draftToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onDisappear { saveToken() }
        Text("手机上把截图、文字、链接发到这个地址，会像粘贴一样进来。").font(.caption).foregroundStyle(.secondary)
    }
    private func saveToken() {
        guard !draftToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        relay.saveToken(draftToken); draftToken = ""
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
            Text(title)
            Spacer(minLength: Space.s2)
            control
        }
        .frame(minHeight: 24)
        .help(help ?? "")
    }
}

private struct SettingsSection<C: View>: View {
    let title: String, icon: String
    @Binding var open: Bool
    @ViewBuilder let content: C
    var body: some View {
        VStack(alignment: .leading, spacing: Space.s1) {
            Button { withAnimation(.easeOut(duration: 0.18)) { open.toggle() } } label: {
                HStack(spacing: Space.s2) {
                    Image(systemName: icon).frame(width: 16).foregroundStyle(.secondary)
                    Text(title).font(Theme.font(.body, .medium))
                    Spacer()
                    Image(systemName: "chevron.right").font(Theme.font(.caption, .semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
                .frame(height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                VStack(alignment: .leading, spacing: Space.s2) { content }
                    .padding(.leading, Space.s6).padding(.bottom, Space.s2)
                    .transition(.opacity)
            }
        }
    }
}

private struct StatePill: View {
    let on: Bool, onText: String, offText: String
    @Binding var isOn: Bool
    var body: some View {
        Button { isOn.toggle() } label: {
            HStack(spacing: Space.s1) {
                Circle().fill(on ? Color.green : Color.orange).frame(width: 8, height: 8)
                Text(on ? onText : offText)
                Image(systemName: on ? "pause.fill" : "play.fill").font(.system(size: 8)).foregroundStyle(.secondary)
            }
            .font(Theme.font(.caption))
            .padding(.horizontal, Space.s2).frame(height: 24)
            .background(Capsule().fill(Color.primary.opacity(0.07)))
        }
        .buttonStyle(.plain)
        .help(on ? "点击暂停" : "点击恢复")
    }
}

private struct MiniStat: View {
    let value: String, label: String, help: String
    var body: some View {
        // Same block as the widget's stat tiles: value 20 + label 11, radius 8 (8 side padding: four fit in 296).
        VStack(alignment: .leading, spacing: 0) {
            Text(value).font(Theme.stat())
            Text(label).font(Theme.font(.caption)).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, Space.s2).padding(.vertical, Space.s2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Space.card, style: .continuous).fill(Color.primary.opacity(0.05)))
        .help(help)
    }
}

private struct ActionButton: View {
    let title: String, icon: String
    var help: String?
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.s2) {
                Image(systemName: icon).frame(width: 16)
                Text(title).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.s2).frame(height: 32)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Space.card, style: .continuous).fill(Color.primary.opacity(0.07)))
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .help(help ?? "")
    }
}

private struct Note: View {
    let text: String, color: Color
    var body: some View { Text(text).font(Theme.font(.caption)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true) }
}

struct PermRow: View {
    let title: String, ok: Bool, status: String, url: String
    var body: some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle" : "exclamationmark.circle").foregroundStyle(ok ? Color.secondary : Color.orange)
            Text(title)
            Spacer()
            Text(status).foregroundStyle(.secondary)
            if !ok { Button("打开") { NSWorkspace.shared.open(URL(string: url)!) } }
        }
        .font(Theme.font(.caption))
    }
}
