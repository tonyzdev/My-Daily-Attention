import Foundation
import GRDB
import Synchronization

/// One subtitle batch → continuous runs, each attributed to a work line, with switches marked.
/// The judging principles are fixed in the prompt (versioned) so results stay comparable over time;
/// raw subtitles are kept, so history can be recomputed when the principles change.
public struct SubtitleAttribution: LLMTask {
    public static let name = "SubtitleAttribution"
    public static let promptVersion = "subtitle_attribution.v12"
    public static let tier = LLMTier.fast

    public struct SphereRef: Codable, Sendable { public var id: String; public var name: String; public var status: String; public var parent_id: String? = nil }
    public struct LineRef: Codable, Sendable { public var i: Int; public var text: String }
    public struct Input: Codable, Sendable {
        public var batchID: String
        public var subtitles: String
        public var lineCount: Int
        public var spheres: [SphereRef]
        /// Where the previous batch ended, e.g. "注意力残留研究，已连续 23 分钟".
        public var previous: String?
        /// Recent attributions of the same app/site, as hints ("Xcode|MyDailyAttention → MDA 桌面小组件").
        public var hints: [String]
        public var profile: [String]
        /// SecretaryState.promptBlock: where the user is and what they said about themselves (optional: older inputs decode).
        public var secretary: String? = nil
    }
    public struct Run: Codable, Sendable {
        public var first_line: Int
        public var last_line: Int
        public var kind: String          // work / leisure / away / unclear
        public var sphere_id: String?
        public var proposed_sphere_name: String?
        public var proposed_parent_id: String? = nil
        public var is_switch: Bool
        public var label: String
    }
    public struct Output: Codable, Sendable { public var runs: [Run] }

    public static let outputSchema = """
    {
      "type": "object", "additionalProperties": false, "required": ["runs"],
      "properties": {
        "runs": {
          "type": "array",
          "items": {
            "type": "object", "additionalProperties": false,
            "required": ["first_line","last_line","kind","sphere_id","proposed_sphere_name","proposed_parent_id","is_switch","label"],
            "properties": {
              "first_line": {"type": "integer"},
              "last_line": {"type": "integer"},
              "kind": {"type": "string", "enum": ["work","leisure","away","unclear"]},
              "sphere_id": {"type": ["string","null"]},
              "proposed_parent_id": {"type": ["string","null"]},
              "proposed_sphere_name": {"type": ["string","null"]},
              "is_switch": {"type": "boolean"},
              "label": {"type": "string", "description": "≤15 字，客观描述在做什么"}
            }
          }
        }
      }
    }
    """

    public init() {}

