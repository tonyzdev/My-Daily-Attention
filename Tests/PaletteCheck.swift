// swiftc -swift-version 6 App/DesignSystem/*.swift Tests/PaletteCheck.swift -o build/palette-check && build/palette-check
import SwiftUI

@main
struct PaletteCheck {
    static func luminance(_ hex: UInt32) -> Double {
        func linear(_ shift: Int) -> Double {
            let v = Double((hex >> shift) & 255) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(16) + 0.7152 * linear(8) + 0.0722 * linear(0)
    }

    @MainActor static func main() {
        let suite = "mda.palette-check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["s1": "ABCDEF"], forKey: "theme.colors")
        precondition(ColorToken.workSlot("accent") == nil && ColorToken.workSlot("s13") == nil)
        precondition(ColorToken.workSlot("s1") == .s1 && ColorToken.workSlot(nil) == nil)
        precondition(Set(AppPalette.classic.colors.keys) == Set(ColorToken.allCases))
        let store = ThemeStore(storage: defaults)
        precondition(store.hex(.s1) == 0xABCDEF)
        store.bgOpacity = 0.88
        store.bgBlur = false
        precondition(Set(AppPalette.all.map(\.id)).count == AppPalette.all.count)
        for palette in AppPalette.all.dropFirst() {
            store.select(palette)
            precondition(store.overrides.isEmpty)
            precondition(palette.colors.keys == AppPalette.classic.colors.keys)
            let bg = luminance(store.hex(.bg))
            var minimum = Double.infinity
            for (key, value) in palette.colors where key != .bg {
                let ink = luminance(value)
                let ratio = (max(ink, bg) + 0.05) / (min(ink, bg) + 0.05)
                precondition(ratio >= 4.5, "\(palette.id) \(key) \(ratio)")
                minimum = min(minimum, ratio)
            }
            print(palette.id, minimum)
        }
        store.set(.s1, Color(hex: 0x123456))
        let saved = ThemeStore(storage: defaults)
        precondition(saved.palette.id == AppPalette.all.last?.id && saved.hex(.s1) == 0x123456)
        saved.select(.classic)
        precondition(saved.hex(.s1) == 0xABCDEF && saved.bgOpacity == 0.88 && !saved.bgBlur)
        saved.select(AppPalette.all.last!)
        saved.reset()
        precondition(saved.overrides.isEmpty && saved.bgBlur)
        saved.select(.classic)
        precondition(saved.hex(.s1) == 0xABCDEF)
        let roles: [ColorToken] = [.accent, .success, .error, .warning, .now]
        saved.set(.now, Color(hex: 0xAA7733))
        let semantic = roles.map(saved.hex)
        for token in ColorToken.workSlots {
            saved.set(token, Color(hex: 0x102030))
            precondition(saved.hex(token) == 0x102030 && roles.map(saved.hex) == semantic)
            saved.reset(token)
        }
        saved.set(.s1, Color(hex: 0xABCDEF))
        saved.selectWork(.muted)
        precondition(saved.hex(.s1) == 0xABCDEF && roles.map(saved.hex) == semantic)
        let reopened = ThemeStore(storage: defaults)
        precondition(reopened.work == .muted && roles.map(reopened.hex) == semantic)
        reopened.reset(.s1)
        precondition(reopened.hex(.s1) == WorkPalette.muted.colors(light: false)[0])
        reopened.select(AppPalette.all.first { $0.light }!)
        precondition(reopened.hex(.s1) == WorkPalette.muted.colors(light: true)[0])
        reopened.selectWork(nil)
        precondition(ThemeStore(storage: defaults).work == nil)
        for palette in AppPalette.all {
            reopened.select(palette)
            reopened.reset()
            for work in WorkPalette.allCases {
                reopened.selectWork(work)
                let bg = luminance(reopened.hex(.bg))
                precondition(Set(work.colors(light: palette.light)).count == 12)
                for key in palette.colors.keys where key != .bg {
                    let ink = luminance(reopened.hex(key))
                    let ratio = (max(ink, bg) + 0.05) / (min(ink, bg) + 0.05)
                    precondition(ratio >= 4.5, "\(palette.id) \(work) \(key) \(ratio)")
                }
                for role in roles { precondition(reopened.hex(role) == palette.colors[role]) }
            }
        }
        let frame = TimelineStyle()
        precondition(frame.sphere("accent") == Theme.faint)
        for token in ColorToken.workSlots {
            precondition(frame.sphere(token.rawValue) == Theme.sphere(token.rawValue))
        }
        print("Palette checks passed")
    }
}
