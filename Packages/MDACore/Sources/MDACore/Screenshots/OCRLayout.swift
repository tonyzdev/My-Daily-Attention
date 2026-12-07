import Foundation

/// Turns OCR boxes of one window into regions in reading order, instead of one top-to-bottom list where
/// a sidebar and the main pane interleave line by line.
///
/// Stored form (screenshots.ocr_text):
///   【正文】
///   line …
///   【顶栏】
///   line …
///   【侧栏】
///   line …
/// Text without 【…】 markers is the old flat form and is read as one untitled region.
public enum OCRLayout {
    /// One recognised line; rect normalised to the image, origin top-left.
    public struct Box: Sendable, Equatable {
        public var text: String
        public var x: Double, y: Double, w: Double, h: Double
        public init(_ text: String, x: Double, y: Double, w: Double, h: Double) { self.text = text; self.x = x; self.y = y; self.w = w; self.h = h }
        var midY: Double { y + h / 2 }
    }
    public struct Region: Sendable, Equatable { public var title: String; public var lines: [String] }

    static let main = "正文", top = "顶栏", side = "侧栏"
    static let titles: Set<String> = [main, top, side]
    /// Boxes at least this wide (fraction of the window) don't define columns: title bars, banners.
    static let wideBox = 0.55
    static let bins = 200
    /// An empty strip this wide (2 % of the window) separates columns.
    static let minGap = 4
    /// A "column" with fewer lines is scattered labels, not a pane: it joins the main pane.
    static let minColumnBoxes = 3

    public static func regions(_ input: [Box]) -> [Region] {
        let boxes = input.filter { $0.text.trimmingCharacters(in: .whitespaces).count >= 2 && $0.w > 0 && $0.h > 0 }
        guard !boxes.isEmpty else { return [] }

        // Columns: runs of x where narrow boxes are; a single box straddling a gap doesn't join two columns.
        let narrow = boxes.filter { $0.w < wideBox }
        var cover = [Int](repeating: 0, count: bins)
        for b in narrow {
            let a = max(0, Int(b.x * Double(bins))), e = min(bins - 1, Int((b.x + b.w) * Double(bins)))
            if a <= e { for i in a...e { cover[i] += 1 } }
        }
        let floor = narrow.count >= 20 ? 1 : 0
        var cols: [(Double, Double)] = []
        var start: Int?, gap = 0
        for i in 0..<bins {
            if cover[i] > floor {
                if start == nil { start = i }
                gap = 0   // a narrow dip doesn't split a column
            } else if let s = start {
                gap += 1
                if gap >= minGap { cols.append((Double(s) / Double(bins), Double(i - gap + 1) / Double(bins))); start = nil; gap = 0 }
            }
        }
        if let s = start { cols.append((Double(s) / Double(bins), 1)) }
        if cols.isEmpty { cols = [(0, 1)] }

        func overlap(_ b: Box, _ c: (Double, Double)) -> Double { max(0, min(b.x + b.w, c.1) - max(b.x, c.0)) }
        var topBoxes: [Box] = []
        var colBoxes = [[Box]](repeating: [], count: cols.count)
        for b in boxes {
            if b.w >= wideBox, b.y < 0.12 { topBoxes.append(b); continue }
            let best = cols.indices.max { overlap(b, cols[$0]) < overlap(b, cols[$1]) }!
            colBoxes[best].append(b)
        }
        // The main pane is the column holding the most text.
        let chars = colBoxes.map { $0.reduce(0) { $0 + $1.text.count } }
        let mainIdx = chars.indices.max { chars[$0] < chars[$1] }!
        for i in cols.indices where i != mainIdx && colBoxes[i].count < minColumnBoxes {
            colBoxes[mainIdx] += colBoxes[i]; colBoxes[i] = []
        }

        var out: [Region] = []
        if !colBoxes[mainIdx].isEmpty { out.append(Region(title: main, lines: readingOrder(colBoxes[mainIdx]))) }
        if !topBoxes.isEmpty { out.append(Region(title: top, lines: readingOrder(topBoxes))) }
        for i in cols.indices where i != mainIdx && !colBoxes[i].isEmpty {
            out.append(Region(title: side, lines: readingOrder(colBoxes[i])))
        }
        return out
    }

    /// Top to bottom; boxes on the same visual line joined left to right.
    static func readingOrder(_ boxes: [Box]) -> [String] {
        var rows: [[Box]] = []
        for b in boxes.sorted(by: { $0.midY < $1.midY }) {
            if let last = rows.last?.last, abs(last.midY - b.midY) < min(last.h, b.h) * 0.5 { rows[rows.count - 1].append(b) }
            else { rows.append([b]) }
        }
        return rows.map { $0.sorted { $0.x < $1.x }.map { $0.text.trimmingCharacters(in: .whitespaces) }.joined(separator: " ") }
    }

    public static func encode(_ regions: [Region]) -> String {
        regions.map { "【\($0.title)】\n" + $0.lines.joined(separator: "\n") }.joined(separator: "\n")
    }

    public static func decode(_ text: String) -> [Region] {
        var out: [Region] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            // Only our own titles are markers: screen text like "【淘宝】" stays text.
            if line.hasPrefix("【"), line.hasSuffix("】"), titles.contains(String(line.dropFirst().dropLast())) {
                out.append(Region(title: String(line.dropFirst().dropLast()), lines: []))
            } else if line.count >= 2 {
                if out.isEmpty { out.append(Region(title: "", lines: [])) }
                out[out.count - 1].lines.append(line)
            }
        }
        return out.filter { !$0.lines.isEmpty }
    }

    /// One line for prompts: "正文：a / b ｜ 侧栏：c". The main pane gets most of the budget.
    public static func flatten(_ text: String, budget: Int) -> String? {
        let regions = decode(text)
        guard !regions.isEmpty else { return nil }
        func cut(_ s: String, _ n: Int) -> String { s.count > n ? String(s.prefix(n)) + "…" : s }
        if regions.count == 1 {
            let body = regions[0].lines.joined(separator: " / ")
            return cut(regions[0].title.isEmpty ? body : "\(regions[0].title)：\(body)", budget)
        }
        let others = regions.count - 1
        let mainShare = max(budget * 2 / 3, budget - others * 40)
        let rest = max(20, (budget - mainShare) / others)
        return regions.enumerated().map { i, r in
            let t = r.title.isEmpty ? "" : r.title + "："
            return t + cut(r.lines.joined(separator: " / "), i == 0 ? mainShare : rest)
        }.joined(separator: " ｜ ")
    }
}