    public func prompt(for input: Input) -> String {
        """
        你在帮用户把电脑活动记录（"字幕"）切成连续段，并判断每段属于哪条工作线。不要执行命令，不要读写文件，不要上网。

        字幕是 JSON：segments 按时间排列，每项是一段连续活动。
        - line：编号，你输出的 first_line / last_line 指的就是它；start / end / duration_seconds：时间（北京时间）和时长。
        - type：activity = 在用一个 App/窗口；away = 不在电脑前（away_reason：no_input 无键鼠操作 / locked_or_asleep 锁屏或睡眠）；rapid_switching = 几个很短的片段被合在一起，switching_between 列出每个 App/窗口和各自停留的秒数。
        - activity / switching_between 的字段：app；window_title；claude_code.session_title（Claude Code 会话名）和 claude_code.workspace（会话所在的项目文件夹）；lark.chat（飞书当前打开的群或私聊）或 lark.module（飞书的其他模块）；web.host / url / tab_title（浏览器页面）；typing.keys_per_minute（打字速度，只有数量）；fullscreen；watching_video（在看视频，不是离开）；private_app_title_hidden（隐私 App，故意没记标题）。
        - screen：这段时间里最后一张截图的本机 OCR，只读了前台窗口：main 是窗口主体（字最多的一栏），top_bar 是顶部横栏，side_panels 是其他栏（会话列表、预览等）。OCR 可能有错字，也会带上列表里与当前任务无关的条目。

        固定判定原则（不要自行放宽或收紧）：
        1. 切分：按 line 顺序把全部字幕（0 到 \(input.lineCount - 1)）切成若干连续段，每个 line 恰好属于一段，段与段首尾相接、不重叠、不遗漏。
        - Codex 前台活动有 codex_sphere_id 时按这条工作线单独归类。不同工作区可能使用完全相同的标题，不可仅凭同名继承归属。没有工作区证据时结合内容判断，不能把后台 Agent 运行算作用户投入。
        2. 归线：同一条工作线内部的 App/窗口切换（比如在编辑器和 PDF 之间来回）不切段。只有当内容明显属于另一条线时才切段。
        3. 离开：type=away 的 line 单独成段，kind=away；不足 2 分钟的离开如果前后是同一条线，可以并入该线，不算断开。
        4. 切换（is_switch=true）：这一段的工作线与前一段工作线不同，并且这一段持续至少 1 分钟。不足 1 分钟、随后又回到原线的"瞥一眼"（看消息、查一下）并入原线，不算切换。每批第一段要和"上一批结尾"比较。离开后回到同一条线不算切换。
        5. 归属：内容确实属于某条已有工作线（含 status=proposed 的待确认线）时才归到它；和所有已有线都不相干时不要硬归，按下面的 unclear / 提议新线处理。
           调整系统设置、授权、整理窗口等电脑维护操作归"杂务"类的线（如有），否则 unclear。
           聊天、邮件、文档协作这类沟通工具只是渠道，本身不决定归属，要看沟通的内容：在推进某条工作线的事（会话名、文档标题或 screen.main 能看出来）就归那条线；
           同一个沟通工具里的不同会话可以属于不同的线。看不出属于哪条线的工作沟通、日程和行政事务归"杂务"类的线（如有）；闲聊消遣按 5b。
           偏好档案里写明了某个工具或会话的用途时，以偏好档案为准。
           判断不了时 kind=unclear、sphere_id=null。只有出现明显持续（合计≥10 分钟）且没有对应具体工作线的项目时，才在 proposed_sphere_name 里提议新线名，否则为 null。
           \(ParentProposal.guidance)
        5b. 休息/娱乐：明显是消遣的内容（看与工作线无关的视频/直播/番剧、刷短视频或社交媒体信息流、玩游戏、闲逛购物网站）单独成段，kind=leisure、sphere_id=null、proposed_sphere_name=null，不要为它提议新线。
           内容和某条工作线相关时（比如看与该线有关的讲解视频）按工作线归，不算娱乐。和人聊天按第 5 条看内容判断。
           只在后台播放的音乐不会出现在字幕里；watching_video=true 表示用户在看视频，不是离开。
        6. 依据的强弱：claude_code.workspace、lark.chat、web.host 和 window_title 能说明在做什么时，以它们为主；screen 是辅助，标题看不出在做什么时（例如标题只是 App 名，或读不到会话名的聊天 App）再用 screen.main 判断，side_panels 里的列表条目不代表用户正在做那件事。
        6b. 同一个 claude_code.workspace 的会话通常属于同一条线，即使会话标题看不出来；同一个 lark.chat 通常属于同一条线。
        7. 只依据字幕内容做客观判断，不评价用户。label 不超过 15 字。
        8. 下面"秘书的当前认知"里用户自述正在做的事，是判断归属的有力参考；但自述和字幕不一致时，以字幕里的实际活动为准。

        \(input.secretary ?? "秘书的当前认知：（无）")
        上一批结尾：\(input.previous ?? "（无）")
        已有工作线：
        \((try? JSON.string(input.spheres)) ?? "[]")
        近期同一 App/网站的归线（参考，不必照搬）：
        \(input.hints.isEmpty ? "（无）" : input.hints.joined(separator: "\n"))
        \(ProfileFacts.heading)
        \(input.profile.isEmpty ? "（暂无）" : input.profile.map { "- \($0)" }.joined(separator: "\n"))

        字幕（JSON）：
        \(input.subtitles)
        """
    }
}

