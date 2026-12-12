import Foundation
import MDACore

extension Date {
    /// "12/12 16:52" (Beijing).
    var monthDayHM: String {
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN"); f.timeZone = DayKey.timeZone; f.dateFormat = "M/d HH:mm"
        return f.string(from: self)
    }
}
