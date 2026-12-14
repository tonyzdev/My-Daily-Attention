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
    public let agents = AgentMonitor()

    public static let pasteDebounce: TimeInterval = 20
    public static let subtitleEvery: TimeInterval = 10 * 60

    public init(db: AppDatabase, backend: any LLMBackend, secondary: (any LLMBackend)? = nil,
                archiveRoot: URL? = AppPaths.llmArchiveDir, secret: @escaping CompatibleBackend.Secret = {_,_ in nil}) async {
        self.db = db
        self.backend = backend
        self.settings = SettingsStore(db)
        self.runner = LLMRunner(db: db, backend: backend, secondary: secondary, archiveRoot: archiveRoot, secret: secret)
        self.queue = JobQueue(db: db)
        self.scheduler = Scheduler(db: db)

        await queue.register(QuickTidyJob.kind, QuickTidyJob(db: db, runner: runner, queue: queue))

        await queue.register(SubtitleAttributionJob.kind, SubtitleAttributionJob(db: db, runner: runner, queue: queue))
        await queue.register(KeyframeJob.kind, KeyframeJob(db: db, runner: runner))
        await queue.register(ScreenshotCleanupJob.kind, ScreenshotCleanupJob(db: db))
        await queue.register(LineClaimJob.kind, LineClaimJob(db: db, runner: runner))
        await queue.register(DaydreamStepJob.kind, DaydreamStepJob(db: db, runner: runner, queue: queue))
        await queue.register(TimingJob.kind, TimingJob(db: db, runner: runner, queue: queue))
        await queue.register(ReplanJob.kind, ReplanJob(db: db, runner: runner))
        await queue.register(DeadlineBackfillJob.kind, DeadlineBackfillJob(db: db, runner: runner))
        self.screenshots = ScreenshotPipeline(db: db, agents: agents)

        let queue = self.queue
        await scheduler.register(.init(id: TimingJob.kind, rule: .interval(every: 60)) { now in
            try await TodoTiming.enqueueDue(db: db, queue: queue, now: now)
        })
        await scheduler.register(.init(id: TriggerID.subtitleBatch, rule: .interval(every: Self.subtitleEvery)) { now in
            try await AppCore.cutSubtitleBatch(db: db, queue: queue, until: now)
        })
        // Waking periods: freeze boundaries whose next period has run 12 h (the open tail is computed on read).
        await scheduler.register(.init(id: TriggerID.wakingPeriods, rule: .interval(every: 300)) { now in
            try await db.writer.write { _ = try WakingPeriods.refresh($0, now: now) }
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
            guard let p = try await db.writer.read({ try Daydream.shouldFirePeriod($0, now: now, settings: s) }) else { return }
            try await Daydream.start(db: db, queue: queue, period: p, trigger: "auto", now: now)
        })
        // Re-plan the rest of the period: woke without a plan, a block was missed, a to-do couldn't be placed or
        // the user moved one. At most every 30 min (Replan.reason); one queued at a time.
        // At most every 30 min after the last attempt, failed ones included; one queued or running at a time.
        await scheduler.register(.init(id: TriggerID.replan, rule: .condition({ now, _ in
            (try? await db.writer.read { try Replan.reason($0, now: now) }) != nil
        })) { now in
            try await Replan.enqueueIfDue(db: db, queue: queue, now: now)
        })
        // Quota pause over (its reset time came): wake waiting jobs, queue what never got done.
        let runner = self.runner
        let primary = backend.name
        await scheduler.register(.init(id: TriggerID.llmResume, rule: .condition({ now, _ in
            BackendGate(settings).expiredPause(primary, now: now) != nil
        })) { now in
            _ = try await LLMRecovery.resume(db: db, queue: queue, backend: primary, now: now)
        })
        // A day whose daydream failed for quota gets a new run once a deep-tier text call can run again.
        await scheduler.register(.init(id: TriggerID.daydreamBackfill, rule: .condition({ now, _ in
            guard [DaydreamPlan.name, DaydreamAttribution.name, DaydreamReview.name].contains(where: {runner.canRun(tier: .deep, task: $0, now: now)}) else { return false }
            return (try? await db.writer.read { try LLMRecovery.daydreamBackfill($0, now: now) }) != nil
        })) { now in
            guard let day = try await db.writer.read({ try LLMRecovery.daydreamBackfill($0, now: now) }) else { return }
            try await Daydream.start(db: db, queue: queue, dayStart: day, trigger: "auto", now: now)
        })
    }

    public var gate: BackendGate { runner.gate }

    /// Switch the app's one backend. Takes effect for the next job: jobs waiting on either backend (codex quota,
    /// DeepSeek without a key) are woken and route again — to the new one, or back to waiting.
    public func setBackend(_ c: BackendChoice) async throws {
        try gate.setChoice(c)
        try await resumeRoutes()
    }
    public func resumeRoutes() async throws {
        try await queue.resumeWaiting("compatible")
        try await queue.resumeWaiting(backend.name)
        try await queue.resumeWaiting(LLMRunner.deepseekName)
    }
    /// A DeepSeek key was saved: jobs waiting for one run now.
    public func deepseekKeyChanged() async throws { try await queue.resumeWaiting(LLMRunner.deepseekName) }

    public enum ProbeResult: Sendable, Equatable { case back, stillOut(Date), failed(String) }

    /// "现在重试": one tiny call to the primary even while it is paused. Back → resume at once.
    public func probePrimary(now: Date = Date()) async -> ProbeResult {
        do {
            _ = try await runner.run(ProbeTask(), .init(), forcePrimary: true)
            _ = try await LLMRecovery.resume(db: db, queue: queue, backend: backend.name, now: now)
            return .back
        } catch LLMError.quotaExhausted(_, let t) {
            return .stillOut(t)
        } catch {
            return .failed((error as? LLMError)?.description ?? "\(error)")
        }
    }

    /// "立即日梦" (also `--daydream-now`).
    @discardableResult
    public func daydreamNow(now: Date = Date()) async throws -> String {
        let p = try await db.writer.read { try Daydream.manualPeriod($0, now: now) }
        return try await Daydream.start(db: db, queue: queue, period: p, trigger: "manual", now: now)
    }

    public func start() async throws {
        try await queue.start()
        // Work left undone by an earlier outage (failed jobs): queued again; it waits if its backend still does.
        do {
            try await LLMRecovery.backfill(db: db, queue: queue)
        } catch {
            await queue.stop()
            throw error
        }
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
        let captured: [SegmentDraft]
        if drafts.contains(where: { $0.bundleID == CodexWorkspace.bundle && !$0.isAway }),
           let links = try? await db.writer.read({ try CodexWorkspace.links($0) }), !links.isEmpty {
            captured = await agents.foreground(drafts, links: links)
        } else { captured = drafts }
        try await db.writer.write { db in for d in captured { try d.insert(db) } }
    }

    public var spheres: SphereStore { SphereStore(db) }

    /// Every case but a thrown error means the item is handled and may be acked. A throw (disk, database) means
    /// try again later: the relay keeps it.
    public enum PhoneIngest: Equatable, Sendable {
        case added, duplicate
        /// Blank text: nothing to keep.
        case blank
        /// The id isn't the relay's shape (`^[A-Za-z0-9_-]{8,40}$`); it would end up in a file name, so it's dropped.
        case badID
        /// An image that doesn't decode: its bytes are kept at this path instead of blocking the queue.
        case quarantined(String)
    }
    public static func validPhoneID(_ s: String) -> Bool {
        (8...40).contains(s.count) && s.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-") }
    }

    /// One item from the phone relay, filed exactly like a paste (source "phone"). The entry id is derived from the
    /// relay's item id, so an item delivered twice (received, but the ack got lost) is added once (`.duplicate`).
    /// Only after this returns is the item safe to ack.
    @discardableResult
    public func ingestPhone(itemID: String, _ item: InboxItem, imageDir: URL = AppPaths.inboxDir,
                            quarantineDir: URL = AppPaths.phoneQuarantineDir, now: Date = Date()) async throws -> PhoneIngest {
        guard Self.validPhoneID(itemID) else { return .badID }
        let id = Self.phoneEntryID(itemID)
        if try await db.writer.read({ try Entry.exists($0, key: id) }) { return .duplicate }
        let entry: Entry?
        do {
            switch item {
            case .text(let s): entry = Inbox.entry(forText: s, source: "phone", now: now, id: id)
            case .imageData(let d): entry = try Inbox.entry(forImage: d, dir: imageDir, source: "phone", now: now, id: id)
            case .imageFile(let u): entry = try Inbox.entry(forImage: Data(contentsOf: u), dir: imageDir, source: "phone", now: now, id: id)
            }
        } catch ImageDownscale.Failure.unreadable {
            let data: Data? = switch item { case .imageData(let d): d; case .imageFile(let u): try? Data(contentsOf: u); case .text: nil }
            try FileManager.default.createDirectory(at: quarantineDir, withIntermediateDirectories: true)
            let url = quarantineDir.appendingPathComponent(itemID + ".bin")
            try (data ?? Data()).write(to: url, options: .atomic)
            return .quarantined(url.path)
        }
        guard let entry else { return .blank }
        let added = try await db.writer.write { db -> Bool in
            try entry.insert(db, onConflict: .ignore)
            return db.changesCount > 0
        }
        if added { try await scheduler.notify(TriggerID.pasteTidy, at: Date(timeIntervalSince1970: entry.createdAt)) }
        return added ? .added : .duplicate
    }
    public static func phoneEntryID(_ itemID: String) -> String { "phone_" + itemID }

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
