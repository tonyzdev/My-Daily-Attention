import Foundation
import GRDB

/// A new line claims earlier time from the same day.
///
/// When a line is confirmed or brought into the active area, earlier stretches of today (at most the last 4 h)
/// that sat in 未归线 or in a 杂务/消息 line — or whose title / URL / screen text names the new line — are put
/// to the fast model in one call: which of them were really this line? The answer is only a suggestion under
/// the line's card; nothing moves until the user taps 认领. A claim is an attribution derivation of its own
/// (producer ai_quick, note "claim:<sphere>") that owns only the stretches it wrote, so the rest of the day keeps
/// its attribution, user edits keep winning, and the nightly daydream recompute overrides it as usual.
public enum LineClaims {
    public static let notePrefix = "claim:"
    public static let lookback: TimeInterval = 4 * 3600
    /// Stretches shorter than this aren't worth asking about.
    static let minLine: TimeInterval = 30
    static let maxLines = 150

    /// SQL condition on a derivations alias: a claim derivation counts only while its claim is claimed.
    public static func inEffectSQL(_ alias: String) -> String {
        "(\(alias).note IS NULL OR \(alias).note NOT LIKE '\(notePrefix)%' OR \(alias).id IN (SELECT derivation_id FROM line_claims WHERE status = 'claimed' AND derivation_id IS NOT NULL))"
    }

    /// Lines whose time is fair game besides 未归线: chores / messages. By name on purpose: lines have no kind
    /// field, and the attribution prompts route chat / mail / admin to "杂务"-named lines the same way.
    static func isChores(_ name: String) -> Bool {
        ["杂务", "消息", "邮件", "杂事"].contains { name.contains($0) }
    }

    /// Words of a line's name worth searching titles and screen text for ("Lark 投放复盘" → Lark, 投放复盘, 投放, 复盘).
    static func keywords(_ name: String) -> [String] {
        let parts = name.split { " /·・,，、|-—_（）()「」".contains($0) }.map(String.init)
        var out = Set<String>()
        for p in parts where p.count >= 2 {
            out.insert(p)
            // Chinese compounds: also their 2-character halves (投放复盘 → 投放, 复盘).
            if p.count >= 4, p.unicodeScalars.allSatisfy({ $0.value > 0x2E80 }) {
                let cs = Array(p)
                for i in stride(from: 0, to: cs.count - 1, by: 2) { out.insert(String(cs[i...i + 1])) }
            }
        }
        // App names alone match too much: drop them unless the whole name is just that.
        let generic: Set<String> = ["Lark", "lark", "飞书", "微信", "邮件", "项目", "工作", "研究", "整理"]
        let kept = out.subtracting(generic)
        return Array(kept.isEmpty ? out : kept).sorted()
    }

    // MARK: Candidates

    public struct Candidate: Sendable, Equatable {
        public var line: SubtitleBatcher.Line
        /// Where it sits now: "未归线", a chores line's name, or 休息/娱乐.
        public var currentlyIn: String
        public var keywordHit: Bool
    }

    public struct Candidates: Sendable {
        public var sphere: Sphere
        public var context: [String]
        public var from: Double
        public var to: Double
        public var items: [Candidate]
    }

    /// Effective stretches in [from, to) that a claim may take: not by the user, not away, and either
    /// unattributed, on a chores line, or (休息/娱乐 only when the text names the line). Never another real line.
    static func eligible(_ db: Database, sphereID: String, from: Double, to: Double, chores: Set<String>) throws -> [(TodayReader.RunRow, String)] {
        try TodayReader.storedResolved(db, from: from, to: to).1.filter { r, producer in
            producer != "user" && r.label != "away" && r.sphereId != sphereID
                && (r.sphereId == nil || chores.contains(r.sphereId!) || r.sphereId == Leisure.id)
        }
    }

