import MDACore
import SwiftUI

/// Vertical timeline 00:00–24:00 Beijing (scrolls inside DayTimeline): plan lane, actual lane, blue band (M6), white line,
/// red "now" arrow. Geometry follows merged.html (176 px wide column).
struct TimelineCanvas: View {
    let snap: TodaySnapshot
    var showBand = true
    var showWhiteLine = true
    /// Only today has a "now" arrow; past days draw the white line to the end of the day.
    var isToday = true

    static let startHour = 0.0, endHour = 24.0, bandStart = 6.0
    static let hourHeight: CGFloat = 40
    /// Space above 00:00 and below 24:00 so the first/last tick and its label aren't clipped by the edges.
    static let inset: CGFloat = 12
    static var height: CGFloat { CGFloat(endHour - startHour) * hourHeight + 2 * inset }
    static func y(hour: Double) -> CGFloat { inset + CGFloat(hour - startHour) * hourHeight }
    /// Top of the axis: the day's start rounded down to the hour (midnight for a calendar day; the wake hour for a
    /// waking period, so a period that crosses midnight stays on one 24 h axis). P7 makes the length follow the period.
    static func origin(_ snap: TodaySnapshot) -> Date {
        let t = snap.dayStart.timeIntervalSince1970
        return Date(timeIntervalSince1970: (t / 3600).rounded(.down) * 3600)
    }
    static func clockHour(_ snap: TodaySnapshot, _ h: Double) -> Int {
        var c = Calendar(identifier: .gregorian); c.timeZone = DayKey.timeZone
        return (c.component(.hour, from: origin(snap)) + Int(h)) % 24
    }
    /// Lanes on the 4pt grid: plan 48–92, 4 gap, actual 96–128.
    static let planX: CGFloat = 48, planW: CGFloat = 44
    static let actX: CGFloat = 96, actW: CGFloat = 32
    /// A plan block at least this tall shows its line's first two characters.
    static let labelMinHeight: CGFloat = 20
    static let curveW: CGFloat = 44

