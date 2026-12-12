import Synchronization
import AppKit
import MDACore
import UniformTypeIdentifiers

/// Maps NSPasteboard / drag-and-drop contents onto `InboxItem`s.
/// Priority per pasteboard item: image file > image data > URL/text.
enum PasteReader {
    static let dropTypes: [UTType] = [.fileURL, .image, .url, .plainText]

    static func items(from pb: NSPasteboard) -> [InboxItem] {
        var out: [InboxItem] = []
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            for u in urls {
                if let t = UTType(filenameExtension: u.pathExtension), t.conforms(to: .image) { out.append(.imageFile(u)) }
                else { out.append(.text("文件：\(u.path)")) }
            }
            return out
        }
        if let data = pb.data(forType: .png) ?? pb.data(forType: .tiff) ?? pb.data(forType: NSPasteboard.PasteboardType("public.jpeg")) {
            return [.imageData(data)]
        }
        if let s = pb.string(forType: .string), !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [.text(s)] }
        if let u = pb.string(forType: .URL) { return [.text(u)] }
        return []
    }

    /// Drop: collect asynchronously from item providers, then hand back once.
    static func items(from providers: [NSItemProvider], done: @escaping @Sendable ([InboxItem]) -> Void) {
        let group = DispatchGroup()
        let results = Mutex<[(Int, InboxItem)]>([])
        @Sendable func add(_ i: Int, _ item: InboxItem) {
            results.withLock { $0.append((i, item)) }
        }
        for (i, p) in providers.enumerated() {
            group.enter()
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = p.loadObject(ofClass: URL.self) { u, _ in
                    if let u { add(i, (UTType(filenameExtension: u.pathExtension)?.conforms(to: .image) ?? false) ? .imageFile(u) : .text("文件：\(u.path)")) }
                    group.leave()
                }
            } else if p.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                p.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { d, _ in if let d { add(i, .imageData(d)) }; group.leave() }
            } else if p.canLoadObject(ofClass: URL.self) {
                _ = p.loadObject(ofClass: URL.self) { u, _ in if let u { add(i, .text(u.absoluteString)) }; group.leave() }
            } else {
                _ = p.loadObject(ofClass: String.self) { s, _ in if let s { add(i, .text(s)) }; group.leave() }
            }
        }
        group.notify(queue: .main) { done(results.withLock { $0 }.sorted { $0.0 < $1.0 }.map(\.1)) }
    }
}
