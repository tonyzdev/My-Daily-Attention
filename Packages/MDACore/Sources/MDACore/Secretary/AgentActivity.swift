import Foundation

public enum AgentPhase: String, Sendable, Codable {
    case running, decision, blocked, completed, ended, interrupted, stale

    public var label: String {
        switch self {
        case .running: "执行中"
        case .decision: "待你决定"
        case .blocked: "受阻"
        case .completed: "报告完成"
        case .ended: "本轮结束"
        case .interrupted: "已中断"
        case .stale: "状态待核实"
        }
    }

    static func conclusion(_ text: String) -> AgentPhase {
        let tail = text.suffix(450).lowercased()
        if ["请确认是否", "请你确认", "需要你确认", "请你决定", "请你选择", "需要你批准", "等你确认", "等你决定",
            "需要你拍板", "please confirm", "awaiting your approval", "need your approval", "which option", "should i "]
            .contains(where: tail.contains) { return .decision }
        if ["当前阻塞", "目前受阻", "无法继续", "卡在", "需要你登录", "blocked by", "blocked on", "cannot proceed"]
            .contains(where: tail.contains) { return .blocked }
        let lead = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80).lowercased()
        if ["任务已完成", "已完成全部", "全部完成", "task completed", "all tasks completed"].contains(where: lead.hasPrefix),
           !["尚未","未完成","还需要","not completed"].contains(where: tail.contains) { return .completed }
        return .ended
    }
}

public struct AgentActivity: Identifiable, Equatable, Sendable {
    public var id: String { client + ":" + session }
    public let client: String
    public let session: String
    public let folder: String
    public let phase: AgentPhase
    public let time: Date
    var submissions: [Date] = []
    var replies: [ReplyEvidence] = []
    // Free-form conclusions are hints, not structured requests for a handoff.
    var inferredFromReply = false
    // Async requests can remain open while the agent runs other tools.
    // Only the local card reads this state, separate from session activity.
    var pendingQuestion: Date?
    var answeredAt: Date?
    var contextTurns: [ProjectContext.Turn] = []
    public var title: String = ""
    public let detail: String
    public init(client: String, session: String, folder: String, phase: AgentPhase, time: Date, detail: String) {
        self.client = client; self.session = session; self.folder = folder
        self.phase = phase; self.time = time; self.detail = detail
    }
    public var eventID: String { id + ":" + String(Int64(time.unix * 1000)) + ":" + phase.rawValue }

    public func phase(at now: Date) -> AgentPhase {
        phase == .running && now.timeIntervalSince(time) > 600 ? .stale : phase
    }
}

