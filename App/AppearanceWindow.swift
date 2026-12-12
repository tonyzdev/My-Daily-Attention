import AppKit
import MDACore
import SwiftUI

/// 外观与颜色: background, text, the "now" marker and every line colour are user-adjustable.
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
                            PaletteTile(palette: palette, selected: selected)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(palette.name)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("配色方案")
            } footer: {
                Text("点选即切换。每套方案单独保存颜色微调，透明度和毛玻璃设置共用。")
            }
            Section("界面") {
                row("背景", "bg")
                HStack(spacing: Space.s2) {
                    Text("背景不透明度")
                    Slider(value: $store.bgOpacity, in: 0...1)
                    Text("\(Int((store.bgOpacity * 100).rounded()))%").monospacedDigit().frame(width: 40, alignment: .trailing)
                }
                .rowHeight()
                Toggle("毛玻璃（模糊背后的内容）", isOn: $store.bgBlur).rowHeight()
                row("主要文字", "ink"); row("次要文字", "dim"); row("弱文字 / 刻度", "faint"); row("现在（时间线、箭头）", "now")
            }
            Section("活跃工作线") {
                let active = model.snapshot?.active ?? []
                ForEach(active) { c in row(c.name, c.colorToken) }
                let used = Set(active.map(\.colorToken))
                let free = SphereStore.activeColors.filter { !used.contains($0) }
                if !free.isEmpty {
                    DisclosureGroup {
                        ForEach(free, id: \.self) { t in row("颜色 \(t)", t) }
                    } label: { Text("空位颜色（新线按顺序使用）").rowHeight() }
                }
            }
            Section("其他") {
                row("待确认 / 搁置", "s4"); row(Leisure.name, Leisure.colorToken)
            }
            Section {
                Button("恢复当前配色与背景设置") { store.reset() }.rowHeight()
            }
        }
        .formStyle(.grouped)
        .font(Theme.font(.body))
        .scrollContentBackground(.hidden)
        .themedPanel()
        .frame(minWidth: 340, minHeight: 420)
    }

    func row(_ title: String, _ key: String) -> some View {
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
    let selected: Bool

    var body: some View {
        let colors = palette.colors
        let ink = Color(hex: colors["ink"]!)
        let accent = Color(hex: colors["s1"]!)
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(palette.name).font(.system(size: 13, weight: .semibold))
                Spacer()
                if selected {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(accent)
                }
            }
            HStack(spacing: 3) {
                ForEach(["s1", "s6", "s3", "s2", "now"], id: \.self) { token in
                    Capsule().fill(Color(hex: colors[token]!)).frame(height: 6)
                }
            }
        }
        .foregroundStyle(ink)
        .padding(9)
        .background(Color(hex: colors["bg"]!), in: RoundedRectangle(cornerRadius: 10))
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
