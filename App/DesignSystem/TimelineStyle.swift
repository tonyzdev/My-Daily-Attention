import SwiftUI
import MDACore

/// Snapshot on the main actor so Canvas can render a consistent frame off actor.
struct TimelineStyle: Sendable {
    let ink, dim, faint, glass, accent, now, marker: Color
    private let slots: [ColorToken: Color]
    private let planOpacity: Double

    @MainActor init() {
        ink = Theme.ink
        dim = Theme.dim
        faint = Theme.faint
        glass = Theme.glass
        accent = Theme.accent
        now = Theme.now
        marker = Theme.warning
        planOpacity = Theme.scheme == .light ? 0.15 : 0.22
        slots = Dictionary(uniqueKeysWithValues: ColorToken.workSlots.map { ($0, ThemeStore.shared.color($0)) })
    }

    var awayStripe: Color { ink.opacity(0.23) }

    func activity(_ kind: ActivityKind) -> Color {
        switch kind {
        case .project: .mint
        case .communication: .blue
        case .upkeep: .orange
        case .leisure: sphere(Leisure.colorToken)
        case .unknown: dim
        case .away: awayStripe
        }
    }
    func planFill(_ color: Color) -> Color { color.opacity(planOpacity) }
    func sphere(_ raw: String?) -> Color {
        ColorToken.workSlot(raw).flatMap { slots[$0] } ?? faint
    }
}