/// A narrow projection of local transcripts. Never decode tool arguments, command output,
/// reasoning blocks or user prompts into the project record. Excerpts live in memory only.
struct AgentLog {
    struct Content: Decodable {
        var type: String?
        var name: String?
        var text: String?
    }
    struct Message: Decodable {
        var stop_reason: String?
        var content: [Content]?
        enum CodingKeys: String, CodingKey { case id, stop_reason, content, type, phase, cwd, last_agent_message, item, role, name, call_id }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            role = try? c.decode(String.self, forKey: .role)
            name = try? c.decode(String.self, forKey: .name)
            callID = try? c.decode(String.self, forKey: .call_id)
            id = try? c.decode(String.self, forKey: .id)
            stop_reason = try c.decodeIfPresent(String.self, forKey: .stop_reason)
            type = try c.decodeIfPresent(String.self, forKey: .type)
            phase = try c.decodeIfPresent(String.self, forKey: .phase)
            cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
            last_agent_message = try c.decodeIfPresent(String.self, forKey: .last_agent_message)
            item = try? c.decode(Item.self, forKey: .item)
            // A Claude user turn may have plain text. Its contents are never used.
            content = role == "user" ? nil : try? c.decode([Content].self, forKey: .content)
        }
        var type: String?
        var id: String?
        var phase: String?
        var cwd: String?
        var role: String?
        var name: String?
        var callID: String?
        var last_agent_message: String?
        var item: Item?
        struct Item: Decodable {
            var type: String?
            var phase: String?
            var content: [Content]?
        }
    }
    struct Line: Decodable {
        let type: String
        var timestamp: String?
        var cwd: String?
        var rowSource: String?
        var customTitle: String?
        var isSidechain: Bool?
        var isMeta: Bool?
        var isApiErrorMessage: Bool?
        var payload: Message?
        var message: Message?
    }

    static func date(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601.time(includingFractionalSeconds: true))) ?? (try? Date(text, strategy: .iso8601))
    }

    static func excerpt(_ text: String) -> String {
        let safe = text.split(separator: "\n").filter { line in
            !line.contains("://") && !line.contains("/Users/") && !line.contains("```") &&
            line.range(of: #"(?i)password|token|secret|bearer|api[_ -]?key|密钥|密码|[a-zA-Z0-9_\-]{28,}"#, options: .regularExpression) == nil
        }
        let relevant = safe.last(where: { AgentPhase.conclusion(String($0)) != .ended }) ?? safe.first
        return String((relevant ?? "").prefix(180))
    }

    static func parse(_ data: Data, client: String, session: String, folder: String) -> AgentActivity? {
        let decoder = JSONDecoder()
        var last: AgentActivity?
        var pending = [String:Date]()
        var answered: Date?
        var submissions: [Date] = []
        var replies: [ReplyEvidence] = []
        var title = ""
        var detail = ""
        for bytes in data.split(separator: 10) where bytes.count <= 512 * 1024 {
            guard let line = try? decoder.decode(Line.self, from: Data(bytes)), line.isSidechain != true else { continue }
            if client == "Claude", line.type == "custom-title", let name = line.customTitle {
                title = String(excerpt(name).prefix(48))
            }
            guard let raw = line.timestamp,
                  let at = date(raw), line.isMeta != true else { continue }
            let phase: AgentPhase
            var text = ""
            var inferred = false
            if client == "Codex" {
                guard let p = line.payload else { continue }
                if line.type == "response_item" {
                    if p.type == "function_call", p.name == "request_user_input_async",
                       let key = p.callID, !key.isEmpty {
                        pending[key] = at
                        if last == nil {
                            last = AgentActivity(client: client, session: session, folder: folder,
                                                 phase: .ended, time: at, detail: "")
                        }
                    } else if p.type == "message", p.role == "user",
                              bytes.range(of: Data("<send_user_message_question_reply>".utf8)) != nil {
                        // The immediate function_call_output only acknowledges dispatch.
                        // Inspect the reply envelope for a matching ID, never store its answer.
                        for key in Array(pending.keys) {
                            // The question ID is inside a nested JSON string; escaping depth
                            // differs by client version. Require both ID boundaries.
                            guard let match = bytes.range(of: Data(key.utf8)),
                                  match.lowerBound > bytes.startIndex,
                                  bytes[match.lowerBound - 1] == 34,
                                  bytes[match.upperBound...].drop(while: { $0 == 92 }).first == 34 else { continue }
                            pending[key] = nil
                            answered = at
                        }
                    }
                    continue
                }
                guard line.type == "event_msg" else { continue }
                if ["task_started","turn_aborted","task_cancelled","task_complete"].contains(p.type) {
                    pending.removeAll()
                    answered = nil
                }
                switch p.type {
                case "task_started": phase = .running; detail = ""
                case "turn_aborted", "task_cancelled": phase = .interrupted
                case "task_complete":
                    text = p.last_agent_message ?? detail
                    if let final=p.last_agent_message,final.count>=36 {
                        let evidence=ReplyEvidence(at:at,text:final)
                        if replies.last?.hashes != evidence.hashes {
                            replies.append(evidence)
                            if replies.count>10 {replies.removeFirst()}
                        }
                    }
                    inferred = true
                    phase = AgentPhase.conclusion(text)
                case "user_input_requested", "request_user_input":
                    phase = .decision; detail = "请在 Codex 中查看待确认事项"
                case "item_completed":
                    guard let item = p.item else { continue }
                    switch item.type {
                    case "AgentMessage":
                        text = item.content?.compactMap(\.text).joined(separator: "\n") ?? ""
                        if text.count >= 36 {
                            replies.append(ReplyEvidence(at: at, text: text))
                            if replies.count > 10 { replies.removeFirst() }
                        }
                        phase = .running
                    case "CommandExecution", "McpToolCall", "FileChange", "UserMessage", "ToolCall":
                        phase = .running
                        if item.type == "UserMessage" { detail = ""; submissions.append(at) }
                    default: continue
                    }
                default: continue
                }
            } else {
                guard line.cwd == folder, let m = line.message else { continue }
                let blocks = m.content ?? []
                if line.type == "user" {
                    if !blocks.contains(where: { $0.type == "tool_result" }) { detail = "" }
                    let cancelled = line.rowSource == "harness" && blocks.contains {
                        $0.type == "text" && $0.text?.hasPrefix("[Request interrupted by user") == true
                    }
                    phase = cancelled ? .interrupted : .running
                } else if line.type == "assistant" {
                    text = blocks.filter { $0.type == "text" }.compactMap(\.text).joined(separator: "\n")
                    if line.isApiErrorMessage == true || m.stop_reason == "max_tokens" { phase = .interrupted }
                    else if blocks.contains(where: { $0.type == "tool_use" && ["AskUserQuestion","ExitPlanMode"].contains($0.name ?? "") }) {
                        phase = .decision
                        detail = "请在 Claude 中查看待确认事项"
                    } else if m.stop_reason == "end_turn" { inferred = true; phase = AgentPhase.conclusion(text) }
                    else if blocks.contains(where: { $0.type == "tool_use" || $0.type == "text" }) { phase = .running }
                    else { continue }
                } else { continue }
            }
            if phase == .running && line.payload?.item?.type != "UserMessage" { answered = nil }
            if !text.isEmpty { detail = excerpt(text) }
            else if phase == .running && last?.phase != .running || phase == .interrupted { detail = "" }
            last = AgentActivity(client: client, session: session, folder: folder, phase: phase, time: at, detail: detail)
            last?.inferredFromReply = inferred
        }
        last?.pendingQuestion = pending.values.max()
        last?.answeredAt = answered
        last?.replies = replies
        last?.submissions = Array(submissions.suffix(32))
        last?.title = title
        return last
    }
}

