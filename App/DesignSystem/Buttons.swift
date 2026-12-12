import SwiftUI

/// State belongs to each rendered control, even when an ancestor supplies the style.
private struct PointerFeedback: ViewModifier {
    @Binding var hovered: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .onHover { hovered = $0 }
            .pointerStyle(enabled ? .link : nil)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
    }
}

struct HoverHighlight: ViewModifier {
    @State private var hovered = false
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        content
            .background(Capsule().fill(hovered && enabled ? Theme.ink.opacity(0.06) : .clear))
            .modifier(PointerFeedback(hovered: $hovered))
    }
}

struct MiniButton: ButtonStyle {
    let color: Color
    func makeBody(configuration: Configuration) -> some View {
        ActionLabel(configuration: configuration, color: color, shape: .pill)
    }
}

struct DashboardButtonStyle: ButtonStyle {
    var color: Color = Theme.dim
    var inset: CGFloat = 6
    func makeBody(configuration: Configuration) -> some View {
        ActionLabel(configuration: configuration, color: color, shape: .text(inset: inset))
    }
}

private struct ActionLabel: View {
    enum Shape { case pill, text(inset: CGFloat) }
    let configuration: ButtonStyleConfiguration
    let color: Color
    let shape: Shape
    @State private var hovered = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let pressed = enabled && configuration.isPressed
        let active = enabled && (hovered || pressed)
        let label = configuration.label.foregroundStyle(active ? Theme.ink : color)
        switch shape {
        case .pill:
            label.font(Theme.font(.caption))
                .padding(.horizontal, Space.s2).frame(height: Space.s4)
                .background(Capsule().fill(active ? Theme.ink.opacity(pressed ? 0.2 : 0.14) : Theme.chip))
                .overlay(Capsule().strokeBorder(Theme.ink.opacity(active ? 0.18 : 0), lineWidth: 1))
                .contentShape(Capsule())
                .modifier(PointerFeedback(hovered: $hovered))
        case .text(let inset):
            label.padding(inset)
                .background(Theme.ink.opacity(active ? (pressed ? 0.18 : 0.10) : 0),
                            in: .rect(cornerRadius: Space.card))
                .contentShape(Rectangle())
                .modifier(PointerFeedback(hovered: $hovered))
                .opacity(enabled ? 1 : 0.45)
                // Extend the hit area into the existing gutters without moving the label.
                .padding(-inset)
        }
    }
}
