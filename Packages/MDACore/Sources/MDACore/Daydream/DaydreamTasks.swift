import Foundation
import GRDB

// MARK: - Deep tasks

/// Same contract as the daytime SubtitleAttribution (same output schema and judging principles), but run on the
/// deep model over the whole day, with a header telling it this is the nightly recompute.
public struct DaydreamAttribution: LLMTask {
    public typealias Input = SubtitleAttribution.Input
    public typealias Output = SubtitleAttribution.Output
    public static let name = "DaydreamAttribution"
    public static let promptVersion = "daydream_attribution.v6(subtitle_attribution.v12)"
    public static let tier = LLMTier.deep
    public static let outputSchema = SubtitleAttribution.outputSchema
    public var part: Int
    public var parts: Int
    public init(part: Int, parts: Int) { self.part = part; self.parts = parts }

    public func prompt(for input: Input) -> String {
        """
        【夜间日梦 · 整天重算，第 \(part)/\(parts) 段】白天每 20 分钟用快速模型归过一次线，现在用完整一天的上下文重新判断。
        判定原则和白天完全相同（见下文），不要自行放宽或收紧；但请利用更长的上下文修正白天可能的误判，
        例如：一段看似无关的浏览其实是在为某条线查资料，或者短暂的切换其实属于同一条线。

        \(SubtitleAttribution().prompt(for: input))
        """
    }
}

public struct DaydreamReview: LLMTask {
    public static let name = "DaydreamReview"
    public static let promptVersion = "daydream_review.v12"
    public static let tier = LLMTier.deep

    public struct SphereRef: Codable, Sendable {
        public var id: String; public var name: String; public var status: String; public var next_step: String?
        /// Whole days since the line last had attributed work (nil = never).
        public var days_since_active: Int? = nil
        /// An "is it over?" question is already waiting for the user: don't ask again.
        public var check_open: Bool = false
    }
    public struct FactRef: Codable, Sendable {
        public var id: String; public var statement: String; public var confidence: Double; public var evidence_count: Int
        /// "stated" = the user's own rule, "observed" = seen in the records. Optional: older inputs decode.
        public var source: String? = nil
        /// Observed: separate waking periods it has been seen in.
        public var evidence_days: Int? = nil
    }
    public struct ShotRef: Codable, Sendable { public var ref: String; public var time: String; public var sphere: String; public var ocr: String }
    public struct Input: Codable, Sendable {
        public var day: String
        public var spheres: [SphereRef]
        public var reconciliation: Reconciliation
        public var keyframes: [String]
        public var pasted: [String]
        public var facts: [FactRef]
        public var history: [String]
        public var answers: [String]
        public var shots: [ShotRef]
        public var imagePaths: [String]
        /// SecretaryState.promptBlock: where the user is and what they said about themselves (optional: older inputs decode).
        public var secretary: String? = nil
        /// Open to-dos without a line (optional: older inputs decode).
        public var todos: [String]? = nil
    }
    public struct Pattern: Codable, Sendable, Equatable { public var statement: String; public var occurrences: Int; public var evidence: [String] }
    public struct ProfileUpdate: Codable, Sendable, Equatable {
        public var fact_id: String?; public var statement: String; public var confidence: Double; public var evidence: [String]
    }
    public struct Suggestion: Codable, Sendable, Equatable { public var sphere_id: String?; public var text: String }
    public struct ProjectUpdate: Codable, Sendable, Equatable {
        public var sphere_id: String
        public var kind: String
        public var text: String
        public var ref: String
    }
    public struct LineCheck: Codable, Sendable, Equatable { public var sphere_id: String; public var kind: String; public var evidence: String }
    public struct Output: Codable, Sendable, Equatable {
        public var mismatch: String
        public var patterns: [Pattern]
        public var profile_updates: [ProfileUpdate]
        public var suggestions: [Suggestion]
        public var question: String?
        public var notes_for_planner: String
        /// Optional only so review outputs stored before v2 still decode.
        public var line_checks: [LineCheck]? = nil
        public var project_updates: [ProjectUpdate]? = nil
    }

