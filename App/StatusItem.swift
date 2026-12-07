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
        item.button?.image = NSImage(systemSymbolName: "timeline.selection", accessibilityDescription: "My Daily Attention")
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

struct StatusMenu: View {
    @Bindable var model: AppModel
    let widget: WidgetController
    @State private var theme = ThemeStore.shared
    @State private var loginItem = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("My Daily Attention").font(.headline)
                if model.isDemo { Text("示例数据").font(.caption).foregroundStyle(.secondary) }
            }
            Label(model.codexStatus, systemImage: model.codexOK ? "checkmark.circle" : "exclamationmark.triangle")
                .font(.caption).foregroundStyle(model.codexOK ? Color.secondary : Color.red)
            if let e = model.lastError { Text(e).foregroundStyle(.red).font(.caption) }

            Divider()
            Text("小组件").font(.caption).foregroundStyle(.secondary)
            Toggle("显示小组件", isOn: $model.widgetVisible).onChange(of: model.widgetVisible) { widget.show() }
            HStack {
                Text("整体不透明度")
                Slider(value: $model.opacity, in: 0.3...1).onChange(of: model.opacity) { widget.applyPrefs() }
            }
            .help("文字、色块和背景一起变淡")
            HStack {
                Text("只调背景")
                Slider(value: $theme.bgOpacity, in: 0...1)
                Toggle("毛玻璃", isOn: $theme.bgBlur).toggleStyle(.checkbox)
            }
            .help("文字和色块保持不变，只让背景变透明。想完全透出桌面，把毛玻璃也关掉。")
            Picker("层级", selection: $model.layer) {
                ForEach(WidgetLayer.allCases) { Text($0.title).tag($0) }
            }
            .onChange(of: model.layer) { widget.applyPrefs() }
            Button("外观与颜色…") { model.presentAppearance?() }
            Toggle("专注块时收起成一条", isOn: $model.collapseOnFocus)
            Toggle("专注曲线：蓝带（满 14 天后显示）", isOn: $model.showBand)
            Toggle("专注曲线：白线", isOn: $model.showWhiteLine)
            Toggle("开机自启", isOn: $loginItem).onChange(of: loginItem) { _, on in
                do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }; loginError = nil }
                catch { loginError = "\(error.localizedDescription)" }
            }
            if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }

            Button("把剪贴板内容加进来") { Task { await model.pasteFromPasteboard() } }
            Divider()
            Text("活动记录").font(.caption).foregroundStyle(.secondary)
            Toggle("暂停记录", isOn: $model.recordingPaused)
            PermRow(title: "辅助功能（窗口标题）", ok: model.permAccessibility, status: model.permAccessibility ? "已允许" : "未允许",
                    url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
            PermRow(title: "自动化（ego lite 网址）", ok: model.permAutomation == "已允许", status: model.permAutomation,
                    url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
            if model.permAutomation == "未询问" { Button("请求 ego lite 自动化权限") { model.requestEgoAutomation() }.font(.caption) }
            PermRow(title: "屏幕录制（M4 截图）", ok: model.permScreen, status: model.permScreen ? "已允许" : "未允许",
                    url: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
            Picker("截图间隔", selection: $model.shotInterval) {
                Text("10 秒").tag(10.0); Text("30 秒").tag(30.0)
            }
            HStack {
                Text("不截图的 App").font(.caption)
                TextField("bundle id，逗号分隔", text: $model.shotExcluded).font(.caption).textFieldStyle(.roundedBorder)
            }
            HStack { Text("今天截图（保留 / 重复）"); Spacer(); Text("\(model.counts["shots_kept"] ?? 0) / \(model.counts["shots_dup"] ?? 0)").monospacedDigit() }.font(.caption)
            Text("⌃⌥⌘P 暂停/恢复记录（含截图）").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("查看字幕") { model.presentSubtitles?() }
                Button("立即归线（不等 20 分钟）") { Task { await model.attributeNow() } }
            }

            Divider()
            Text("AI").font(.caption).foregroundStyle(.secondary)
            Toggle("暂停 AI", isOn: $model.aiPaused)
            HStack { Text("今天调用 codex"); Spacer(); Text("\(model.counts["llm_calls_today"] ?? 0) 次").monospacedDigit() }.font(.caption)
            HStack { Text("今天上传图片"); Spacer(); Text("\(model.counts["images_today"] ?? 0) 张").monospacedDigit() }.font(.caption)
            HStack { Text("队列中"); Spacer(); Text("\(model.counts["jobs_queued"] ?? 0)").monospacedDigit() }.font(.caption)

            HStack { Text("快速档模型").font(.caption); TextField(ModelConfig.defaultFast.model, text: $model.fastModel).font(.caption).textFieldStyle(.roundedBorder) }
            HStack { Text("日梦档模型").font(.caption); TextField(ModelConfig.defaultDeep.model, text: $model.deepModel).font(.caption).textFieldStyle(.roundedBorder) }

            Divider()
            Text("日梦").font(.caption).foregroundStyle(.secondary)
            Toggle("自动日梦", isOn: $model.ddEnabled)
            Stepper("\(model.ddAfterHour):00 以后", value: $model.ddAfterHour, in: 18...23).font(.caption)
            Stepper("离开电脑满 \(model.ddAwayMinutes) 分钟", value: $model.ddAwayMinutes, in: 15...120, step: 15).font(.caption)
            if let d = model.daydream {
                Text(d.status == "running" ? "日梦中（\(d.day)）：\(d.stepTitle)，已 \(Int(Date().timeIntervalSince(d.startedAt) / 60)) 分钟"
                     : d.status == "failed" ? "上次日梦失败（\(d.day)）：\(d.error ?? "")"
                     : "上次日梦：\(d.day)，用时 \(Int((d.finishedAt ?? d.startedAt).timeIntervalSince(d.startedAt) / 60)) 分钟")
                    .font(.caption).foregroundStyle(d.status == "failed" ? Color.red : Color.secondary).lineLimit(3)
            }
            if let e = model.daydreamError { Text(e).font(.caption).foregroundStyle(.red) }
            HStack {
                Button("立即日梦") { Task { await model.daydreamNow() } }.disabled(model.daydream?.status == "running")
                Button("查看晨报") { model.presentReport?() }.disabled(model.report == nil)
            }

            Divider()
            HStack {
                Button("刷新") { Task { await model.refresh(); await model.refreshCounts() } }
                Spacer()
                Button("退出") { NSApp.terminate(nil) }
            }
        }
        .toggleStyle(.switch).controlSize(.small)
        .padding(14).frame(width: 300)
    }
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
