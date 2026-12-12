import AppKit
import MDACore
import SwiftUI

enum DashboardPage: String, CaseIterable, Identifiable {
    case settings = "设置", actions = "更多操作"
    case overview = "运行概览", dream = "晨报与日梦", record = "记录与截图", ai = "AI 模型"
    case phone = "手机", widget = "桌面小组件", appearance = "外观与颜色", credentials = "密钥与口令"

    var id: Self { self }
    var icon: String {
        switch self {
        case .settings: "gearshape"
        case .actions: "ellipsis.circle"
        case .overview: "rectangle.grid.2x2"
        case .dream: "moon.stars"
        case .record: "display"
        case .ai: "sparkles"
        case .phone: "iphone"
        case .widget: "rectangle.on.rectangle"
        case .appearance: "paintpalette"
        case .credentials: "key"
        }
    }
}

@MainActor @Observable
final class DashboardNavigation {
    private var path: [DashboardPage] = []
    var page: DashboardPage { path.last ?? .overview }

    func reset(_ page: DashboardPage) {
        path = page == .overview ? [] : [page]
    }

    func push(_ page: DashboardPage) {
        if self.page != page { path.append(page) }
    }

    func back() { _ = path.popLast() }
}

struct Dashboard: View {
    let model: AppModel
    let widget: WidgetController
    let navigation: DashboardNavigation

    var body: some View {
        VStack(spacing: 0) {
            if navigation.page == .overview {
                DashboardOverview(model: model, navigation: navigation)
            } else {
                HStack {
                    Button { navigation.back() } label: {
                        Label("返回", systemImage: "chevron.left")
                    }.buttonStyle(DashboardButtonStyle()).keyboardShortcut(.escape, modifiers: [])
                    Spacer()
                }
                .overlay { Text(navigation.page.rawValue).font(.headline) }
                .frame(height: 40).padding(.horizontal, 18)
                Divider()
                detail.id(navigation.page).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .font(Theme.font(.body))
        .themedPanel()
        .preferredColorScheme(Theme.scheme)
    }

    @ViewBuilder private var detail: some View {
        switch navigation.page {
        case .settings:
            ScrollView {
                VStack(spacing: 0) {
                    ForEach([DashboardPage.record, .ai, .phone, .widget, .appearance, .credentials, .dream]) { page in
                        DashboardLink(title: page.rawValue, icon: page.icon) { navigation.push(page) }
                    }
                }.padding(.horizontal, 20).padding(.vertical, 8)
            }
        case .actions: DashboardActions(model: model, navigation: navigation)
        case .appearance: AppearanceView(model: model)
        case .credentials: CredentialSettings(model: model)
        default: DashboardSettings(model: model, widget: widget, page: navigation.page, navigation: navigation)
        }
    }
}

/// Each button owns its hover state, even when the style is shared by a whole toolbar.
struct DashboardButtonStyle: ButtonStyle {
    var color: Color = Theme.dim
    var inset: CGFloat = 6

    func makeBody(configuration: Configuration) -> some View {
        Content(label: configuration.label, pressed: configuration.isPressed, color: color, inset: inset)
    }

    private struct Content: View {
        let label: ButtonStyleConfiguration.Label
        let pressed: Bool
        let color: Color
        let inset: CGFloat
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovered = false

        var body: some View {
            let active = enabled && (hovered || pressed)
            return label
                .foregroundStyle(active ? Theme.ink : color)
                .padding(inset)
                .background(Theme.ink.opacity(active ? (pressed ? 0.18 : 0.10) : 0),
                            in: .rect(cornerRadius: Space.card))
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
                .pointerStyle(enabled ? .link : nil)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
                .opacity(enabled ? 1 : 0.45)
                // Extend the hit area into the existing gutters without moving the label.
                .padding(-inset)
        }
    }
}

private struct DashboardLink: View {
    let title: String
    let icon: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).frame(width: 20).foregroundStyle(Theme.dim)
                Text(title)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.dim)
            }
            .padding(.horizontal, 10).frame(height: 44)
        }
        .buttonStyle(DashboardButtonStyle(color: Theme.ink, inset: 0))
    }
}

private struct DashboardActions: View {
    let model: AppModel
    let navigation: DashboardNavigation
    @State private var feedback: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                DashboardLink(title: "查看字幕", icon: "captions.bubble") { model.presentSubtitles?() }
                DashboardLink(title: "立即归线", icon: "arrow.triangle.branch") {
                    Task { await model.attributeNow(); feedback = model.inboxError ?? "已检查待归线的记录" }
                }
                DashboardLink(title: "添加剪贴板内容", icon: "doc.on.clipboard") {
                    Task { await model.pasteFromPasteboard(); feedback = model.inboxError ?? "已添加剪贴板内容" }
                }
                DashboardLink(title: "晨报与日梦", icon: "moon.stars") { navigation.push(.dream) }
                DashboardLink(title: model.projects.hint == nil ? "项目记忆与 Agent" : "有新动态 · 查看项目",
                              icon: "rectangle.stack") { model.projects.show(model) }
                if let error = model.lastError {
                    Text(error).foregroundStyle(Theme.now).textSelection(.enabled).padding(8)
                }
                if let feedback { Text(feedback).foregroundStyle(Theme.dim).padding(8) }
                Divider().padding(.vertical, 12)
                Text("最近活动").font(.callout).foregroundStyle(Theme.dim).padding(.bottom, 8)
                let recent = events.prefix(3)
                if recent.isEmpty {
                    Text(model.activity == nil ? "暂时无法读取活动" : "暂无已完成的活动").foregroundStyle(Theme.dim)
                }
                ForEach(recent) { event in
                    HStack {
                        Text(Fmt.when(event.time, now: model.now())).monospacedDigit().foregroundStyle(Theme.dim)
                        Text(event.title)
                        Spacer()
                        Button(event.action, action: event.open).buttonStyle(DashboardButtonStyle(color: Theme.accent))
                    }.font(.callout).frame(minHeight: 32)
                }
            }.padding(18)
        }
    }

    private struct Event: Identifiable {
        let time: Date
        let title: String
        let action: String
        let open: () -> Void
        var id: String { title }
    }

    private var events: [Event] {
        var result: [Event] = []
        if let time = model.activity?.attribution {
            result.append(Event(time: time, title: "完成归线", action: "查看字幕") { model.presentSubtitles?() })
        }
        if let time = model.activity?.tidy {
            result.append(Event(time: time, title: "完成整理", action: "查看项目") { model.projects.show(model) })
        }
        if let time = model.phone?.lastReceived {
            result.append(Event(time: time, title: "收到手机内容", action: "查看手机") { navigation.push(.phone) })
        }
        if let report = model.report, report.id != model.daydream?.reportID {
            result.append(Event(time: report.createdAt, title: "晨报已生成", action: "查看晨报") { model.presentReport?() })
        }
        if let run = model.daydream {
            let title = run.status == "running" ? "日梦进行中" : run.status == "failed" ? "日梦失败" : "日梦完成"
            result.append(Event(time: run.finishedAt ?? run.startedAt, title: title, action: "晨报与日梦") { navigation.push(.dream) })
        }
        return result.sorted { $0.time > $1.time }
    }
}
