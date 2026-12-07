import Foundation
import GRDB

/// Fast, shallow tidy of pasted material: assign to a sphere (or propose one), extract a next
/// step only if the user explicitly wrote one. Reads the profile from day one.
public struct QuickTidy: LLMTask {
    public static let name = "QuickTidy"
    public static let promptVersion = "quick_tidy.v3"
    public static let tier = LLMTier.fast

    public struct Item: Codable, Sendable {
        public var entryId: String
        public var kind: String
        public var text: String?
        public var url: String?
        /// 1-based position among the attached images, nil when the entry has no image.
        public var imageIndex: Int?
    }
    public struct SphereRef: Codable, Sendable { public var id: String; public var name: String; public var status: String }
    /// An open next step the user wrote earlier (so "做完了 X" can tick it off).
    public struct StepRef: Codable, Sendable { public var id: String; public var sphere_id: String; public var text: String }
    public struct Input: Codable, Sendable {
        public var now: String
        public var items: [Item]
        public var spheres: [SphereRef]
        public var openSteps: [StepRef] = []
        public var profile: [String]
        public var imagePaths: [String]
    }
    public struct OutItem: Codable, Sendable {
        public var entry_id: String
        public var sphere_id: String?
        public var proposed_sphere_name: String?
        public var material_type: String
        public var title: String
        public var summary: String
        public var next_step: String?
        public var tags: [String]
        public var content_read: Bool
        /// Open steps this entry explicitly says are done. Optional only so older archived outputs still decode.
        public var completed_step_ids: [String]? = nil
        /// The user explicitly says the whole line is finished (asks them to confirm; never applied directly).
        public var completes_sphere_id: String? = nil
    }
    public struct Output: Codable, Sendable { public var items: [OutItem] }

    public static let outputSchema = """
    {
      "type": "object",
      "additionalProperties": false,
      "required": ["items"],
      "properties": {
        "items": {
          "type": "array",
          "items": {
            "type": "object",
            "additionalProperties": false,
            "required": ["entry_id","sphere_id","proposed_sphere_name","material_type","title","summary","next_step","tags","content_read","completed_step_ids","completes_sphere_id"],
            "properties": {
              "entry_id": {"type": "string"},
              "sphere_id": {"type": ["string","null"], "description": "id of an existing sphere, or null"},
              "proposed_sphere_name": {"type": ["string","null"], "description": "only when no existing sphere fits"},
              "material_type": {"type": "string", "enum": ["link","paper","image","idea","task","other"]},
              "title": {"type": "string"},
              "summary": {"type": "string"},
              "next_step": {"type": ["string","null"], "description": "only if the user explicitly wrote a next step"},
              "tags": {"type": "array", "items": {"type": "string"}},
              "content_read": {"type": "boolean", "description": "true only if you actually opened the link / looked at the image"},
              "completed_step_ids": {"type": "array", "items": {"type": "string"}, "description": "ids from open_steps the user explicitly says are done"},
              "completes_sphere_id": {"type": ["string","null"], "description": "only if the user explicitly says the whole line is finished"}
            }
          }
        }
      }
    }
    """

    public init() {}