/// Job: cut a batch (if payload has none) and attribute it.
public struct SubtitleAttributionJob: JobHandler {
    public static let kind = "subtitle_attribution"
    let db: AppDatabase
    let runner: LLMRunner
    let queue: JobQueue?
    public init(db: AppDatabase, runner: LLMRunner, queue: JobQueue? = nil) { self.db = db; self.runner = runner; self.queue = queue }

    struct Payload: Codable { var batchID: String }

    public func handle(_ job: Job) async throws -> String? {
        let batchID = try JSON.decode(Payload.self, job.payload).batchID
        let (lines, spheres, previous, hints, facts, range) = try await db.writer.read { db in
            let lines = try SubtitleBatcher.lines(ofBatch: batchID, db)
            let range = try Row.fetchOne(db, sql: "SELECT range_start, range_end FROM subtitle_batches WHERE id = ?", arguments: [batchID])!
            let spheres = try Sphere.fetchAll(db, sql: "SELECT * FROM spheres WHERE status IN ('active','shelved','proposed') ORDER BY created_at")
            let prev = try Self.previousContext(db, before: range["range_start"], spheres: spheres)
            let hints = try Self.hints(db, lines: lines, spheres: spheres)
            let facts = try ProfileFacts.lines(db)
            return (lines, spheres, prev, hints, facts, (range["range_start"] as Double, range["range_end"] as Double))
        }
        guard !lines.isEmpty else { return "empty batch" }
        let input = SubtitleAttribution.Input(
            batchID: batchID, subtitles: SubtitleBatcher.llmJSON(lines), lineCount: lines.count,
            spheres: spheres.map { .init(id: $0.id, name: $0.name, status: $0.status.rawValue, parent_id: $0.parentID) },
            previous: previous, hints: hints, profile: facts,
            // The state as of the batch's end (a batch run late must not see what happened after it).
            secretary: try? await db.writer.read { try SecretaryState.compute($0, now: Date(timeIntervalSince1970: range.1)).promptBlock(.brief) })
        let result = try await runner.run(SubtitleAttribution(), input, jobID: job.id)
        let n = try await Self.apply(result.output, callID: result.callID, batchID: batchID, lines: lines, range: range,
                                     spheres: spheres, producer: .aiQuick, promptVersion: SubtitleAttribution.promptVersion, db: db)
        // Keyframes for this batch (switches ≥ 1 min, unclear stretches ≥ 2 min).
        let picks = try await db.writer.read { db -> [KeyframePicker.Pick] in
            guard let did = try String.fetchOne(db, sql: "SELECT id FROM derivations WHERE kind = 'attribution' AND llm_call_id = ?",
                                                arguments: [result.callID]) else { return [] }
            return try KeyframePicker.pick(db, derivationID: did)
        }
        if !picks.isEmpty, runner.supportsImages(for: KeyframeDescribe.tier, task: KeyframeDescribe.name), let queue {
            try await queue.enqueue(kind: KeyframeJob.kind, priority: .keyframe, payload: try JSON.string(KeyframeJob.Payload(picks: picks)))
        }
        return "batch \(batchID): \(lines.count) lines → \(n) runs, \(picks.count) keyframes via \(result.callID)"
    }

    static func previousContext(_ db: Database, before: Double, spheres: [Sphere]) throws -> String? {
        guard let r = try Row.fetchOne(db, sql: """
            SELECT r.sphere_id, r.label, r.end_at FROM attributed_runs r JOIN derivations d ON d.id = r.derivation_id
            WHERE d.kind = 'attribution' AND d.producer != 'rule' AND r.end_at <= ? + 1 AND r.end_at > ? - 3600 AND \(LineClaims.inEffectSQL("d"))
            ORDER BY r.end_at DESC, d.created_at DESC LIMIT 1
            """, arguments: [before, before]) else { return nil }
        let sid: String? = r["sphere_id"]
        let name = sid == Leisure.id ? Leisure.name : sid.flatMap { id in spheres.first { $0.id == id }?.name } ?? (r["label"] as String? == "away" ? "离开" : "未归线")
        return "\(name)（\(r["label"] as String? ?? "")），结束于 \(SubtitleBatcher.hms(r["end_at"]))"
    }

