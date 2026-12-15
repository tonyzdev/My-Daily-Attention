// swiftc App/ProjectCardLayout.swift Tests/ProjectCardLayoutCheck.swift -o build/card-layout-check && build/card-layout-check
import SwiftUI

@main
struct ProjectCardLayoutCheck {
    @MainActor static func main() {
        for width in [CGFloat(208), 328, 540] {
            for hasProgress in [false, true] {
                let card = ProjectCardLayout(header: {
                    Text(String(repeating: "项目名", count: 40)).lineLimit(1)
                }, progress: hasProgress ? Text(String(repeating: "下一步", count: 40)) : nil) {
                    Color.clear
                }
                let renderer = ImageRenderer(content: card)
                renderer.proposedSize = ProposedViewSize(width: width, height: nil)
                guard let image = renderer.cgImage else { fatalError("Card render failed") }
                let size = CGSize(width: image.width, height: image.height)
                precondition(size.height == 60, "Unexpected height: \(size)")
                precondition(size.width <= width, "Overflow: \(size)")
            }
        }
        print("Project card layout passed at three widths with and without progress")
    }
}