    public func prompt(for input: Input) -> String {
        """
        你是一个研究者的注意力管理助手，做"快速、浅层"的整理。不要执行命令，不要读写文件。
        对每条粘贴内容：
        1. 归到一条已有的工作线（sphere_id 填其 id）。没有合适的线时 sphere_id 为 null，并在 proposed_sphere_name 里提议一个简短线名（用户确认后才成立）。杂务/邮件也算一条线。
        2. material_type 只是标签（arXiv 等论文链接用 paper）。链接请用网页搜索/打开读取内容后再判断；图片按 imageIndex 对应附带的第几张图，请看图。
           content_read：真的读到了链接内容或看到了图才填 true；读不到时如实填 false，并只根据已有信息整理，不要编造内容。
        3. title 不超过 20 字，summary 一两句话，只写客观内容，不给建议。
        4. next_step：只有用户在内容里明确写了自己的下一步才提取，否则为 null。不要替用户编下一步。
        5. 每个输入条目恰好输出一项，entry_id 原样返回。
        6. 优先归到已有的线（包括 status 为 proposed 的待确认线），不要为相近的内容重复提议新线。
        7. completed_step_ids：用户明确说某件事已经做完（"做完了""已回复""交了""搞定"等），且对应下面"未完成的下一步"里的某一条时，填那条的 id。
           只填用户明说完成的；"在做""准备做""明天做"都不算。对不上任何一条时给 []。这种内容照常归线、写 title。
        8. completes_sphere_id：只有用户明确说整条工作线结束了（例如"比赛结束了""论文投出去了，这条线完了"），才填那条线的 id，否则 null。
           只做完一个下一步不算整条线结束。

        现在（北京时间）：\(input.now)
        已有工作线：
        \((try? JSON.string(input.spheres)) ?? "[]")
        未完成的下一步：
        \(input.openSteps.isEmpty ? "（无）" : ((try? JSON.string(input.openSteps)) ?? "[]"))
        偏好档案（参考）：
        \(input.profile.isEmpty ? "（暂无）" : input.profile.map { "- \($0)" }.joined(separator: "\n"))
        粘贴内容：
        \((try? JSON.string(input.items)) ?? "[]")
        """
    }

    /// Already downscaled upload copies, in imageIndex order.
    public func images(for input: Input) -> [URL] { input.imagePaths.map(URL.init(fileURLWithPath:)) }
    public func needsWebSearch(for input: Input) -> Bool { input.items.contains { $0.url != nil } }
}

/// Job handler: tidies every entry that has no tidy yet, in one call (debounced batch).
public struct QuickTidyJob: JobHandler {
    public static let kind = "quick_tidy"
    let db: AppDatabase
    let runner: LLMRunner

    public init(db: AppDatabase, runner: LLMRunner) { self.db = db; self.runner = runner }

    public func handle(_ job: Job) async throws -> String? {
        let (entries, spheres, facts, steps) = try await db.writer.read { db in
            let entries = try Entry.fetchAll(db, sql: """
                SELECT * FROM entries WHERE id NOT IN (SELECT entry_id FROM entry_tidies) ORDER BY created_at LIMIT 20
                """)
            let spheres = try Sphere.fetchAll(db, sql: "SELECT * FROM spheres WHERE status IN ('active','shelved','proposed') ORDER BY created_at")
            let facts = try String.fetchAll(db, sql: "SELECT statement FROM profile_facts WHERE superseded_by IS NULL ORDER BY confidence DESC LIMIT 30")
            let steps = try Row.fetchAll(db, sql: """
                SELECT n.id, n.sphere_id, n.text FROM next_steps n JOIN spheres s ON s.id = n.sphere_id
                WHERE n.done_at IS NULL AND s.status IN ('active','shelved') ORDER BY n.created_at
                """).map { QuickTidy.StepRef(id: $0["id"], sphere_id: $0["sphere_id"], text: $0["text"]) }
            return (entries, spheres, facts, steps)
        }
        guard !entries.isEmpty else { return "nothing to tidy" }
        // Upload copies: long edge ≤ 1280 px, JPEG, next to the original (original never leaves the Mac).
        var uploads: [String] = []
        var index: [String: Int] = [:]
        for e in entries {
            guard let p = e.imagePath else { continue }
            let src = URL(fileURLWithPath: p)
            let dst = src.deletingLastPathComponent().appendingPathComponent("upload", isDirectory: true)
                .appendingPathComponent(src.deletingPathExtension().lastPathComponent + ".jpg")
            if !FileManager.default.fileExists(atPath: dst.path) { try ImageDownscale.uploadCopy(of: src, to: dst) }
            uploads.append(dst.path)
            index[e.id] = uploads.count
        }
        let input = QuickTidy.Input(
            now: BeijingTime.iso(Date()),
            items: entries.map { .init(entryId: $0.id, kind: $0.kind.rawValue, text: $0.text, url: $0.url, imageIndex: index[$0.id]) },
            spheres: spheres.map { .init(id: $0.id, name: $0.name, status: $0.status.rawValue) },
            openSteps: steps,
            profile: facts,
            imagePaths: uploads)
        let result = try await runner.run(QuickTidy(), input, jobID: job.id)
        try await QuickTidyJob.apply(result.output, callID: result.callID, entries: entries, spheres: spheres, db: db)
        return "tidied \(result.output.items.count) via \(result.callID)"
    }

