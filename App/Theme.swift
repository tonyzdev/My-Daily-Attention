import AppKit
import SwiftUI

/// Tokens from design/merged.html; every one can be overridden by the user (外观与颜色 window).
/// Grid: 4pt base unit (spacing only 4/8/12/16/24; 1–2 only for strokes), concentric corners
/// (inner radius = outer radius − inset). See design/grid-review.
enum Space {
    static let s1: CGFloat = 4, s2: CGFloat = 8, s3: CGFloat = 12, s4: CGFloat = 16, s6: CGFloat = 24
    /// Widget window corner; everything touching the window edge sits `margin` in, so its radius is window − margin.
    static let window: CGFloat = 20
    static let margin: CGFloat = 12
    /// Cards, tiles, fields, elements at the window edge (= window − margin).
    static let card: CGFloat = 8
    /// Colour bars / progress bars.
    static let bar: CGFloat = 4
    /// Inner radius for a shape inset `by` inside an outer one of radius `outer`.
    static func inner(_ outer: CGFloat, inset by: CGFloat) -> CGFloat { max(0, outer - by) }
}

enum Theme {
    static var ink: Color { ThemeStore.shared.color("ink") }
    static var dim: Color { ThemeStore.shared.color("dim") }
    static var faint: Color { ThemeStore.shared.color("faint") }
    static var now: Color { ThemeStore.shared.color("now") }
    static var glass: Color { ThemeStore.shared.color("bg") }
    static let line = Color.white.opacity(0.08)
    static let blockText = Color(hex: 0x0F1115)

    static func sphere(_ token: String?) -> Color {
        guard let token, ThemeStore.defaults[token] != nil else { return Color.gray }
        return ThemeStore.shared.color(token)
    }

    /// The whole type scale: three sizes. Hierarchy comes from weight and colour, not extra sizes.
    enum Size: CGFloat {
        case caption = 11     // captions, meta lines, chips, ticks
        case body = 13        // body text, steps, list rows, inputs, line names
        case display = 20     // stat numbers, titles
        /// Line names / headings: body size; use a heavier weight for emphasis.
        static let title = Size.body
    }
    static func font(_ size: Size, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size.rawValue, weight: weight)
    }
    /// Times and numbers: SF Pro with tabular digits (columns align, counters don't jitter), not a code font.
    static func num(_ size: Size, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size.rawValue, weight: weight).monospacedDigit()
    }
    /// Big stat values.
    static func stat(_ weight: Font.Weight = .semibold) -> Font {
        .system(size: Size.display.rawValue, weight: weight, design: .rounded).monospacedDigit()
    }
}

/// User colour overrides (UserDefaults `theme.colors`, hex RRGGBB). Observable so views redraw on change.
@Observable
final class ThemeStore: @unchecked Sendable {
    nonisolated(unsafe) static let shared = ThemeStore()
    static let defaults: [String: UInt32] = [
        "bg": 0x202228, "ink": 0xECEBE6, "dim": 0x9A9A94, "faint": 0x5D5F63, "now": 0xFF6B4A,
        "s1": 0x7AA2FF, "s2": 0xE78FB3, "s3": 0x8FD18B, "s4": 0xD8C27A, "s5": 0x9C8FD6,
        "s6": 0x5FC9C9, "s7": 0xF2A65A, "s8": 0xB98BF0, "s9": 0xE06C6C, "s10": 0x6FB3E8,
        "s11": 0xC8D86A, "s12": 0xD9A0D0,
    ]
    private static let key = "theme.colors"
    private(set) var overrides: [String: UInt32]
    static let defaultBgOpacity = 0.82
    /// Opacity of the background colour layer only (text and blocks stay opaque).
    var bgOpacity: Double = UserDefaults.standard.object(forKey: "theme.bgOpacity") as? Double ?? ThemeStore.defaultBgOpacity {
        didSet { UserDefaults.standard.set(bgOpacity, forKey: "theme.bgOpacity") }
    }
    /// Frosted-glass blur behind the background (off = fully see-through at low opacity).
    var bgBlur: Bool = UserDefaults.standard.object(forKey: "theme.bgBlur") as? Bool ?? true {
        didSet { UserDefaults.standard.set(bgBlur, forKey: "theme.bgBlur") }
    }

    init() {
        let raw = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: String] ?? [:]
        overrides = raw.compactMapValues { UInt32($0, radix: 16) }
    }

    func hex(_ k: String) -> UInt32 { overrides[k] ?? Self.defaults[k] ?? 0x808080 }
    func color(_ k: String) -> Color { Color(hex: hex(k)) }
    func isCustom(_ k: String) -> Bool { overrides[k] != nil }

    func set(_ k: String, _ c: Color) {
        guard let n = NSColor(c).usingColorSpace(.sRGB) else { return }
        let v = UInt32((n.redComponent * 255).rounded()) << 16 | UInt32((n.greenComponent * 255).rounded()) << 8 | UInt32((n.blueComponent * 255).rounded())
        if v == Self.defaults[k] { overrides[k] = nil } else { overrides[k] = v }
        save()
    }
    func reset(_ k: String? = nil) {
        if let k { overrides[k] = nil } else { overrides = [:]; bgOpacity = Self.defaultBgOpacity; bgBlur = true }
        save()
    }
    private func save() {
        UserDefaults.standard.set(overrides.mapValues { String(format: "%06X", $0) }, forKey: Self.key)
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: alpha)
    }
}

enum Fmt {
    /// 3h, 0.5h, 1.4h
    static func hours(_ s: Double) -> String {
        let h = (s / 3600 * 10).rounded() / 10
        return h == h.rounded() ? "\(Int(h))h" : String(format: "%.1fh", h)
    }
    static func minutes(_ s: Double) -> String { "\(Int((s / 60).rounded()))m" }

    static let bj = TimeZone(identifier: "Asia/Shanghai")!
    static func hm(_ d: Date) -> String { time.string(from: d) }
    static func dateBar(_ d: Date) -> String { weekday.string(from: d) }
    static func md(_ d: Date) -> String { monthDay.string(from: d) }
    /// "15:00" today, "明天 15:00", otherwise "12/09 15:00".
    static func when(_ d: Date, now: Date) -> String {
        let day = date.string(from: d)
        if day == date.string(from: now) { return hm(d) }
        if day == date.string(from: now.addingTimeInterval(86_400)) { return "明天 " + hm(d) }
        return dateTime.string(from: d)
    }
    private static func formatter(_ pattern: String) -> DateFormatter {
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN"); df.timeZone = bj; df.dateFormat = pattern
        return df
    }
    private static let time = formatter("HH:mm")
    private static let weekday = formatter("MM/dd EEE")
    private static let monthDay = formatter("MM/dd")
    private static let date = formatter("yyyy-MM-dd")
    private static let dateTime = formatter("MM/dd HH:mm")
}