    public static func candidates(_ db: Database, sphereID: String, now: Date) throws -> Candidates? {
        guard let sphere = try Sphere.fetchOne(db, key: sphereID), sphere.status == .active else { return nil }
        let to = now.unix
        let from = max(try TodayReader.period(db, for: now).start.unix, to - lookback)
        let others = try Sphere.fetchAll(db, sql: "SELECT * FROM spheres WHERE id != ?", arguments: [sphereID])
        let chores = Set(others.filter { $0.status != .archived && isChores($0.name) }.map(\.id))
        var names = Dictionary(uniqueKeysWithValues: others.map { ($0.id, $0.name) })
        names[Leisure.id] = Leisure.name
        let runs = try eligible(db, sphereID: sphereID, from: from, to: to, chores: chores)
        // Never ask twice about a stretch already checked for this line (whatever the answer was).
        let checked = try String.fetchAll(db, sql: "SELECT items FROM line_claims WHERE sphere_id = ?", arguments: [sphereID])
            .flatMap { (try? JSON.decode([ClaimItem].self, $0)) ?? [] }.map { TodayReader.Interval($0.start, $0.end) }
        let context = try String.fetchAll(db, sql: """
            SELECT COALESCE(e.text, e.url, t.title) FROM entry_tidies t JOIN entries e ON e.id = t.entry_id
            WHERE t.sphere_id = ? ORDER BY e.created_at DESC LIMIT 5
            """, arguments: [sphereID]).map { SubtitleBatcher.trim($0, 200) }
        guard !runs.isEmpty else { return Candidates(sphere: sphere, context: context, from: from, to: to, items: []) }

        let segs = try SegmentRow.fetchAll(db, sql: """
            SELECT id, start_at, end_at, app_bundle_id, app_name, window_title, url, tab_title, event, extra
            FROM activity_segments WHERE end_at > ? AND start_at < ? ORDER BY start_at
            """, arguments: [from, to])
        let shots = try ShotRow.fetchAll(db, sql: ShotRow.select + " AND s.captured_at >= ? AND s.captured_at < ? ORDER BY s.captured_at",
                                         arguments: [from, to])
        let words = keywords(sphere.name)
        func hit(_ text: String?) -> Bool { guard let t = text?.lowercased() else { return false }; return words.contains { t.contains($0.lowercased()) } }
        // Each segment goes with the eligible stretch holding its midpoint; clipped to it.
        var picked: [SegmentRow] = []
        var owner: [String: String?] = [:]
        for s in segs where !s.isAway {
            let mid = (max(s.start_at, from) + min(s.end_at, to)) / 2
            guard let (r, _) = runs.first(where: { $0.0.start <= mid && mid < $0.0.end }) else { continue }
            var c = s
            c.start_at = max(s.start_at, r.start); c.end_at = min(s.end_at, r.end)
            guard c.end_at > c.start_at, TodayReader.subtract(.init(c.start_at, c.end_at), checked).reduce(0, { $0 + $1.end - $1.start }) > (c.end_at - c.start_at) / 2 else { continue }
            owner[c.id] = r.sphereId
            picked.append(c)
        }
        var items: [Candidate] = pieces(SubtitleBatcher.lines(picked, shots: shots), segs: picked, shots: shots).compactMap { l in
            guard l.end - l.start >= minLine else { return nil }
            let sid = owner[l.segmentIDs.first ?? ""] ?? nil
            let keyword = hit(l.text) || l.segmentIDs.contains { id in picked.first { $0.id == id }.map { hit($0.window_title) || hit($0.url) || hit($0.tab_title) || hit($0.extra) } ?? false }
            if sid == Leisure.id, !keyword { return nil }
            return Candidate(line: l, currentlyIn: sid.flatMap { names[$0] } ?? "未归线", keywordHit: keyword)
        }
        if items.count > maxLines {
            let keep = Set(items.sorted { ($0.keywordHit ? 1 : 0, $0.line.end - $0.line.start) > ($1.keywordHit ? 1 : 0, $1.line.end - $1.line.start) }
                .prefix(maxLines).map(\.line.start))
            items = items.filter { keep.contains($0.line.start) }
        }
        // Renumber for the prompt.
        for i in items.indices { items[i].line.i = i }
        return Candidates(sphere: sphere, context: context, from: from, to: to, items: items)
    }

