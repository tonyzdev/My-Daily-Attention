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
            Divider()
            VStack(spacing: 2) {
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
        .font(.system(size: 12))
        .padding(14).frame(width: 320)
    }

    // MARK: Top

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("My Daily Attention").font(.system(size: 13, weight: .semibold))
                if model.isDemo { Text("示例数据").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button { Task { await model.refresh(); await model.refreshCounts() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary).help("刷新")
            }
            HStack(spacing: 6) {
                StatePill(on: !model.recordingPaused, onText: "记录中", offText: "记录已暂停", isOn: Binding(
                    get: { !model.recordingPaused }, set: { model.recordingPaused = !$0 }))
                    .help("⌃⌥⌘P 也可以暂停/恢复（含截图）")
                StatePill(on: !model.aiPaused, onText: "AI 运行中", offText: "AI 已暂停", isOn: Binding(
                    get: { !model.aiPaused }, set: { model.aiPaused = !$0 }))
                Spacer()
            }
            HStack(spacing: 4) {
                Image(systemName: model.codexOK ? "checkmark.circle" : "exclamationmark.triangle")
                Text(model.codexStatus).lineLimit(1)
            }
            .font(.caption).foregroundStyle(model.codexOK ? Color.secondary : Color.red)
            if let p = model.phone, p.state != .off { PhoneStatusLine(relay: p) }
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("需要权限").font(.caption.weight(.semibold)).foregroundStyle(.orange)
            PermRow(title: "辅助功能（窗口标题）", ok: model.permAccessibility, status: model.permAccessibility ? "已允许" : "未允许",
                    url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
            PermRow(title: "自动化（ego lite 网址）", ok: model.permAutomation == "已允许", status: model.permAutomation,
                    url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
            if model.permAutomation == "未询问" { Button("请求 ego lite 自动化权限") { model.requestEgoAutomation() }.font(.caption) }
            PermRow(title: "屏幕录制（截图）", ok: model.permScreen, status: model.permScreen ? "已允许" : "未允许",
                    url: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.1)))
    }

    private var stats: some View {
        HStack(spacing: 6) {
            MiniStat(value: "\(model.counts["shots_kept"] ?? 0)", label: "截图", help: "今天保留 \(model.counts["shots_kept"] ?? 0) 张，重复跳过 \(model.counts["shots_dup"] ?? 0) 张")
            MiniStat(value: "\(model.counts["llm_calls_today"] ?? 0)", label: "AI 调用", help: "今天调用 codex 的次数")
            MiniStat(value: "\(model.counts["images_today"] ?? 0)", label: "上传图片", help: "今天随 AI 调用上传的图片")
            MiniStat(value: "\(model.counts["jobs_queued"] ?? 0)", label: "队列", help: "等待中的 AI 任务")
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow {
                    ActionButton(title: "查看字幕", icon: "captions.bubble") { model.presentSubtitles?() }
                    ActionButton(title: "立即归线", icon: "arrow.triangle.branch", help: "不等 20 分钟，把还没归线的记录交给 AI") {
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
                     : d.status == "failed" ? "上次日梦失败（\(d.day)）：\(d.error ?? "")"
                     : "上次日梦 \(d.day)，用时 \(Int((d.finishedAt ?? d.startedAt).timeIntervalSince(d.startedAt) / 60)) 分钟")
                    .font(.caption).foregroundStyle(d.status == "failed" ? Color.red : Color.secondary).lineLimit(3)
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
        VStack(alignment: .leading, spacing: 4) {
            Text("不截图的 App")
            TextField("bundle id，逗号分隔", text: $model.shotExcluded).textFieldStyle(.roundedBorder)
        }
        if permsOK {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.shield")
                Text("辅助功能、自动化、屏幕录制都已允许")
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        Text("密码管理器、银行支付类 App 和无痕窗口默认不截。").font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private var aiSettings: some View {
        Row("快速档") { TextField(ModelConfig.defaultFast.model, text: $model.fastModel).textFieldStyle(.roundedBorder).frame(width: 160) }
        Row("日梦档") { TextField(ModelConfig.defaultDeep.model, text: $model.deepModel).textFieldStyle(.roundedBorder).frame(width: 160) }
    }

    @ViewBuilder private var daydreamSettings: some View {
        Row("自动日梦") { Toggle("", isOn: $model.ddEnabled).labelsHidden() }
        Row("最早开始") { Stepper("\(model.ddAfterHour):00", value: $model.ddAfterHour, in: 18...23).monospacedDigit() }
            .disabled(!model.ddEnabled)
        Row("离开电脑满") { Stepper("\(model.ddAwayMinutes) 分钟", value: $model.ddAwayMinutes, in: 15...120, step: 15).monospacedDigit() }
            .disabled(!model.ddEnabled)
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
                SecureField("粘贴口令", text: $draftToken).textFieldStyle(.roundedBorder).frame(width: 150)
                    .onSubmit { relay.saveToken(draftToken); draftToken = "" }
            }
        }
        Text("手机上把截图、文字、链接发到这个地址，会像粘贴一样进来。").font(.caption).foregroundStyle(.secondary)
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
            Spacer(minLength: 8)
            control
        }
        .frame(minHeight: 22)
        .help(help ?? "")
    }
}

private struct SettingsSection<C: View>: View {
    let title: String, icon: String
    @Binding var open: Bool
    @ViewBuilder let content: C
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.easeOut(duration: 0.18)) { open.toggle() } } label: {
                HStack(spacing: 8) {
                    Image(systemName: icon).frame(width: 16).foregroundStyle(.secondary)
                    Text(title).font(.system(size: 12, weight: .medium))
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
                .padding(.vertical, 5).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                VStack(alignment: .leading, spacing: 6) { content }
                    .padding(.leading, 24).padding(.bottom, 8)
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
            HStack(spacing: 5) {
                Circle().fill(on ? Color.green : Color.orange).frame(width: 6, height: 6)
                Text(on ? onText : offText)
                Image(systemName: on ? "pause.fill" : "play.fill").font(.system(size: 8)).foregroundStyle(.secondary)
            }
            .font(.caption)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Capsule().fill(Color.primary.opacity(0.07)))
        }
        .buttonStyle(.plain)
        .help(on ? "点击暂停" : "点击恢复")
    }
}

private struct MiniStat: View {
    let value: String, label: String, help: String
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value).font(.system(size: 15, weight: .semibold, design: .rounded)).monospacedDigit()
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.05)))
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
            HStack(spacing: 6) {
                Image(systemName: icon).frame(width: 14)
                Text(title).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.07)))
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .help(help ?? "")
    }
}

private struct Note: View {
    let text: String, color: Color
    var body: some View { Text(text).font(.caption).foregroundStyle(color).fixedSize(horizontal: false, vertical: true) }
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
        .font(.caption)
    }
}
