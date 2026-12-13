import Foundation

/// The on-disk format contains only Shanghai calendar dates and counters.
/// No generic event payload, timestamps, per-project or per-person identifiers.
public struct UsageBook: Codable, Sendable {
    public enum Event: String, CaseIterable, Sendable {
        case widgetVisit, currentVisible, currentOutside, returnedToView, planAvailable, hintAvailable
        case locate, located, pin, unpin, drag, move
        case accept, skip, cancel, restore, expandPlan
        case badge, openHint, later, acknowledge, useful, interrupt
        case openCard, openMenu, agentNote, approvedDraft, dismissedDraft, manualNote
        case subtitles, editSubtitle, editTyped, undoTyped, excludeApp, includeApp
    }

    private var days: [String:[String:Int]] = [:]
    public init() {}

    public mutating func record(_ events: [Event], at now: Date) {
        guard !events.isEmpty else { return }
        let key = DayKey.string(for: now)
        for event in events { days[key, default: [:]][event.rawValue, default: 0] += 1 }
        trim(at: now)
    }

    @discardableResult public mutating func trim(at now: Date) -> Bool {
        let cutoff = DayKey.string(for: now.addingTimeInterval(-27 * 86400))
        let count = days.count
        days = days.filter { $0.key >= cutoff }
        return days.count != count
    }

    public struct Summary: Sendable {
        public fileprivate(set) var activeDays = 0
        fileprivate var counts: [String:Int] = [:]
        public subscript(_ event: Event) -> Int { counts[event.rawValue] ?? 0 }

        /// Investigation prompts, never automatic changes to scheduling or ranking.
        public var quieterHints: Bool { self[.interrupt] >= 2 && self[.interrupt] > self[.useful] }

        public var nextCheck: String {
            if quieterHints { return "近一周打扰反馈较多，普通 Agent 提醒间隔已延长到 45 分钟。待决事项和主动推迟不受这次调整影响。" }
            if self[.interrupt] >= 2 {
                return "已有多次明确反馈提醒打扰了你。优先复查这些提示的时机，试验减少非待决提醒。"
            }
            if self[.restore] >= 3 {
                return "多次移除安排后又撤销。先检查跳过与取消的文案、按钮间距和误触。"
            }
            if self[.locate] >= 5 && self[.locate] - self[.located] >= 3 {
                return "多次点击定位后，5 秒内未观察到对应卡片露出。先复查滚动目标、窗口尺寸和当前线是否改变。"
            }
            let samples = self[.currentOutside] + self[.currentVisible]
            if samples >= 10 && self[.currentOutside] * 2 >= samples && self[.returnedToView] >= 3 {
                return "当前卡片常在屏外，且多次在操作后进入视野。值得检查定位入口是否好找。"
            }
            if self[.editSubtitle] + self[.editTyped] >= 5 {
                return "近期多次手动纠正时间归属。建议复查归线规则，纠正次数本身不能说明错误率。"
            }
            if self[.later] >= 3 {
                return "最近多次选择稍后提醒。值得核对提醒时机，推迟本身不能说明提醒无用。"
            }
            return activeDays < 3 ? "先积累几个有操作的日子。只看不点也可能有用。" : "目前没有反复出现的明显信号。先保留现有交互。"
        }
    }

    public func week(ending now: Date) -> Summary {
        let first = DayKey.string(for: now.addingTimeInterval(-6 * 86400))
        let last = DayKey.string(for: now)
        var result = Summary()
        for (day, counters) in days where day >= first && day <= last {
            result.activeDays += 1
            for (key, n) in counters { result.counts[key, default: 0] += n }
        }
        return result
    }
}

/// A visit starts with a click or scroll after a minute without either.
/// A render, background refresh or unattended window is never a visit.
public struct WidgetVisits: Sendable {
    private var last: Date?
    private var pending: (id: String, start: Date)?
    private var shortcut: (id: String, start: Date)?
    public init() {}

    public mutating func locate(_ id: String, at now: Date) { shortcut = (id, now) }

    public mutating func located(_ id: String, at now: Date) -> Bool {
        guard let shortcut, shortcut.id == id else { return false }
        self.shortcut = nil
        return (0...5).contains(now.timeIntervalSince(shortcut.start))
    }

    public mutating func interact(at now: Date, currentID: String?, currentVisible: Bool?, plan: Bool, hint: Bool) -> [UsageBook.Event] {
        defer { last = now }
        if let last, (0..<60).contains(now.timeIntervalSince(last)) { return [] }
        var events: [UsageBook.Event] = [.widgetVisit]
        pending = nil
        if let currentID, let currentVisible {
            events.append(currentVisible ? .currentVisible : .currentOutside)
            if !currentVisible { pending = (currentID, now) }
        }
        if hint { events.append(.hintAvailable) }
        else if plan { events.append(.planAvailable) }
        return events
    }

    /// Capture the same card becoming visible once, not why the list moved.
    public mutating func becameVisible(_ id: String, at now: Date) -> Bool {
        guard let pending, pending.id == id else { return false }
        self.pending = nil
        return (0...30).contains(now.timeIntervalSince(pending.start))
    }
}
