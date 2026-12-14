import AppKit
import MDACore
import SwiftUI

struct SectionLabel: View {
    let left: String
    var right: String?
    var body: some View {
        HStack {
            Text(left)
            Spacer()
            if let right { Text(right) }
        }
        .font(Theme.font(.caption)).foregroundStyle(Theme.faint)
    }
}

/// Stat block: radius 8, padding 8 / 12, value 20 + label 11. Shared by the widget and the morning report.
struct StatTile: View {
    /// Width of one tile in the widget's three-up row: (328 − 2 × 8) / 3.
    static let width: CGFloat = 104
    let value: String, label: String
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value).font(Theme.stat()).foregroundStyle(Theme.ink)
            Text(label).font(Theme.font(.caption)).foregroundStyle(Theme.faint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Space.s3).padding(.vertical, Space.s2)
        .cardSurface()
    }
}

/// 改时间: say when in your own words ("下午出门前", "等回复后"); the secretary re-plans with it.
struct RetimeButton: View {
    let todo: TodoItem
    let submit: (String) -> Void
    @State private var open = false
    @State private var text = ""
    var body: some View {
        Button(todo.timing == .clarify ? "补充" : "改时间") { open = true }.buttonStyle(MiniButton(color: Theme.dim))
            .popover(isPresented: $open, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: Space.s2) {
                    if let detail = todo.timingDetail {
                        Text(detail).widgetContent().lineLimit(5).fixedSize(horizontal: false, vertical: true)
                    }
                    if let raw = todo.originalRequest {
                        Text("上次说「\(raw)」").widgetContent().lineLimit(3)
                    }
                    if let review = todo.reviewAt {
                        Text("最早复核 " + BeijingTime.iso(review)).foregroundStyle(Theme.dim)
                    }
                    TextField("说说想怎么安排，或补充条件", text: $text)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { send() }
                    Text("AI 会结合之前的要求和当前安排理解这句话。")
                        .font(Theme.font(.caption)).foregroundStyle(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        if todo.timing == .failed, let raw = todo.originalRequest {
                            Button("重试上次请求") { submit(raw); open = false }
                        }
                        Spacer()
                        Button("交给 AI", action: send)
                            .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .frame(width: 254)
                .padding(Space.s3).themedPopover()
            }
    }
    private func send() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        submit(t); text = ""; open = false
    }
}
