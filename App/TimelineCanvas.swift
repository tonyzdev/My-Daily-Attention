import MDACore
import SwiftUI

/// Vertical timeline over one waking period, Beijing time (scrolls inside DayTimeline): plan lane, actual lane, blue band (M6), white line,
/// red "now" arrow. Geometry follows merged.html (176 px wide column).
struct TimelineCanvas: View {
    @Environment(\.blurWidgetContent) private var masked
    let snap: TodaySnapshot
    let overview: ActivityOverview
    let cards: [SphereCard]
    let selected: String?
    @Environment(\.displayScale) private var displayScale
    var showBand = true
    var showWhiteLine = true
    /// Only today has a "now" arrow; past days draw the white line to the end of the day.
    var isToday = true

    nonisolated static let startHour = 0.0, bandStart = 6.0, bandEnd = 24.0
    nonisolated static let hourHeight: CGFloat = 40
    /// Space above the first tick and below the last so they and their labels aren't clipped by the edges.
    nonisolated static let inset: CGFloat = 12
    /// Axis length in hours: the period as long as it was (a closed one), at least 24 h while it goes on, and
    /// always past the last block; even, 12–36.
    static func hours(_ snap: TodaySnapshot) -> Double {
        let o = origin(snap)
        var end = snap.dayEnd ?? o.addingTimeInterval(24 * 3600)
        for b in snap.plan + snap.actual where b.end > end { end = b.end }
        for m in snap.markers where m.at > end { end = m.at }
        if snap.dayEnd == nil, snap.now > end { end = snap.now }
        let h = (end.timeIntervalSince(o) / 3600).rounded(.up)
        return min(max((h / 2).rounded(.up) * 2, 12), 36)
    }
    static func height(_ snap: TodaySnapshot) -> CGFloat { CGFloat(hours(snap) - startHour) * hourHeight + 2 * inset }
    nonisolated static func y(hour: Double) -> CGFloat { inset + CGFloat(hour - startHour) * hourHeight }
    /// Top of the axis: the day's start rounded down to the hour (midnight for a calendar day; the wake hour for a
    /// waking period, so a period that crosses midnight stays on one axis).
    static func origin(_ snap: TodaySnapshot) -> Date {
        let t = snap.dayStart.timeIntervalSince1970
        return Date(timeIntervalSince1970: (t / 3600).rounded(.down) * 3600)
    }
    /// Hours from the axis origin to the first Beijing midnight after it, if the axis reaches it.
    static func midnightHour(_ snap: TodaySnapshot) -> Double? {
        let o = origin(snap)
        var c = Calendar(identifier: .gregorian); c.timeZone = DayKey.timeZone
        guard let next = c.nextDate(after: o, matching: DateComponents(hour: 0, minute: 0), matchingPolicy: .nextTime) else { return nil }
        let h = next.timeIntervalSince(o) / 3600
        return h > 0 && h < hours(snap) ? h.rounded() : nil
    }
    static func clockHour(_ snap: TodaySnapshot, _ h: Double) -> Int {
        var c = Calendar(identifier: .gregorian); c.timeZone = DayKey.timeZone
        return (c.component(.hour, from: origin(snap)) + Int(h)) % 24
    }
    /// Lanes on the 4pt grid: plan 48–92, 4 gap, actual 96–128.
    static let planX: CGFloat = 48, planW: CGFloat = 44
    static let actX: CGFloat = 96, actW: CGFloat = 32
    /// A plan block at least this tall shows its line's first two characters.
    nonisolated static let labelMinHeight: CGFloat = 20
    static let curveW: CGFloat = 44

