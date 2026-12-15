import Foundation
import GRDB

// MARK: - Step outputs (stored in daydream_steps.output_json; the report reads them)

public struct ReconRow: Codable, Sendable, Equatable {
    public var sphere_id: String
    public var name: String
    public var status: String
    public var planned_min: Int
    public var actual_min: Int
    public var longest_min: Int
    public var switch_aways: Int
    public var includedChildren: [String]? = nil
}

public struct TimelineRef: Codable, Sendable, Equatable {
    public var ref: String
    public var time: String
    public var minutes: Int
    public var sphere: String
    public var label: String
    public var is_switch: Bool
    public var run_id: String
}

public struct Reconciliation: Codable, Sendable, Equatable {
    public var day: String
    public var rows: [ReconRow]
    public var at_computer_min: Int
    public var longest_min: Int
    public var switches: Int
    public var unattributed_min: Int
    public var away_min: Int
    public var first_activity: String?
    public var last_activity: String?
    /// Stretches ≥ 30 min without any record between the first and last activity.
    public var gaps: [String]
    public var hourly: [String]
    public var streaks: [String]
    public var timeline: [TimelineRef]
    public var segments: Int
    public var shots_total: Int
    public var shots_kept: Int
}

public struct AttributionStepOutput: Codable, Sendable { public var part: Int; public var parts: Int; public var lines: Int; public var runs: Int }

public struct ReviewStepOutput: Codable, Sendable {
    public var review: DaydreamReview.Output
    public var trace: [String]
    public var newFactIDs: [String]
    public var shotIDs: [String]
}

public struct PlanStepOutput: Codable, Sendable {
    public var skipped: String?
    public var versions: Int
    public var problems: [[String]]
    public var output: DaydreamPlan.Output?
    public var final: [DaydreamPlan.Block]
    public var trace: String
    /// The date the plan's clock times count from (the next waking period's wake date). Optional: older runs.
    public var planDay: String? = nil
    public var awaitingPresentation: Bool? = nil
}

public struct MorningReport: Codable, Sendable, Equatable {
    public struct Row: Codable, Sendable, Equatable {
        public var name: String; public var status: String
        public var colorToken: String? = nil // Absent from older reports.
        public var planned_min: Int; public var actual_min: Int; public var longest_min: Int; public var switch_aways: Int
        public var includedChildren: [String]? = nil
    }
    public struct PlanBlock: Codable, Sendable, Equatable {
        public var start: String; public var end: String; public var sphere: String; public var title: String; public var is_focus: Bool
    }
    public struct Call: Codable, Sendable, Equatable {
        public var id: String; public var task: String; public var model: String; public var seconds: Double; public var status: String
    }
    public var runID: String
    public var day: String
    public var tomorrow: String
    public var trigger: String
    public var generatedAt: Double
    public var rows: [Row]
    public var atComputerMin: Int
    public var longestMin: Int
    public var switches: Int
    public var unattributedMin: Int
    public var mismatch: String
    public var patterns: [DaydreamReview.Pattern]
    public var adjustments: [String]
    public var plan: [PlanBlock]
    public var suggestions: [String]
    public var question: String?
    public var trace: [String]
    public var calls: [Call]
    public var wallSeconds: Double
    public var archiveDir: String?
    /// "Is this line over?" questions raised tonight (answered in the widget). nil in reports before v2.
    public var lineChecks: [String]? = nil
    /// "waking" when the reviewed day was a waking period; nil = an older report about a calendar day (not re-run).
    public var coverage: String? = nil
    public var dayKind: String? = nil
    public var isCalendarDay: Bool { dayKind != "waking" }
}