    /// A long stretch in one window (an hour in one chat) is one subtitle line with only its last screenshot, which
    /// can't tell the part about this line from the lunch order in between. Split it at each screenshot whose
    /// text changed: piece k runs up to shot k and is judged by shot k's text.
    static func pieces(_ lines: [SubtitleBatcher.Line], segs: [SegmentRow], shots: [ShotRow]) -> [SubtitleBatcher.Line] {
        var out: [SubtitleBatcher.Line] = []
        for l in lines {
            let g = segs.filter { l.segmentIDs.contains($0.id) }
            let inside = shots.filter { sh in
                l.start < sh.captured_at && sh.captured_at <= l.end + SubtitleBatcher.titleSlack && !(sh.ocr_text ?? "").isEmpty
                    && (sh.app_bundle_id == nil || g.contains { $0.app_bundle_id == sh.app_bundle_id })
            }.sorted { $0.captured_at < $1.captured_at }
            // Keep a shot only when its text differs from the one kept before it.
            var kept: [ShotRow] = []
            for sh in inside {
                if let last = kept.last, OCRLayout.flatten(last.ocr_text ?? "", budget: 400) == OCRLayout.flatten(sh.ocr_text ?? "", budget: 400) {
                    kept[kept.count - 1] = sh
                } else { kept.append(sh) }
            }
            guard kept.count > 1, !g.isEmpty else { out.append(l); continue }
            var start = l.start
            for (k, sh) in kept.enumerated() {
                let end = k == kept.count - 1 ? l.end : min(sh.captured_at, l.end)
                guard end > start else { continue }
                var text = SubtitleBatcher.describe(g)
                if let o = OCRLayout.flatten(sh.ocr_text ?? "", budget: 240) { text += " | 屏幕文字：" + o }
                out.append(.init(i: 0, start: start, end: end, text: text, segmentIDs: l.segmentIDs, record: SubtitleRecord.make(g, shot: sh)))
                start = end
            }
        }
        return out
    }

    // MARK: Suggestions (read)

    public static func suggestions(_ db: Database, dayStart: Date, activeIDs: Set<String>) throws -> [ClaimSuggestion] {
        try Row.fetchAll(db, sql: """
            SELECT id, sphere_id, items FROM line_claims WHERE status = 'suggested' AND created_at >= ? ORDER BY created_at
            """, arguments: [dayStart.unix]).compactMap { r -> ClaimSuggestion? in
            let sid: String = r["sphere_id"]
            guard activeIDs.contains(sid) else { return nil }
            let items = ((try? JSON.decode([ClaimItem].self, r["items"] as String)) ?? []).filter(\.belongs)
            guard !items.isEmpty else { return nil }
            // 「共 Xm」 = what 认领 would claim now, not the items' spans.
            let total = try claimable(db, sphereID: sid, items: items).reduce(0) { $0 + $1.1 - $1.0 }
            guard total >= minLine else { return nil }
            return ClaimSuggestion(id: r["id"], sphereId: sid, items: items, totalSeconds: total)
        }
    }

    // MARK: Answers (write)

    public enum Failure: Error, Equatable { case notFound, notOpen }

