import Foundation

/// The overflow cue changes only when a row's midpoint enters the viewport.
/// Keep the boundary independent of the current card count and undo slot.
struct CardViewport: Equatable {
    private let firstBelow: CGFloat

    init(bottom: CGFloat = .infinity, height: CGFloat, gap: CGFloat) {
        firstBelow = floor((bottom + 0.5 - height / 2) / (height + gap)) + 1
    }

    func hiddenCards(count: Int, undoIndex: Int?) -> Int {
        let rows = count + (undoIndex == nil ? 0 : 1)
        let start = Int(min(CGFloat(rows), max(0, firstBelow)))
        return rows - start - (undoIndex.map { $0 >= start } == true ? 1 : 0)
    }
}
