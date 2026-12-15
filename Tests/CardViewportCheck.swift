// swiftc App/CardViewport.swift Tests/CardViewportCheck.swift -o build/viewport-check && build/viewport-check
import Foundation

@main
struct CardViewportCheck {
    static func main() {
        for bottom in stride(from: CGFloat(-40), through: 650, by: 0.25) {
            let viewport = CardViewport(visible: CGRect(x: 0, y: bottom - 120, width: 300, height: 120))
            for count in 0...8 {
                for slot in -1...count {
                    let rows = count + (slot < 0 ? 0 : 1)
                    let expected = (0..<rows).filter { $0 != slot && CGFloat($0) * 68 + 30 > bottom + 0.5 }.count
                    let frames = (0..<rows).filter { $0 != slot }.map {
                        CGRect(x: 0, y: CGFloat($0) * 68, width: 300, height: 60)
                    }
                    precondition(viewport.hiddenCards(frames: frames) == expected)
                }
            }
        }
        let mixed = [CGRect(x: 0, y: 0, width: 300, height: 40),
                     CGRect(x: 0, y: 48, width: 300, height: 60),
                     CGRect(x: 0, y: 184, width: 300, height: 40)]
        precondition(CardViewport().hiddenCards(frames: mixed) == 0)
        precondition(list(0, 78).hiddenCards(frames: mixed) == 1)
        precondition(list(0, 77).hiddenCards(frames: mixed) == 2)
        precondition(list(100, 104).hiddenCards(frames: mixed) == 0)
        precondition(list(0, 213).needsLocator(mixed[2]))
        precondition(!list(0, 214).needsLocator(mixed[2]))
        let frame = CGRect(x: 0, y: 272, width: 300, height: 60)
        func list(_ y: CGFloat, _ height: CGFloat) -> CardViewport {
            CardViewport(visible:CGRect(x:0,y:y,width:300,height:height),contentHeight:402)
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
