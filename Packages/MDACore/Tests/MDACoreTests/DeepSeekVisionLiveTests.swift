import CoreGraphics
import ImageIO
import Foundation
import GRDB
import Testing
@testable import MDACore

/// Opt-in, billable. Only synthetic data in an isolated database. Run review before
/// keyframes so the review can't learn the answer from a saved frame description.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MDA_LIVE_VISION"] == "1"))
struct DeepSeekVisionLiveTests {
    @Test func reviewAndKeyframes() async throws {
        let (runner, store) = try LiveDeepSeekTests.runner()
        try runner.settings.set(SettingKey.deepseekFastModel, "deepseek-chat")
        try runner.settings.set(SettingKey.deepseekDeepModel, "deepseek-chat")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pipe = ScreenshotPipeline(db: store, dir: dir, ocr: { _ in "" })
        let base = bj("2026-12-09 10:00").unix
        let line = Sphere(name: "图标设计", status: .active, slot: 0)
        let ctx = try #require(CGContext(data: nil, width: 1600, height: 900, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 1600, height: 900))
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fillEllipse(in: CGRect(x: 120, y: 150, width: 600, height: 600))
        ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 880, y: 150, width: 600, height: 600))
        let image = try #require(ctx.makeImage())
        _ = try await pipe.process(image, at: Date(timeIntervalSince1970: base + 30), bundleID: "test")
        // The second shot, selected by review, contains a delivery status visible only in pixels.
        let png = QuotaTests.textPNG("ORBIT Published")
        let src = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let status = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        _ = try await pipe.process(status, at: Date(timeIntervalSince1970: base + 1100), bundleID: "test")
        let picks = try await store.writer.write { db in
            try line.insert(db)
            let d = Derivation(kind: "attribution", producer: .aiQuick, scopeStart: base, scopeEnd: base + 1200)
            try d.insert(db)
            try db.execute(sql: """
                INSERT INTO activity_segments(id,start_at,end_at,event) VALUES ('a',?,?,'start');
                INSERT INTO attributed_runs(id,derivation_id,start_at,end_at,sphere_id,is_switch,label,segment_ids)
                VALUES ('x',?,?,?,?,1,'图标设计','["a"]');
                INSERT INTO daydream_runs(id,day,trigger,scope_start,scope_end,started_at,status)
                VALUES ('r','2026-12-09','manual',?,?,?,'running');
                """, arguments: [base,base+1200,d.id,base,base+1200,line.id,base-60,base+1300,base+1300])
            return try KeyframePicker.pick(db, derivationID: d.id)
        }
        try #require(picks.count == 1)
        let handler = DaydreamStepJob(db: store, runner: runner, queue: JobQueue(db: store))
        for step in [DaydreamStep.reconcile, .review] {
            let payload = DaydreamStepJob.Payload(runID: "r", step: step)
            _ = try await handler.handle(Job(id: 1, kind: DaydreamStepJob.kind, priority: 10,
                                             payload: try JSON.string(payload), attempts: 0))
        }
        _ = try await KeyframeJob(db: store, runner: runner).handle(Job(id: 2, kind: KeyframeJob.kind, priority: 15,
            payload: try JSON.string(KeyframeJob.Payload(picks: picks)), attempts: 0))
        try await store.writer.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM llm_calls WHERE status='ok' ORDER BY started_at")
            #expect(rows.map { $0["task_name"] as String } == ["DaydreamReview", "KeyframeDescribe"])
            for row in rows {
                let output: String = row["output_json"]
                let prompt: String = row["prompt_text"]
                print("VISION", row["task_name"] as String, row["model"] as String, row["image_count"] as Int, output)
                #expect(row["model"] as String == "deepseek-flash")
                #expect(row["image_count"] as Int == 1)
                if row["task_name"] as String == "DaydreamReview" {
                    #expect(!prompt.contains("ORBIT") && !prompt.contains("Published"))
                    let review = try JSON.decode(DaydreamReview.Output.self, output)
                    let check = try #require(review.line_checks?.first { $0.kind == "maybe_done" })
                    #expect(check.evidence.contains("S1"))
                    #expect(check.evidence.contains("发布") || check.evidence.lowercased().contains("published"))
                } else {
                    #expect(!prompt.contains("红") && !prompt.contains("蓝"))
                    for clue in ["红", "蓝", "圆", "方"] { #expect(output.contains(clue)) }
                }
            }
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM keyframe_notes") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM daydream_steps WHERE step='review'") == 1)
        }
    }
}