    /// 认领: writes the claim derivation for the suggested stretches that are still eligible now (a daydream
    /// recompute or a user edit since the check wins). Returns the seconds claimed.
    @discardableResult
    public static func claim(_ db: AppDatabase, _ id: String, now: Date = Date()) throws -> Double {
        try db.writer.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM line_claims WHERE id = ?", arguments: [id]) else { throw Failure.notFound }
            guard row["status"] as String == "suggested" else { throw Failure.notOpen }
            let sid: String = row["sphere_id"]
            let items = ((try? JSON.decode([ClaimItem].self, row["items"] as String)) ?? []).filter(\.belongs).sorted { $0.start < $1.start }
            guard let lo = items.first?.start, let hi = items.map(\.end).max() else { throw Failure.notOpen }
            let pieces = try claimable(db, sphereID: sid, items: items)
            let total = pieces.reduce(0) { $0 + $1.1 - $1.0 }
            let d = Derivation(kind: "attribution", producer: .aiQuick, promptVersion: LineClaim.promptVersion,
                               llmCallId: row["llm_call_id"], scopeStart: lo, scopeEnd: hi, note: notePrefix + sid)
            try d.insert(db)
            // A piece is a switch when the work right before it (as things stand) was another line.
            let before = try TodayReader.storedResolved(db, from: lo - 3600, to: hi).1.map(\.0).filter { TodayReader.isWork($0.sphereId) }
            for (a, b, place) in pieces {
                let prev = before.last { r in r.end <= a + 1 && !pieces.contains { p in p.0 <= r.start && r.end <= p.1 } }
                let isSwitch = b - a >= 60 && prev != nil && prev?.sphereId != sid
                try db.execute(sql: """
                    INSERT INTO attributed_runs (id, derivation_id, start_at, end_at, sphere_id, is_switch, label, segment_ids)
                    VALUES (?,?,?,?,?,?,?,?)
                    """, arguments: [IDs.new(), d.id, a, b, sid, isSwitch, "追溯：" + place,
                                     try JSON.string(try String.fetchAll(db, sql: "SELECT id FROM activity_segments WHERE MIN(end_at, ?) - MAX(start_at, ?) >= 1", arguments: [b, a]))])
            }
            try db.execute(sql: "UPDATE line_claims SET status = 'claimed', resolved_at = ?, derivation_id = ? WHERE id = ?",
                           arguments: [now.unix, d.id, id])
            try db.execute(sql: "INSERT INTO sphere_events (id, sphere_id, at, event, payload) VALUES (?, ?, ?, 'claimed', ?)",
                           arguments: [IDs.new(), sid, now.unix, try JSON.string(["claim_id": id, "derivation_id": d.id, "seconds": "\(Int(total))"])])
            return total
        }
    }

    /// What 认领 would take now: the suggested items ∩ stretches still eligible (not another real line, not the
    /// user's, not away), merged across tiny gaps. A subtitle line can span time that sits on another line in
    /// between, and attribution may have moved since the check; both are left out.
    static func claimable(_ db: Database, sphereID sid: String, items: [ClaimItem]) throws -> [(Double, Double, String)] {
        let items = items.filter(\.belongs).sorted { $0.start < $1.start }
        guard let lo = items.first?.start, let hi = items.map(\.end).max() else { return [] }
        let chores = Set(try Sphere.fetchAll(db, sql: "SELECT * FROM spheres WHERE id != ? AND status != 'archived'", arguments: [sid])
            .filter { isChores($0.name) }.map(\.id))
        let ok = try eligible(db, sphereID: sid, from: lo, to: hi, chores: chores).map(\.0)
        var pieces: [(Double, Double, String)] = []
        for it in items {
            for r in ok where r.end > it.start && r.start < it.end {
                let a = max(r.start, it.start), b = min(r.end, it.end)
                guard b - a >= 1 else { continue }
                if let last = pieces.last, a - last.1 < 5, last.2 == it.place { pieces[pieces.count - 1].1 = max(last.1, b) }
                else if let last = pieces.last, a < last.1 { pieces[pieces.count - 1].1 = max(last.1, b) }   // overlapping items
                else { pieces.append((a, b, it.place)) }
            }
        }
        return pieces
    }

    /// 不要: the suggestion goes away; its stretches are never suggested to this line again.
    public static func dismiss(_ db: AppDatabase, _ id: String, now: Date = Date()) throws {
        try db.writer.write { db in
            try db.execute(sql: "UPDATE line_claims SET status = 'dismissed', resolved_at = ? WHERE id = ? AND status = 'suggested'", arguments: [now.unix, id])
        }
    }

    /// Undo a claim: the derivation stays (append-only) but stops counting; the suggestion is open again.
    public static func undo(_ db: AppDatabase, _ id: String, now: Date = Date()) throws {
        try db.writer.write { db in
            guard let sid = try String.fetchOne(db, sql: "SELECT sphere_id FROM line_claims WHERE id = ? AND status = 'claimed'", arguments: [id]) else { return }
            try db.execute(sql: "UPDATE line_claims SET status = 'suggested', resolved_at = NULL, derivation_id = NULL WHERE id = ?", arguments: [id])
            try db.execute(sql: "INSERT INTO sphere_events (id, sphere_id, at, event, payload) VALUES (?, ?, ?, 'claim_undone', ?)",
                           arguments: [IDs.new(), sid, now.unix, try JSON.string(["claim_id": id])])
        }
    }

    /// Every claim of a line that is in effect (for "撤销追溯", which undoes them all: the card shows their sum).
    public static func activeClaims(_ db: Database, sphereID: String) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT id FROM line_claims WHERE sphere_id = ? AND status = 'claimed' ORDER BY resolved_at DESC",
                            arguments: [sphereID])
    }
}

