import Foundation
import MDACore
import Observation

struct TimelineScroll: Equatable {
    enum Kind: Equatable { case now, top, bottom }
    var token: Int
    var kind: Kind
}

/// Owns selection, adjacent day labels and scroll requests independently of today's live snapshot.
@MainActor @Observable
final class TimelineBrowser {
    /// 0 = today, -1 = yesterday, +1 = tomorrow (plan only).
    private(set) var viewOffset = 0
    private(set) var viewSnapshot: TodaySnapshot?
    private(set) var earliestDayStart: Date?
    private(set) var timelineScroll = TimelineScroll(token: 0, kind: .now)
    /// Direction of the last switch (-1 came from the top, +1 from the bottom) for the slide-in.
    private(set) var lastShift = 0

    private var neighborKey = ""
    private(set) var neighborDays: (prev: String?, next: String?) = (nil, nil)

    func canGoBack(today: TodaySnapshot?) -> Bool {
        guard let first = earliestDayStart, let s = viewOffset == 0 ? today : viewSnapshot else { return false }
        return s.dayStart > first
    }

    func refresh(db: AppDatabase, now t: Date, today: TodaySnapshot?) async {
        if earliestDayStart == nil || viewOffset != 0 {
            earliestDayStart = try? await db.writer.read { db -> Date in
                guard let first = try Double.fetchOne(db, sql: "SELECT min(start_at) FROM activity_segments") else { return try TodayReader.period(db, for: t).start }
                return try TodayReader.period(db, for: Date(timeIntervalSince1970: first)).start
            }
            let offset = viewOffset
            if offset != 0, let s = await loadDay(offset, db: db, now: t), viewOffset == offset, s != viewSnapshot { viewSnapshot = s }
        }
        await updateNeighbors(db: db, now: t, today: today)
    }

    private func updateNeighbors(db: AppDatabase, now n: Date, today: TodaySnapshot?) async {
        let off = viewOffset
        let key = "\(off)|\((off == 0 ? today : viewSnapshot)?.day ?? "")"
        guard key != neighborKey else { return }
        neighborKey = key
        let days = try? await db.writer.read { db -> (String?, String?) in
            (try WakingPeriods.period(db, offset: off - 1, from: n)?.day, try WakingPeriods.period(db, offset: off + 1, from: n)?.day)
        }
        guard key == neighborKey, viewOffset == off else { return }
        if days == nil { neighborKey = "" }
        neighborDays = days ?? (nil, nil)
    }

    func shift(_ d: Int, db: AppDatabase, now: Date, today: TodaySnapshot?) async {
        guard d < 0 ? canGoBack(today: today) : viewOffset < 1 else { return }
        let token = timelineScroll.token
        let n = viewOffset + d
        let s = n == 0 ? nil : await loadDay(n, db: db, now: now)
        guard token == timelineScroll.token, n == 0 || s != nil else { return }
        lastShift = d
        viewSnapshot = s
        viewOffset = n
        timelineScroll = TimelineScroll(token: timelineScroll.token + 1, kind: n == 0 ? .now : d < 0 ? .bottom : .top)
        await updateNeighbors(db: db, now: now, today: today)
    }

    func resetBoundary() {
        earliestDayStart = nil
        neighborDays = (nil,nil)
        goToday()
    }

    func goToday() {
        neighborKey = ""
        guard viewOffset != 0 else { return }
        lastShift = viewOffset < 0 ? 1 : -1
        viewOffset = 0; viewSnapshot = nil
        timelineScroll = TimelineScroll(token: timelineScroll.token + 1, kind: .now)
    }

    private func loadDay(_ off: Int, db: AppDatabase, now n: Date) async -> TodaySnapshot? {
        // Past day: as of its end. Future day: its first second (plan only, no actual yet).
        return try? await db.writer.read { db -> TodaySnapshot? in
            guard let p = try WakingPeriods.period(db, offset: off, from: n) else { return nil }
            let t = off < 0 ? min(p.upper, n).addingTimeInterval(-1) : p.start.addingTimeInterval(1)
            return try TodayReader.snapshot(db, now: t, period: p)
        }
    }
}
