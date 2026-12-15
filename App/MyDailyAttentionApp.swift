import AppKit
import MDACore
import SwiftUI

@main
struct MyDailyAttentionApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    #if HIERARCHY_PREVIEW
    init() {
        HierarchyPreview.prepare()
    }
    #endif
    var body: some Scene {
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("设置…") { delegate.status?.settings() }.keyboardShortcut(",")
                }
            }
    }
}

/// Launch flags (development/acceptance only):
///   --demo                in-memory DB seeded with a synthetic, fragmented day (no codex calls)
///   --demo-design         … with the tidy example day from design/merged.html instead
///   --demo-now HH:mm      shift the clock to this Beijing time (demo only)
///   --demo-claim          … plus a new line with a "this earlier time may be yours" suggestion (--demo-claimed: already claimed)
///   --demo-quota          … with codex out of quota until 12/12 16:52 (the menu's quota line)
///   --demo-deepseek       … with DeepSeek as the selected backend
///   --demo-lines N        archive the active lines past the first N (demo only)
///   --demo-archive-undo   archive the second card and keep its undo on offer (demo only)
///   --demo-step-undo      tick the first card's next step and keep its undo on offer (demo only)
///   --expanded            don't collapse during a focus block
///   --open-menu           open the dashboard after launch
///   --selftest-m2         ⌘V via the panel handler + sphere confirm/rename/reject/swap (real DB in MDA_SUPPORT_DIR!)
///   --selftest            print window/space checks (SELFTEST lines) then keep running
///   --smoke-quicktidy     M0 smoke: one QuickTidy through the real queue, then exit
///   --daydream-now        start a manual daydream right after launch (same as the menu button)
///   --open-report         open the latest morning report after launch
///   --secretary-dump      headless: print the secretary state block (--at "yyyy-MM-dd HH:mm" for another moment), then exit
///   --recompute-days      headless: append daily_stats.v2 per waking period after a VACUUM INTO backup, then exit
///                         (--dry-run: print old calendar-day vs waking-period totals, write nothing)
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var widget: WidgetController!
    var status: StatusItemController!
    var reports: ReportController!
    var subtitles: SubtitleController!
    var appearance: AppearanceController!
    private var probeSource: (any DispatchSourceSignal)?
    private var pasteSource: (any DispatchSourceSignal)?

    func applicationWillTerminate(_ notification: Notification) {
        AppModel.shared.stopServicesForQuit()
        AppModel.shared.usage.flush()
        Thread.sleep(forTimeInterval: 0.3)   // let the last segment write land
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if HIERARCHY_PREVIEW
        let args = HierarchyPreview.arguments
        #else
        let args = CommandLine.arguments
        if args.contains("--recompute-days") { RecomputeCLI.run(args) }
        if args.contains("--secretary-dump") { RecomputeCLI.secretaryDump(args) }
        #endif
        let model = AppModel.shared
        model.configure(args: args)
        widget = WidgetController(model: model)
        status = StatusItemController(model: model, widget: widget)
        reports = ReportController(model: model)
        model.presentReport = { [weak self] in self?.reports.show() }
        subtitles = SubtitleController(model: model)
        model.presentSubtitles = { [weak self] in self?.subtitles.show() }
        appearance = AppearanceController(model: model)

        Task { @MainActor in
            await model.boot()
            #if HIERARCHY_PREVIEW
            model.layer = .floating
            model.widgetVisible = true
            widget.panel.center()
            #endif
            widget.show()
            if args.contains("--smoke-quicktidy") { await model.runSmokeQuickTidy() }
            if args.contains("--open-menu") { status.open(); SelfTest.log("dashboard_window=\(status.windowNumber ?? -1)") }
            if model.isDemo, args.contains("--selftest-dashboard") {
                await SelfTest.dashboard(status, model: model)
                NSApp.terminate(nil)
            }
            if args.contains("--selftest") { await SelfTest.run(widget: widget, status: status) }
            if args.contains("--selftest-m2") { await SelfTest.runM2(widget: widget, model: model) }
            if args.contains("--daydream-now") { await model.daydreamNow() }
            if args.contains("--demo-usage"), model.isDemo { model.usage.show(model) }
            if args.contains("--demo-projects"), model.isDemo { model.projects.seedDemo(model); model.projects.show(model) }
            if args.contains("--open-subtitles") { self.subtitles.show() }
            if args.contains("--open-appearance") { self.appearance.show() }
            if let i = args.firstIndex(of: "--timeline-shift"), i + 1 < args.count, let n = Int(args[i + 1]) {
                for _ in 0..<abs(n) { await model.shiftDay(n < 0 ? -1 : 1) }
            }
            if args.contains("--open-report") { await model.refreshDaydream(); self.reports.show() }
        }

        // Debug probe: `kill -USR1 <pid>` logs the widget window state.
        signal(SIGUSR1, SIG_IGN)
        let sig = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        sig.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let p = self?.widget.panel else { return }
                SelfTest.log("probe " + SelfTest.describe(p))
                AppModel.shared.refreshPermissions()
                let m = AppModel.shared
                SelfTest.log("probe shots interval=\(m.shotInterval) skips=\(m.shotSkips) err=\(m.shotError ?? "-")")
                SelfTest.log("probe daydream run=\(m.daydream.map { "\($0.day) \($0.status) step=\($0.step ?? "-") err=\($0.error ?? "-")" } ?? "none") report=\(m.report?.day ?? "none") report_window=\(self?.reports.windowNumber ?? -1)")
                SelfTest.log("probe chip now=\(m.recordingNow.map { "\($0.app) | \($0.detail ?? "-")" } ?? "nil")")
                SelfTest.log("probe recorder recording=\(m.recording) ax=\(m.permAccessibility) automation=\(m.permAutomation.label) screen=\(m.permScreen) \(m.recorderDebug)")
            }
        }
        sig.resume()
        probeSource = sig
        // Acceptance driver: `kill -USR2 <pid>` = same path as ⌘V in the widget (reads the general pasteboard).
        signal(SIGUSR2, SIG_IGN)
        let sig2 = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        sig2.setEventHandler { Task { @MainActor in await AppModel.shared.pasteFromPasteboard() } }
        sig2.resume()
        pasteSource = sig2

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                await AppModel.shared.core?.scheduler.tick()
                await AppModel.shared.refresh()
            }
        }
        ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let p = self?.widget.panel else { return }
                // Re-assert in case the system dropped it (never observed, but cheap).
                if AppModel.shared.widgetVisible, !p.isVisible { p.orderFrontRegardless() }
                SelfTest.log("space_change " + SelfTest.spaceVerdict(p))
            }
        }
    }
}

