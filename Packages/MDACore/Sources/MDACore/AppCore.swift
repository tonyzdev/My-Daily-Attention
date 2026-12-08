import Foundation
import GRDB

/// Composition root: one DB, one LLM runner, one job queue, one scheduler.
/// Later milestones add handlers/triggers here; they never get their own timers or codex calls.
public final class AppCore: Sendable {
    public let db: AppDatabase
    public let runner: LLMRunner
    public let queue: JobQueue
    public let scheduler: Scheduler
    public let backend: any LLMBackend
    public let settings: SettingsStore
    public let screenshots: ScreenshotPipeline

    public static let pasteDebounce: TimeInterval = 20
    public static let subtitleEvery: TimeInterval = 20 * 60

    public init(db: AppDatabase, backend: any LLMBackend, archiveRoot: URL? = AppPaths.llmArchiveDir) async {
        self.db = db
        self.backend = backend
        self.settings = SettingsStore(db)
        self.runner = LLMRunner(db: db, backend: backend, archiveRoot: archiveRoot)
        self.queue = JobQueue(db: db)
        self.scheduler = Scheduler(db: db)

        await queue.register(QuickTidyJob.kind, QuickTidyJob(db: db, runner: runner))

        await queue.register(SubtitleAttributionJob.kind, SubtitleAttributionJob(db: db, runner: runner, queue: queue))
        await queue.register(KeyframeJob.kind, KeyframeJob(db: db, runner: runner))
        await queue.register(ScreenshotCleanupJob.kind, ScreenshotCleanupJob(db: db))
        await queue.register(LineClaimJob.kind, LineClaimJob(db: db, runner: runner))
        await queue.register(DaydreamStepJob.kind, DaydreamStepJob(db: db, runner: runner, queue: queue))
        self.screenshots = ScreenshotPipeline(db: db)

        let queue = self.queue
        await scheduler.register(.init(id: TriggerID.subtitleBatch, rule: .interval(every: Self.subtitleEvery)) { now in
            try await AppCore.cutSubtitleBatch(db: db, queue: queue, until: now)
        })
        await scheduler.register(.init(id: TriggerID.screenshotCleanup, rule: .interval(every: 3600)) { _ in
            try await queue.enqueue(kind: ScreenshotCleanupJob.kind, priority: .maintenance, dedupeKey: ScreenshotCleanupJob.kind, needsLLM: false)
        })
        await scheduler.register(.init(id: TriggerID.pasteTidy, rule: .debounce(quiet: Self.pasteDebounce)) { _ in
            try await queue.enqueue(kind: QuickTidyJob.kind, priority: .paste, dedupeKey: QuickTidyJob.kind)
        })
        // 日梦: after 22:00 once away ≥ 45 min (settings), or catch-up the next morning. Checked every scheduler tick.
        let settings = self.settings
        await scheduler.register(.init(id: TriggerID.daydream, rule: .condition({ now, _ in
            let s = DaydreamSettings.load(settings)
            return (try? await db.writer.read { try Daydream.shouldFire($0, now: now, settings: s) }) != nil
        })) { now in
            let s = DaydreamSettings.load(settings)
            guard let day = try await db.writer.read({ try Daydream.shouldFire($0, now: now, settings: s) }) else { return }
            try await Daydream.start(db: db, queue: queue, dayStart: day, trigger: "auto", now: now)
        })
    }

    /// "立即日梦" (also `--daydream-now`).
    @discardableResult
    public func daydreamNow(now: Date = Date()) async throws -> String {
        try await Daydream.start(db: db, queue: queue, dayStart: Daydream.manualDayStart(now: now), trigger: "manual", now: now)
    }

    public func start() async throws {
        try await queue.start()
        await scheduler.start()
    }

    /// Inbox: paste / drop / typed input → raw entries → debounce. Returns the stored entries.
    @discardableResult
    public func ingest(_ items: [InboxItem], source: String = "paste", now: Date = Date()) async throws -> [Entry] {
        let entries = try Inbox.entries(for: items, imageDir: AppPaths.inboxDir, source: source, now: now)
        for e in entries { try await addEntry(e) }
        return entries
    }

    /// Cut a subtitle batch (raw) and queue its attribution. Also used by "立即归线".
    @discardableResult
    public static func cutSubtitleBatch(db: AppDatabase, queue: JobQueue, until: Date) async throws -> String? {
        guard let batch = try await db.writer.write({ try SubtitleBatcher.cut($0, until: until) }) else { return nil }
        try await queue.enqueue(kind: SubtitleAttributionJob.kind, priority: .subtitle,
                                payload: try JSON.string(["batchID": batch.id]))
        return batch.id
    }

    /// Append closed activity segments (raw layer).
    public func record(_ drafts: [SegmentDraft]) async throws {
        guard !drafts.isEmpty else { return }
        try await db.writer.write { db in for d in drafts { try d.insert(db) } }
    }

    public var spheres: SphereStore { SphereStore(db) }

    /// A line just became active (confirmed, brought back, reopened): look for earlier time of today that may be its.
    public func checkClaims(for sphereID: String) async throws {
        // One check per line at a time: a queued one absorbs this (dedupe); a running one has already read the
        // stretches, so a second check now would only ask about the same ones again (a second LLM call).
        let key = "\(LineClaimJob.kind):\(sphereID)"
        if try await db.writer.read({ try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM jobs WHERE dedupe_key = ? AND status = 'running')", arguments: [key]) }) == true {
            return
        }
        try await queue.enqueue(kind: LineClaimJob.kind, priority: .paste, payload: try JSON.string(LineClaimJob.Payload(sphereID: sphereID)),
                                dedupeKey: "\(LineClaimJob.kind):\(sphereID)")
    }

    /// Inbox: append a raw entry and arm the paste debounce.
    @discardableResult
    public func addEntry(_ e: Entry) async throws -> Entry {
        try await db.writer.write { db in try e.insert(db) }
        try await scheduler.notify(TriggerID.pasteTidy, at: Date(timeIntervalSince1970: e.createdAt))
        return e
    }
}
