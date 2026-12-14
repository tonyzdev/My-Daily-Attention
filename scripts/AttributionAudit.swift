import Foundation
import GRDB

@testable import MDACore

/// Offline replay. The reference is an archived successful call. A second output
/// must have been generated from that exact input, never from another day's prompt.
@main struct AttributionAudit {
  struct Pair {
    let id: String
    let lines: [SubtitleBatcher.Line]
    let outputs: [SubtitleAttribution.Output]
    let start: Double
    let end: Double
  }
  static func main() throws {
    let night = CommandLine.arguments.contains("--night")
    guard CommandLine.arguments.count == 2 || (night && CommandLine.arguments.count == 3) else {
      print("Usage: scripts/audit-attribution <replay-directory> [--night]")
      exit(2)
    }
    let dir = URL(fileURLWithPath: CommandLine.arguments[1])
    let cutoff = try String(contentsOf: dir.appendingPathComponent("cutoff"), encoding: .utf8)
    guard let end = Double(cutoff.trimmingCharacters(in: .whitespacesAndNewlines)) else { exit(2) }
    var config = Configuration()
    config.readonly = true
    let source = try DatabaseQueue(path: AppPaths.databaseURL.path, configuration: config)
    let copy = try DatabaseQueue()
    try source.backup(to: copy)
    let store = try AppDatabase(copy)
    try store.writer.write { db in
      let rows = try Row.fetchAll(
        db,
        sql:
          "SELECT id,input_json,output_json,(SELECT scope_start FROM derivations WHERE llm_call_id=llm_calls.id AND kind='attribution' LIMIT 1) AS start_time FROM llm_calls WHERE status='ok' AND task_name=? AND started_at>=? AND started_at<? ORDER BY started_at DESC",
        arguments: [night ? DaydreamAttribution.name : SubtitleAttribution.name, end - 172800, end])
      var seen = Set<String>()
      var pairs = [Pair]()
      for row in rows {
        let file = dir.appendingPathComponent((row["id"] as String) + ".json")
        guard FileManager.default.fileExists(atPath: file.path) else { continue }
        let input = try JSON.decode(SubtitleAttribution.Input.self, row["input_json"])
        guard seen.insert(input.batchID).inserted else { continue }
        let lines: [SubtitleBatcher.Line]
        if night {
          guard let start: Double = row["start_time"],
            let idx = Int(input.batchID.split(separator: ":").last ?? "")
          else { continue }
          let day = TodayReader.dayStart(for: Date(timeIntervalSince1970: start)).unix
          let all = try Daydream.dayLines(db, from: day, to: day + 86400)
          lines = all.dropFirst(idx * Daydream.chunkLines).prefix(Daydream.chunkLines).enumerated()
            .map { i, line in
              var x = line
              x.i = i
              return x
            }
        } else {
          lines = try SubtitleBatcher.lines(ofBatch: input.batchID, db)
        }
        guard input.lineCount == lines.count, let lo = lines.first?.start, let hi = lines.last?.end,
          let original = try JSONSerialization.jsonObject(with: Data(input.subtitles.utf8))
            as? NSDictionary,
          let fresh = try JSONSerialization.jsonObject(
            with: Data(SubtitleBatcher.llmJSON(lines).utf8)) as? NSDictionary,
          original == fresh
        else { continue }
        let output = try JSONDecoder().decode(
          SubtitleAttribution.Output.self, from: Data(contentsOf: file))
        pairs.append(
          Pair(
            id: input.batchID, lines: lines,
            outputs: [
              try JSON.decode(SubtitleAttribution.Output.self, row["output_json"]), output,
            ], start: lo, end: hi))
      }
      guard !pairs.isEmpty else {
        print("No matching archived input")
        exit(1)
      }
      let now = Date(timeIntervalSince1970: end)
      let days = Set(pairs.map { TodayReader.dayStart(for: Date(timeIntervalSince1970: $0.start)) })
        .sorted()
      let spheres = try Sphere.fetchAll(db)
      let names = Dictionary(uniqueKeysWithValues: spheres.map { ($0.id, $0.name) })
      for quick in night ? [false] : [true, false] {
        var both = [[TodaySnapshot]]()
        for trial in 0...1 {
          try db.inSavepoint {
            for pair in pairs.reversed() {
              _ = try SubtitleAttributionJob.apply(
                pair.outputs[trial], callID: nil, batchID: pair.id, lines: pair.lines,
                range: (pair.start, pair.end), spheres: spheres,
                producer: night ? .daydream : .aiQuick,
                promptVersion: night
                  ? DaydreamAttribution.promptVersion : SubtitleAttribution.promptVersion, db: db)
            }
            if quick {
              try db.execute(
                sql:
                  "CREATE TEMP VIEW derivations AS SELECT rowid AS rowid,* FROM main.derivations WHERE producer!='daydream' OR kind!='attribution' OR scope_end<=\(days[0].unix)"
              )
            }
            both.append(
              try days.map { day in
                let p = DayPeriod(
                  day: DayKey.string(for: day), start: day, end: day.addingTimeInterval(86400),
                  isCalendar: true)
                return try TodayReader.snapshot(db, now: now, period: p)
              })
            return .rollback
          }
        }
        for (i, day) in days.enumerated() {
          let snaps = both.map { $0[i] }
          let cards = snaps.map { s in
            DayKey.string(for: day) == DayKey.string(for: now)
              ? s.active
              : (s.active + s.dayLines).filter {
                $0.actualSeconds > 0 || $0.plannedSeconds > 0 || !$0.doneSteps.isEmpty
              }
          }
          let spans = zip(snaps, cards).map {
            ActivityOverview(actual: $0.actual, cardIDs: Set($1.map(\.id)), streaks: $0.streaks)
              .spans
          }
          let lo = day.unix
          let hi = min(end, lo + 86400)
          let segs = try SegmentRow.fetchAll(
            db,
            sql: "SELECT * FROM activity_segments WHERE start_at<? AND end_at>? ORDER BY start_at",
            arguments: [hi, lo])
          var bounds = Set([lo, hi])
          var raw = [(Double, Double, Bool)]()
          for p in pairs where p.start < hi && p.end > lo {
            let runs = p.outputs.map {
              SubtitleAttributionJob.normalize($0.runs, lineCount: p.lines.count)
            }
            for (idx, line) in p.lines.enumerated() {
              let tags = runs.map { set in
                set.first { $0.first_line <= idx && idx <= $0.last_line }!
              }
              let a = max(lo, line.start)
              let b = min(hi, line.end)
              if a < b {
                raw.append(
                  (a, b, tags[0].kind != tags[1].kind || tags[0].sphere_id != tags[1].sphere_id))
                bounds.insert(a)
                bounds.insert(b)
              }
            }
          }
          raw.sort { $0.0 < $1.0 }
          for s in segs {
            bounds.insert(max(lo, s.start_at))
            bounds.insert(min(hi, s.end_at))
          }
          for s in snaps {
            for b in s.actual {
              bounds.insert(b.start.unix)
              bounds.insert(b.end.unix)
            }
          }
          let times = bounds.sorted()
          var r = 0
          var k = 0
          var bi = [0, 0]
          var vi = [0, 0]
          var stats = [String: Double]()
          var apps = [String: [String: Double]]()
          for (a, b) in zip(times, times.dropFirst()) {
            while r < raw.count && raw[r].1 <= a { r += 1 }
            while k < segs.count && segs[k].end_at <= a { k += 1 }
            guard r < raw.count, raw[r].0 <= a, k < segs.count, segs[k].start_at <= a else {
              continue
            }
            let seg = segs[k]
            let dt = b - a
            let app = seg.isAway ? "away" : (seg.app_bundle_id ?? "other")
            func add(_ key: String) {
              stats[key, default: 0] += dt
              apps[app, default: [:]][key, default: 0] += dt
            }
            let blocks = snaps.indices.map { j -> TimelineBlock? in
              let x = snaps[j].actual
              while bi[j] < x.count && x[bi[j]].end.unix <= a { bi[j] += 1 }
              guard bi[j] < x.count, x[bi[j]].start.unix <= a else { return nil }
              return x[bi[j]]
            }
            let view = spans.indices.map { j -> ActivityOverview.Span? in
              let x = spans[j]
              while vi[j] < x.count && x[vi[j]].end.unix <= a { vi[j] += 1 }
              guard vi[j] < x.count, x[vi[j]].start.unix <= a else { return nil }
              return x[vi[j]]
            }
            add("total")
            if seg.isAway {
              if blocks[0]?.isAway != blocks[1]?.isAway { add("awayFlip") }
              continue
            }
            add("present")
            if raw[r].2 { add("raw") }
            if view[0]?.tone != view[1]?.tone {
              add("color")
            } else if view[0]?.opacity != view[1]?.opacity {
              add("shade")
            }
            if blocks[0]?.activityKind != blocks[1]?.activityKind { add("kind") }
            if blocks[0]?.sphereId != blocks[1]?.sphereId { add("line") }
            for j in 0...1 {
              if blocks[j]?.activityKind == .unknown { add("unknown\(j)") }
              if blocks[j]?.activityKind == .project { add("project\(j)") }
              if let origin = blocks[j]?.source { add("origin\(j)." + origin) }
            }
          }
          var values = [String: [Double]]()
          for j in 0...1 {
            for card in cards[j] {
              values[names[card.id] ?? card.id, default: [0, 0]][j] = card.actualSeconds
            }
          }
          let obj: [String: Any] = [
            "night": night, "day": DayKey.string(for: day), "quick": quick, "stats": stats,
            "apps": apps, "cards": values, "switches": snaps.map { $0.stats.switches },
            "batches": pairs.count, "eligible": rows.count, "lines": raw.count,
          ]
          print(
            String(
              decoding: try JSONSerialization.data(withJSONObject: obj, options: .sortedKeys),
              as: UTF8.self))
        }
      }
    }
  }
}
