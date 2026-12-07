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
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 620),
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
            Section("界面") {
                row("背景", "bg")
                HStack {
                    Text("背景不透明度")
                    Slider(value: $store.bgOpacity, in: 0...1)
                    Text("\(Int((store.bgOpacity * 100).rounded()))%").monospacedDigit().frame(width: 40, alignment: .trailing)
                }
                Toggle("毛玻璃（模糊背后的内容）", isOn: $store.bgBlur)
                row("主要文字", "ink"); row("次要文字", "dim"); row("弱文字 / 刻度", "faint"); row("现在（红线、箭头）", "now")
            }
            Section("活跃工作线") {
                let active = model.snapshot?.active ?? []
                ForEach(active) { c in row(c.name, c.colorToken) }
                let used = Set(active.map(\.colorToken))
                let free = SphereStore.activeColors.filter { !used.contains($0) }
                if !free.isEmpty {
                    DisclosureGroup("空位颜色（新线按顺序使用）") {
                        ForEach(free, id: \.self) { t in row("颜色 \(t)", t) }
                    }
                }
            }
            Section("其他") {
                row("待确认 / 搁置", "s4"); row(Leisure.name, Leisure.colorToken)
            }
            Section {
                Button("全部恢复默认") { store.reset() }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 340, minHeight: 420)
    }

    func row(_ title: String, _ key: String) -> some View {
        HStack {
            ColorPicker(title, selection: Binding(get: { store.color(key) }, set: { store.set(key, $0) }), supportsOpacity: false)
            if store.isCustom(key) {
                Button { store.reset(key) } label: { Image(systemName: "arrow.uturn.backward") }.buttonStyle(.borderless).help("恢复默认")
            }
        }
    }
}