    var body: some View {
        let names = Dictionary((snap.active + snap.dayLines).map { ($0.id, $0.name) } + snap.shelved.map { ($0.id, $0.name) },
                               uniquingKeysWith: { a, _ in a })
        Canvas { ctx, size in
            let W = size.width, H = size.height
            func y(_ hour: Double) -> CGFloat { Self.y(hour: hour) }
            let origin = Self.origin(snap)
            func yd(_ d: Date) -> CGFloat { y(d.timeIntervalSince(origin) / 3600) }

            // Blue band (historical, M6).
            if showBand, let band = snap.band, band.count > 1 {
                var p = Path()
                p.move(to: CGPoint(x: W, y: y(Self.bandStart)))
                for (i, v) in band.enumerated() {
                    p.addLine(to: CGPoint(x: W - CGFloat(v) * Self.curveW, y: y(Self.bandStart + Double(i) * (Self.endHour - Self.bandStart) / Double(band.count - 1))))
                }
                p.addLine(to: CGPoint(x: W, y: H)); p.closeSubpath()
                ctx.fill(p, with: .color(Color(hex: 0x7AA2FF, alpha: 0.14)))
            }

            // Ticks every 2 h. An hour label the now arrow/line would cross is left out (the arrow says the time).
            let nowYForLabels: CGFloat? = isToday ? y(min(max(snap.now.timeIntervalSince(origin) / 3600, Self.startHour), Self.endHour)) : nil
            for h in stride(from: Self.startHour, through: Self.endHour, by: 2) {
                let yy = y(h)
                var line = Path(); line.move(to: CGPoint(x: 0, y: yy)); line.addLine(to: CGPoint(x: W, y: yy))
                ctx.stroke(line, with: .color(.white.opacity(0.05)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                if let ny = nowYForLabels, ny > yy - 8, ny < yy + 32 { continue }   // arrow line or the time label above it
                if h < Self.endHour {
                    ctx.draw(Text(String(format: "%02d:00", Self.clockHour(snap, h))).font(Theme.num(.caption)).foregroundStyle(Theme.faint),
                             at: CGPoint(x: 8, y: yy + 1), anchor: .topLeading)
                }
            }

            func drawBlock(_ b: TimelineBlock, x: CGFloat, w: CGFloat, radius: CGFloat, opacity: Double) {
                // A very short run still gets 2 pt to stay visible, but it grows upward from its end, so nothing
                // is ever drawn past the moment it ended (in particular, below the now line).
                let bottom = yd(b.end)
                let top = min(yd(b.start) + 1, bottom - 2)
                let rect = CGRect(x: x, y: top, width: w, height: bottom - top)
                let shape = Path(roundedRect: rect, cornerRadius: radius)
                if b.isAway {
                    ctx.drawLayer { l in
                        l.clip(to: shape)
                        var stripes = Path()
                        var s = rect.minX - rect.height
                        while s < rect.maxX { stripes.move(to: CGPoint(x: s, y: rect.maxY)); stripes.addLine(to: CGPoint(x: s + rect.height, y: rect.minY)); s += 6 }
                        l.stroke(stripes, with: .color(.white.opacity(0.07)), lineWidth: 2.5)
                    }
                    return
                }
                if b.doneEarly {
                    // Its step was done before the block started: an outline with a tick, the slot is free.
                    let c = Theme.sphere(b.colorToken)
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
                    let c = b.colorToken.map { Theme.sphere($0) } ?? Theme.dim
                    ctx.fill(shape, with: .color(c.opacity(0.45)))
                    ctx.stroke(Path(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), cornerRadius: radius),
                               with: .color(Theme.ink.opacity(0.6)), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                    if rect.height >= 14 {
                        ctx.draw(Text("建议").font(Theme.font(.caption)).foregroundStyle(Theme.ink.opacity(0.8)),
                                 at: CGPoint(x: rect.maxX - 2, y: rect.maxY - 1), anchor: .bottomTrailing)
                    }
                } else {
                    ctx.fill(shape, with: .color(Theme.sphere(b.colorToken).opacity(opacity)))
                }
                if b.source == "user" { ctx.stroke(shape, with: .color(Theme.ink.opacity(0.7)), lineWidth: 1) }
                // Plan blocks tall enough carry the line's first two characters (11pt); short ones rely on colour.
                if b.lane == .plan, rect.height >= Self.labelMinHeight, let id = b.sphereId, let name = names[id] {
                    ctx.draw(Text(String(name.prefix(2))).font(Theme.font(.caption, .semibold)).foregroundStyle(Color.black.opacity(0.72)),
                             at: CGPoint(x: rect.minX + Space.s1, y: rect.minY + Space.s1), anchor: .topLeading)
                }
            }
            for b in snap.plan { drawBlock(b, x: Self.planX, w: Self.planW, radius: 4, opacity: 0.95) }
            for b in snap.actual { drawBlock(b, x: Self.actX, w: Self.actW, radius: 2, opacity: 0.8) }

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
                ctx.stroke(p, with: .color(Theme.ink.opacity(0.85)), lineWidth: 1.3)
            }

            // Now arrow (Beijing time), today only.
            guard isToday else { return }
            let nh = snap.now.timeIntervalSince(origin) / 3600
            let ny = y(min(max(nh, Self.startHour), Self.endHour))
            var nowLine = Path(); nowLine.move(to: CGPoint(x: 0, y: ny)); nowLine.addLine(to: CGPoint(x: W, y: ny))
            ctx.stroke(nowLine, with: .color(Theme.now), lineWidth: 1.5)
            var tri = Path()
            tri.move(to: CGPoint(x: 0, y: ny - 6)); tri.addLine(to: CGPoint(x: 9, y: ny)); tri.addLine(to: CGPoint(x: 0, y: ny + 6)); tri.closeSubpath()
            ctx.fill(tri, with: .color(Theme.now))
            // Time on the left, just above the arrow (the right edge is where the white curve runs).
            ctx.draw(Text(Fmt.hm(snap.now)).font(Theme.num(.caption, .semibold)).foregroundStyle(Theme.now),
                     at: CGPoint(x: 2, y: ny - 7), anchor: .bottomLeading)
        }
    }
}
