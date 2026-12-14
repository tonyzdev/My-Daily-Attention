import Foundation
import GRDB

/// Keyframes: the few screenshots that are actually uploaded. Picked after each attribution batch:
///  - a switch to another line that lasted ≥ 1 min → first frame after the switch;
///  - a stretch the text couldn't attribute (unclear, ≥ 2 min) → one frame from its middle
///    (charts, video, design files: OCR/title say little).
/// One call per batch (each frame ≤ 1280 px).
public enum KeyframePicker {
    public struct Pick: Codable, Sendable, Equatable {
        public var screenshotID: String
        public var reason: String          // switch / unclear
        public var start: Double
        public var end: Double
        public var label: String?
        public var sphereID: String?
    }
    public static let maxPerBatch = 4

    public static func pick(_ db: Database, derivationID: String) throws -> [Pick] {
        let runs = try Row.fetchAll(db, sql: """
            SELECT start_at, end_at, sphere_id, is_switch, label FROM attributed_runs WHERE derivation_id = ? ORDER BY start_at
            """, arguments: [derivationID])
        var out: [Pick] = []
        for r in runs {
            let a: Double = r["start_at"], b: Double = r["end_at"]
            let sid: String? = r["sphere_id"], label: String? = r["label"]
            let isSwitch = (r["is_switch"] as Int? ?? 0) != 0
            let reason: String
            let window: (Double, Double)
            if isSwitch, sid != nil, b - a >= 60 {
                reason = "switch"; window = (a, min(b, a + 120))
            } else if sid == nil, label != "away", b - a >= 120 {
                reason = "unclear"; window = (a, b)
            } else { continue }
            let shots = try ShotRow.fetchAll(db, sql: ShotRow.select + " AND s.path IS NOT NULL AND s.captured_at >= ? AND s.captured_at <= ? ORDER BY s.captured_at",
                                             arguments: [window.0, window.1]).filter { !$0.purged }
            guard !shots.isEmpty else { continue }
            let shot = reason == "switch" ? shots[0] : shots[shots.count / 2]
            out.append(Pick(screenshotID: shot.id, reason: reason, start: a, end: b, label: label, sphereID: sid))
        }
        // Unclear stretches first (they gain the most), then switches; cap per batch.
        return Array((out.filter { $0.reason == "unclear" } + out.filter { $0.reason == "switch" }).prefix(maxPerBatch))
            .sorted { $0.start < $1.start }
    }
}

public struct KeyframeDescribe: LLMTask {
    public static let name = "KeyframeDescribe"
    public static let promptVersion = "keyframe_describe.v3"
    public static let tier = LLMTier.fast

    public struct Frame: Codable, Sendable { public var index: Int; public var time: String; public var context: String; public var reason: String }
    public struct SphereRef: Codable, Sendable { public var id: String; public var name: String }
    public struct Input: Codable, Sendable {
        public var frames: [Frame]
        public var spheres: [SphereRef]
        public var imagePaths: [String]
        /// SecretaryState.promptBlock: where the user is and what they said about themselves (optional: older inputs decode).
        public var secretary: String? = nil
    }
    public struct Item: Codable, Sendable {
        public var index: Int
        public var description: String
        public var content_kind: String
        public var sphere_id: String?
        public var confidence: Double
    }
    public struct Output: Codable, Sendable { public var frames: [Item] }

    public static let outputSchema = """
    {
      "type": "object", "additionalProperties": false, "required": ["frames"],
      "properties": {
        "frames": {
          "type": "array",
          "items": {
            "type": "object", "additionalProperties": false,
            "required": ["index","description","content_kind","sphere_id","confidence"],
            "properties": {
              "index": {"type": "integer"},
              "description": {"type": "string", "description": "≤40 字，客观描述画面上在做什么"},
              "content_kind": {"type": "string", "enum": ["text","code","chart","video","design","chat","web","other"]},
              "sphere_id": {"type": ["string","null"]},
              "confidence": {"type": "number"}
            }
          }
        }
      }
    }
    """

    public init() {}

    public func prompt(for input: Input) -> String {
        """
        下面附带了几张电脑屏幕截图（按顺序是第 1、2… 张），是用户使用电脑时的关键帧。不要执行命令，不要读写文件，不要上网。
        对每张图：用不超过 40 字客观描述画面上在做什么（不评价）；判断内容类型；如果能看出属于哪条已有工作线，填 sphere_id 和 0–1 的把握，看不出就 sphere_id=null、confidence=0。
        画面里可能有聊天、邮件等私人内容：描述时只写活动类型（如\"在回复聊天消息\"），不要转述具体内容、人名或数字。

        \(input.secretary ?? "秘书的当前认知：（无）")
        已有工作线：
        \((try? JSON.string(input.spheres)) ?? "[]")
        各帧上下文（index 对应第几张图）：
        \((try? JSON.string(input.frames)) ?? "[]")
        """
    }

    public func images(for input: Input) -> [URL] { input.imagePaths.map(URL.init(fileURLWithPath:)) }
}

