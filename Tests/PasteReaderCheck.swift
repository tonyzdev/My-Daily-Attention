import AppKit
import MDACore
import UniformTypeIdentifiers

@main
enum PasteReaderCheck {
    static func main() async {
        func load(_ providers: [NSItemProvider]) async -> [InboxItem] {
            await withCheckedContinuation { continuation in
                PasteReader.items(from: providers) { continuation.resume(returning: $0) }
            }
        }
        let empty = await load([])
        precondition(empty.isEmpty)
        var providers = (0..<32).map { i in
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: UTType.image.identifier, visibility: .all) { finish in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(32 - i)) {
                    finish(Data([UInt8(i)]), nil)
                }
                return nil
            }
            return provider
        }
        providers.insert(NSItemProvider(), at: 5)
        let items = await load(providers)
        precondition(items.count == 32)
        for (i, item) in items.enumerated() {
            guard case .imageData(let data) = item else { fatalError() }
            precondition(data == Data([UInt8(i)]))
        }
    }
}
