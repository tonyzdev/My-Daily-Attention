// swiftc App/CardViewport.swift Tests/CardViewportCheck.swift -o build/viewport-check && build/viewport-check
import Foundation

@main
struct CardViewportCheck {
    static func main() {
        for bottom in stride(from: CGFloat(-40), through: 650, by: 0.25) {
            let viewport = CardViewport(bottom: bottom, height: 60, gap: 8)
            for count in 0...8 {
                for slot in -1...count {
                    let rows = count + (slot < 0 ? 0 : 1)
                    let expected = (0..<rows).filter { $0 != slot && CGFloat($0) * 68 + 30 > bottom + 0.5 }.count
                    precondition(viewport.hiddenCards(count: count, undoIndex: slot < 0 ? nil : slot) == expected)
                }
            }
        }
        precondition(CardViewport(height: 60, gap: 8).hiddenCards(count: 6, undoIndex: 2) == 0)
        let frame = CGRect(x: 0, y: 272, width: 300, height: 60)
        func list(_ y: CGFloat, _ height: CGFloat) -> CardViewport {
            CardViewport(bottom:y+height,height:60,gap:8,visible:CGRect(x:0,y:y,width:300,height:height),contentHeight:402)
        }
        precondition(!list(0,600).needsLocator(frame))
        precondition(!list(0,317).needsLocator(frame))
        precondition(list(0,316).needsLocator(frame))
        precondition(list(300,100).needsLocator(frame))
        precondition(!list(230,150).needsLocator(frame))
        precondition(!list(0,0).needsLocator(frame) && !list(0,180).needsLocator(nil))
        print("Card midpoint, overscroll and undo checks passed")
    }
}