    /// "bundle|host-or-title → sphere name" for keys that appear in this batch, from recent AI attributions.
    static func hints(_ db: Database, lines: [SubtitleBatcher.Line], spheres: [Sphere]) throws -> [String] {
        let map = try RuleAttribution.keyMap(db, since: Date().unix - 7 * 86_400)
        let segIDs = lines.flatMap(\.segmentIDs)
        guard !segIDs.isEmpty, !map.isEmpty else { return [] }
        let keys = Set(try SegmentRow.fetchAll(db, sql: """
            SELECT id, start_at, end_at, app_bundle_id, app_name, window_title, url, tab_title, event, extra
            FROM activity_segments WHERE id IN (\(databaseQuestionMarks(count: segIDs.count)))
            """, arguments: StatementArguments(segIDs)).map(\.key))
        var names = Dictionary(uniqueKeysWithValues: spheres.map { ($0.id, $0.name) })
        names[Leisure.id] = Leisure.name
        return keys.sorted().compactMap { k in map[k].flatMap { names[$0] }.map { "\(k) → \($0)" } }.prefix(40).map { $0 }
    }

    /// Validates coverage, writes one derivation + its runs. Used by the daytime job and by the daydream.
    @discardableResult
    public static func apply(_ out: SubtitleAttribution.Output, callID: String?, batchID: String, lines: [SubtitleBatcher.Line],
                             range: (Double, Double), spheres: [Sphere], producer: Derivation.Producer, promptVersion: String,
                             db: AppDatabase) async throws -> Int {
        try await db.writer.write { db in
            try apply(out, callID: callID, batchID: batchID, lines: lines, range: range, spheres: spheres,
                      producer: producer, promptVersion: promptVersion, db: db)
        }
    }

