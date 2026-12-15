import CoreGraphics
import Foundation

/// The overflow cue changes only when a row's midpoint enters the viewport.
/// Keep the boundary independent of the current card count and undo slot.
struct CardViewport: Equatable {
    private let visible: CGRect?
    private let fits: Bool

    /// Missing geometry is not evidence that a card is off screen.
    func visibleFraction(of frame: CGRect?) -> CGFloat? {
        guard let visible, visible.height > 0, let frame, frame.height > 0 else { return nil }
        if fits { return 1 }
        let overlap = min(frame.maxY, visible.maxY) - max(frame.minY, visible.minY)
        return min(1, max(0, overlap / frame.height))
    }

    func needsLocator(_ frame: CGRect?) -> Bool {
        guard let fraction = visibleFraction(of: frame) else { return false }
        return fraction < 0.75
    }

    init(visible: CGRect? = nil, contentHeight: CGFloat? = nil) {
        self.visible = visible
        self.fits = (contentHeight ?? .infinity) <= (visible?.height ?? 0) + 0.5
    }

    /// Frames exclude undo and claim rows but include their effect on subsequent positions.
    func hiddenCards(frames: [CGRect]) -> Int {
        guard !fits, let visible else { return 0 }
        return frames.count { $0.midY > visible.maxY + 0.5 }
    }
}