public struct KeyframeJob: JobHandler {
    public static let kind = "keyframe_describe"
    let db: AppDatabase
    let runner: LLMRunner
    public init(db: AppDatabase, runner: LLMRunner) { self.db = db; self.runner = runner }

    public struct Payload: Codable, Sendable { public var picks: [KeyframePicker.Pick] }

    public func handle(_ job: Job) async throws -> String? {
        // Text-only backend: keyframes are images only; attribution keeps what titles, URLs and OCR gave it.
        if !runner.supportsImages(for: KeyframeDescribe.tier, task: KeyframeDescribe.name) { return "skipped: selected model takes no images" }
        let picks = try JSON.decode(Payload.self, job.payload).picks
        let (shots, spheres) = try await db.writer.read { db in
            (try ShotRow.fetchAll(db, sql: ShotRow.select + " AND s.id IN (\(databaseQuestionMarks(count: picks.count)))",
                                  arguments: StatementArguments(picks.map(\.screenshotID))),
             try Sphere.fetchAll(db, sql: "SELECT * FROM spheres WHERE status IN ('active','shelved','proposed')"))
        }
        let byID = Dictionary(uniqueKeysWithValues: shots.map { ($0.id, $0) })
        var frames: [KeyframeDescribe.Frame] = [], paths: [String] = [], used: [KeyframePicker.Pick] = []
        for p in picks {
            guard let s = byID[p.screenshotID], !s.purged, let path = s.path, FileManager.default.fileExists(atPath: path) else { continue }
            let up = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("upload", isDirectory: true)
                .appendingPathComponent(s.id + ".jpg")
            if !FileManager.default.fileExists(atPath: up.path) { try ImageDownscale.uploadCopy(of: URL(fileURLWithPath: path), to: up) }
            paths.append(up.path); used.append(p)
            frames.append(.init(index: paths.count, time: SubtitleBatcher.hms(s.captured_at),
                                context: "\(p.reason == "switch" ? "切换后的第一帧" : "文字判断不了的一段")；\(p.label ?? "")；App \(s.app_bundle_id ?? "?")",
                                reason: p.reason))
        }
        guard !frames.isEmpty else { return "no frames" }
        let input = KeyframeDescribe.Input(frames: frames, spheres: spheres.map { .init(id: $0.id, name: $0.name) }, imagePaths: paths,
                                           secretary: try? await db.writer.read { try SecretaryState.compute($0, now: Date()).promptBlock(.brief) })
        let result = try await runner.run(KeyframeDescribe(), input, jobID: job.id)
        let valid = Set(spheres.map(\.id))
        let picked = used
        let reattributed = try await db.writer.write { db -> Int in
            let d = Derivation(kind: "keyframe", producer: .aiQuick, promptVersion: KeyframeDescribe.promptVersion, llmCallId: result.callID,
                               scopeStart: picked.map(\.start).min(), scopeEnd: picked.map(\.end).max())
            try d.insert(db)
            var n = 0
            for item in result.output.frames where item.index >= 1 && item.index <= picked.count {
                let p = picked[item.index - 1]
                let sid = item.sphere_id.flatMap { valid.contains($0) ? $0 : nil }
                try db.execute(sql: """
                    INSERT INTO keyframe_notes (id, derivation_id, screenshot_id, reason, run_start, run_end, description, content_kind, sphere_id, confidence)
                    VALUES (?,?,?,?,?,?,?,?,?,?)
                    """, arguments: [IDs.new(), d.id, p.screenshotID, p.reason, p.start, p.end, item.description, item.content_kind, sid, item.confidence])
                // An unclear stretch the picture can attribute confidently: a newer, narrower attribution wins on read.
                if p.reason == "unclear", let sid, item.confidence >= 0.6 {
                    let a = Derivation(kind: "attribution", producer: .aiQuick, promptVersion: KeyframeDescribe.promptVersion,
                                       llmCallId: result.callID, scopeStart: p.start, scopeEnd: p.end, note: "keyframe:\(p.screenshotID)")
                    try a.insert(db)
                    try db.execute(sql: """
                        INSERT INTO attributed_runs (id, derivation_id, start_at, end_at, sphere_id, is_switch, label, segment_ids)
                        VALUES (?,?,?,?,?,0,?,'[]')
                        """, arguments: [IDs.new(), a.id, p.start, p.end, sid, String(item.description.prefix(15))])
                    n += 1
                }
            }
            return n
        }
        return "\(used.count) keyframes, \(reattributed) re-attributed via \(result.callID)"
    }
}

/// Maintenance job: delete originals older than 7 days (no LLM).
public struct ScreenshotCleanupJob: JobHandler {
    public static let kind = "screenshot_cleanup"
    let db: AppDatabase
    public init(db: AppDatabase) { self.db = db }
    public func handle(_ job: Job) async throws -> String? { "purged \(try ScreenshotPipeline.purge(db: db))" }
}