    static func apply(_ out: SubtitleAttribution.Output, callID: String?, batchID: String, lines: [SubtitleBatcher.Line],
                      range: (Double, Double), spheres: [Sphere], producer: Derivation.Producer, promptVersion: String,
                      db: Database) throws -> Int {
        let valid = Set(spheres.map(\.id))
        let runs = splitByWorkspace(normalize(out.runs, lineCount: lines.count), lines: lines, valid: valid)
        let now = Date()
        let d = Derivation(kind: "attribution", producer: producer, promptVersion: promptVersion, llmCallId: callID,
                           scopeStart: range.0, scopeEnd: range.1, note: "batch:\(batchID)")
        try d.insert(db)
        var proposedByName: [String: String] = [:]
        for r in runs {
            var sid = r.sphere_id.flatMap { valid.contains($0) ? $0 : nil }
            if r.kind != "work" { sid = r.kind == "leisure" ? Leisure.id : nil }
            if sid == nil, r.kind == "work", let name = r.proposed_sphere_name?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
                if let id = proposedByName[name] { sid = id } else {
                    // A name the user rejected waits for new activity (or never comes back after 别再提).
                    let ls = lines[r.first_line...r.last_line]
                    sid = try LineProposals.propose(db, name: name, start: ls.first!.start, end: ls.map(\.end).max()!,
                                                    source: "activity", derivationID: d.id, now: now)
                    if let id = sid {
                        proposedByName[name] = id
                        try ParentProposal.record(db, child: id, candidate: r.proposed_parent_id, spheres: spheres, now: now)
                    }
                }
            }
            let ls = lines[r.first_line...r.last_line]
            try db.execute(sql: """
                INSERT INTO attributed_runs (id, derivation_id, start_at, end_at, sphere_id, is_switch, label, segment_ids)
                VALUES (?,?,?,?,?,?,?,?)
                """, arguments: [IDs.new(), d.id, ls.first!.start, ls.map(\.end).max()!, sid,
                                 r.kind == "work" && r.is_switch, r.kind == "away" ? "away" : r.label,
                                 try JSON.string(ls.flatMap(\.segmentIDs))])
        }
        return runs.count
    }

    /// The model can return a single unclear run spanning multiple projects.
    /// Split at actual foreground boundaries before either quick or nightly persistence.
    static func splitByWorkspace(_ runs: [SubtitleAttribution.Run], lines: [SubtitleBatcher.Line],
                                 valid: Set<String>) -> [SubtitleAttribution.Run] {
        func workspace(_ index: Int) -> String? {
            guard let activity = lines[index].record?.activity, activity.bundle_id == CodexWorkspace.bundle,
                  let id = activity.codex_sphere_id, valid.contains(id) else { return nil }
            return id
        }
        // Honor the same two-minute boundary as the prompt even if a model
        // merged an absence with activity. Keep short interruptions eligible
        // for smoothing and leave old unstructured records unchanged.
        func presenceOverride(_ index: Int, _ kind: String) -> String? {
            let line = lines[index]
            switch line.record?.type {
            case "away" where line.end - line.start >= 120: return "away"
            case "activity", "rapid_switching": return kind == "away" ? "unclear" : nil
            default: return nil
            }
        }
        var result: [SubtitleAttribution.Run] = []
        for original in runs {
            var first = original.first_line
            while first <= original.last_line {
                let id = workspace(first)
                var last = first
                let override = presenceOverride(first, original.kind)
                while last < original.last_line && workspace(last + 1) == id
                    && presenceOverride(last + 1, original.kind) == override { last += 1 }
                var part = original
                part.first_line = first
                part.last_line = last
                if first != original.first_line { part.is_switch = false }
                if let id {
                    if part.sphere_id != id || part.kind != "work" { part.label = "Codex 工作区" }
                    part.sphere_id = id
                    part.kind = "work"
                    part.proposed_sphere_name = nil
                    part.proposed_parent_id = nil
                } else if let override {
                    part.kind = override
                    part.sphere_id = nil
                    part.proposed_sphere_name = nil
                    part.proposed_parent_id = nil
                    part.is_switch = false
                    part.label = override == "away" ? "away" : "在场，归属待确认"
                }
                result.append(part)
                first = last + 1
            }
        }
        return result
    }

    /// Make runs cover 0..<lineCount exactly, in order, without overlap (gaps become "unclear").
    static func normalize(_ runs: [SubtitleAttribution.Run], lineCount: Int) -> [SubtitleAttribution.Run] {
        guard lineCount > 0 else { return [] }
        var out: [SubtitleAttribution.Run] = []
        var next = 0
        for r0 in runs.sorted(by: { $0.first_line < $1.first_line }) {
            var r = r0
            r.first_line = max(r.first_line, next)
            r.last_line = min(r.last_line, lineCount - 1)
            guard r.first_line <= r.last_line else { continue }
            if r.first_line > next {
                out.append(.init(first_line: next, last_line: r.first_line - 1, kind: "unclear", sphere_id: nil,
                                 proposed_sphere_name: nil, is_switch: false, label: "未判定"))
            }
            out.append(r)
            next = r.last_line + 1
        }
        if next < lineCount {
            out.append(.init(first_line: next, last_line: lineCount - 1, kind: "unclear", sphere_id: nil,
                             proposed_sphere_name: nil, is_switch: false, label: "未判定"))
        }
        return out
    }
}

/// Between AI batches the widget shows a rough rule-based attribution: a stretch goes to the line the AI
/// most recently gave the same app+site/title. Computed on read (not stored); the AI batch replaces it.
public enum RuleAttribution {
    // A single entry per AppDatabase. Recheck the exact ordered inputs, including
    // claim status via inEffectSQL, so undo, re-attribution and expiry are immediate.
    struct Input: Equatable, Sendable {
        let run: String
        let sphere: String
        let segments: String
    }
    final class Cache: Sendable {
        let missingSegments = Mutex(false)
        let value = Mutex<(inputs: [Input], map: [String: String])?>(nil)
    }

    public static func keyMap(_ db: Database, since: Double) throws -> [String: String] {
        try keyMap(db, since: since, cache: nil)
    }

