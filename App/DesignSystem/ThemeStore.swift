import AppKit
import SwiftUI

/// The original palette retains the pre-palette defaults key.
@MainActor @Observable
final class ThemeStore {
    // Trying themes in a demo window must not replace the live widget's preferences.
    #if HIERARCHY_PREVIEW
    static let shared = ThemeStore(storage: .standard)
    #else
    static let shared = ThemeStore(storage: CommandLine.arguments.contains("--demo")
        ? UserDefaults(suiteName: "dev.tonglin.MyDailyAttention.demoAppearance")! : .standard)
    #endif
    private let storage: UserDefaults
    private(set) var palette: AppPalette
    private(set) var work: WorkPalette?
    private(set) var base: [ColorToken: UInt32]

    func selectWork(_ next: WorkPalette?) {
        work = next
        base = palette.colors(using: next ?? palette.recommended)
        storage.set(next?.rawValue, forKey: "theme.work")
    }

    private static func key(_ palette: AppPalette) -> String {
        palette.id == AppPalette.classic.id ? "theme.colors" : "theme.colors." + palette.id
    }
    private(set) var overrides: [String: UInt32]
    private var opacityOverride: Double?
    var bgOpacity: Double {
        get { opacityOverride ?? 0.96 }
        set { opacityOverride = newValue; storage.set(newValue, forKey: "theme.bgOpacity") }
    }
    var bgBlur: Bool {
        didSet { storage.set(bgBlur, forKey: "theme.bgBlur") }
    }

    init(storage: UserDefaults = .standard) {
        self.storage = storage
        let selected = AppPalette.all.first { $0.id == storage.string(forKey: "theme.palette") } ?? .classic
        palette = selected
        let pinned = storage.string(forKey: "theme.work").flatMap(WorkPalette.init)
        work = pinned
        base = selected.colors(using: pinned ?? selected.recommended)
        overrides = Self.load(selected, from: storage)
        opacityOverride = storage.object(forKey: "theme.bgOpacity") as? Double
        bgBlur = storage.object(forKey: "theme.bgBlur") as? Bool ?? true
    }

    private static func load(_ palette: AppPalette, from storage: UserDefaults) -> [String: UInt32] {
        let raw = storage.dictionary(forKey: key(palette)) as? [String: String] ?? [:]
        return raw.compactMapValues { value in
            guard let hex = UInt32(value, radix: 16), hex <= 0xFFFFFF else { return nil }
            return hex
        }
    }

    func select(_ next: AppPalette) {
        guard next.id != palette.id else { return }
        palette = next
        base = next.colors(using: work ?? next.recommended)
        overrides = Self.load(next, from: storage)
        storage.set(next.id, forKey: "theme.palette")
    }

    func hex(_ k: ColorToken) -> UInt32 { overrides[k.rawValue] ?? base[k] ?? 0x808080 }
    func color(_ k: ColorToken) -> Color { Color(hex: hex(k)) }
    func isCustom(_ k: ColorToken) -> Bool { overrides[k.rawValue] != nil }

    func set(_ k: ColorToken, _ c: Color) {
        guard let n = NSColor(c).usingColorSpace(.sRGB) else { return }
        let v = UInt32((n.redComponent * 255).rounded()) << 16 | UInt32((n.greenComponent * 255).rounded()) << 8 | UInt32((n.blueComponent * 255).rounded())
        if v == base[k] { overrides[k.rawValue] = nil } else { overrides[k.rawValue] = v }
        save()
    }
    func reset(_ k: ColorToken? = nil) {
        if let k { overrides[k.rawValue] = nil } else {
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