@MainActor @Observable
final class AppModel {
    static let shared = AppModel()
    private(set) var core: AppCore?
    private(set) var isDemo = false
    private var clockOffset: TimeInterval = 0
    private var forceExpanded = false
    private let refreshCoordinator = RefreshCoordinator()
    private let browser = TimelineBrowser()

    let usage = UsageReview()
    let projects = ProjectDesk()
    let digests = CardDigests()
    let skydive = SkydiveBoard()
    var snapshot: TodaySnapshot?
    private static let orderKey = "widget.workLineOrder.v1"
    var lineOrder = WorkLineOrder() {
        didSet {
            guard !isDemo, oldValue != lineOrder,
                  let data = try? JSONEncoder().encode(lineOrder) else { return }
            Self.ud.set(data, forKey: Self.orderKey)
        }
    }

    func orderedCards(_ cards: [SphereCard]) -> [SphereCard] {
        let byID = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0) })
        return lineOrder.displayed.compactMap { byID[$0] }
    }

    let notifier = ReminderNotifier()
    var codexStatus = "检查 codex…"
    var codexOK = true
    var activity: DashboardActivity?
    var counts: [String: Int] = [:]
    var lastError: String?
    var recording = false
    /// Something is being dragged over the widget (the paste box shows where it lands).
    var dropTargeted = false
    private var recorder: ActivityRecorder?
    /// User switch "暂停记录" (persisted).
    var recordingPaused = ud.object(forKey: "record.paused") as? Bool ?? false {
        didSet { Self.ud.set(recordingPaused, forKey: "record.paused"); applyRecording(); skydive.restart(); if recordingPaused { projects.pause(); usage.resetSession() } }
    }
    var permAccessibility = false
    var permAutomation: PermissionStatus = .unchecked
    var permScreen = false
    let screenRepair = ScreenPermissionRepair()

    func refreshPermissions() {
        permAccessibility = ActivityRecorder.axTrusted
        permScreen = !isDemo && CGPreflightScreenCaptureAccess()
        if permScreen { screenRepair.clearResult() }
        permAutomation = .automation(ActivityRecorder.egoAutomationStatus(ask: false))
        if !isDemo { Task { await notifier.refreshAuthorization() } }
    }

    private var screenshotter: Screenshotter?
    private let hotKey = PauseHotKey()
    var shotInterval = UserDefaults.standard.double(forKey: "shot.interval") >= 5 ? UserDefaults.standard.double(forKey: "shot.interval") : 30 {
        didSet { UserDefaults.standard.set(shotInterval, forKey: "shot.interval"); screenshotter?.reschedule() }
    }
    var shotExcluded = UserDefaults.standard.string(forKey: "shot.excluded") ?? "" {
        didSet { UserDefaults.standard.set(shotExcluded, forKey: "shot.excluded") }
    }
    var shotSkips: [String: Int] { screenshotter?.skips ?? [:] }
    var shotError: String? { screenshotter?.lastError }

    private func applyRecording() {
        guard let core, !isDemo else { return }
        if screenshotter == nil {
            screenshotter = Screenshotter(pipeline: core.screenshots) { [weak self] in
                let s = self?.recorder?.lastSample
                return (self?.recorder?.reading, s?.tabTitle == "（无痕窗口）", s?.url)
            }
            hotKey.register { AppModel.shared.recordingPaused.toggle(); SelfTest.log("hotkey paused=\(AppModel.shared.recordingPaused)") }
        }
        if recordingPaused {
            recorder?.stop()
            screenshotter?.stop()
        } else {
            screenshotter?.start()
            if recorder == nil {
                recorder = ActivityRecorder { drafts in
                    Task { try? await core.record(drafts) }
                }
            }
            recorder?.onSample = { [weak self] s in
                guard let self else { return }
                self.screenshotter?.recordingWidget = s.bundleID == Bundle.main.bundleIdentifier && s.windowTitle == "桌面组件"
                let v = Self.describeNow(s)
                if v != self.recordingNow { self.recordingNow = v }
            }
            recorder?.start()
        }
        recording = recorder?.running ?? false
        if !recording { recordingNow = nil }
    }

    /// What is being recorded right now, for the header chip (app · window/tab title, or 离开 / 看视频).
    struct NowRecording: Equatable { var app: String; var detail: String? }
    var recordingNow: NowRecording?
    static func describeNow(_ s: ActivitySample) -> NowRecording {
        if s.locked { return .init(app: "离开", detail: "锁屏/睡眠") }
        if s.idleSeconds >= ActivitySegmenter.idleThreshold, !s.mediaPlaying { return .init(app: "离开", detail: "无键鼠操作") }
        let app = s.appName ?? s.bundleID ?? "?"
        var d = s.tabTitle ?? s.windowTitle
        if d == app { d = nil }
        if PrivacyRules.isSensitive(s.bundleID) { d = nil }
        if let w = s.workspace { d = (ClaudeSessionIndex.sessionTitle(fromWindowTitle: d) ?? d ?? "") + " · " + w }
        if s.watching { d = "看视频" + (d.map { " · " + $0 } ?? "") }
        return .init(app: app, detail: d)
    }

    func stopServicesForQuit() {
        skydive.stop()
        refreshCoordinator.stopPolling()
        healthTask?.cancel()
        phone?.stop()
        phone = nil
        recorder?.stop()
        screenshotter?.stop()
    }

    var recorderDebug: String {
        guard let s = recorder?.lastSample else { return "no sample" }
        return "app=\(s.bundleID ?? "-") title=\(s.windowTitle ?? "-") url=\(s.url ?? "-") idle=\(Int(s.idleSeconds)) fs=\(s.fullScreen) media=\(s.mediaPlaying) keys=\(s.keys) locked=\(s.locked) scriptErr=\(recorder?.lastScriptError ?? "-")"
    }

    /// "立即归线": cut a subtitle batch now instead of waiting for the 20-minute trigger.
    func attributeNow() async {
        guard let core else { return }
        do {
            try await core.scheduler.fireNow(TriggerID.subtitleBatch, now: now())
            inboxError = nil
        } catch { inboxError = "归线失败：\(error)" }
        await refreshCounts()
    }
    // MARK: Timeline day browsing (left column scrolls across days)

    var viewOffset: Int { browser.viewOffset }
    var viewSnapshot: TodaySnapshot? { browser.viewSnapshot }
    var lastShift: Int { browser.lastShift }
    var timelineScroll: TimelineScroll { browser.timelineScroll }
    var neighborDays: (prev: String?, next: String?) { browser.neighborDays }
    var canGoPrevDay: Bool { browser.canGoBack(today: snapshot) }
    var canGoNextDay: Bool { viewOffset < 1 }
    /// Noon of the viewed day's label (a day is a waking period; its label is the wake's date). For date captions.
    var viewedDayStart: Date {
        let s = viewOffset == 0 ? snapshot : viewSnapshot
        return s.flatMap { WakingPeriods.noon(of: $0.day) } ?? now()
    }
    func timelineSnapshot(today: TodaySnapshot) -> TodaySnapshot { viewOffset == 0 ? today : (viewSnapshot ?? today) }

    func shiftDay(_ d: Int) async {
        guard let core else { return }
        await browser.shift(d, db: core.db, now: now(), today: snapshot)
        SelfTest.log("timeline day=\(DayKey.string(for: viewedDayStart)) offset=\(viewOffset)")
    }

    func goToday() { browser.goToday() }

    // MARK: M5 daydream

    var daydream: Daydream.RunStatus?
    var report: Daydream.StoredReport?
    var daydreamError: String?
    var presentReport: (() -> Void)?
    var phone: PhoneRelay?
    var presentSubtitles: (() -> Void)?
    /// A manual run the user started here: open its report as soon as it is done.
    private var awaitingManualRun: String?

    var ddEnabled = true { didSet { if oldValue != ddEnabled { try? core?.settings.set(DaydreamKey.enabled, ddEnabled) } } }
    var ddAfterHour = 22 { didSet { if oldValue != ddAfterHour { try? core?.settings.set(DaydreamKey.afterHour, ddAfterHour) } } }
    var ddAwayMinutes = 45 { didSet { if oldValue != ddAwayMinutes { try? core?.settings.set(DaydreamKey.awayMinutes, ddAwayMinutes) } } }
    var ddSleepAwayMinutes = 90 { didSet { if oldValue != ddSleepAwayMinutes { try? core?.settings.set(DaydreamKey.sleepAwayMinutes, ddSleepAwayMinutes) } } }
    /// How long an absence must be to split the day (minutes).
    var minSleepMinutes = 180 {
        didSet { if oldValue != minSleepMinutes { try? core?.settings.set(DayKeys.minSleepMinutes, minSleepMinutes); Task { await refresh() } } }
    }
    /// 睡醒后提醒: minutes at the computer after waking before it goes out (15–60).
    var afterWakeMinutes = ReminderPolicy.defaultAfterWakeMin {
        didSet { if oldValue != afterWakeMinutes { try? core?.settings.set(ReminderKeys.afterWakeMinutes, afterWakeMinutes); Task { await refresh() } } }
    }
    /// A day = a waking period, or the calendar day (rollback).
    var dayBoundary = DayBoundaryMode.waking {
        didSet { if oldValue != dayBoundary { try? core?.settings.set(DayKeys.boundary, dayBoundary); browser.resetBoundary(); Task { await refresh() } } }
    }
    var fastModel = "" { didSet { if oldValue != fastModel, !fastModel.isEmpty { try? core?.settings.set(SettingKey.fastModel, fastModel) } } }
    var connectionIssue: String?
    func checkConnectionKeys() {
        let inUse = Set(modelRoutes.overrides.values).union([modelRoutes.primary].compactMap { $0 })
        let missing = modelRoutes.connections.first { profile in
            guard inUse.contains(profile.id), let id = profile.credential else { return false }
            return (try? LocalCredential.connection(id, profile.baseURL).read()) == nil
        }
        connectionIssue = missing.map { "请检查「\($0.title)」的密钥" }
    }
    var modelRoutes = ModelRoutes()
    var customDefault: ModelConnection? { modelRoutes.connections.first { $0.id == modelRoutes.primary } }
    var usingCodex: Bool { modelRoutes.primary == nil && backend == .codex }
    var backend = BackendChoice.codex
    @ObservationIgnored private var healthTask: Task<Void, Never>?

    func refreshCodexHealth() {
        healthTask?.cancel()
        healthTask = nil
        guard usingCodex, !isDemo else {
            codexOK = true
            codexStatus = "Codex 未启用"
            return
        }
        healthTask = Task {
            let h = await CodexCLIBackend().health()
            guard !Task.isCancelled, backend == .codex else { return }
            codexOK = h.ok
            codexStatus = h.message
        }
    }

    var dsFastModel = "" { didSet { if oldValue != dsFastModel, !dsFastModel.isEmpty { try? core?.settings.set(SettingKey.deepseekFastModel, dsFastModel) } } }
    var dsDeepModel = "" { didSet { if oldValue != dsDeepModel, !dsDeepModel.isEmpty { try? core?.settings.set(SettingKey.deepseekDeepModel, dsDeepModel) } } }
    nonisolated static var credentialDirectory: URL {
        if ProcessInfo.processInfo.environment["MDA_SUPPORT_DIR"]?.isEmpty == false {
            return AppPaths.supportDir.appendingPathComponent("TestAccount")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/MyDailyAttention")
    }

    let deepseekKey = Credential("DeepSeek API 密钥", variable: "MDA_DEEPSEEK_API_KEY",
        item: LocalCredential(root: AppPaths.supportDir, slot: .deepseek, accountDirectory: AppModel.credentialDirectory),
        legacyRead: LegacyKeychainItem(service: "My Daily Attention · DeepSeek", account: "api_key").read)
    let relayToken = Credential("手机中转口令", variable: "MDA_RELAY_TOKEN",
        item: LocalCredential(root: AppPaths.supportDir, slot: .relay, accountDirectory: AppModel.credentialDirectory),
        legacyRead: LegacyKeychainItem(service: "My Daily Attention · phone relay", account: "token").read)
    var deepseekHasKey: Bool { deepseekKey.status == .saved || deepseekKey.status == .environment }
    /// Codex out of quota until this time (nil: not paused). Refreshed with the counts.
    var codexPausedUntil: Date?
    /// Result of the last "现在重试" probe, shown under the quota line for a while.
    var probeNote: String?
    var probing = false

    func updateCredential(_ credential: Credential, _ action: Credential.Action) async -> Bool {
        let old = credential.value
        guard await credential.perform(action) else { return false }
        guard old != credential.value else { return true }
        if credential === relayToken {
            phone?.restart()
        } else if credential.value != nil, let core {
            try? await core.deepseekKeyChanged()
        }
        return true
    }

    /// "现在重试": one tiny codex call; back → the queue drains and missed work is queued again.
    func retryCodex() async {
        guard let core, !probing else { return }
        probing = true; probeNote = nil
        defer { probing = false }
        if isDemo { probeNote = "示例数据模式不调用 codex"; return }
        switch await core.probePrimary(now: now()) {
        case .back: probeNote = "Codex 已恢复，正在补做"
        case .stillOut(let t): probeNote = "还没恢复（\(t.monthDayHM)）"
        case .failed(let why): probeNote = "重试失败：\(why)"
        }
        await refreshCounts()
    }
    var deepModel = "" { didSet { if oldValue != deepModel, !deepModel.isEmpty { try? core?.settings.set(SettingKey.deepModel, deepModel) } } }

    func daydreamNow() async {
        guard let core, !isDemo else { daydreamError = "示例数据模式不运行日梦"; return }
        do {
            awaitingManualRun = try await core.daydreamNow(now: now())
            daydreamError = nil
            SelfTest.log("daydream started run=\(awaitingManualRun ?? "-")")
        } catch {
            daydreamError = "\(error)"
            SelfTest.log("daydream start failed \(error)")
        }
        await refreshDaydream()
    }

    func refreshDaydream() async {
        guard let core else { return }
        let t = now()
        let (run, rep, period) = (try? await core.db.writer.read { db in
            let report = try Daydream.latestReport(db)
            let period = report != nil && report?.shownAt == nil ? try TodayReader.period(db, for: t, now: t) : nil
            let allowed = period != nil ? try DecisionHabits.readyToPresent(db,now:t) : false
            return (try Daydream.latestRun(db), report, allowed ? period : nil)
        }) ?? (nil, nil, nil)
        if run != daydream {
            if let r = run, r.status != daydream?.status || r.step != daydream?.step {
                SelfTest.log("daydream \(r.day) \(r.status) step=\(r.step ?? "-") err=\(r.error ?? "-")")
            }
            daydream = run
        }
        if rep != report { report = rep }
        // Open the report: a manual run just finished, or (auto) first time back at the computer in the morning.
        if let rep, let waiting = awaitingManualRun, run?.id == waiting, run?.status != "running" {
            awaitingManualRun = nil
            if run?.status == "done" { presentReport?() }
            _ = rep
        } else if let rep, let period, snapshot?.focus == nil, Daydream.shouldShow(createdAt: rep.createdAt, shownAt: rep.shownAt, period: period, reportDay: rep.day, now: t),
                  CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) < 30 {
            presentReport?()
        }
    }

    func choosePlan(_ block: TimelineBlock, accept: Bool) {
        guard let core, block.source != "user", block.end > now() else { return }
        let time = now()
        do {
            try core.db.writer.write { try PlanAcks.choose($0, blockID: block.id, accept: accept, at: time) }
            countUsage(accept ? .accept : (block.suggested ? .skip : .cancel))
            if !accept {
                offerUndo("已移除「\(block.title ?? "安排")」", at: .card(index: 0, color: "s1")) { [weak self] in
                    guard let self else { return }
                    do {
                        try core.db.writer.write { try PlanAcks.restore($0, blockID: block.id, wasSuggestion: block.suggested, at: time) }
                        self.countUsage(.restore)
                        Task { await self.refresh() }
                    } catch { self.inboxError = error.localizedDescription }
                }
            }
            focusExpandedOverride = nil
            Task { await refresh() }
        } catch { inboxError = error.localizedDescription }
    }

    func markReportShown() {
        guard let core, let id = report?.id, report?.shownAt == nil else { return }
        do {
            try Daydream.markShown(core.db, reportID: id,at:now())
            Task { await refresh() }
        } catch { daydreamError = error.localizedDescription }
    }

    func answerQuestion(_ q: String, _ a: String) {
        guard let core, let id = report?.id else { return }
        do { try Daydream.answer(core.db, reportID: id, question: q, answer: a) } catch { daydreamError = "\(error)" }
        Task { await refreshDaydream() }
    }

    var focusExpandedOverride: Date?    // focus block the user expanded by double-click
    var inboxError: String?

    /// false when macOS doesn't allow this app's notifications (then due reminders show in the widget).
    var notificationsAllowed: Bool { isDemo ? !CommandLine.arguments.contains("--demo-stress") : notifier.authorized == true }

    // MARK: Undo, shown in place (6 s)

    struct UndoOffer: Identifiable {
        /// card: the archived line's slot in the card list. step: the step's own row on its card.
        /// line: right under a line's card (a claim on it).
        enum Place: Equatable { case card(index: Int, color: String), step(String), line(String) }
        let id = UUID()
        let text: String
        let place: Place
        let seconds: Double
        let deadline: ContinuousClock.Instant
        let action: () -> Void

        var fractionRemaining: CGFloat {
            let left = ContinuousClock.now.duration(to: deadline).components
            return min(1, max(0, (Double(left.seconds) + Double(left.attoseconds) / 1e18) / seconds))
        }
    }
    var undo: UndoOffer?
    private var undoSeconds: Double = 6
    func offerUndo(_ text: String, at place: UndoOffer.Place, _ action: @escaping () -> Void) {
        let o = UndoOffer(text: text, place: place, seconds: undoSeconds,
                          deadline: ContinuousClock.now.advanced(by: .seconds(undoSeconds)), action: action)
        undo = o
        SelfTest.log("undo offer: \(text)")
        Task { [weak self] in
            try? await Task.sleep(until: o.deadline, clock: .continuous)
            if self?.undo?.id == o.id { self?.undo = nil }
        }
    }
    func performUndo(_ id: UUID) {
        guard let offer = undo, offer.id == id else { return }
        undo = nil
        if ContinuousClock.now < offer.deadline { offer.action() }
    }

    /// Steps that the tidy just ticked off because the user said they were done (not by clicking ○).
    private func announceSaidDone(old: TodaySnapshot?, new: TodaySnapshot) {
        guard let old, old.day == new.day else { return }
        let before = Set(old.allActiveCards.flatMap(\.doneSteps).map(\.id))
        for d in new.allActiveCards.flatMap(\.doneSteps) where d.saidEntryID != nil && !before.contains(d.id) {
            offerUndo("你说做完了：已勾掉「\(d.text)」", at: .step(d.id)) { [weak self] in self?.reopenStep(d.id) }
        }
    }

    var isCollapsed: Bool {
        guard collapseOnFocus, !forceExpanded, let f = snapshot?.focus else { return false }
        return focusExpandedOverride != f.start
    }

    // Widget prefs (UserDefaults; AI settings live in the DB `settings` table).
    private static let ud = UserDefaults.standard
    var widgetVisible = ud.object(forKey: "widget.visible") as? Bool ?? true { didSet { Self.ud.set(widgetVisible, forKey: "widget.visible") } }
    var opacity = ud.object(forKey: "widget.opacity") as? Double ?? 1 { didSet { Self.ud.set(opacity, forKey: "widget.opacity") } }
    var layer = WidgetLayer(rawValue: ud.string(forKey: "widget.layer") ?? "") ?? .desktop { didSet { Self.ud.set(layer.rawValue, forKey: "widget.layer") } }
    var blurWidgetContent = ud.bool(forKey: "widget.blurContent") {
        didSet {
            if !isDemo {
                Self.ud.set(blurWidgetContent, forKey: "widget.blurContent")
                if digests.contextual && oldValue != blurWidgetContent {
                    digests.resetContext()
                    skydive.restart()
                }
            }
        }
    }
    var collapseOnFocus = ud.object(forKey: "widget.collapseOnFocus") as? Bool ?? true { didSet { Self.ud.set(collapseOnFocus, forKey: "widget.collapseOnFocus") } }
    var showBand = ud.object(forKey: "curve.band") as? Bool ?? true { didSet { Self.ud.set(showBand, forKey: "curve.band"); Task { await refresh() } } }
    var showWhiteLine = ud.object(forKey: "curve.white") as? Bool ?? true { didSet { Self.ud.set(showWhiteLine, forKey: "curve.white") } }
    var aiPaused = false { didSet { if oldValue != aiPaused { try? core?.settings.set(SettingKey.aiPaused, aiPaused); skydive.retry() } } }

    #if HIERARCHY_PREVIEW
    @ObservationIgnored private lazy var previewTime = Date().addingTimeInterval(clockOffset)
    func now() -> Date { previewTime }
    #else
    func now() -> Date { Date().addingTimeInterval(clockOffset) }
    #endif

    func configure(args: [String]) {
        isDemo = args.contains("--demo")
        if !isDemo, let data = Self.ud.data(forKey: Self.orderKey),
           let saved = try? JSONDecoder().decode(WorkLineOrder.self, from: data) {
            lineOrder = saved
        }
        forceExpanded = args.contains("--expanded")
        if isDemo, let i = args.firstIndex(of: "--demo-now"), i + 1 < args.count {
            let parts = args[i + 1].split(separator: ":").compactMap { Double($0) }
            if parts.count == 2 {
                let target = TodayReader.dayStart(for: Date()).addingTimeInterval(parts[0] * 3600 + parts[1] * 60)
                clockOffset = target.timeIntervalSince(Date())
            }
        }
    }

    /// Demo only, for screenshots: --demo-lines N archives the active lines past the first N;
    /// --demo-archive-undo archives the second card and keeps its undo on offer.
    private func applyDemoStage() async {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--demo-lines"), i + 1 < args.count, let n = Int(args[i + 1]), let core {
            for c in (snapshot?.active ?? []).dropFirst(n) { try? core.spheres.complete(c.id, now: now()) }
            await refresh()
        }
        if args.contains("--demo-archive-undo"), let active = snapshot?.active, active.count > 1 {
            undoSeconds = 600
            completeSphere(active[1].id, name: active[1].name)
        }
        if args.contains("--demo-step-undo"), let c = snapshot?.active.first, let sid = c.nextStepID, let text = c.nextStep {
            undoSeconds = 600
            completeStep(sid, text: text)
        }
    }

    @ObservationIgnored private var startup: Task<Void, Never>?

    func boot() async {
        if let startup { await startup.value; return }
        guard core == nil else { return }
        let task = Task { await startSession() }
        startup = task
        await task.value
        startup = nil
    }

    private func startSession() async {
        usage.load(demo:isDemo)
        do {
            #if HIERARCHY_PREVIEW
            let session = try await AppStartup.makeCore(
                demo: true, arguments: HierarchyPreview.arguments, now: now(),
                primary: HierarchyPreview.Offline(), secondary: HierarchyPreview.Offline())
            #else
            await deepseekKey.perform(.refresh)
            let session = try await AppStartup.makeCore(
                demo: isDemo, arguments: CommandLine.arguments, now: now(),
                primary: CodexCLIBackend(), secondary: DeepSeekBackend(apiKey: { [deepseekKey] in deepseekKey.value }))
            #endif
            core = session
            loadSettings(session.settings)
            #if HIERARCHY_PREVIEW
            try skydive.seedPreview(self)
            let time=now()
            try await session.db.writer.write { db in
                let sample=try FollowUp.create(db,line:"demo-0",title:"复查样本外结果",condition:"等第 42 轮实验产出结果",now:time.addingTimeInterval(-1800))
                let binding=try FollowUp.bind(db,step:sample.step,expected:sample.version,source:.experiment,target:"run-42",condition:sample.condition,review:nil,notify:false,now:time.addingTimeInterval(-1799))
                try FollowUp.reconcile(db,now:time.addingTimeInterval(-180),receipts:[.init(run:binding.run,batch:"run-42",sequence:1,status:.ready)])
                let manual=try FollowUp.create(db,line:"demo-2",title:"确定下一步开发计划",condition:"等你验收互动效果",now:time.addingTimeInterval(-60))
                try FollowUp.bind(db,step:manual.step,expected:manual.version,source:.manual,target:nil,condition:manual.condition,review:time.addingTimeInterval(-2),notify:false,now:time.addingTimeInterval(-59))
                try FollowUp.reconcile(db,now:time)
            }
            projects.runningDemo = true
            projects.bindings = ["/Sample": "demo-1"]
            projects.events = [AgentActivity(client: "Codex", session: "example", folder: "/Sample", phase: .decision,
                                             time: now(), detail: "是否保留旧版接口？")]
            #endif
            #if !HIERARCHY_PREVIEW
            if isDemo {
                recording = true
                recordingNow = .init(app: "Claude", detail: "实现 My Daily Attention · my-daily-attention")
            }
            #endif
            refreshCodexHealth()
            await refresh()
            if isDemo { await applyDemoStage() }
            await refreshCounts()
            await startServices()
        } catch {
            lastError = "\(error)"
        }
    }

    private func loadSettings(_ st: SettingsStore) {
        aiPaused = st.get(SettingKey.aiPaused, default: false)
        let d = DaydreamSettings.load(st)
        ddEnabled = d.enabled; ddAfterHour = d.afterHour; ddAwayMinutes = d.awayMinutes; ddSleepAwayMinutes = d.sleepAwayMinutes
        minSleepMinutes = st.get(DayKeys.minSleepMinutes, default: 180)
        afterWakeMinutes = min(max(st.get(ReminderKeys.afterWakeMinutes, default: ReminderPolicy.defaultAfterWakeMin),
                                   ReminderPolicy.afterWakeRange.lowerBound), ReminderPolicy.afterWakeRange.upperBound)
        dayBoundary = st.get(DayKeys.boundary, default: DayBoundaryMode.waking)
        fastModel = st.get(SettingKey.fastModel, default: ModelConfig.defaultFast.model)
        deepModel = st.get(SettingKey.deepModel, default: ModelConfig.defaultDeep.model)
        let g = BackendGate(st)
        do { modelRoutes = try ModelRoutes.load(st) } catch { lastError = "模型连接读取失败，AI 请求已暂停" }
        checkConnectionKeys()
        self.backend = g.choice
        dsFastModel = g.deepseekModel(for: .fast); dsDeepModel = g.deepseekModel(for: .deep)
    }

    private func startServices() async {
        skydive.start(self)
        startRefreshLoop()
        refreshPermissions()
        applyRecording()
        #if !HIERARCHY_PREVIEW
        // Phone → Mac relay. Off in demo mode unless a test relay is given in the environment.
        if !isDemo || ProcessInfo.processInfo.environment["MDA_RELAY_URL"] != nil {
            await relayToken.perform(.refresh)
            let p = PhoneRelay(model: self); phone = p; p.start()
        }
        #endif
    }

    private func startRefreshLoop() {
        refreshCoordinator.start(busy: { [weak self] in (self?.snapshot?.untidied ?? 0) > 0 }) { [weak self] in
            await self?.refresh()
        }
    }

    func refresh() async {
        await refreshCoordinator.request { [weak self] in await self?.refreshOnce() }
    }

    private func refreshOnce() async {
        guard let core else { return }
        let t = now()
        do {
            if !isDemo {
                do {
                    try await core.db.refreshFollowUps(now:t,tasks:skydive.enabled && !recordingPaused ? skydive.tasks : nil)
                } catch { inboxError = "跟进复核失败，将稍后重试" }
            }
            var s = try await core.db.todaySnapshot(now: t)
            if lastError != nil { lastError = nil }
            if isDemo, showBand { s.band = DemoSeed.band() }
            if s.active.map(\.id) != snapshot?.active.map(\.id) {
                lineOrder.reconcile(s.active.map(\.id))
            }
            if s != snapshot { announceSaidDone(old: snapshot, new: s); snapshot = s }
        } catch {
            lastError = "\(error)"
        }
        await browser.refresh(db: core.db, now: t, today: snapshot)
        if !isDemo {
            let due = await notifier.sync(InboxStore(core.db), now: t)
            if due != dueReminderIDs { dueReminderIDs = due }
        }
        await refreshDaydream()
        if let snapshot { await projects.refresh(self, snap: snapshot) }
    }

    /// Reminders ReminderPolicy lets out now, shown in the widget when system notifications are off.
    var dueReminderIDs: [String] = []

    func refreshCounts() async {
        guard let core else { return }
        let t = now()
        let totals = try? await core.db.menuCounts(now: t)
        let recent = try? await core.db.dashboardActivity()
        guard !Task.isCancelled else { return }
        counts = totals ?? [:]
        activity = recent
        codexPausedUntil = core.gate.choice == .codex ? core.gate.pausedUntil(core.backend.name) : nil
    }

    /// M0 acceptance: one QuickTidy through the real paste → debounce → queue → codex path.
    func runSmokeQuickTidy() async {
        guard let core, !isDemo else { print("SMOKE FAIL: no core \(lastError ?? "")"); exit(1) }
        do {
            let e = try await core.addEntry(Entry(kind: .text, text: "M0 冒烟测试：明天想把注意力论文的相关工作部分重写一遍。下一步：先列出 5 篇必须引用的论文。"))
            print("SMOKE entry \(e.id) added; waiting for debounce + queue…")
            let deadline = Date().addingTimeInterval(300)
            while Date() < deadline {
                try await Task.sleep(for: .seconds(2))
                let status = try await core.db.writer.read { db in
                    try String.fetchOne(db, sql: "SELECT status || '|' || COALESCE(result, error, '') FROM jobs WHERE kind = 'quick_tidy' ORDER BY id DESC LIMIT 1")
                }
                if let status, status.hasPrefix("done") || status.hasPrefix("failed") {
                    print("SMOKE job: \(status)")
                    exit(status.hasPrefix("done") ? 0 : 2)
                }
            }
            print("SMOKE FAIL: timeout"); exit(3)
        } catch {
            print("SMOKE FAIL: \(error)"); exit(1)
        }
    }
}