    var body: some View {
        let names = Dictionary((snap.active + snap.dayLines).map { ($0.id, $0.name) } + snap.shelved.map { ($0.id, $0.name) },
                               uniquingKeysWith: { a, _ in a })
        let style = TimelineStyle()
        let cardColors = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, style.sphere($0.colorToken)) })
        let scale = max(1, displayScale)
        let hideLabels = masked
        Canvas { ctx, size in
            let W = size.width, H = size.height
            func y(_ hour: Double) -> CGFloat { Self.y(hour: hour) }
            let origin = Self.origin(snap)
            func yd(_ d: Date) -> CGFloat { y(d.timeIntervalSince(origin) / 3600) }
            let endHour = Self.hours(snap)

            // Blue band (historical, M6).
            if showBand, let band = snap.band, band.count > 1 {
                var p = Path()
                p.move(to: CGPoint(x: W, y: y(Self.bandStart)))
                for (i, v) in band.enumerated() {
                    p.addLine(to: CGPoint(x: W - CGFloat(v) * Self.curveW, y: y(Self.bandStart + Double(i) * (Self.bandEnd - Self.bandStart) / Double(band.count - 1))))
                }
                p.addLine(to: CGPoint(x: W, y: H)); p.closeSubpath()
                ctx.fill(p, with: .color(style.accent.opacity(0.14)))
            }

            // Ticks every 2 h. An hour label the now arrow/line would cross is left out (the arrow says the time).
            let nowYForLabels: CGFloat? = isToday ? y(min(max(snap.now.timeIntervalSince(origin) / 3600, Self.startHour), endHour)) : nil
            for h in stride(from: Self.startHour, through: endHour, by: 2) {
                let yy = y(h)
                var line = Path(); line.move(to: CGPoint(x: 0, y: yy)); line.addLine(to: CGPoint(x: W, y: yy))
                ctx.stroke(line, with: .color(style.ink.opacity(0.05)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                if let ny = nowYForLabels, ny > yy - 8, ny < yy + 32 { continue }   // arrow line or the time label above it
                if h < endHour {
                    // Crossing midnight: the 00:00 tick carries the new date.
                    let clock = Self.clockHour(snap, h)
                    let label = clock == 0 && h > 0 ? Fmt.md(origin.addingTimeInterval(h * 3600)) : String(format: "%02d:00", clock)
                    ctx.draw(Text(label).font(Theme.num(.caption, clock == 0 && h > 0 ? .semibold : .regular)).foregroundStyle(style.faint),
                             at: CGPoint(x: 8, y: yy + 1), anchor: .topLeading)
                }
            }
            // Midnight off the 2-hour grid (the axis starts at an odd hour): its own tick and date, so the date change
            // is always marked.
            if let mh = Self.midnightHour(snap), mh.truncatingRemainder(dividingBy: 2) != 0, mh < endHour {
                let yy = y(mh)
                var line = Path(); line.move(to: CGPoint(x: 0, y: yy)); line.addLine(to: CGPoint(x: W, y: yy))
                ctx.stroke(line, with: .color(style.ink.opacity(0.09)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                if !(nowYForLabels.map { $0 > yy - 8 && $0 < yy + 32 } ?? false) {
                    ctx.draw(Text(Fmt.md(origin.addingTimeInterval(mh * 3600))).font(Theme.num(.caption, .semibold)).foregroundStyle(style.faint),
                             at: CGPoint(x: 8, y: yy + 1), anchor: .topLeading)
                }
            }

            func drawBlock(_ b: TimelineBlock, x: CGFloat, w: CGFloat, radius: CGFloat) {
                // A very short run still gets 2 pt to stay visible, but it grows upward from its end, so nothing
                // is ever drawn past the moment it ended (in particular, below the now line).
                let bottom = yd(b.end)
                let top = min(yd(b.start) + 1, bottom - 2)
                let rect = CGRect(x: x, y: top, width: w, height: bottom - top)
                let shape = Path(roundedRect: rect, cornerRadius: radius)
                if b.doneEarly {
                    // Its step was done before the block started: an outline with a tick, the slot is free.
                    let c = style.sphere(b.colorToken)
                    ctx.fill(shape, with: .color(c.opacity(0.08)))
                    ctx.stroke(Path(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), cornerRadius: radius),
                               with: .color(c.opacity(0.55)), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    if rect.height >= 14 {
                        ctx.draw(Image(systemName: "checkmark").resizable(), in: CGRect(x: rect.midX - 5, y: rect.minY + 5, width: 10, height: 8))
                    }
                    return
                }
                if b.suggested {
                    // The secretary's suggestion (not agreed, not the nightly plan): lighter, dashed, marked 建议.
                    let c = b.colorToken.map { style.sphere($0) } ?? style.dim
                    ctx.fill(shape, with: .color(c.opacity(0.24)))
                    ctx.stroke(Path(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), cornerRadius: radius),
                               with: .color(style.ink.opacity(0.6)), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                    if rect.height >= 14 {
                        ctx.draw(Text("建议").font(Theme.font(.caption)).foregroundStyle(style.ink.opacity(0.8)),
                                 at: CGPoint(x: rect.maxX - 2, y: rect.maxY - 1), anchor: .bottomTrailing)
                    }
                } else if b.lane == .plan && rect.height >= Self.labelMinHeight {
                    // Match the card rail without letting a long plan dominate the actual runs.
                    let c = style.sphere(b.colorToken)
                    ctx.fill(shape, with: .color(style.planFill(c)))
                    ctx.drawLayer { layer in
                        layer.clip(to: shape)
                        layer.fill(Path(CGRect(x: x, y: top, width: 3, height: rect.height)), with: .color(c))
                    }
                } else {
                    ctx.fill(shape, with: .color(style.sphere(b.colorToken).opacity(0.84)))
                }
                if b.source == "user" { ctx.stroke(shape, with: .color(style.ink.opacity(0.7)), lineWidth: 1) }
                // Plan blocks tall enough carry the line's first two characters (11pt); short ones rely on colour.
                if !hideLabels, b.lane == .plan, rect.height >= Self.labelMinHeight, let id = b.sphereId, let name = names[id] {
                    ctx.draw(Text(String(name.prefix(2))).font(Theme.font(.caption, .semibold)).foregroundStyle(style.ink),
                             at: CGPoint(x: rect.minX + Space.s2, y: rect.minY + Space.s1), anchor: .topLeading)
                }
            }
            for b in snap.plan { drawBlock(b, x: Self.planX, w: Self.planW, radius: 4) }
            // Align both edges to the same pixel grid. A minimum height of
            // two points used to overwrite neighboring short stretches.
            for span in overview.spans {
                let top = (yd(span.start) * scale).rounded() / scale
                let bottom = (yd(span.end) * scale).rounded() / scale
                guard bottom > top else { continue }
                let rect = CGRect(x: Self.actX, y: top, width: Self.actW, height: bottom - top)
                let path = Path(rect)
                var lane = ctx
                if let selected, span.tone != .line(selected) { lane.opacity = 0.17 }
                if span.tone == .away {
                    lane.clip(to: path)
                    var stripes = Path()
                    var s = rect.minX - rect.height
                    while s < rect.maxX {
                        stripes.move(to: CGPoint(x: s, y: rect.maxY))
                        stripes.addLine(to: CGPoint(x: s + rect.height, y: rect.minY))
                        s += 6
                    }
                    lane.stroke(stripes, with: .color(style.awayStripe), lineWidth: 2.5)
                    continue
                }
                let color: Color, left: Double, right: Double
                switch span.tone {
                case .line(let id): (color, left, right) = (cardColors[id] ?? style.dim, 0.56, 1)
                case .otherLine: (color, left, right) = (style.dim, 0.55, 0.85)
                case .communication: (color, left, right) = (style.dim, 0.34, 0.76)
                case .upkeep: (color, left, right) = (style.dim, 0.66, 0.66)
                case .leisure: (color, left, right) = (style.dim, 0.95, 0.45)
                case .unknown: (color, left, right) = (style.dim, 0.25, 0.25)
                case .away: continue
                }
                lane.fill(path, with: .linearGradient(Gradient(colors: [color.opacity(left),color.opacity(right)]),
                          startPoint: CGPoint(x:rect.minX,y:top), endPoint: CGPoint(x:rect.maxX,y:top)))
                if span.corrected && rect.height >= 2 {
                    lane.stroke(Path(rect.insetBy(dx: 0.5, dy: 0.5)), with: .color(style.ink.opacity(0.7)), lineWidth: 1)
                }
            }

            // Reminders on the plan lane: a tick at their time with a bell and the first characters of the text. One
            // that waits for a state or event sits at its expected time, dashed and marked ≈. Never a block.
            // Labels that would overlap (reminders a few minutes apart) merge into one at the latest of them:
            // "🔔 给房东 +3". Every tick is still drawn at its own time.
            let labelH: CGFloat = 18
            var clusters: [[TimelineMarker]] = []
            for m in snap.markers.sorted(by: { $0.at < $1.at }) {
                if let last = clusters.last?.last, yd(m.at) - yd(last.at) < labelH { clusters[clusters.count - 1].append(m) } else { clusters.append([m]) }
            }
            for group in clusters {
                for m in group {
                    let c = style.marker.opacity(m.sent ? 0.5 : 1)
                    var tick = Path(); tick.move(to: CGPoint(x: Self.planX - 6, y: yd(m.at))); tick.addLine(to: CGPoint(x: Self.planX + Self.planW, y: yd(m.at)))
                    ctx.stroke(tick, with: .color(c), style: StrokeStyle(lineWidth: 1.5, dash: m.estimated ? [3, 2] : []))
                }
                guard let m = group.last else { continue }
                let yy = yd(m.at)
                let estimated = group.allSatisfy(\.estimated)
                let c = style.marker.opacity(group.allSatisfy(\.sent) ? 0.5 : 1)
                let label = hideLabels ? "提醒" : group.count > 1 ? String(group[0].text.prefix(3)) + " +\(group.count - 1)" : (m.estimated ? "≈" : "") + String(m.text.prefix(4))
                let text = Text("\(Image(systemName: estimated ? "bell" : "bell.fill")) \(label)")
                let resolved = ctx.resolve(text.font(Theme.font(.caption, .semibold)).foregroundStyle(estimated ? style.ink.opacity(0.75) : style.ink))
                let sz = resolved.measure(in: CGSize(width: Self.planW + Self.actW + 8, height: 20))
                let rect = CGRect(x: Self.planX - 4, y: yy - sz.height - 3, width: sz.width + 8, height: sz.height + 2)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(style.glass.opacity(0.95)))
                ctx.stroke(Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 4), with: .color(c.opacity(0.8)),
                           style: StrokeStyle(lineWidth: 1, dash: estimated ? [2, 2] : []))
                ctx.draw(resolved, at: CGPoint(x: rect.minX + 4, y: rect.midY), anchor: .leading)
            }

            // White line: length of the current continuous stretch at each moment (cap 60 min).
            if showWhiteLine, !snap.streaks.isEmpty {
                var p = Path()
                var t = origin.addingTimeInterval(Self.startHour * 3600)
                let end = snap.now
                var first = true
                while t <= end {
                    let v = snap.streaks.first { $0.start <= t && t < $0.end }.map { min(60, t.timeIntervalSince($0.start) / 60) } ?? 0
                    let pt = CGPoint(x: W - CGFloat(v / 60) * Self.curveW, y: yd(t))
                    if first { p.move(to: pt); first = false } else { p.addLine(to: pt) }
                    t = t.addingTimeInterval(60)
                }
                ctx.stroke(p, with: .color(style.ink.opacity(0.85)), lineWidth: 1.3)
            }

            // Now arrow (Beijing time), today only.
            guard isToday else { return }
            let nh = snap.now.timeIntervalSince(origin) / 3600
            let ny = y(min(max(nh, Self.startHour), endHour))
            var nowLine = Path(); nowLine.move(to: CGPoint(x: 0, y: ny)); nowLine.addLine(to: CGPoint(x: W, y: ny))
            ctx.stroke(nowLine, with: .color(style.now), lineWidth: 1.5)
            var tri = Path()
            tri.move(to: CGPoint(x: 0, y: ny - 6)); tri.addLine(to: CGPoint(x: 9, y: ny)); tri.addLine(to: CGPoint(x: 0, y: ny + 6)); tri.closeSubpath()
            ctx.fill(tri, with: .color(style.now))
            // Time on the left, just above the arrow (the right edge is where the white curve runs).
            ctx.draw(Text(Fmt.hm(snap.now)).font(Theme.num(.caption, .semibold)).foregroundStyle(style.now),
                     at: CGPoint(x: 2, y: ny - 7), anchor: .bottomLeading)
        }
    }
}

