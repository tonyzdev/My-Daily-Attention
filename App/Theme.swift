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
    static var scheme: ColorScheme { ThemeStore.shared.palette.light ? .light : .dark }
    static var line: Color { ink.opacity(scheme == .light ? 0.14 : 0.09) }
    static var accent: Color { sphere("s1") }
    static func blockText(_ token: String?) -> Color {
        let hex = ThemeStore.shared.hex(token ?? "")
        func channel(_ shift: Int) -> Double {
            let x = Double((hex >> shift) & 255) / 255
            return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
        return luminance > 0.179 ? .black : .white
    }
    static var inset: Color { scheme == .light ? .white.opacity(0.75) : .black.opacity(0.22) }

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

/// Fixed role order keeps a work line's identity across palette switches.
struct AppPalette: Identifiable, Sendable {
    let id: String
    let name: String
    let light: Bool
    let colors: [String: UInt32]

    private init(_ id: String, _ name: String, light: Bool = false,
                 background: UInt32, text: [UInt32], now: UInt32, lines: [UInt32]) {
        self.id = id
        self.name = name
        self.light = light
        precondition(text.count == 3 && lines.count == 12)
        var values = ["bg": background, "ink": text[0], "dim": text[1], "faint": text[2], "now": now]
        for (i, value) in lines.enumerated() { values["s\(i + 1)"] = value }
        colors = values
    }

    static let classic = AppPalette("classic", "石墨", background: 0x202228,
        text: [0xECEBE6, 0x9A9A94, 0x5D5F63], now: 0xFF6B4A,
        lines: [0x7AA2FF, 0xE78FB3, 0x8FD18B, 0xD8C27A, 0x9C8FD6, 0x5FC9C9,
                0xF2A65A, 0xB98BF0, 0xE06C6C, 0x6FB3E8, 0xC8D86A, 0xD9A0D0])
    static let all: [AppPalette] = [
        classic,
        AppPalette("ocean", "深海", background: 0x0E1D32,
            text: [0xF0F7FF, 0xB5C8E1, 0x91A8C2], now: 0xFF9477,
            lines: [0x70BDFF, 0xC1A5FF, 0x5DE0BE, 0xF9D681, 0xA1B6CF, 0x60D7F1,
                    0xFFAF71, 0x93A5FF, 0xFF8BA7, 0x89E1FF, 0xB6DC77, 0xEA9FE8]),
        AppPalette("pine", "松林", background: 0x102822,
            text: [0xF1F6E9, 0xBDD2C3, 0x94B3A5], now: 0xFF9B75,
            lines: [0x8BD6BE, 0xF3B58C, 0xABDB89, 0xEAD27D, 0xA9BFB1, 0x75C8D1,
                    0xE5A767, 0xC5ACE7, 0xED9192, 0x8FBDEA, 0xD0D883, 0xE7A7C7]),
        AppPalette("plum", "暮莓", background: 0x2C1C30,
            text: [0xFFF2F4, 0xDCC0D1, 0xBC9DB8], now: 0xFF9A7C,
            lines: [0xC3A7FF, 0xFF95BF, 0x97D9AB, 0xF7CE81, 0xBCA9BC, 0x88D6D1,
                    0xFFB882, 0x9FAEFF, 0xFF8589, 0x81C8F6, 0xD4D781, 0xE59BEB]),
        AppPalette("mist", "晨雾", light: true, background: 0xF1F6FC,
            text: [0x152945, 0x425772, 0x566982], now: 0xB13627,
            lines: [0x255BB5, 0x9C3871, 0x236B46, 0x815900, 0x5D637D, 0x006A75,
                    0x9D4A0A, 0x6649A3, 0xAD3344, 0x16638C, 0x56670A, 0x893F94]),
        AppPalette("linen", "杏纸", light: true, background: 0xFBF3E6,
            text: [0x34291F, 0x5D5043, 0x72614F], now: 0xB0311C,
            lines: [0x315B83, 0x994357, 0x426532, 0x815406, 0x706051, 0x17695F,
                    0x994916, 0x6B5489, 0xA23532, 0x256373, 0x686118, 0x884577]),
        AppPalette("carbon", "碳黑", background: 0x101112,
            text: [0xF1F0EC, 0xC4C2BB, 0x999B9C], now: 0xEA955C,
            lines: [0xC5CCD2, 0xB6A893, 0x99B6A6, 0xD6BC8A, 0x94918D, 0x859EB3,
                    0xD0A184, 0xABA5BD, 0xC08883, 0x83A8AA, 0xB3B78C, 0xBE9BA7]),
        AppPalette("titanium", "钛蓝", background: 0x202A35,
            text: [0xF2F6FA, 0xC1CCD5, 0x96A8B7], now: 0xA2CFFF,
            lines: [0x89B5E3, 0xC0C7D1, 0x96BEB9, 0xD1BB91, 0x98A2B1, 0x88ADB9,
                    0xD4AC90, 0xA5A4C9, 0xD89F9D, 0xACCBDB, 0xB8C69E, 0xBDA6BC]),
        AppPalette("ceramic", "瓷白", light: true, background: 0xF7F8F8,
            text: [0x181B1E, 0x454C53, 0x626B72], now: 0x225CA8,
            lines: [0x305F91, 0x585962, 0x41665C, 0x795B39, 0x646969, 0x476476,
                    0x87583D, 0x5E5779, 0x8D4845, 0x386B73, 0x5D653D, 0x754E64])
    ]
}

/// The original palette retains the pre-palette defaults key.
@Observable
final class ThemeStore: @unchecked Sendable {
    // Trying themes in a demo window must not replace the live widget's preferences.
    static let shared = ThemeStore(storage: CommandLine.arguments.contains("--demo")
        ? UserDefaults(suiteName: "dev.tonglin.MyDailyAttention.demoAppearance")! : .standard)
    static let defaults = AppPalette.classic.colors
    private let storage: UserDefaults
    private(set) var palette: AppPalette
    private static func key(_ palette: AppPalette) -> String {
        palette.id == AppPalette.classic.id ? "theme.colors" : "theme.colors." + palette.id
    }
    private(set) var overrides: [String: UInt32]
    private var opacityOverride: Double?
    var bgOpacity: Double {
        get { opacityOverride ?? (palette.id == AppPalette.classic.id ? 0.82 : 0.96) }
        set { opacityOverride = newValue; storage.set(newValue, forKey: "theme.bgOpacity") }
    }
    var bgBlur: Bool {
        didSet { storage.set(bgBlur, forKey: "theme.bgBlur") }
    }

    init(storage: UserDefaults = .standard) {
        self.storage = storage
        let selected = AppPalette.all.first { $0.id == storage.string(forKey: "theme.palette") } ?? .classic
        palette = selected
        overrides = Self.load(selected, from: storage)
        opacityOverride = storage.object(forKey: "theme.bgOpacity") as? Double
        bgBlur = storage.object(forKey: "theme.bgBlur") as? Bool ?? true
    }

    private static func load(_ palette: AppPalette, from storage: UserDefaults) -> [String: UInt32] {
        let raw = storage.dictionary(forKey: key(palette)) as? [String: String] ?? [:]
        return raw.compactMapValues { UInt32($0, radix: 16) }
    }

    func select(_ next: AppPalette) {
        guard next.id != palette.id else { return }
        palette = next
        overrides = Self.load(next, from: storage)
        storage.set(next.id, forKey: "theme.palette")
    }

    func hex(_ k: String) -> UInt32 { overrides[k] ?? palette.colors[k] ?? 0x808080 }
    func color(_ k: String) -> Color { Color(hex: hex(k)) }
    func isCustom(_ k: String) -> Bool { overrides[k] != nil }

    func set(_ k: String, _ c: Color) {
        guard let n = NSColor(c).usingColorSpace(.sRGB) else { return }
        let v = UInt32((n.redComponent * 255).rounded()) << 16 | UInt32((n.greenComponent * 255).rounded()) << 8 | UInt32((n.blueComponent * 255).rounded())
        if v == palette.colors[k] { overrides[k] = nil } else { overrides[k] = v }
        save()
    }
    func reset(_ k: String? = nil) {
        if let k { overrides[k] = nil } else {
            overrides = [:]
            opacityOverride = nil
            storage.removeObject(forKey: "theme.bgOpacity")
            bgBlur = true
        }
        save()
    }
    private func save() {
        storage.set(overrides.mapValues { String(format: "%06X", $0) }, forKey: Self.key(palette))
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

extension View {
    func themedPopover() -> some View {
        themedPanel().presentationBackground(Theme.glass).preferredColorScheme(Theme.scheme)
    }

    func themedPanel() -> some View {
        background(Theme.glass)
            .foregroundStyle(Theme.ink)
            .tint(Theme.accent)
            .environment(\.colorScheme, Theme.scheme)
    }
}
