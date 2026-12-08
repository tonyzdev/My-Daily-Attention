import Foundation
import GRDB
import Testing
@testable import MDACore

/// Live: replays archived codex calls (inputs from a copy of the real DB) through DeepSeek and compares.
///   MDA_LIVE_DS=1 MDA_DS_COPY=/path/copy.sqlite MDA_DEEPSEEK_API_KEY=… swift test --filter LiveDeepSeek
/// Prints aggregate agreement only (no screen text).
@Suite(.serialized) struct LiveDeepSeekTests {
    static var enabled: Bool { ProcessInfo.processInfo.environment["MDA_LIVE_DS"] == "1" }
    static let copy = ProcessInfo.processInfo.environment["MDA_DS_COPY"] ?? ""

    struct Archived { var input: String; var output: String; var ms: Int }
    static func archived(_ task: String, limit: Int) throws -> [Archived] {
        let q = try DatabaseQueue(path: copy, configuration: { var c = Configuration(); c.readonly = true; return c }())
        return try q.read { db in
            try Row.fetchAll(db, sql: """
                SELECT input_json, output_json, duration_ms FROM llm_calls
                WHERE task_name = ? AND status = 'ok' AND backend = 'codex-cli' AND image_count = 0 AND web_search = 0
                  AND started_at BETWEEN strftime('%s','2026-12-06 16:00:00') AND strftime('%s','2026-12-08 16:00:00')
                ORDER BY length(input_json) DESC LIMIT ?
                """, arguments: [task, limit]).map { Archived(input: $0[0], output: $0[1], ms: $0[2]) }
        }
    }
    static func runner() throws -> (LLMRunner, AppDatabase) {
        let db = try AppDatabase.inMemory()
        let ds = DeepSeekBackend(apiKey: { ProcessInfo.processInfo.environment["MDA_DEEPSEEK_API_KEY"] })
        let r = LLMRunner(db: db, backend: FakeBackend { _ in throw LLMError.backendUnavailable("codex not used") }, secondary: ds, archiveRoot: nil)
        try r.settings.set(SettingKey.fastBackend, "deepseek")
        return (r, db)
    }
    static func calls(_ db: AppDatabase) throws -> [String] {
        try db.writer.read { try String.fetchAll($0, sql: "SELECT status || ' ' || backend || ' ' || model || ' ' || duration_ms || 'ms ' || COALESCE(error,'') FROM llm_calls ORDER BY started_at") }
    }

    @Test(.enabled(if: enabled)) func subtitleAttribution() async throws {
        for a in try Self.archived(SubtitleAttribution.name, limit: 3) {
            let (runner, db) = try Self.runner()
            let input = try JSON.decode(SubtitleAttribution.Input.self, a.input)
            let codex = try JSON.decode(SubtitleAttribution.Output.self, a.output)
            let out = try await runner.run(SubtitleAttribution(), input).output
            func perLine(_ o: SubtitleAttribution.Output) -> [Int: String] {
                var m: [Int: String] = [:]
                for r in o.runs where r.first_line <= r.last_line { for i in r.first_line...r.last_line { m[i] = r.sphere_id ?? (r.proposed_sphere_name.map { "new:" + $0 } ?? r.kind) } }
                return m
            }
            let c = perLine(codex), d = perLine(out)
            let same = (1...input.lineCount).filter { c[$0] != nil && c[$0] == d[$0] }.count
            let covered = (1...input.lineCount).filter { d[$0] != nil }.count
            print("LIVE-DS attribution lines=\(input.lineCount) agree=\(same) (\(same * 100 / max(1, input.lineCount))%) covered=\(covered) runs codex=\(codex.runs.count) ds=\(out.runs.count) switches codex=\(codex.runs.filter(\.is_switch).count) ds=\(out.runs.filter(\.is_switch).count) codexMs=\(a.ms)")
            for l in try Self.calls(db) { print("LIVE-DS   call \(l)") }
        }
    }

    @Test(.enabled(if: enabled)) func quickTidy() async throws {
        for a in try Self.archived(QuickTidy.name, limit: 6) {
            let (runner, db) = try Self.runner()
            // Inputs archived before openSteps / recentTime existed: fill them in empty.
            var obj = try JSONSerialization.jsonObject(with: Data(a.input.utf8)) as! [String: Any]
            for k in ["openSteps", "recentTime"] where obj[k] == nil { obj[k] = [Any]() }
            let input = try JSONDecoder().decode(QuickTidy.Input.self, from: try JSONSerialization.data(withJSONObject: obj))
            let codex = try JSON.decode(QuickTidy.Output.self, a.output)
            let out = try await runner.run(QuickTidy(), input).output
            for c in codex.items {
                guard let d = out.items.first(where: { $0.entry_id == c.entry_id }) else { print("LIVE-DS tidy item missing"); continue }
                if ProcessInfo.processInfo.environment["MDA_DS_VERBOSE"] == "1", c.sphere_id != d.sphere_id {
                    let n = Dictionary(uniqueKeysWithValues: input.spheres.map { ($0.id, $0.name) })
                    let text = input.items.first { $0.entryId == c.entry_id }.map { String(($0.text ?? $0.url ?? "").prefix(60)) } ?? ""
                    print("LIVE-DS-V \(text) | codex=\(c.sphere_id.flatMap { n[$0] } ?? c.proposed_sphere_name ?? "-") ds=\(d.sphere_id.flatMap { n[$0] } ?? d.proposed_sphere_name ?? "-")")
                }
                print("LIVE-DS tidy sameLine=\(c.sphere_id == d.sphere_id) codexNew=\(c.proposed_sphere_name != nil) dsNew=\(d.proposed_sphere_name != nil) intents codex=\(c.intents ?? []) ds=\(d.intents ?? []) codexMs=\(a.ms)")
            }
            for l in try Self.calls(db) { print("LIVE-DS   call \(l)") }
        }
    }
}