    public static let outputSchema = """
    {
      "type": "object", "additionalProperties": false,
      "required": ["mismatch","patterns","profile_updates","suggestions","question","notes_for_planner","line_checks","project_updates"],
      "properties": {
        "mismatch": {"type": "string", "description": "计划与实际的错位，1–2 句，只用记录值"},
        "patterns": {"type": "array", "items": {
          "type": "object", "additionalProperties": false, "required": ["statement","occurrences","evidence"],
          "properties": {
            "statement": {"type": "string"},
            "occurrences": {"type": "integer"},
            "evidence": {"type": "array", "items": {"type": "string"}}
          }}},
        "profile_updates": {"type": "array", "items": {
          "type": "object", "additionalProperties": false, "required": ["fact_id","statement","confidence","evidence"],
          "properties": {
            "fact_id": {"type": ["string","null"]},
            "statement": {"type": "string"},
            "confidence": {"type": "number"},
            "evidence": {"type": "array", "items": {"type": "string"}}
          }}},
        "suggestions": {"type": "array", "items": {
          "type": "object", "additionalProperties": false, "required": ["sphere_id","text"],
          "properties": {"sphere_id": {"type": ["string","null"]}, "text": {"type": "string"}}}},
        "question": {"type": ["string","null"]},
        "notes_for_planner": {"type": "string"},
        "project_updates": {"type":"array","items":{
          "type":"object","additionalProperties":false,"required":["sphere_id","kind","text","ref"],
          "properties":{"sphere_id":{"type":"string"},"kind":{"type":"string","enum":["progress","decision","blocker"]},
                        "text":{"type":"string"},"ref":{"type":"string"}}}},
        "line_checks": {"type": "array", "items": {
          "type": "object", "additionalProperties": false, "required": ["sphere_id","kind","evidence"],
          "properties": {"sphere_id": {"type": "string"}, "kind": {"type": "string", "enum": ["maybe_done","stale"]}, "evidence": {"type": "string"}}}}
      }
    }
    """

    public init() {}

    public func prompt(for input: Input) -> String {
        """
        你在为用户做夜间复盘（"日梦"）。不要执行命令，不要读写文件，不要上网。下面是 \(input.day)（北京时间）的记录。
        \(input.imagePaths.isEmpty ? "没有附图，截图证据仅限 OCR 片段。" : "附图按顺序对应 shots 里的 S1、S2…，请结合画面与 OCR 复盘。")

        要做的事：
        1. mismatch：按工作线对比计划和实际，指出最大的错位（用户想把注意力给哪条线，实际给了哪条线），1–2 句。没有计划时，说明实际注意力的分布。
        2. patterns：找出行为模式（例如卡住时转去某类事、某个时段更专注、切走前停在同一处）。每条必须有证据（evidence 填时间线编号 R… 或截图编号 S…）；
           occurrences 是这个模式在历史记录和今天合计出现的次数（结合 history 和偏好档案判断，不确定就只算今天）。没有把握就不写，宁缺毋滥。
        归线和专注时长是根据前台活动推测的，无法证明工作成果。计划分钟只含已确认安排。不要把未安排的活动当成失约，单日行为不能当成用户偏好。
        3. profile_updates：更新长期偏好档案里"观察到的倾向"。和已有 source=observed 的条目是同一个倾向时，填它的 fact_id 并给出新的置信度
           （0–1，有新证据就上调，有反例就下调）；新发现的倾向 fact_id=null。evidence 填 R…/S… 编号。只写对之后分析有用、可被数据检验的倾向，不写评价。
           source=stated 的条目是用户自己说的规则，不要改写，也不要填它的 fact_id；记录和它不符时，在 question 里问用户。
           evidence_days 是这个倾向已经在几个不同日期里出现过；不到几个不同日期的倾向不会交给排计划那一步，所以不必为了凑数重复写同一天的现象。
        4. suggestions：给用户的建议，最多 3 条（会在晨报里标成「建议」）。如果某条搁置线（status=shelved）实际上今天花了不少时间，建议把它换上来。
        5. question：最多一个问题，问记录本身说不清、只有用户知道的事（例如长时间没有记录时是离开了还是在纸上工作）。没有就 null。
        6. notes_for_planner：给排下一天计划那一步的要点（哪段时间适合难的事、哪条线需要保护、要避免什么），3–5 行。
        7. line_checks：工作线是否已经结束，看的是"这件事做没做完"，不是几天没碰。只针对 status 为 active/shelved 且 check_open=false 的线：
           - maybe_done：记录或截图里有完成的迹象（页面或记录里出现了这件事已经交付、提交或收尾的明确状态），evidence 写看到的迹象和编号；
           - stale：days_since_active ≥ 7 且没有任何完成迹象，只是问用户还在不在做，evidence 写"N 天没有记录"。
           只是在等（截止日未到、等审稿、等下一轮）的迹象明显时不要问。没有就给 []。最多 2 条。用户会自己确认，不要据此改计划。

        8. project_updates：只提取有直接证据的新进展、已作出的决定及理由、或具体阻塞。每条给同一工作线的时间线 R 编号 ref。
           不能用时长、打开窗口、计划或自己的建议证明任务已完成。不要记录敏感信息或私人对话。每条最多 100 字，总计最多 3 条，无证据填 []。
           这些只是待核实的草稿，不得当成用户已经确认的项目记忆。
        对账里的「休息/娱乐」(sphere_id=leisure) 是固定类别，不是工作线：如实记录，不评价，不要建议减少它，排计划时也不为它排块。
        原则：数字只引用下面给出的记录值，不要自己编数字；不评价用户；截图里如有聊天、邮件等私人内容，只说活动类型，不转述内容、人名或数字。

        \(input.secretary ?? "秘书的当前认知：（无）")
        工作线：
        \((try? JSON.string(input.spheres)) ?? "[]")
        对账与时间线（R 编号可作为证据引用）：
        includedChildren 为父项目已包含的明细，按父项目总结并说明子项，不重复累计。
        \((try? JSON.string(input.reconciliation)) ?? "{}")
        白天看过的关键帧：
        \(input.keyframes.isEmpty ? "（无）" : input.keyframes.joined(separator: "\n"))
        今天粘贴整理的材料：
        \(input.pasted.isEmpty ? "（无）" : input.pasted.joined(separator: "\n"))
        截图（S 编号，附 OCR 片段）：
        \((try? JSON.string(input.shots)) ?? "[]")
        还没归线的待办：
        \((input.todos ?? []).isEmpty ? "（无）" : (input.todos ?? []).joined(separator: "\n"))
        已有偏好档案：
        \((try? JSON.string(input.facts)) ?? "[]")
        过去 14 天对账与已确认项目记忆：
        \(input.history.isEmpty ? "（暂无）" : input.history.joined(separator: "\n"))
        用户对之前问题的回答：
        \(input.answers.isEmpty ? "（暂无）" : input.answers.joined(separator: "\n"))
        """
    }

