import CoreGraphics
import Foundation

/// The overflow cue changes only when a row's midpoint enters the viewport.
/// Keep the boundary independent of the current card count and undo slot.
struct CardViewport: Equatable {
    private let firstBelow: CGFloat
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

    init(bottom: CGFloat = .infinity, height: CGFloat, gap: CGFloat, visible: CGRect? = nil, contentHeight: CGFloat? = nil) {
        self.visible = visible
        self.fits = (contentHeight ?? .infinity) <= (visible?.height ?? 0) + 0.5
        firstBelow = floor((bottom + 0.5 - height / 2) / (height + gap)) + 1
    }

    func hiddenCards(count: Int, undoIndex: Int?) -> Int {
        let rows = count + (undoIndex == nil ? 0 : 1)
        let start = Int(min(CGFloat(rows), max(0, firstBelow)))
        return rows - start - (undoIndex.map { $0 >= start } == true ? 1 : 0)
    }
}
