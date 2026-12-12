import SwiftUI

/// Shared motion vocabulary for the widget: one spring for things moving into place, one stagger step, and the
/// two entrance modifiers. Everything here collapses to a plain fade (or nothing) under Reduce Motion.
enum Motion {
    /// Things settling into place (cards, lists, numbers).
    static let settle = Animation.spring(response: 0.38, dampingFraction: 0.86)
    /// Small UI responses (a fold opening).
    static let snappy = Animation.spring(response: 0.28, dampingFraction: 0.9)
    /// Gap between consecutive items entering. Shorter than the usual 60ms: the widget is small and glanced at.
    static let stagger: Double = 0.04
    /// Items past this index enter together, so a long list never makes you wait.
    static let maxStaggered = 5
    static func delay(_ index: Int) -> Double { Double(min(index, maxStaggered)) * stagger }
}

/// Enters from `from` (−1 above, +1 below, 0 straight up a little) with a fade, `index` steps after the first —
/// the same direction the timeline slides, so the two columns read as one move.
struct StaggerIn: ViewModifier {
    let index: Int
    var from: Int = 0
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        let dy: CGFloat = reduceMotion ? 0 : (from == 0 ? 6 : CGFloat(from) * 16)
        content
            .offset(y: shown ? 0 : dy)
            .opacity(shown ? 1 : 0)
            .onAppear {
                withAnimation(reduceMotion ? .easeOut(duration: 0.15) : Motion.settle.delay(Motion.delay(index))) { shown = true }
            }
    }
}

/// A bar that draws in from its leading edge when it appears.
struct DrawIn: ViewModifier {
    var delay: Double = 0
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .scaleEffect(x: shown || reduceMotion ? 1 : 0.001, anchor: .leading)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.spring(response: 0.55, dampingFraction: 0.9).delay(delay + 0.06)) { shown = true }
            }
    }
}

extension AnyTransition {
    /// A list rising out of the row it opens from.
    static var rise: AnyTransition {
        .asymmetric(insertion: .offset(y: 8).combined(with: .opacity), removal: .opacity)
    }
}

/// A scroll view whose content runs past an edge fades out over 20pt there instead of being cut mid-line, so a
/// short window reads as "more here" rather than broken. No fade when everything fits.
struct FadesOverflow: ViewModifier {
    @State private var hiddenAbove = false
    @State private var hiddenBelow = false
    static let fade: CGFloat = 20
    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: [Bool].self) { g in
                [g.contentOffset.y > 1, g.contentSize.height - g.contentOffset.y - g.containerSize.height > 1]
            } action: { _, v in hiddenAbove = v[0]; hiddenBelow = v[1] }
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.black.opacity(hiddenAbove ? 0 : 1), .black], startPoint: .top, endPoint: .bottom).frame(height: Self.fade)
                    Color.black
                    LinearGradient(colors: [.black, .black.opacity(hiddenBelow ? 0 : 1)], startPoint: .top, endPoint: .bottom).frame(height: Self.fade)
                }
            }
    }
}