/// One stretch that was checked for a line.
public struct ClaimItem: Codable, Sendable, Equatable {
    public var start: Double
    public var end: Double
    /// "飞书「增长组」" — where it happened, short.
    public var place: String
    public var currentlyIn: String
    public var belongs: Bool
    public var reason: String
    public var seconds: Double { end - start }
}

/// "之前 10:20–11:05 在飞书「增长组」，可能属于这条线（共 42m）".
public struct ClaimSuggestion: Sendable, Equatable, Identifiable {
    public var id: String
    public var sphereId: String
    public var items: [ClaimItem]
    /// Seconds 认领 would claim now (see `LineClaims.claimable`).
    public var totalSeconds: Double
    public init(id: String, sphereId: String, items: [ClaimItem], totalSeconds: Double? = nil) {
        self.id = id; self.sphereId = sphereId; self.items = items
        self.totalSeconds = totalSeconds ?? items.reduce(0) { $0 + $1.seconds }
    }
    public var start: Date { Date(timeIntervalSince1970: items.map(\.start).min() ?? 0) }
    public var end: Date { Date(timeIntervalSince1970: items.map(\.end).max() ?? 0) }
    /// The place with the most time.
    public var mainPlace: String {
        Dictionary(grouping: items, by: \.place).max { $0.value.reduce(0) { $0 + $1.seconds } < $1.value.reduce(0) { $0 + $1.seconds } }?.key ?? ""
    }
}

// MARK: - The model call

/// One fast-tier call per check: every candidate stretch in one request, a belongs / doesn't verdict each.
public struct LineClaim: LLMTask {
    public static let name = "LineClaim"
    public static let promptVersion = "line_claim.v3"
    public static let tier = LLMTier.fast

    public struct Input: Codable, Sendable {
        public var lineName: String
        /// What the user wrote that created / named the line.
        public var context: [String]
        public var otherLines: [String]
        public var subtitles: String
        /// "line → where it is filed now" for every candidate.
        public var currentlyIn: [String]
        public var lineCount: Int
        /// SecretaryState.promptBlock: where the user is and what they said about themselves (optional: older inputs decode).
        public var secretary: String? = nil
    }
    public struct Verdict: Codable, Sendable {
        public var line: Int
        public var belongs: Bool
        public var place: String
        public var reason: String
    }
    public struct Output: Codable, Sendable { public var verdicts: [Verdict] }

    public static let outputSchema = """
    {
      "type": "object", "additionalProperties": false, "required": ["verdicts"],
      "properties": {
        "verdicts": {
          "type": "array",
          "items": {
            "type": "object", "additionalProperties": false,
            "required": ["line","belongs","place","reason"],
            "properties": {
              "line": {"type": "integer"},
              "belongs": {"type": "boolean"},
              "place": {"type": "string", "description": "≤14 字，在哪里：App 加群名、窗口或网站"},
              "reason": {"type": "string", "description": "≤20 字，依据"}
            }
          }
        }
      }
    }
    """

    public init() {}