    public func images(for input: Input) -> [URL] { input.imagePaths.map(URL.init(fileURLWithPath:)) }
}

public struct DaydreamPlan: LLMTask {
    public static let name = "DaydreamPlan"
    public static let promptVersion = "daydream_plan.v14"
    public static let tier = LLMTier.deep

    public struct StepRef: Codable, Sendable {
        public var id: String; public var text: String
        /// Minutes it takes, and when (the user's word when user_said). Optional: older inputs decode.
        public var estimate_min: Int? = nil; public var when_hint: String? = nil; public var user_said: Bool? = nil
    }
    public struct SphereRef: Codable, Sendable { public var id: String; public var name: String; public var open_steps: [StepRef] }
    public struct Input: Codable, Sendable {
        public var today: String
        public var tomorrow: String
        public var spheres: [SphereRef]
        public var reconciliation: [ReconRow]
        public var hourly: [String]
        public var notes: String
        public var patterns: [String]
        public var facts: [String]
        public var fixedBlocks: [String]
        /// Deadlines and reminders from pastes ("MM-dd HH:mm 截止：…"). Optional so v2 inputs still decode.
        public var deadlines: [String]? = nil
        /// Self-check problems of the previous attempt (empty on v1).
        public var problems: [String]
        public var previousAttempt: [Block]?
        /// "HH:MM–HH:MM" (hours may pass 24) and the personal focus-block limit; optional so older inputs decode.
        public var window: String? = nil
        public var focusMaxMin: Int? = nil
        /// SecretaryState.promptBlock: where the user is and what they said about themselves (optional: older inputs decode).
        public var secretary: String? = nil
        /// Open to-dos without a line (sphere_id "" when planned). Optional: older inputs decode.
        public var todos: [StepRef]? = nil
    }
    public struct Block: Codable, Sendable, Equatable {
        public var start: String; public var end: String; public var sphere_id: String; public var title: String; public var is_focus: Bool
        /// The open step this block is for; nil for a time box. Optional so v1 outputs still decode.
        public var next_step_id: String?
    }
    public struct Output: Codable, Sendable, Equatable { public var blocks: [Block]; public var adjustments: [String]; public var rationale: String }

