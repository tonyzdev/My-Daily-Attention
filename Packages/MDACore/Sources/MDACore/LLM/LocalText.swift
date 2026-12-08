import CoreGraphics
import Foundation
import ImageIO

/// Text the Mac produces itself, for a backend that takes neither images nor web pages (DeepSeek):
/// Vision OCR of a screenshot, and the title + readable text of a link fetched here.
public enum LocalText {
    /// OCR of an image file, flattened to plain text (≤ `budget` characters). nil: unreadable or no text.
    public static func ocr(_ url: URL, budget: Int = 1500) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let t = OCRLayout.flatten(OCR.text(img), budget: budget)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return t?.isEmpty == false ? t : nil
    }

    public struct Page: Sendable, Equatable { public var title: String?; public var text: String }
    public typealias Fetch = @Sendable (URL) async -> Page?

    /// GET the page (http/https/file), ≤ 2 MB, 15 s; title + readable text, trimmed to `budget`.
    public static func page(_ url: URL, budget: Int = 3000) async -> Page? {
        guard ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("Mozilla/5.0 (Macintosh) MyDailyAttention", forHTTPHeaderField: "User-Agent")
        let c = URLSessionConfiguration.ephemeral; c.timeoutIntervalForResource = 20
        guard let (data, resp) = try? await URLSession(configuration: c).data(for: req) else { return nil }
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) { return nil }
        let type = (resp.mimeType ?? "").lowercased()
        guard data.count <= 2_000_000, type.isEmpty || type.hasPrefix("text/") || type.contains("html") || type.contains("xml") else { return nil }
        return parse(String(decoding: data, as: UTF8.self), budget: budget)
    }

    /// HTML (or plain text) → title + text: drops script/style/nav/head, tags, entities; collapses whitespace.
    public static func parse(_ html: String, budget: Int = 3000) -> Page? {
        func firstMatch(_ p: String) -> String? {
            guard let r = html.range(of: p, options: [.regularExpression, .caseInsensitive]) else { return nil }
            return String(html[r])
        }
        var title = firstMatch(#"<title[^>]*>[\s\S]*?</title>"#).map { strip($0) }
        if title?.isEmpty == true { title = nil }
        var body = html
        for tag in ["head", "script", "style", "noscript", "nav", "footer", "svg"] {
            body = body.replacingOccurrences(of: "<\(tag)\\b[\\s\\S]*?</\(tag)>", with: " ", options: [.regularExpression, .caseInsensitive])
        }
        body = body.replacingOccurrences(of: #"<(br|/p|/div|/li|/h[1-6])[^>]*>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
        var text = strip(body)
        if text.count > budget { text = String(text.prefix(budget)) + "…" }
        guard title != nil || !text.isEmpty else { return nil }
        return Page(title: title, text: text)
    }

    static func strip(_ s: String) -> String {
        var t = s.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        for (e, c) in [("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&#x27;", "'")] {
            t = t.replacingOccurrences(of: e, with: c)
        }
        let lines = t.components(separatedBy: .newlines)
            .map { $0.replacingOccurrences(of: #"[ \t\u{00A0}]+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: "\n")
    }
}
