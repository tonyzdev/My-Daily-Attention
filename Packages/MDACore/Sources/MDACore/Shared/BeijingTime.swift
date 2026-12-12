import Foundation

/// Calendar labels, archive paths and model timestamps share the same clock.
/// Keep the formatters private and never reconfigure them after initialization.
public enum DayKey {
    public static let timeZone = TimeZone(identifier: "Asia/Shanghai")!
    private static let day = formatter("yyyy-MM-dd")

    fileprivate static func formatter(_ pattern: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = pattern
        return f
    }

    public static func string(for date: Date) -> String { day.string(from: date) }
    static func date(from key: String) -> Date? { day.date(from: key) }
}

public enum BeijingTime {
    private static let timestamp = DayKey.formatter("yyyy-MM-dd HH:mm (EEE)")
    public static func iso(_ d: Date) -> String { timestamp.string(from: d) }
}
