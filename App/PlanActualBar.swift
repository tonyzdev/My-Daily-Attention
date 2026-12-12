import AppKit
import MDACore
import SwiftUI

/// Plan vs actual on the list's shared scale. Actual is one continuous bar made of the line's stretches in
/// time order: the longer a stretch ran unbroken, the more solid its colour (fragments are faint). Each
/// stretch holds its colour over its middle 40% and blends into the next. Plan is an outline box 2pt outside
/// the bar, so its corner is concentric with the bar's (4 + 2 = 6).
struct PlanActualBar: View {
    let planned: Double, actual: Double, runs: [Double], scale: Double, color: Color
    /// A stretch this long (or longer) is drawn fully opaque.
    static let solidRunMinutes: Double = 30
    static func opacity(_ seconds: Double) -> Double { 0.18 + 0.82 * min(1, seconds / 60 / solidRunMinutes) }
    static let height: CGFloat = 8

    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let unit = scale > 0 ? w / scale : 0
            ZStack(alignment: .leading) {
                if actual > 0 {
                    // A sliver stays visible as a short bar, not a dot.
                    let aw = min(w, max(4, actual * unit))
                    RoundedRectangle(cornerRadius: min(Space.bar, aw / 2))
                        .fill(LinearGradient(stops: stops, startPoint: .leading, endPoint: .trailing))
                        .frame(width: aw, height: Self.height)
                }
                if planned > 0 {
                    RoundedRectangle(cornerRadius: Space.bar + 2)
                        .strokeBorder(Color.white.opacity(0.45), lineWidth: 1)
                        .frame(width: max(Space.s3, min(w, planned * unit)), height: Self.height + 4)
                }
            }
            .frame(height: g.size.height)
        }
        .frame(height: Self.height + 4)
    }

    private var stops: [Gradient.Stop] {
        let total = runs.reduce(0, +)
        guard total > 0, runs.count > 1 else {
            let c = color.opacity(Self.opacity(runs.first ?? actual))
            return [.init(color: c, location: 0), .init(color: c, location: 1)]
        }
        var x = 0.0, out: [Gradient.Stop] = []
        for r in runs {
            let c = color.opacity(Self.opacity(r))
            out.append(.init(color: c, location: (x + r * 0.3) / total))
            out.append(.init(color: c, location: (x + r * 0.7) / total))
            x += r
        }
        return out
    }
}
