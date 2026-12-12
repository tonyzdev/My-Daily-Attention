import AppKit
import SwiftUI

/// Grid: 4pt base unit (spacing only 4/8/12/16/24; 1–2 only for strokes), concentric corners
/// (inner radius = outer radius − inset). See design/grid-review.
enum Space {
    static let s1: CGFloat = 4, s2: CGFloat = 8, s3: CGFloat = 12, s4: CGFloat = 16, s6: CGFloat = 24
    /// Widget window corner; everything touching the window edge sits `margin` in, so its radius is window − margin.
    static let window: CGFloat = 20
    static let margin: CGFloat = 12
    /// Cards, tiles, fields, elements at the window edge (= window − margin).
    static let card: CGFloat = 8
    /// Colour bars / progress bars.
    static let bar: CGFloat = 4
}

@MainActor
enum Theme {
    static var ink: Color { ThemeStore.shared.color(.ink) }
    static var dim: Color { ThemeStore.shared.color(.dim) }
    static var faint: Color { ThemeStore.shared.color(.faint) }
    static var now: Color { ThemeStore.shared.color(.now) }
    static var glass: Color { ThemeStore.shared.color(.bg) }
    static var scheme: ColorScheme { ThemeStore.shared.palette.light ? .light : .dark }
    static var line: Color { ink.opacity(scheme == .light ? 0.14 : 0.09) }
    static var accent: Color { ThemeStore.shared.color(.accent) }
    static var success: Color { ThemeStore.shared.color(.success) }
    static var warning: Color { ThemeStore.shared.color(.warning) }
    static var error: Color { ThemeStore.shared.color(.error) }
    static var selection: Color { accent.opacity(scheme == .light ? 0.10 : 0.16) }
    static var inset: Color { scheme == .light ? .white.opacity(0.75) : .black.opacity(0.22) }

    static func sphere(_ token: String?) -> Color {
        guard let token = ColorToken.workSlot(token) else { return Theme.faint }
        return ThemeStore.shared.color(token)
    }

    static var card: Color { ink.opacity(0.04) }
    static var chip: Color { ink.opacity(0.07) }
    static var planOutline: Color { ink.opacity(0.45) }


    /// Text scale. Symbols may have their own optical sizes.
    enum Size: CGFloat {
        case caption = 11     // captions, meta lines, chips, ticks
        case body = 13        // body text, steps, list rows, inputs, line names
        case display = 20     // stat numbers, titles
        case headline = 21   // dashboard status
        /// Line names / headings: body size; use a heavier weight for emphasis.
        static let title = Size.body
    }
    nonisolated static func font(_ size: Size, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size.rawValue, weight: weight)
    }
    /// Times and numbers: SF Pro with tabular digits (columns align, counters don't jitter), not a code font.
    nonisolated static func num(_ size: Size, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size.rawValue, weight: weight).monospacedDigit()
    }
    /// Big stat values.
    static func stat(_ weight: Font.Weight = .semibold) -> Font {
        .system(size: Size.display.rawValue, weight: weight, design: .rounded).monospacedDigit()
    }
}

extension View {
    func cardSurface() -> some View {
        background(Theme.card, in: RoundedRectangle(cornerRadius: Space.card, style: .continuous))
    }

    func themedPopover() -> some View {
        themedPanel().presentationBackground(Theme.glass).preferredColorScheme(Theme.scheme)
    }

    func themedPanel() -> some View {
        background(Theme.glass)
            .foregroundStyle(Theme.ink)
            .tint(Theme.accent)
            .environment(\.colorScheme, Theme.scheme)
    }
}
