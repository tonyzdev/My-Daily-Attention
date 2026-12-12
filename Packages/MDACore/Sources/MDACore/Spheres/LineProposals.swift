import Foundation
import GRDB

/// Where a new line gets proposed (paste tidy, daytime and nightly attribution). A name the user rejected before
/// (same or similar) is not proposed again until there is clearly new activity on it since the rejection: at least
/// `minNewSeconds` (overlaps counted once, so a nightly recompute of the same stretch adds nothing) spread over at
/// least `minPeriods` waking periods. Until then that activity is kept as `held` events on the rejected line.
/// A line rejected with "别再提" is never proposed again. A re-proposal says when it was rejected and what is new.
public enum LineProposals {
    public static let minNewSeconds: Double = 30 * 60
    public static let minPeriods = 2
    /// A paste naming the topic counts as this much activity (it has no duration of its own).
    public static let pasteSeconds: Double = 10 * 60
    /// Dice similarity of the names' character bigrams at or above which two names are the same line.
    public static let similarity = 0.65

    struct Rejected { var id: String; var name: String; var at: Double; var forever: Bool }

    /// The line `name` stands for: an existing open line of that name, a new proposal, or nil when it is held back.
    /// `start`/`end` is the activity behind the proposal (a paste: its time).
    public static func propose(_ db: Database, name: String, start: Double, end: Double, source: String, derivationID: String,
                               now: Date) throws -> String? {
        if let existing = try String.fetchOne(db, sql: "SELECT id FROM spheres WHERE name = ? AND status != 'archived'", arguments: [name]) {
            return existing
        }
        var payload = ["derivation_id": derivationID]
        if source == "activity" { payload["source"] = "activity" }
        let matches = try rejected(db).filter { similar($0.name, name) }
        if !matches.isEmpty {
            if matches.contains(where: \.forever) { return nil }
            let last = matches.max { $0.at < $1.at }!
            try SphereStore.event(db, last.id, "held", ["name": name, "start": "\(start)", "end": "\(max(end, start))",
                                                        "source": source, "derivation_id": derivationID], now)
            let (seconds, periods) = try evidence(db, sphere: last.id, since: last.at, now: now)
            guard seconds >= minNewSeconds, periods >= minPeriods else { return nil }
            payload["reproposal_of"] = last.id
            payload["rejected_at"] = "\(last.at)"
            payload["new_minutes"] = "\(Int(seconds / 60))"
            payload["periods"] = "\(periods)"
        }
        let s = Sphere(name: name, status: .proposed, now: now)
        try s.insert(db)
        try SphereStore.event(db, s.id, "proposed", payload, now)
        return s.id
    }

    /// Rejected proposals (archived without completion) with their latest rejection.
    static func rejected(_ db: Database) throws -> [Rejected] {
        try Row.fetchAll(db, sql: """
            SELECT s.id, s.name, max(e.at) AS at, max(e.payload LIKE '%"forever"%') AS forever
            FROM spheres s JOIN sphere_events e ON e.sphere_id = s.id AND e.event = 'rejected'
            WHERE s.status = 'archived' AND s.completed_at IS NULL GROUP BY s.id
            """).map { Rejected(id: $0["id"], name: $0["name"], at: $0["at"], forever: ($0["forever"] as Int? ?? 0) != 0) }
    }

    /// Held activity on a rejected line since its rejection: seconds (overlaps once) and waking periods touched.
    static func evidence(_ db: Database, sphere: String, since: Double, now: Date) throws -> (Double, Int) {
        let spans = try String.fetchAll(db, sql: "SELECT payload FROM sphere_events WHERE sphere_id = ? AND event = 'held' AND at >= ?",
                                        arguments: [sphere, since])
            .compactMap { p -> (Double, Double)? in
                guard let d = try? JSON.decode([String: String].self, p), let a = d["start"].flatMap(Double.init),
                      let b = d["end"].flatMap(Double.init) else { return nil }
                return d["source"] == "paste" ? (a, a + pasteSeconds) : (a, b)
            }.sorted { $0.0 < $1.0 }
        var merged: [(Double, Double)] = []
        for s in spans {
            if let l = merged.last, s.0 <= l.1 { merged[merged.count - 1].1 = max(l.1, s.1) } else { merged.append(s) }
        }
        let seconds = merged.reduce(0) { $0 + $1.1 - $1.0 }
        let waking = try WakingPeriods.mode(db) == .waking
        let periods = waking ? try WakingPeriods.all(db, now: max(now.unix, merged.last?.1 ?? 0)) : []
        let labels = Set(merged.map { s -> String in
            let t = Date(timeIntervalSince1970: s.0)
            if waking, let p = periods.last(where: { $0.start <= t }) { return p.day }
            return DayKey.string(for: t)
        })
        return (seconds, labels.count)
    }

    /// Same line: equal after dropping case, spaces and punctuation; one contains the other (≥ 4 characters);
    /// or character bigrams overlap with Dice ≥ `similarity`.
    public static func similar(_ a: String, _ b: String) -> Bool {
        func norm(_ s: String) -> [Character] { Array(s.lowercased().filter { $0.isLetter || $0.isNumber }) }
        let x = norm(a), y = norm(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        let (short, long) = x.count <= y.count ? (x, y) : (y, x)
        if short.count >= 4, String(long).contains(String(short)) { return true }
        func bigrams(_ c: [Character]) -> [String: Int] {
            guard c.count >= 2 else { return [:] }
            var m: [String: Int] = [:]
            for i in 0..<(c.count - 1) { m[String(c[i...i + 1]), default: 0] += 1 }
            return m
        }
        let bx = bigrams(x), by = bigrams(y)
        let shared = bx.reduce(0) { $0 + min($1.value, by[$1.key] ?? 0) }
        let total = bx.values.reduce(0, +) + by.values.reduce(0, +)
        return total > 0 && 2 * Double(shared) / Double(total) >= similarity
    }

    /// "你 12-09 拒绝过 · 之后又有 45m，跨 2 个清醒期" for a re-proposal; nil otherwise.
    public static func note(_ db: Database, sphere: String) throws -> String? {
        guard let p = try String.fetchOne(db, sql: "SELECT payload FROM sphere_events WHERE sphere_id = ? AND event = 'proposed' ORDER BY at DESC LIMIT 1",
                                          arguments: [sphere]),
              let d = try? JSON.decode([String: String].self, p), d["reproposal_of"] != nil,
              let at = d["rejected_at"].flatMap(Double.init) else { return nil }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = DayKey.timeZone; f.dateFormat = "MM-dd"
        return "你 \(f.string(from: Date(timeIntervalSince1970: at))) 拒绝过 · 之后又有 \(d["new_minutes"] ?? "?")m，跨 \(d["periods"] ?? "?") 个清醒期"
    }
}
