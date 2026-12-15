import Foundation
import GRDB

/// "字幕" for one day as the user can read it: the same lines the AI sees (recomputed from raw segments + OCR),
/// each with the attribution currently in effect at its midpoint (daydream > quick > live rule).
public struct SubtitleLogRow: Sendable, Equatable, Identifiable {
    public var id: Int
    public var start: Date
    public var end: Date
    public var text: String
    public var sphereName: String?
    public var colorToken: String?
    public var isAway: Bool
    public var source: String?
    public var app: String?
    public var excluded: Bool = false
    public var activityKind: ActivityKind? = nil
    public var kindDetail: String? = nil
    public var earlierEstimate: String? = nil
}

public enum SubtitleLog {
    public static func day(_ db: Database, dayStart: Date, now: Date) throws -> [SubtitleLogRow] {
        try day(db, period: try TodayReader.period(db, for: dayStart, now: now), now: now)
    }

    public static func day(_ db: Database, period: DayPeriod, now: Date) throws -> [SubtitleLogRow] {
        let d0 = period.start.unix, d1 = period.upper.unix
        let to = min(d1, now.unix)
        guard to > d0 else { return [] }
        let lines = try Daydream.dayLines(db, from: d0, to: to)
        let snap = try TodayReader.timeline(db, now: Date(timeIntervalSince1970: to - 1), period: period)
        let names = snap.lineNames
        // Compare the two effective estimates, including the same local evidence
        // on both sides. A live-tail heuristic is not a second AI judgement.
        let earlier = snap.actual.contains(where:{$0.source == "daydream"})
            ? try TodayReader.activity(db,period:period,now:Date(timeIntervalSince1970:to-1),allSpheres:snap.allSpheres,includeDaydream:false).resolved
            : []
        let excluded = try AttentionRules.privateApps(db)
        return lines.map { l in
            let mid = (l.start + l.end) / 2
            let b = snap.actual.first { $0.start.unix <= mid && mid < $0.end.unix }
            let away = l.text.hasPrefix("【离开")
            var source = b?.source
            if let sphere = l.record?.activity?.codex_sphere_id, b?.sphereId == sphere,
               source != "skydive", source != "user", source != "private_app", source != "claim" { source = "codex_workspace" }
            var estimate: String?
            if !away, source == "daydream", let b,
               let prior=earlier.first(where:{$0.0.start <= mid && mid < $0.0.end}),
               prior.1=="ai_quick",prior.0.sphereId != b.sphereId {
                estimate=prior.0.sphereId.flatMap{names[$0]} ?? prior.0.activityKind?.label ?? "未归线"
            }
            var detail: String?
            if b?.activityKind == .unknown, let bundle = l.record?.activity?.bundle_id {
                if LarkNavigation.isLark(bundle) { detail = "飞书会话未确认" }
                if bundle == CodexWorkspace.bundle { detail = "Codex 工作区未确认" }
                if bundle == WindowSnapshot.desktopBundle { detail = "没有可见的前台窗口" }
            }
            return SubtitleLogRow(id: l.i, start: Date(timeIntervalSince1970: l.start), end: Date(timeIntervalSince1970: l.end),
                                  text: l.text, sphereName: away ? nil : b?.sphereId.flatMap { names[$0] },
                                  colorToken: away ? nil : b?.colorToken, isAway: away, source: source,
                                  app: l.record?.activity?.app, excluded: excluded.contains(l.record?.activity?.app ?? ""), activityKind:b?.activityKind, kindDetail:detail, earlierEstimate:estimate)
        }
    }
}
