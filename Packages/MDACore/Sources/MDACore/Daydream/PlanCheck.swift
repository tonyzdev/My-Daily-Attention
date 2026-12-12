import Foundation
import GRDB

/// Deterministic self-check for a generated plan.
public enum PlanCheck {
    /// Where and how long blocks may go. "HH:MM" counts from `t0` (midnight of the plan's date); hours past 24 are the
    /// small hours of the next date, so a night owl's day fits.
    public struct Rules: Sendable, Equatable {
        public var t0: Double
        /// Absolute bounds: not before now or the expected wake, not after the expected sleep.
        public var windowStart: Double
        public var windowEnd: Double
        /// One focus block at most this long (the personal baseline).
        public var maxFocusBlock: Double
        /// Deep focus per day.
        public var maxDeep: Double
        public init(t0: Double, windowStart: Double, windowEnd: Double, maxFocusBlock: Double, maxDeep: Double = FocusBaseline.maxDeepPerDay) {
            self.t0 = t0; self.windowStart = windowStart; self.windowEnd = windowEnd; self.maxFocusBlock = maxFocusBlock; self.maxDeep = maxDeep
        }
        /// "HH:MM–HH:MM" in the plan's own clock (hours may pass 24).
        public var windowText: String { "\(PlanCheck.hhmm(windowStart - t0))–\(PlanCheck.hhmm(windowEnd - t0))" }
    }

    public static func hhmm(_ s: Double) -> String { String(format: "%02d:%02d", Int(s) / 3600, Int(s) % 3600 / 60) }

    /// "HH:MM" → seconds from the plan date's midnight. Hours 0–47 (past 24 = the next date's small hours).
    public static func seconds(_ s: String) -> Double? {
        let p = s.split(separator: ":")
        guard p.count == 2, let h = Int(p[0]), let m = Int(p[1]), (0..<48).contains(h), (0..<60).contains(m) else { return nil }
        return Double(h * 3600 + m * 60)
    }

    /// The user is already up in a newer period than the one a run reviewed (a catch-up, a late or backfill run): the
    /// plan is for the rest of that period, not for the one after the next sleep.
    public static func plansCurrent(state: SecretaryState?, runPeriodStart: Date?) -> Bool {
        guard let s = state, let r = runPeriodStart, !s.period.isCalendar else { return false }
        return s.presence != .asleep && s.period.start > r
    }

    /// Which period a review's plan is for (its label and the midnight its HH:MM count from) and its window.
    public struct Target: Sendable, Equatable { public var day: String; public var t0: Double; public var rules: Rules; public var current: Bool }

    /// `next`: the label/midnight to use when there is no rhythm to go by (the calendar date after the run's day).
    public static func target(now: Date, state: SecretaryState?, runPeriodStart: Date, baselineMin: Int, waking: Bool,
                              next: (day: String, t0: Double)) -> Target {
        if let state, let rhythm = state.deskRhythm {
            let t0 = max(next.t0,TodayReader.dayStart(for:now).unix)
            let earliest = max(t0, now.unix)
            let learned = rhythm.regularHours.map { t0+Double($0)*3600 }.first { $0 >= earliest }
            let working = state.presence == .atComputer && now.unix >= t0
            let start = working ? earliest : max(earliest, learned ?? (t0+6*3600))
            let rules = Rules(t0:t0,windowStart:start,windowEnd:t0+86400,maxFocusBlock:Double(baselineMin)*60)
            return Target(day:DayKey.string(for:Date(timeIntervalSince1970:t0)),t0:t0,rules:rules,current:now.unix >= t0)
        }
        if waking, plansCurrent(state: state, runPeriodStart: runPeriodStart), let s = state {
            let from = max(now, s.period.start)
            let t0 = TodayReader.dayStart(for: from).unix
            return Target(day: s.period.day, t0: t0, rules: rules(t0: t0, now: now, state: s, baselineMin: baselineMin, runPeriodStart: runPeriodStart),
                          current: true)
        }
        let (day, t0): (String, Double) = {
            if waking, let w = state?.expectedWake, w > now { return (DayKey.string(for: w), TodayReader.dayStart(for: w).unix) }
            return next
        }()
        return Target(day: day, t0: t0, rules: rules(t0: t0, now: now, state: state, baselineMin: baselineMin, runPeriodStart: runPeriodStart),
                      current: false)
    }