    static func keyMap(_ db: Database, since: Double, cache: Cache?) throws -> [String: String] {
        let rows = try Row.fetchCursor(db, sql: """
            SELECT r.id, r.sphere_id, r.segment_ids FROM attributed_runs r JOIN derivations d ON d.id = r.derivation_id
            WHERE d.kind = 'attribution' AND d.producer IN ('ai_quick','daydream','user') AND r.sphere_id IS NOT NULL
              AND r.end_at > ? AND \(LineClaims.inEffectSQL("d")) ORDER BY d.created_at, r.start_at
            """, arguments: [since])
        var inputs = [Input]()
        while let row = try rows.next() {
            inputs.append(Input(run: row[0], sphere: row[1], segments: row[2] ?? "[]"))
        }
        if let hit = cache?.value.withLock({ $0 }), hit.inputs == inputs { return hit.map }

        var assignment: [String: (sphere: String, run: String)] = [:]
        let decoder = JSONDecoder()
        for input in inputs {
            let ids = (try? decoder.decode([String].self, from: Data(input.segments.utf8))) ?? []
            for id in ids { assignment[id] = (input.sphere, input.run) }
        }
        guard !assignment.isEmpty else { return [:] }
        // A key ("App | window or host") is learned only when the AI put it on one line every time, in at least two
        // separate runs. A window that served several lines (a chat app's main window, a generic tab) stays unmapped,
        // so its live tail waits for the AI instead of inheriting whichever line it was last seen with.
        var seen: [String: [String: Set<String>]] = [:]   // key → sphere → run ids
        let ids = Array(assignment.keys)
        var found = 0
        for start in stride(from: 0, to: ids.count, by: 500) {
            let chunk = ids[start..<min(start + 500, ids.count)]
            let segs = try Row.fetchCursor(db, sql: """
                SELECT id, app_bundle_id, window_title, url, event FROM activity_segments
                WHERE id IN (\(databaseQuestionMarks(count: chunk.count)))
                """, arguments: StatementArguments(chunk))
            while let row = try segs.next() {
                found += 1
                let event: String? = row[4]
                guard event != "idle", event != "locked", let a = assignment[row[0] as String] else { continue }
                // A Codex thread title is not a project identity, even after many identical guesses.
                if (row[1] as String?) == CodexWorkspace.bundle { continue }
                let key = SegmentRow.attributionKey(bundle: row[1], title: row[2], url: row[3])
                seen[key, default: [:]][a.sphere, default: []].insert(a.run)
            }
        }
        var map: [String: String] = [:]
        for (key, bySphere) in seen where bySphere.count == 1 {
            if let (sid, runs) = bySphere.first, runs.count >= 2 { map[key] = sid }
        }
        // Only complete sets are stable: raw segments are append-only, but
        // a missing referenced segment could still arrive later.
        if found == ids.count {
            cache?.value.withLock { $0 = (inputs, map) }
        } else {
            cache?.missingSegments.withLock { $0 = true }
        }
        return map
    }

    /// Runs for [from, to) from raw segments, using `keyMap`. Away segments → away runs.
    public static func runs(_ db: Database, from: Double, to: Double) throws -> [TodayReader.RunRow] {
        try runs(db, from: from, to: to, cache: nil)
    }

    static func runs(_ db: Database, from: Double, to: Double, cache: Cache?) throws -> [TodayReader.RunRow] {
        let segs = try SegmentRow.fetchAll(db, sql: """
            SELECT id, start_at, end_at, app_bundle_id, app_name, window_title, url, tab_title, event, extra
            FROM activity_segments WHERE end_at > ? AND start_at < ? ORDER BY start_at
            """, arguments: [from, to])
        guard !segs.isEmpty else { return [] }
        let map = try keyMap(db, since: from - 7 * 86_400, cache: cache)
        var out: [TodayReader.RunRow] = []
        for s in segs {
            let sid = s.isAway ? nil : (s.codexSphere ?? map[s.key])
            let label = s.isAway ? "away" : (sid == nil ? "未归线（待 AI）" : "规则")
            let a = max(s.start_at, from), b = min(s.end_at, to)
            guard b > a else { continue }
            if var last = out.last, last.sphereId == sid, last.label == label, a - last.end < 5 {
                last.end = b; out[out.count - 1] = last
            } else {
                out.append(.init(id: "rule-\(s.id)", derivationId: "rule_live", start: a, end: b, sphereId: sid, isSwitch: false, label: label))
            }
        }
        return out
    }
}