/// Read only recent files with a selected workspace. Never follow a session-file symlink.
/// The cache is actor-isolated and evicts entries when the folder is disconnected.
public actor AgentMonitor {
    let codex: URL
    let claude: URL
    struct Cached {
        var modified: Date
        var size: Int
        var activity: AgentActivity?
        var threadID: String?
        var codexFolder: String?
        var reviewSource: AgentActivity?
    }
    var cache: [URL: Cached] = [:]
    var lastScan = Date.distantPast
    var selection = Set<String>()
    private var workspaces = CodexWorkspace()
    private var markers: [CodexWorkspace.Marker] = []

    func needsHeader(_ title: String) -> Bool {
        guard let group = workspaces.groups[title] else { return false }
        return group.incomplete || group.candidates.count > 1
    }

    func observeHeader(title: String, at: Date, lines: [String], body: [String] = []) {
        let header = workspaces.headerFolder(title: title, lines: lines)
        let response = workspaces.replyFolder(title: title, at: at, lines: body)
        guard let folder = header ?? response, response == nil || header == nil || header == response else { return }
        markers.removeAll { at.timeIntervalSince($0.at) > 180 }
        markers.append(.init(at: at, title: title, folder: folder))
    }

    func foreground(_ drafts: [SegmentDraft], links: [String:CodexWorkspace.Link]) -> [SegmentDraft] {
        guard !links.isEmpty else { return drafts }
        let folders = Set(links.keys)
        let now = Date()
        // Refresh only the matching transcripts if a submission arrived between
        // dashboard polls. Never rescan the entire sessions tree on each window switch.
        let titles = Set(drafts.compactMap(\.windowTitle))
        _ = scan(folders: folders, now: now, refreshing: titles)
        return drafts.map { raw in
            var draft = raw
            if let id = workspaces.resolve(raw, links: links, markers: markers) {
                draft.extra[CodexWorkspace.field] = id
            }
            return draft
        }
    }
    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        codex = home.appendingPathComponent(".codex/sessions")
        claude = home.appendingPathComponent(".claude/projects")
    }

    public func scan(folders: Set<String>, now: Date) -> [AgentActivity] {
        scan(folders: folders, now: now, refreshing: [], checkHandoffs: true)
    }

    private var indexDate: Date?
    private var ambiguousLogs: [String:Set<URL>] = [:]
    private func scan(folders: Set<String>, now: Date, refreshing titles: Set<String>, checkHandoffs: Bool = false) -> [AgentActivity] {
        if selection != folders { workspaces = CodexWorkspace(); markers.removeAll(); ambiguousLogs.removeAll() }
        guard !folders.isEmpty else { cache.removeAll(); selection = []; return [] }
        let recent = selection == folders && (0..<12).contains(now.timeIntervalSince(lastScan))
        var refresh = Set(titles.flatMap { ambiguousLogs[$0] ?? [] })
        // Keep the full-scan throttle. Revisit only changed active Codex logs
        // on a dashboard tick so a short question isn't hidden by the cache.
        if recent && checkHandoffs {
            for (file, entry) in cache {
                guard let event = entry.activity, event.client == "Codex",
                      event.pendingQuestion != nil || event.answeredAt != nil || event.phase(at: now) == .running else { continue }
                let meta = try? URL(fileURLWithPath: file.path).resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                if meta?.contentModificationDate != entry.modified || meta?.fileSize != entry.size {
                    refresh.insert(file)
                }
            }
        }
        let index = codex.deletingLastPathComponent().appendingPathComponent("session_index.jsonl")
        if recent, refresh.isEmpty {
            if titles.isEmpty || (try? index.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) == indexDate {
                return cache.values.compactMap(\.activity)
            }
        }
        if selection != folders { cache.removeAll(); selection = folders }
        if !recent { lastScan = now }
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
        var next: [URL: Cached] = recent ? cache : [:]
        func visit(_ file: URL, client: String) {
            guard file.pathExtension == "jsonl",
                  let meta = try? file.resourceValues(forKeys: Set(keys)), meta.isRegularFile == true, meta.isSymbolicLink != true,
                  let modified = meta.contentModificationDate, modified > now.addingTimeInterval(-14 * 86400),
                  let size = meta.fileSize, size > 0 else { return }
            if let old = cache[file], old.modified == modified && old.size == size { next[file] = old; return }
            guard let handle = try? FileHandle(forReadingFrom: file) else { return }
            defer { try? handle.close() }
            guard let head = try? handle.read(upToCount: 262144) else { return }
            let decoder = JSONDecoder()
            var threadID: String?
            var folder: String?
            var title = ""
            for bytes in head.split(separator: 10).prefix(50) where bytes.count < 262144 {
                guard let l = try? decoder.decode(AgentLog.Line.self, from: Data(bytes)) else { continue }
                if client == "Codex", l.type == "session_meta" { folder = l.payload?.cwd; threadID = l.payload?.id; break }
                if client == "Claude", l.type == "custom-title", let name = l.customTitle {
                    title = String(AgentLog.excerpt(name).prefix(48))
                }
                if client == "Claude", let path = l.cwd, l.isSidechain != true { folder = path; break }
            }
            guard let folder, folders.contains(folder) else {
                next[file] = Cached(modified: modified, size: size, activity: nil)
                return
            }
            do {
                try handle.seek(toOffset: UInt64(max(0,size - 1024 * 1024)))
                let data = try handle.read(upToCount: 1024 * 1024) ?? Data()
                let id = file.deletingPathExtension().lastPathComponent
                var activity = AgentLog.parse(data, client: client, session: id, folder: folder)
                if activity?.title == "" { activity?.title = title }
                if client == "Codex", var update = activity, let previous = cache[file]?.activity {
                    update.submissions = Array(Set(previous.submissions + update.submissions).sorted().suffix(32))
                    if let previousTime = previous.replies.last?.at {
                        let newer = update.replies.filter { $0.at > previousTime }
                        update.replies = Array((previous.replies + newer).suffix(10))
                    }
                    activity = update
                }
                next[file] = Cached(modified: modified, size: size, activity: activity ?? cache[file]?.activity,
                                    threadID: client == "Codex" ? (threadID ?? String(id.suffix(36))) : nil,
                                    codexFolder: client == "Codex" ? folder : nil,
                                    reviewSource: AgentActivity(client: client, session: id, folder: folder,
                                                              phase: .stale, time: modified, detail: ""))
            } catch { return }
        }
        if recent {
            for file in refresh {
                next[file] = nil
                visit(URL(fileURLWithPath: file.path), client: "Codex")
            }
        } else {
            if let files = fm.enumerator(at: codex, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) {
                for case let file as URL in files { visit(file, client: "Codex") }
            }
            for folder in folders {
                let encoded = folder.replacingOccurrences(of: #"[^a-zA-Z0-9-]"#, with: "-", options: .regularExpression)
                let dir = claude.appendingPathComponent(encoded)
                for file in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? [] {
                    visit(file, client: "Claude")
                }
            }
        }
        // Read only the recent index tail and keep titles for matching rollout IDs.
        var matching: [String:URL] = [:]
        for (file, entry) in next {
            if let id = entry.threadID { matching[id] = file }
        }
        workspaces = CodexWorkspace()
        ambiguousLogs.removeAll()
        indexDate = try? index.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        if !matching.isEmpty, let handle = try? FileHandle(forReadingFrom: index) {
            defer { try? handle.close() }
            struct Title: Decodable { let id: String; let thread_name: String }
            let decoder = JSONDecoder()
            if let size = try? handle.seekToEnd(),
               (try? handle.seek(toOffset: size > 1048576 ? size - 1048576 : 0)) != nil,
               let data = try? handle.read(upToCount: 1048576) {
                var names: [String:String] = [:]
                for line in data.split(separator: 10) {
                    if let item = try? decoder.decode(Title.self, from: Data(line)) {
                        names[item.id] = item.thread_name
                    }
                }
                var selected: [String:CodexWorkspace.Candidate] = [:]
                for (id, file) in matching {
                    guard let name = names[id], let folder = next[file]?.codexFolder else { continue }
                    next[file]?.activity?.title = String(AgentLog.excerpt(name).prefix(48))
                    selected[id] = .init(folder: folder, submissions: next[file]?.activity?.submissions ?? [], replies: next[file]?.activity?.replies ?? [])
                }
                workspaces = CodexWorkspace(names: names, selected: selected, complete: size <= 1048576)
                for (id, file) in matching {
                    if let name = names[id], needsHeader(name) { ambiguousLogs[name, default: []].insert(file) }
                }
            }
        }
        cache = next
        return next.values.compactMap(\.activity)
    }
}
