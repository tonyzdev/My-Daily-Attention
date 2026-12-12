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
    let submit: (String) -> Void
    @State private var open = false
    @State private var text = ""
    var body: some View {
        Button("改时间") { open = true }.buttonStyle(MiniButton(color: Theme.dim))
            .popover(isPresented: $open, arrowEdge: .bottom) {
                HStack(spacing: Space.s2) {
                    TextField("什么时候做？", text: $text).textFieldStyle(.roundedBorder).frame(width: 180)
                        .onSubmit { send() }
                    Button("好", action: send).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(Space.s3).themedPopover()
            }
    }
    private func send() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        submit(t); text = ""; open = false
    }
}
