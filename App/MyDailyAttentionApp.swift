import AppKit
import MDACore
import SwiftUI

@main
struct MyDailyAttentionApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene { Settings { EmptyView() } }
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
///   --open-menu           open the menu bar popover after launch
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
    let credentials = CredentialWindow()
    private var probeSource: (any DispatchSourceSignal)?
    private var pasteSource: (any DispatchSourceSignal)?

    func applicationWillTerminate(_ notification: Notification) {
        AppModel.shared.stopRecordingForQuit()
        Thread.sleep(forTimeInterval: 0.3)   // let the last segment write land
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if args.contains("--recompute-days") { RecomputeCLI.run(args) }
        if args.contains("--secretary-dump") { RecomputeCLI.secretaryDump(args) }
        let model = AppModel.shared
        model.configure(args: args)
        widget = WidgetController(model: model)
        status = StatusItemController(model: model, widget: widget)
        reports = ReportController(model: model)
        model.presentReport = { [weak self] in self?.reports.show() }
        subtitles = SubtitleController(model: model)
        model.presentSubtitles = { [weak self] in self?.subtitles.show() }
        model.presentCredentials = { [weak self] in self?.credentials.show(.shared) }
        appearance = AppearanceController(model: model)
        model.presentAppearance = { [weak self] in self?.appearance.show() }

        Task { @MainActor in
            await model.boot()
            widget.show()
            if args.contains("--smoke-quicktidy") { await model.runSmokeQuickTidy() }
            if args.contains("--open-menu") { status.open(); SelfTest.log("popover_window=\(status.popoverWindowNumber ?? -1)") }
            if args.contains("--selftest") { await SelfTest.run(widget: widget, status: status) }
            if args.contains("--selftest-m2") { await SelfTest.runM2(widget: widget, model: model) }
            if args.contains("--daydream-now") { await model.daydreamNow() }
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
                SelfTest.log("probe recorder recording=\(m.recording) ax=\(m.permAccessibility) automation=\(m.permAutomation) screen=\(m.permScreen) \(m.recorderDebug)")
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
    private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var needsRefresh = false

    let projects = ProjectDesk()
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

    private let notifier = ReminderNotifier()
    var codexStatus = "检查 codex…"
    var codexOK = true
    var counts: [String: Int] = [:]
    var lastError: String?
    var recording = false
    /// Something is being dragged over the widget (the paste box shows where it lands).
    var dropTargeted = false
    private var recorder: ActivityRecorder?
    /// User switch "暂停记录" (persisted).
    var recordingPaused = ud.object(forKey: "record.paused") as? Bool ?? false {
        didSet { Self.ud.set(recordingPaused, forKey: "record.paused"); applyRecording(); if recordingPaused { projects.pause() } }
    }
    var permAccessibility = false
    var permAutomation = "未知"
    var permScreen = false

    func refreshPermissions() {
        permAccessibility = ActivityRecorder.axTrusted
        permScreen = CGPreflightScreenCaptureAccess()
        let st = ActivityRecorder.egoAutomationStatus(ask: false)
        permAutomation = switch st {
        case noErr: "已允许"
        case OSStatus(errAEEventNotPermitted): "已拒绝"
        case OSStatus(errAEEventWouldRequireUserConsent): "未询问"
        case OSStatus(procNotFound): "ego lite 未运行"
        default: "状态 \(st)"
        }
    }

    func requestEgoAutomation() {
        Task.detached { _ = ActivityRecorder.egoAutomationStatus(ask: true); await MainActor.run { AppModel.shared.refreshPermissions() } }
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

    func stopRecordingForQuit() { recorder?.stop(); screenshotter?.stop() }

    var recorderDebug: String {
        guard let s = recorder?.lastSample else { return "no sample" }
        return "app=\(s.bundleID ?? "-") title=\(s.windowTitle ?? "-") url=\(s.url ?? "-") idle=\(Int(s.idleSeconds)) fs=\(s.fullScreen) media=\(s.mediaPlaying) keys=\(s.keys) locked=\(s.locked) scriptErr=\(recorder?.lastScriptError ?? "-")"
    }

    /// "立即归线": cut a subtitle batch now instead of waiting for the 20-minute trigger.
    func attributeNow() async {
        guard let core else { return }
        do { try await core.scheduler.fireNow(TriggerID.subtitleBatch, now: now()) } catch { inboxError = "归线失败：\(error)" }
        await refreshCounts()
    }
    // MARK: Timeline day browsing (left column scrolls across days)

    /// 0 = today, -1 = yesterday, +1 = tomorrow (plan only).
    private(set) var viewOffset = 0
    private(set) var viewSnapshot: TodaySnapshot?
    private(set) var earliestDayStart: Date?
    private(set) var timelineScroll = TimelineScroll(token: 0, kind: .now)
    /// Direction of the last switch (-1 came from the top, +1 from the bottom) for the slide-in.
    private(set) var lastShift = 0

    /// Noon of the viewed day's label (a day is a waking period; its label is the wake's date). For date captions.
    var viewedDayStart: Date {
        let s = viewOffset == 0 ? snapshot : viewSnapshot
        return s.flatMap { WakingPeriods.noon(of: $0.day) } ?? now()
    }
    var canGoPrevDay: Bool {
        guard let first = earliestDayStart, let s = viewOffset == 0 ? snapshot : viewSnapshot else { return false }
        return s.dayStart > first
    }
    var canGoNextDay: Bool { viewOffset < 1 }
    /// Labels (yyyy-MM-dd) of the periods before and after the viewed one, for the pull hints.
    private(set) var neighborDays: (prev: String?, next: String?) = (nil, nil)
    private var neighborKey = ""
    func refreshNeighborDays() async {
        guard let core else { return }
        let off = viewOffset, n = now()
        let key = "\(off)|\((viewOffset == 0 ? snapshot : viewSnapshot)?.day ?? "")"
        guard key != neighborKey else { return }
        neighborKey = key
        neighborDays = (try? await core.db.writer.read { db -> (String?, String?) in
            (try WakingPeriods.period(db, offset: off - 1, from: n)?.day, try WakingPeriods.period(db, offset: off + 1, from: n)?.day)
        }) ?? (nil, nil)
    }
    func timelineSnapshot(today: TodaySnapshot) -> TodaySnapshot { viewOffset == 0 ? today : (viewSnapshot ?? today) }

    func shiftDay(_ d: Int) async {
        guard d < 0 ? canGoPrevDay : canGoNextDay else { return }
        let n = viewOffset + d
        let s = n == 0 ? nil : await loadDay(n)
        if n != 0, s == nil { return }
        lastShift = d
        viewSnapshot = s
        viewOffset = n
        timelineScroll = TimelineScroll(token: timelineScroll.token + 1, kind: n == 0 ? .now : d < 0 ? .bottom : .top)
        await refreshNeighborDays()
        SelfTest.log("timeline day=\(DayKey.string(for: viewedDayStart)) offset=\(n) plan=\(s?.plan.count ?? -1) actual=\(s?.actual.count ?? -1)")
    }

    func goToday() {
        guard viewOffset != 0 else { return }
        lastShift = viewOffset < 0 ? 1 : -1
        viewOffset = 0; viewSnapshot = nil
        timelineScroll = TimelineScroll(token: timelineScroll.token + 1, kind: .now)
    }

    private func loadDay(_ off: Int) async -> TodaySnapshot? {
        guard let core else { return nil }
        let n = now()
        // Past day: as of its end. Future day: its first second (plan only, no actual yet).
        return try? await core.db.writer.read { db -> TodaySnapshot? in
            guard let p = try WakingPeriods.period(db, offset: off, from: n) else { return nil }
            let t = off < 0 ? min(p.upper, n).addingTimeInterval(-1) : p.start.addingTimeInterval(1)
            return try TodayReader.snapshot(db, now: t, period: p)
        }
    }

    // MARK: M5 daydream

    var daydream: Daydream.RunStatus?
    var report: Daydream.StoredReport?
    var daydreamError: String?
    var presentReport: (() -> Void)?
    var phone: PhoneRelay?
    var presentSubtitles: (() -> Void)?
    var presentCredentials: (() -> Void)?
    var presentAppearance: (() -> Void)?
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
        didSet { if oldValue != dayBoundary { try? core?.settings.set(DayKeys.boundary, dayBoundary); Task { await refresh() } } }
    }
    var fastModel = "" { didSet { if oldValue != fastModel, !fastModel.isEmpty { try? core?.settings.set(SettingKey.fastModel, fastModel) } } }
    /// The one AI backend for every task (takes effect for the next job).
    var backend = BackendChoice.codex {
        didSet {
            guard oldValue != backend, let core else { return }
            let c = backend
            refreshCodexHealth()
            Task { try? await core.setBackend(c); await refreshCounts() }
        }
    }
    @ObservationIgnored private var healthTask: Task<Void, Never>?

    func refreshCodexHealth() {
        healthTask?.cancel()
        healthTask = nil
        guard backend == .codex, !isDemo else {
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
    let deepseekKey = Credential("DeepSeek API 密钥", variable: "MDA_DEEPSEEK_API_KEY",
        item: KeychainItem(service: "My Daily Attention · DeepSeek", account: "api_key"))
    let relayToken = Credential("手机中转口令", variable: "MDA_RELAY_TOKEN",
        item: KeychainItem(service: "My Daily Attention · phone relay", account: "token"))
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
            return (try Daydream.latestRun(db), report, period)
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
        } else if let rep, let period, Daydream.shouldShow(createdAt: rep.createdAt, shownAt: rep.shownAt, period: period, reportDay: rep.day, now: t),
                  CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) < 30 {
            presentReport?()
        }
    }

    func choosePlan(_ block: TimelineBlock, accept: Bool) {
        guard let core, block.source != "user", block.end > now() else { return }
        let time = now()
        do {
            try core.db.writer.write { try PlanAcks.choose($0, blockID: block.id, accept: accept, at: time) }
            if !accept {
                offerUndo("已移除「\(block.title ?? "安排")」", at: .card(index: 0, color: "s1")) { [weak self] in
                    guard let self else { return }
                    do {
                        try core.db.writer.write { try PlanAcks.restore($0, blockID: block.id, wasSuggestion: block.suggested, at: time) }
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
        try? Daydream.markShown(core.db, reportID: id)
        Task { await refreshDaydream() }
    }

    func answerQuestion(_ q: String, _ a: String) {
        guard let core, let id = report?.id else { return }
        do { try Daydream.answer(core.db, reportID: id, question: q, answer: a) } catch { daydreamError = "\(error)" }
        Task { await refreshDaydream() }
    }

    var focusExpandedOverride: Date?    // focus block the user expanded by double-click
    var inboxError: String?

    // MARK: M2 actions

    func pasteFromPasteboard() async {
        let items = PasteReader.items(from: .general)
        SelfTest.log("paste items=\(items.count)")
        guard !items.isEmpty else { inboxError = "剪贴板里没有可用的文字、链接或图片"; return }
        await ingest(items, source: "paste")
    }

    func applyCorrection(_ text: String) throws -> Bool {
        guard let core, let request = RecentCorrection(text) else { return false }
        let time = now()
        let receipt = try core.db.writer.write { try request.apply($0, now: time) }
        inboxError = nil
        offerUndo("已修正 " + Fmt.minutes(receipt.seconds) + " · " + request.target, at: .card(index: 0, color: "s3")) { [weak self] in
            guard let self else { return }
            do {
                try core.db.writer.write { try receipt.undo($0) }
                Task { await self.refresh() }
            } catch { self.inboxError = error.localizedDescription }
        }
        Task { await refresh() }
        return true
    }

    func ingest(_ items: [InboxItem], source: String) async {
        guard let core else { return }
        do {
            let es = try await core.ingest(items, source: source, now: now())
            inboxError = nil
            SelfTest.log("ingested \(es.map { "\($0.kind.rawValue):\($0.id)" }.joined(separator: ","))")
        } catch {
            inboxError = "没存上：\(error)"
        }
        await refresh()
    }

    /// File an inbox paste to a line (nil = just clear it from the inbox).
    func fileEntry(_ id: String, to sphere: String?) {
        guard let core else { return }
        do { try InboxStore(core.db).file(id, to: sphere, now: now()) } catch { lastError = "\(error)" }
        Task { await refresh() }
    }
    /// 不做: off the to-do list (undo puts it back).
    func dropTodo(_ id: String, text: String) {
        guard let core else { return }
        do { try InboxStore(core.db).dropTodo(id, now: now()) } catch { lastError = "\(error)" }
        offerUndo("不做了「\(text)」", at: .step(id)) { [weak self] in
            guard let self, let core = self.core else { return }
            try? InboxStore(core.db).restoreTodo(id)
            Task { await self.refresh() }
        }
        Task { await refresh() }
    }
    /// 改时间: the user's words about when; the next re-plan (within a minute) places it accordingly.
    func retimeTodo(_ id: String, when: String) {
        guard let core else { return }
        do { try InboxStore(core.db).retimeTodo(id, when: when, now: now()) } catch { lastError = "\(error)" }
        Task { await refresh() }
    }
    func cancelReminder(_ id: String) {
        guard let core else { return }
        do { try InboxStore(core.db).cancelReminder(id, now: now()) } catch { lastError = "\(error)" }
        Task { await refresh() }
    }

    private func sphereOp(_ body: (SphereStore) throws -> Void) {
        guard let core else { return }
        do { try body(core.spheres); inboxError = nil } catch { inboxError = "操作失败：\(error)" }
        Task { await refresh() }
    }
    func confirmSphere(_ id: String, name: String?) { sphereOp { _ = try $0.confirm(id, name: name, now: now()) }; checkClaims(id) }
    func rejectSphere(_ id: String, forever: Bool = false) { sphereOp { try $0.reject(id, forever: forever, now: now()) } }
    func activateSphere(_ id: String, replacing: String?) { sphereOp { try $0.activate(id, replacing: replacing, now: now()) }; checkClaims(id) }
    func shelveSphere(_ id: String) { sphereOp { try $0.shelve(id, now: now()) } }
    func renameSphere(_ id: String, to name: String) { sphereOp { try $0.rename(id, to: name, now: now()) } }
    func markShelvedSeen() { sphereOp { try $0.markShelvedSeen() } }
    func completeStep(_ id: String, text: String) {
        sphereOp { try $0.completeNextStep(id, now: now()) }
        offerUndo("已完成「\(text)」", at: .step(id)) { [weak self] in self?.reopenStep(id) }
    }
    func reopenStep(_ id: String) { sphereOp { try $0.reopenNextStep(id) } }
    func completeSphere(_ id: String, name: String) {
        let slot = archiveSlot(id)
        sphereOp { try $0.complete(id, now: now()) }
        offerUndo("「\(name)」已完成并归档", at: slot) { [weak self, lineOrder] in
            self?.undoArchive(id, previous: lineOrder)
        }
    }
    func reopenSphere(_ id: String) { sphereOp { try $0.reopen(id, now: now()) }; checkClaims(id) }

    // MARK: Claiming earlier time

    /// A line just became active: look for earlier time today that may be its (a suggestion, never moved silently).
    private func checkClaims(_ id: String) {
        guard let core, !isDemo else { return }
        Task { do { try await core.checkClaims(for: id) } catch { SelfTest.log("claim check enqueue error \(error)") } }
    }
    func claim(_ s: ClaimSuggestion, lineName: String) {
        guard let core else { return }
        do {
            let secs = try LineClaims.claim(core.db, s.id, now: now())
            SelfTest.log("claimed \(Int(secs))s for \(s.sphereId)")
            offerUndo("「\(lineName)」认领了之前的 \(Fmt.minutes(secs))", at: .line(s.sphereId)) { [weak self] in self?.undoClaim(s.id) }
        } catch { inboxError = "认领失败：\(error)" }
        Task { await refresh() }
    }
    /// false when macOS doesn't allow this app's notifications (then due reminders show in the widget).
    var notificationsAllowed: Bool { notifier.authorized != false && !(isDemo && CommandLine.arguments.contains("--demo-stress")) }
    /// A due reminder the widget showed: done with it.
    func acknowledgeReminder(_ id: String) {
        guard let core else { return }
        try? InboxStore(core.db).markNotified([id], at: now())
        Task { await refresh() }
    }
    /// Due reminder → again in an hour.
    func snoozeReminder(_ id: String) {
        guard let core else { return }
        try? core.db.writer.write { try $0.execute(sql: "UPDATE reminders SET due_at = ?, trigger = 'at', not_before = NULL WHERE id = ? AND notified_at IS NULL", arguments: [now().addingTimeInterval(3600).timeIntervalSince1970, id]) }
        Task { await refresh() }
    }
    func openNotificationSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
    }
    func dismissClaim(_ s: ClaimSuggestion) {
        guard let core else { return }
        do { try LineClaims.dismiss(core.db, s.id, now: now()) } catch { inboxError = "操作失败：\(error)" }
        Task { await refresh() }
    }
    private func undoClaim(_ claimID: String) { undoClaims([claimID]) }
    private func undoClaims(_ ids: [String]) {
        guard let core else { return }
        do { for id in ids { try LineClaims.undo(core.db, id, now: now()) } } catch { inboxError = "撤销失败：\(error)" }
        Task { await refresh() }
    }
    /// 撤销追溯: every claim of the line in effect (the button shows their sum).
    func undoClaim(sphereID: String, name: String) {
        guard let core, let ids = try? core.db.writer.read({ try LineClaims.activeClaims($0, sphereID: sphereID) }), !ids.isEmpty else { return }
        undoClaims(ids)
    }
    func answerCheck(_ check: SphereCheck, _ a: SphereStore.CheckAnswer) {
        let slot = archiveSlot(check.sphereId)
        sphereOp { try $0.answerCheck(check.id, a, now: now()) }
        if a == .completed {
            offerUndo("「\(check.sphereName)」已完成并归档", at: slot) { [weak self, lineOrder] in
                self?.undoArchive(check.sphereId, previous: lineOrder)
            }
        }
    }
    private func undoArchive(_ id: String, previous: WorkLineOrder) {
        sphereOp { store in
            try store.reopen(id, now: now())
            lineOrder.restore(id, from: previous)
        }
    }

    /// Where an archived line's card was: the undo takes its place in the list (after the cards if it had none).
    private func archiveSlot(_ id: String) -> UndoOffer.Place {
        let active = orderedCards(snapshot?.active ?? [])
        let i = active.firstIndex { $0.id == id }
        return .card(index: i ?? active.count, color: i.map { active[$0].colorToken } ?? "s3")
    }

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
        let before = Set(old.active.flatMap(\.doneSteps).map(\.id))
        for d in new.active.flatMap(\.doneSteps) where d.saidEntryID != nil && !before.contains(d.id) {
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
    var collapseOnFocus = ud.object(forKey: "widget.collapseOnFocus") as? Bool ?? true { didSet { Self.ud.set(collapseOnFocus, forKey: "widget.collapseOnFocus") } }
    var showBand = ud.object(forKey: "curve.band") as? Bool ?? true { didSet { Self.ud.set(showBand, forKey: "curve.band"); Task { await refresh() } } }
    var showWhiteLine = ud.object(forKey: "curve.white") as? Bool ?? true { didSet { Self.ud.set(showWhiteLine, forKey: "curve.white") } }
    var aiPaused = false { didSet { if oldValue != aiPaused { try? core?.settings.set(SettingKey.aiPaused, aiPaused) } } }

    func now() -> Date { Date().addingTimeInterval(clockOffset) }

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

    func boot() async {
        do {
            let backend = CodexCLIBackend()
            await deepseekKey.perform(.refresh)
            let deepseek = DeepSeekBackend(apiKey: { [deepseekKey] in deepseekKey.value })
            if isDemo {
                let db = try AppDatabase.inMemory()
                if CommandLine.arguments.contains("--demo-design") { try DemoSeed.seed(db, now: now()) }
                else { try DemoFragmentedDay.seed(db, now: now()) }
                let args = CommandLine.arguments
                if args.contains("--demo-stress") { try DemoStress.seed(db, now: now()) }   // layout checks: long text, many reminders
                if args.contains("--demo-claim") || args.contains("--demo-claimed") {
                    try DemoClaim.seed(db, now: now(), claim: args.contains("--demo-claimed"))
                }
                if CommandLine.arguments.contains("--demo-quota") {   // screenshots: codex out of quota until 12/12 16:52
                    var c = Calendar(identifier: .gregorian); c.timeZone = DayKey.timeZone
                    let t = c.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 16, minute: 52))!
                    try BackendGate(SettingsStore(db)).pause(backend.name, until: t)
                }
                if CommandLine.arguments.contains("--demo-deepseek") { try BackendGate(SettingsStore(db)).setChoice(.deepseek) }
                core = await AppCore(db: db, backend: backend, secondary: deepseek, archiveRoot: nil)  // queue not started: no codex calls
            } else {
                let core = await AppCore(db: try AppDatabase.onDisk(), backend: backend, secondary: deepseek)
                self.core = core
                try await core.start()
            }
            aiPaused = core?.settings.get(SettingKey.aiPaused, default: false) ?? false
            if isDemo { recording = true; recordingNow = .init(app: "Claude", detail: "实现 My Daily Attention · my-daily-attention") }
            if let st = core?.settings {
                let d = DaydreamSettings.load(st)
                ddEnabled = d.enabled; ddAfterHour = d.afterHour; ddAwayMinutes = d.awayMinutes; ddSleepAwayMinutes = d.sleepAwayMinutes
                minSleepMinutes = st.get(DayKeys.minSleepMinutes, default: 180)
                afterWakeMinutes = min(max(st.get(ReminderKeys.afterWakeMinutes, default: ReminderPolicy.defaultAfterWakeMin),
                                           ReminderPolicy.afterWakeRange.lowerBound), ReminderPolicy.afterWakeRange.upperBound)
                dayBoundary = st.get(DayKeys.boundary, default: DayBoundaryMode.waking)
                fastModel = st.get(SettingKey.fastModel, default: ModelConfig.defaultFast.model)
                deepModel = st.get(SettingKey.deepModel, default: ModelConfig.defaultDeep.model)
                let g = BackendGate(st)
                self.backend = g.choice
                dsFastModel = g.deepseekModel(for: .fast); dsDeepModel = g.deepseekModel(for: .deep)
            }
            if !isDemo { await notifier.requestAuthorization() }
            refreshCodexHealth()
            await refresh()
            if isDemo { await applyDemoStage() }
            await refreshCounts()
            startRefreshLoop()
            refreshPermissions()
            applyRecording()
            // Phone → Mac relay. Off in demo mode unless a test relay is given in the environment.
            if !isDemo || ProcessInfo.processInfo.environment["MDA_RELAY_URL"] != nil {
                await relayToken.perform(.refresh)
                let p = PhoneRelay(model: self); phone = p; p.start()
            }
        } catch {
            lastError = "\(error)"
        }
    }

    private func startRefreshLoop() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                let busy = await MainActor.run { (self?.snapshot?.untidied ?? 0) > 0 }
                do { try await Task.sleep(for: .seconds(busy ? 3 : 15)) } catch { return }
                await self?.refresh()
            }
        }
    }

    /// A paste burst or wake can request several refreshes while an earlier
    /// read is suspended. Run one trailing read so the newest edit always wins.
    func refresh() async {
        needsRefresh = true
        if let refreshing { await refreshing.value; return }
        let work = Task {
            while needsRefresh {
                needsRefresh = false
                await refreshOnce()
            }
            refreshing = nil
        }
        refreshing = work
        await work.value
    }

    private func refreshOnce() async {
        guard let core else { return }
        let t = now()
        do {
            var s = try await core.db.todaySnapshot(now: t)
            if isDemo, showBand { s.band = DemoSeed.band() }
            if s.active.map(\.id) != snapshot?.active.map(\.id) {
                lineOrder.reconcile(s.active.map(\.id))
            }
            if s != snapshot { announceSaidDone(old: snapshot, new: s); snapshot = s }
        } catch {
            lastError = "\(error)"
        }
        if earliestDayStart == nil || viewOffset != 0 {
            earliestDayStart = try? await core.db.writer.read { db -> Date in
                guard let first = try Double.fetchOne(db, sql: "SELECT min(start_at) FROM activity_segments") else { return try TodayReader.period(db, for: t).start }
                return try TodayReader.period(db, for: Date(timeIntervalSince1970: first)).start
            }
            let offset = viewOffset
            if offset != 0, let s = await loadDay(offset), viewOffset == offset, s != viewSnapshot { viewSnapshot = s }
        }
        await refreshNeighborDays()
        if !isDemo {
            let due = await notifier.sync(InboxStore(core.db), now: t)
            if due != dueReminderIDs { dueReminderIDs = due }
        }
        await refreshDaydream()
        if let snapshot { await projects.refresh(self, snap: snapshot) }
    }

    /// Reminders ReminderPolicy lets out now, shown in the widget when system notifications are off.
    var dueReminderIDs: [String] = []

    /// One line from SecretaryState (menu header).
    var secretarySummary: String?

    func refreshCounts() async {
        guard let core else { return }
        let t = now()
        secretarySummary = try? await core.db.writer.read { try SecretaryState.compute($0, now: t).summary }
        counts = (try? await core.db.menuCounts(now: t)) ?? [:]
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
