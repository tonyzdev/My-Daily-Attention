/// Raw values are persisted in preferences and in work-line records.
enum ColorToken: String, CaseIterable, Sendable {
    case bg, ink, dim, faint
    case now, accent, success, warning, error
    case s1, s2, s3, s4, s5, s6, s7, s8, s9, s10, s11, s12

    static let workSlots: [Self] = [.s1, .s2, .s3, .s4, .s5, .s6, .s7, .s8, .s9, .s10, .s11, .s12]

    static func workSlot(_ raw: String?) -> Self? {
        guard let raw, let token = Self(rawValue: raw), workSlots.contains(token) else { return nil }
        return token
    }
}

/// Slot order is stable across families and appearances. s4 is pending, s5 is leisure.
enum WorkPalette: String, CaseIterable, Identifiable, Sendable {
    case balanced, muted, vivid
    var id: String { rawValue }
    var name: String {
        switch self {
        case .balanced: "均衡"
        case .muted: "柔和"
        case .vivid: "鲜明"
        }
    }

    func colors(light: Bool) -> [UInt32] {
        switch (self, light) {
        case (.balanced, false):
            [0x80ABF3, 0xC399E9, 0x75C594, 0xD7BD82, 0x9CA6B6, 0x5AC6CC,
             0xE7AC65, 0xE18EB1, 0xE4807F, 0x9D9AF3, 0xBBC572, 0x72BDDF]
        case (.balanced, true):
            [0x315FAD, 0x8046A1, 0x277143, 0x865D16, 0x5D6674, 0x006D74,
             0x96540A, 0xA13669, 0xAB373C, 0x554BAF, 0x636B15, 0x13658B]
        case (.muted, false):
            [0x90AED6, 0xB8A0D1, 0x91BC97, 0xCDB88B, 0xA0A6AF, 0x7CBFBE,
             0xD7A37D, 0xD49AB2, 0xD48E87, 0xA0A1D2, 0xB6BD83, 0x86B5CC]
        case (.muted, true):
            [0x42628B, 0x745387, 0x416B45, 0x775B2F, 0x60666C, 0x286B69,
             0x8F502B, 0x934466, 0x974845, 0x55568F, 0x636728, 0x38647B]
        case (.vivid, false):
            [0x6EA4FF, 0xC48CFF, 0x65D386, 0xE8C16A, 0x98A8C0, 0x3BCFD1,
             0xFF9E58, 0xF385B5, 0xFF7773, 0x9791FF, 0xBCD557, 0x51BFF5]
        case (.vivid, true):
            [0x165BC9, 0x8434BB, 0x007332, 0x895900, 0x52657C, 0x006E70,
             0xAF4400, 0xB31C6B, 0xC32030, 0x5041CE, 0x5C6B00, 0x00669D]
        }
    }
}

struct AppPalette: Identifiable, Sendable {
    let id: String
    let name: String
    let light: Bool
    let recommended: WorkPalette
    private let interface: [ColorToken: UInt32]
    var colors: [ColorToken: UInt32] { colors(using: recommended) }

    func colors(using work: WorkPalette) -> [ColorToken: UInt32] {
        var result = interface
        let swatches = work.colors(light: light)
        precondition(swatches.count == ColorToken.workSlots.count)
        for (token, value) in zip(ColorToken.workSlots, swatches) { result[token] = value }
        return result
    }

    private init(_ id: String, _ name: String, _ bg: UInt32, _ ink: UInt32, _ dim: UInt32, _ faint: UInt32,
                 light: Bool = false, work: WorkPalette = .balanced) {
        self.id = id
        self.name = name
        self.light = light
        recommended = work
        interface = [.bg: bg, .ink: ink, .dim: dim, .faint: faint,
                     .accent: light ? 0x235BB3 : 0x80ADFF, .now: light ? 0xBB3414 : 0xFF8762,
                     .success: light ? 0x196D48 : 0x78C99A, .warning: light ? 0x845900 : 0xEBC16F,
                     .error: light ? 0xB52D42 : 0xFF858F]
    }

    static let classic = AppPalette("classic", "墨岩", 0x1E1F22, 0xE1E3E7, 0xB2B7C1, 0x9299A6)
    static let all: [AppPalette] = [
        classic,
        AppPalette("ocean", "深海", 0x121E30, 0xE1EAF8, 0xABBDD4, 0x8C9FB9, work: .vivid),
        AppPalette("pine", "松林", 0x172521, 0xE2EBE5, 0xAEC1B6, 0x8EAA9D, work: .muted),
        AppPalette("plum", "暮莓", 0x291F2B, 0xEFE4EA, 0xC4B1C1, 0xA692A4, work: .vivid),
        AppPalette("mist", "雾银", 0xF5F7FA, 0x25282E, 0x505966, 0x646D7B, light: true),
        AppPalette("linen", "杏纸", 0xFAF4E9, 0x332D26, 0x594F45, 0x706355, light: true, work: .muted),
        AppPalette("carbon", "碳黑", 0x111214, 0xE5E5E6, 0xACADB1, 0x8E9097, work: .muted),
        AppPalette("titanium", "钛蓝", 0x232A34, 0xE4E9F0, 0xB8C3CF, 0x97A5B7),
        AppPalette("ceramic", "瓷白", 0xFDFCFC, 0x202225, 0x50545A, 0x686C73, light: true, work: .vivid)
    ]
}