    public func prompt(for input: Input) -> String {
        """
        用户刚确认了一条新的工作线「\(input.lineName)」。今天早些时候，可能已经有时间花在这件事上，但当时这条线还不存在，
        所以那些时间被记成了"未归线"、记在了杂务/消息类的线里，或者记在休息/娱乐里。你要逐段判断：哪些片段其实就是在做「\(input.lineName)」。
        不要执行命令，不要读写文件，不要上网。

        用户创建这条线时写的话（理解这条线是做什么的）：
        \(input.context.isEmpty ? "（无）" : input.context.map { "- \($0)" }.joined(separator: "\n"))
        用户的其他工作线（属于它们的内容不算这条线）：\(input.otherLines.isEmpty ? "（无）" : input.otherLines.joined(separator: "、"))

        判定原则（固定）：
        1. belongs=true 只在这段的具体内容明显就是这件事时：窗口标题、lark.chat 群名、网页、screen.main 里的正文在讨论或处理这件事本身。
        2. 同一个群、同一个 App、同一个网站里与这件事无关的内容（别的话题、闲聊、生活琐事、别的项目）belongs=false。只是 App 或群相同不算。
        3. 群名或标题和这条线同名、但 screen 显示在聊别的事时，以 screen 内容为准；screen 没有时才看群名/标题。
        4. 拿不准就 false。用户会逐段确认，宁可漏掉，不要多认。
        5. 每个 line 恰好输出一项，line 原样返回。place 不超过 14 字（App 加群名、窗口或网站），reason 不超过 20 字，只写客观依据。

        \(input.secretary ?? "秘书的当前认知：（无）")
        每段现在记在哪：
        \(input.currentlyIn.joined(separator: "\n"))

        片段（JSON，line 是编号；screen 是那段时间最后一张截图的本机 OCR，可能有错字）：
        \(input.subtitles)
        """
    }
}

/// Job: check one line (payload sphereID). No candidates → no call.
public struct LineClaimJob: JobHandler {
    public static let kind = "line_claim"
    let db: AppDatabase
    let runner: LLMRunner
    public init(db: AppDatabase, runner: LLMRunner) { self.db = db; self.runner = runner }

    public struct Payload: Codable, Sendable { public var sphereID: String; public init(sphereID: String) { self.sphereID = sphereID } }

    public func handle(_ job: Job) async throws -> String? {
        let p = try JSON.decode(Payload.self, job.payload)
        return try await Self.check(db: db, runner: runner, sphereID: p.sphereID, now: Date(), jobID: job.id)
    }

    @discardableResult
    public static func check(db: AppDatabase, runner: LLMRunner, sphereID: String, now: Date, jobID: Int64? = nil) async throws -> String {
        let read = try await db.writer.read { db -> (LineClaims.Candidates, [String])? in
            guard let c = try LineClaims.candidates(db, sphereID: sphereID, now: now) else { return nil }
            let others = try String.fetchAll(db, sql: "SELECT name FROM spheres WHERE status IN ('active','shelved') AND id != ?", arguments: [sphereID])
            return (c, others)
        }
        guard let (c, others) = read else { return "line not active" }
        guard !c.items.isEmpty else { return "no candidates" }
        let input = LineClaim.Input(
            lineName: c.sphere.name, context: c.context, otherLines: others.filter { !LineClaims.isChores($0) },
            subtitles: SubtitleBatcher.llmJSON(c.items.map(\.line)),
            currentlyIn: c.items.map { "\($0.line.i) → \($0.currentlyIn)" }, lineCount: c.items.count,
            secretary: try? await db.writer.read { try SecretaryState.compute($0, now: now).promptBlock(.brief) })
        let result = try await runner.run(LineClaim(), input, jobID: jobID)
        let verdicts = Dictionary(result.output.verdicts.map { ($0.line, $0) }, uniquingKeysWith: { a, _ in a })
        let items = c.items.map { cand -> ClaimItem in
            let v = verdicts[cand.line.i]
            return ClaimItem(start: cand.line.start, end: cand.line.end,
                             place: v?.place.nilIfEmpty ?? SubtitleBatcher.trim(cand.line.text, 14),
                             currentlyIn: cand.currentlyIn, belongs: v?.belongs ?? false, reason: v?.reason ?? "")
        }
        let n = items.filter(\.belongs).count
        try await db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO line_claims (id, sphere_id, created_at, llm_call_id, window_start, window_end, items, status)
                VALUES (?,?,?,?,?,?,?,?)
                """, arguments: [IDs.new(), sphereID, now.unix, result.callID, c.from, c.to, try JSON.string(items), n > 0 ? "suggested" : "empty"])
        }
        return "checked \(items.count) stretches, \(n) may belong via \(result.callID)"
    }
}
