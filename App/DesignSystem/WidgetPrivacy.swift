import SwiftUI

// Scope masking to the widget, including its popovers. Other windows can reuse
// the same rows without inheriting the widget's presentation preference.
extension EnvironmentValues {
    @Entry var blurWidgetContent = false
}

extension View {
    func widgetContent(when sensitive: Bool = true) -> some View {
        modifier(WidgetContentMask(sensitive: sensitive))
    }

    func widgetHelp(_ text: String) -> some View {
        modifier(WidgetHelp(text: text))
    }
}

private struct WidgetContentMask: ViewModifier {
    @Environment(\.blurWidgetContent) private var enabled
    let sensitive: Bool

    func body(content: Content) -> some View {
        if enabled && sensitive {
            content.textSelection(.disabled).blur(radius: 5)
        } else {
            content
        }
    }
}

private struct WidgetHelp: ViewModifier {
    @Environment(\.blurWidgetContent) private var enabled
    let text: String

    func body(content: Content) -> some View {
        content.help(enabled ? "" : text)
    }
}