    /// The window for planning the next day: from max(now, expected wake) to the expected sleep (medians of recent days).
    /// Without enough history: from max(now, 06:00 of the plan date) for 18 h. When the user is already up in a newer
    /// period than `runPeriodStart` (see `plansCurrent`): from max(now, that period's wake) to its expected sleep.
    public static func rules(t0: Double, now: Date, state: SecretaryState?, baselineMin: Int, runPeriodStart: Date? = nil) -> Rules {
        if let s = state, plansCurrent(state: s, runPeriodStart: runPeriodStart) {
            let start = max(now.unix, s.period.start.unix)
            var end = s.expectedSleep?.unix ?? s.medianAwake.map { s.period.start.unix + $0 } ?? s.period.start.unix + 16 * 3600
            // Up later than usual: at least 2 h ahead.
            end = min(max(end, start + 2 * 3600), t0 + 47 * 3600)
            return Rules(t0: t0, windowStart: start, windowEnd: end, maxFocusBlock: Double(baselineMin) * 60)
        }
        let fallbackStart = max(now.unix, t0 + 6 * 3600)
        var start = fallbackStart, end = t0 + 24 * 3600
        if let s = state, let awake = s.medianAwake {
            if let w = s.expectedWake?.unix {
                start = max(now.unix, w)
                end = w + awake
            }
        }
        end = min(end, t0 + 47 * 3600)
        if end - start < 3600 { start = fallbackStart; end = max(t0 + 24 * 3600, fallbackStart + 6 * 3600) }
        return Rules(t0: t0, windowStart: start, windowEnd: end, maxFocusBlock: Double(baselineMin) * 60)
    }

    public static func validate(_ blocks: [DaydreamPlan.Block], active: Set<String>, fixed: [TodayReader.Interval], rules r: Rules) -> [String] {
        var problems: [String] = []
        var kept: [(Double, Double, String)] = []
        var deep = 0.0
        for b in blocks {
            let tag = "\(b.start)–\(b.end)「\(b.title)」"
            guard let a = seconds(b.start), let e = seconds(b.end) else { problems.append("\(tag) 时间格式不对"); continue }
            if r.t0 + a < r.windowStart - 59 { problems.append("\(tag) 早于可排的起点 \(hhmm(r.windowStart - r.t0))（现在或预计醒来）") }
            if r.t0 + e > r.windowEnd + 59 { problems.append("\(tag) 晚于预计入睡 \(hhmm(r.windowEnd - r.t0))") }
            if e - a < 15 * 60 { problems.append("\(tag) 不足 15 分钟或结束早于开始") }
            if !active.contains(b.sphere_id) { problems.append("\(tag) 的 sphere_id 不是活跃工作线") }
            if let o = kept.first(where: { $0.0 < e && a < $0.1 }) { problems.append("\(tag) 和 \(o.2) 重叠") }
            if fixed.contains(where: { $0.start < e && a < $0.end }) { problems.append("\(tag) 和已固定的块重叠") }
            if b.is_focus, e - a > r.maxFocusBlock + 59 { problems.append("\(tag) 专注 \(Int((e - a) / 60)) 分钟，超过用户的单块上限 \(Int(r.maxFocusBlock / 60)) 分钟") }
            if b.is_focus { deep += max(0, e - a) }
            kept.append((a, e, tag))
        }
        if deep > r.maxDeep + 59 { problems.append("深度专注合计 \(String(format: "%.1f", deep / 3600)) 小时，超过 \(Int(r.maxDeep / 3600)) 小时") }
        return problems
    }

    /// Last resort after the retry: keep blocks that pass on their own, in order, without overlaps. A focus block
    /// over the personal limit, or past the day's deep-focus total, stays as shallow work.
    public static func sanitize(_ blocks: [DaydreamPlan.Block], active: Set<String>, fixed: [TodayReader.Interval], rules r: Rules) -> [DaydreamPlan.Block] {
        var out: [DaydreamPlan.Block] = []
        var deep = 0.0
        for b in blocks {
            guard let a = seconds(b.start), let e = seconds(b.end), r.t0 + a >= r.windowStart - 59, r.t0 + e <= r.windowEnd + 59,
                  e - a >= 15 * 60, active.contains(b.sphere_id),
                  !fixed.contains(where: { $0.start < e && a < $0.end }),
                  !out.contains(where: { seconds($0.start)! < e && a < seconds($0.end)! }) else { continue }
            var c = b
            if c.is_focus, e - a > r.maxFocusBlock + 59 || deep + e - a > r.maxDeep + 59 { c.is_focus = false }
            if c.is_focus { deep += e - a }
            out.append(c)
        }
        return out
    }
}