    /// Writes the derivation + per-entry tidy rows; creates proposed spheres; records explicit next steps.
    static func apply(_ out: QuickTidy.Output, callID: String, entries: [Entry], spheres: [Sphere], db: AppDatabase) async throws {
        let validEntry = Set(entries.map(\.id))
        // Only links and images have content to "read"; plain text never gets the 未读到内容 flag.
        let hasContent = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.url != nil || $0.imagePath != nil) })
        let validSphere = Set(spheres.map(\.id))
        try await db.writer.write { db in
            let now = Date()
            let d = Derivation(kind: "entry_tidy", producer: .aiQuick, promptVersion: QuickTidy.promptVersion, llmCallId: callID,
                               scopeStart: entries.map(\.createdAt).min(), scopeEnd: entries.map(\.createdAt).max())
            try d.insert(db)
            var proposedByName: [String: String] = [:]
            for item in out.items where validEntry.contains(item.entry_id) {
                var sphereID = item.sphere_id.flatMap { validSphere.contains($0) ? $0 : nil }
                if sphereID == nil, let name = item.proposed_sphere_name?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
                    if let existing = try String.fetchOne(db, sql: "SELECT id FROM spheres WHERE name = ? AND status != 'archived'", arguments: [name]) {
                        sphereID = existing
                    } else if let id = proposedByName[name] {
                        sphereID = id
                    } else {
                        let s = Sphere(name: name, status: .proposed, now: now)
                        try s.insert(db)
                        try db.execute(sql: "INSERT INTO sphere_events (id, sphere_id, at, event, payload) VALUES (?, ?, ?, 'proposed', ?)",
                                       arguments: [IDs.new(), s.id, now.unix, try JSON.string(["derivation_id": d.id])])
                        proposedByName[name] = s.id
                        sphereID = s.id
                    }
                }
                if let sid = sphereID {
                    try db.execute(sql: "UPDATE spheres SET shelved_unseen = shelved_unseen + 1 WHERE id = ? AND status = 'shelved'", arguments: [sid])
                }
                try EntryTidy(derivationId: d.id, entryId: item.entry_id, sphereId: sphereID,
                              proposedSphereName: item.proposed_sphere_name, materialType: item.material_type,
                              title: item.title, summary: item.summary, nextStep: item.next_step,
                              tags: try JSON.string(item.tags + (item.content_read || !hasContent[item.entry_id, default: false] ? [] : ["未读到内容"]))).insert(db)
                // The user said something is done: tick off those open steps (undoable in the widget).
                for stepID in Set(item.completed_step_ids ?? []) {
                    try db.execute(sql: "UPDATE next_steps SET done_at = ?, done_entry_id = ? WHERE id = ? AND done_at IS NULL",
                                   arguments: [now.unix, item.entry_id, stepID])
                }
                // …or that a whole line is over: ask (never archive on the AI's reading alone).
                if let lid = item.completes_sphere_id, validSphere.contains(lid),
                   spheres.first(where: { $0.id == lid }).map({ $0.status == .active || $0.status == .shelved }) == true {
                    try SphereStore.addCheck(db, sphere: lid, kind: "said_done", evidence: item.title, source: "entry:\(item.entry_id)", now: now)
                }
                if let step = item.next_step?.trimmingCharacters(in: .whitespacesAndNewlines), !step.isEmpty {
                    try db.execute(sql: "INSERT INTO next_steps (id, sphere_id, text, created_at, source_entry_id) VALUES (?, ?, ?, ?, ?)",
                                   arguments: [IDs.new(), sphereID, step, now.unix, item.entry_id])
                }
            }
        }
    }
}

public enum BeijingTime {
    public static func iso(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = DayKey.timeZone
        f.dateFormat = "yyyy-MM-dd HH:mm (EEE)"
        return f.string(from: d)
    }
}