    public static let outputSchema = """
    {
      "type": "object", "additionalProperties": false, "required": ["blocks","adjustments","rationale"],
      "properties": {
        "blocks": {"type": "array", "items": {
          "type": "object", "additionalProperties": false, "required": ["start","end","sphere_id","title","is_focus","next_step_id"],
          "properties": {
            "start": {"type": "string", "description": "HH:MM，北京时间"},
            "end": {"type": "string", "description": "HH:MM；小时数可以超过 24，表示次日凌晨"},
            "sphere_id": {"type": "string", "description": "工作线 id；做没归线的待办时为空字符串"},
            "title": {"type": "string", "description": "≤15 字"},
            "is_focus": {"type": "boolean"},
            "next_step_id": {"type": ["string","null"], "description": "这块要做的那一步（open_steps 里的 id）；集中回消息之类的时间盒填 null"}
          }}},
        "adjustments": {"type": "array", "items": {"type": "string"}},
        "rationale": {"type": "string"}
      }
    }
    """

    public init() {}

    public func prompt(for input: Input) -> String {
        """
        你在为用户排目标日期（按北京时间 \(input.tomorrow) 的钟点）的计划。不要执行命令，不要读写文件，不要上网。
        规则（违反会被自检打回）：
        - 这是建议。优先明确待办、截止时间和用户填写的目标。只有项目名或历史耗时不足以排程，没有依据就留空。不要把短期作息当作偏好。
        - 只用下面列出的活跃工作线（sphere_id 必须是其中之一；做"还没归线的待办"时 sphere_id 为空字符串 ""，next_step_id 填它的 id）；时间格式 HH:MM，按 \(input.tomorrow) 的钟点，小时数可以超过 24（表示次日凌晨）。
        - 所有块都落在 \(input.window ?? "用户醒着的时段") 之内：不要排到窗口外。常用电脑时段只用于排序，不代表空闲；离开、锁屏和记录缺失都不能视为入睡。
          每块至少 15 分钟；块之间不重叠，也不和"已固定的块"重叠。
        - 专注块（is_focus=true）留给最难、最重要的事，放在复盘认为状态最好的时段；单块不超过 \(input.focusMaxMin.map { "\($0)" } ?? "用户能保持的") 分钟（用户自己的基线），
          深度专注全天合计不超过 4 小时（超过后收益很小）。其余块是浅层工作（is_focus=false）。块之间留出余量。
        - 待办带 estimate_min（大概多少分钟）和 when_hint（大概何时；user_said=true 是用户亲口说的，按用户说的放）。
        - 一块只做一件事：要推进某一步就填它的 next_step_id（必须是这条线 open_steps 里的，或还没归线的待办），标题写那一步；不要把几件事塞进同一块。没有具体事项的时间盒（例如"集中回消息"）填 null。这一步提前做完时，对应的块会显示为已完成。
        - adjustments：相对这一天的做法，下一天要做的最多 3 处调整，每条一句，具体可执行（说清哪一块、挪到什么时段或改成什么），依据来自记录。
        - rationale：2–3 句说明依据，只引用给出的记录值。
        \(input.problems.isEmpty ? "" : "\n上一版没有通过自检，问题如下，请修正后重新给出完整计划：\n" + input.problems.map { "- \($0)" }.joined(separator: "\n") + "\n上一版：\((try? JSON.string(input.previousAttempt ?? [])) ?? "[]")\n")
        \(input.secretary ?? "秘书的当前认知：（无）")
        活跃工作线（open_steps 是还没做完的步骤）：
        \((try? JSON.string(input.spheres)) ?? "[]")
        还没归线的待办：
        \((try? JSON.string(input.todos ?? [])) ?? "[]")
        今天（\(input.today)）的对账：
        includedChildren 为父项目已包含的明细，按父项目总结并说明子项，不重复累计。
        \((try? JSON.string(input.reconciliation)) ?? "[]")
        今天每小时的投入（分钟）：
        \(input.hourly.isEmpty ? "（无）" : input.hourly.joined(separator: "\n"))
        复盘给排计划的要点：
        \(input.notes.isEmpty ? "（无）" : input.notes)
        行为模式：
        \(input.patterns.isEmpty ? "（无）" : input.patterns.map { "- \($0)" }.joined(separator: "\n"))
        \(ProfileFacts.heading)
        \(input.facts.isEmpty ? "（暂无）" : input.facts.map { "- \($0)" }.joined(separator: "\n"))
        已固定的块（用户自己排的，不要动）：
        \(input.fixedBlocks.isEmpty ? "（无）" : input.fixedBlocks.joined(separator: "\n"))
        用户记下的截止和提醒（有截止的事要倒排：截止前留够时间做完，临近的优先排；提醒的时刻不要排专注块）：
        \((input.deadlines ?? []).isEmpty ? "（无）" : (input.deadlines ?? []).joined(separator: "\n"))
        """
    }
}
