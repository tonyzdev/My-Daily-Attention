// swiftc App/Theme.swift Tests/PaletteCheck.swift -o build/palette-check && build/palette-check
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
        let store = ThemeStore(storage: defaults)
        precondition(store.hex("s1") == 0xABCDEF)
        store.bgOpacity = 0.88
        store.bgBlur = false
        precondition(Set(AppPalette.all.map(\.id)).count == AppPalette.all.count)
        for palette in AppPalette.all.dropFirst() {
            store.select(palette)
            precondition(store.overrides.isEmpty)
            precondition(palette.colors.keys == AppPalette.classic.colors.keys)
            let bg = luminance(store.hex("bg"))
            var minimum = Double.infinity
            for (key, value) in palette.colors where key != "bg" {
                let ink = luminance(value)
                let ratio = (max(ink, bg) + 0.05) / (min(ink, bg) + 0.05)
                precondition(ratio >= 4.5, "\(palette.id) \(key) \(ratio)")
                minimum = min(minimum, ratio)
            }
            print(palette.id, minimum)
        }
        store.set("s1", Color(hex: 0x123456))
        let saved = ThemeStore(storage: defaults)
        precondition(saved.palette.id == AppPalette.all.last?.id && saved.hex("s1") == 0x123456)
        saved.select(.classic)
        precondition(saved.hex("s1") == 0xABCDEF && saved.bgOpacity == 0.88 && !saved.bgBlur)
        saved.select(AppPalette.all.last!)
        saved.reset()
        precondition(saved.overrides.isEmpty && saved.bgBlur)
        saved.select(.classic)
        precondition(saved.hex("s1") == 0xABCDEF)
        print("Palette checks passed")
    }
}
