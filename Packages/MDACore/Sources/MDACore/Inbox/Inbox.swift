import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pasted / dropped / typed material, before it becomes a raw `entries` row. AppKit-free so it is testable;
/// the App maps NSPasteboard contents onto these cases.
public enum InboxItem: Sendable, Equatable {
    case text(String)
    case imageData(Data)          // any ImageIO-readable format (PNG, TIFF, JPEG, HEIC)
    case imageFile(URL)
}

public enum Inbox {
    /// Classify text: a lone http(s) URL is a link; text containing a URL keeps the text and records the URL.
    public static func entry(forText raw: String, source: String, now: Date = Date(), id: String = IDs.new()) -> Entry? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let urls = detectURLs(t)
        if let u = urls.first, t == u || t == "<\(u)>" {
            return Entry(id: id, createdAt: now, kind: .link, url: u, source: source)
        }
        return Entry(id: id, createdAt: now, kind: .text, text: t, url: urls.first, source: source)
    }

    public static func detectURLs(_ s: String) -> [String] {
        guard let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        return det.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { m in
            guard let u = m.url, let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
            return u.absoluteString
        }
    }

    /// Store the original image (PNG) under `dir` and return the entry. The original stays local; only a
    /// downscaled copy is ever uploaded (see `ImageDownscale`).
    public static func entry(forImage data: Data, dir: URL, source: String, now: Date = Date(), id: String = IDs.new()) throws -> Entry {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(id).png")
        try ImageDownscale.writePNG(from: data, to: url)
        return Entry(id: id, createdAt: now, kind: .image, imagePath: url.path, source: source)
    }

    public static func entries(for items: [InboxItem], imageDir: URL, source: String, now: Date = Date()) throws -> [Entry] {
        try items.enumerated().compactMap { i, item in
            let t = now.addingTimeInterval(Double(i) * 0.001)
            switch item {
            case .text(let s): return entry(forText: s, source: source, now: t)
            case .imageData(let d): return try entry(forImage: d, dir: imageDir, source: source, now: t)
            case .imageFile(let u): return try entry(forImage: Data(contentsOf: u), dir: imageDir, source: source, now: t)
            }
        }
    }
}

public enum ImageDownscale {
    public static let uploadLongEdge = 1280

    public enum Failure: Error { case unreadable, writeFailed }

    public static func writePNG(from data: Data, to url: URL) throws {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw Failure.unreadable }
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw Failure.writeFailed }
        CGImageDestinationAddImage(dst, img, nil)
        guard CGImageDestinationFinalize(dst) else { throw Failure.writeFailed }
    }

    /// JPEG copy with long edge ≤ `maxEdge` (never upscaled). Returns the written URL.
    @discardableResult
    public static func uploadCopy(of source: URL, to dest: URL, maxEdge: Int = uploadLongEdge) throws -> URL {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, nil) else { throw Failure.unreadable }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { throw Failure.unreadable }
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let dst = CGImageDestinationCreateWithURL(dest as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { throw Failure.writeFailed }
        CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { throw Failure.writeFailed }
        return dest
    }

    public static func pixelSize(_ url: URL) -> (Int, Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }
}
