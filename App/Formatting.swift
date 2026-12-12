import Foundation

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
