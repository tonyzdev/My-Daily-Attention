import AppKit
import MDACore
import SwiftUI

/// 外观与颜色: background, text, the .now marker and every line colour are user-adjustable.
@MainActor
final class AppearanceController {
    private var panel: NSPanel?
    let model: AppModel
    init(model: AppModel) { self.model = model }

    func show() {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 412, height: 720),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
            p.title = "外观与颜色"
            p.isFloatingPanel = true
            p.hidesOnDeactivate = false
            p.isReleasedWhenClosed = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.contentViewController = NSHostingController(rootView: AppearanceView(model: model))
            p.center()
            panel = p
        }
        NSApp.activate()
        panel?.makeKeyAndOrderFront(nil)
        SelfTest.log("appearance_window shown window=\(panel?.windowNumber ?? -1)")
    }
}

struct AppearanceView: View {
    let model: AppModel
    @State private var store = ThemeStore.shared

    var body: some View {
        Form {
            Section {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    ForEach(AppPalette.all) { palette in
                        let selected = store.palette.id == palette.id
                        Button { store.select(palette) } label: {
                            PaletteTile(palette: palette, work: store.work, selected: selected)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(palette.name)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("界面主题")
            }
            Section {
                Picker("工作线配色", selection: Binding(get: { store.work }, set: { store.selectWork($0) })) {
                    Text("跟随主题").tag(nil as WorkPalette?)
                    ForEach(WorkPalette.allCases) { choice in
                        Text(choice.name).tag(Optional(choice))
                    }
                }
                .pickerStyle(.segmented).labelsHidden()
                HStack(spacing: 5) {
                    ForEach(SphereStore.activeColors, id: \.self) { token in
                        Capsule().fill(Theme.sphere(token)).frame(height: 8)
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("工作线配色")
            } footer: {
                Text("当前为\((store.work ?? store.palette.recommended).name)。手动调整的颜色优先，按界面主题保存。")
            }
            Section("界面") {
                row("背景", .bg)
                HStack(spacing: Space.s2) {
                    Text("背景不透明度")
                    Slider(value: $store.bgOpacity, in: 0...1)
                    Text("\(Int((store.bgOpacity * 100).rounded()))%").monospacedDigit().frame(width: 40, alignment: .trailing)
                }
                .rowHeight()
                Toggle("毛玻璃（模糊背后的内容）", isOn: $store.bgBlur).rowHeight()
                row("主要文字", .ink); row("次要文字", .dim); row("弱文字 / 刻度", .faint)
            }
            Section("状态与操作") {
                row("当前时间", .now)
                row("选中与操作", .accent)
                row("运行与完成", .success)
                row("提醒与待处理", .warning)
                row("异常与阻塞", .error)
            }
            Section("活跃工作线") {
                let active = model.snapshot?.active ?? []
                ForEach(active) { c in workRow(c.name, c.colorToken) }
                let used = Set(active.map(\.colorToken))
                let free = SphereStore.activeColors.filter { !used.contains($0) }
                if !free.isEmpty {
                    DisclosureGroup {
                        ForEach(free, id: \.self) { t in workRow("颜色 \(t)", t) }
                    } label: { Text("空位颜色（新线按顺序使用）").rowHeight() }
                }
            }
            Section("其他") {
                row("待确认 / 搁置", .s4)
                workRow(Leisure.name, Leisure.colorToken)
            }
            Section {
                Button("重置当前主题微调与背景设置") { store.reset() }.rowHeight()
            }
        }
        .formStyle(.grouped)
        .font(Theme.font(.body))
        .scrollContentBackground(.hidden)
        .themedPanel()
        .frame(minWidth: 340, minHeight: 420)
    }

    @ViewBuilder
    private func workRow(_ title: String, _ raw: String) -> some View {
        if let token = ColorToken.workSlot(raw) { row(title, token) }
    }

    private func row(_ title: String, _ key: ColorToken) -> some View {
        // Label as its own text, so it centres on the swatch like the other rows' labels do.
        HStack(spacing: Space.s2) {
            Text(title)
            Spacer(minLength: Space.s2)
            ColorPicker(title, selection: Binding(get: { store.color(key) }, set: { store.set(key, $0) }), supportsOpacity: false)
                .labelsHidden()
            if store.isCustom(key) {
                Button { store.reset(key) } label: { Image(systemName: "arrow.uturn.backward") }.buttonStyle(.borderless).help("恢复默认")
            }
        }
        .rowHeight()
    }
}

private struct PaletteTile: View {
    let palette: AppPalette
    let work: WorkPalette?
    let selected: Bool

    var body: some View {
        let colors = palette.colors(using: work ?? palette.recommended)
        let ink = Color(hex: colors[.ink]!)
        let accent = Color(hex: colors[.accent]!)
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(palette.name).font(Theme.font(.body, .semibold))
                Spacer()
                if selected {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(accent)
                }
            }
            HStack(spacing: 3) {
                ForEach(SphereStore.activeColors.prefix(6), id: \.self) { token in
                    if let slot = ColorToken.workSlot(token), let hex = colors[slot] {
                        Capsule().fill(Color(hex: hex)).frame(height: 6)
                    }
                }
            }
        }
        .foregroundStyle(ink)
        .padding(9)
        .background(Color(hex: colors[.bg]!), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(selected ? accent : ink.opacity(0.16), lineWidth: selected ? 2 : 1)
        }
        .contentShape(Rectangle())
    }
}

extension View {
    /// Every appearance row is the same height (24), whatever control it holds.
    func rowHeight() -> some View { frame(minHeight: 24, maxHeight: 24) }
}
