import AppKit
import MDACore
import SwiftUI

/// "今天的字幕": the lines the AI attributes, readable by the user, with the attribution in effect.
@MainActor
final class SubtitleController {
    private var panel: NSPanel?
    let model: AppModel
    init(model: AppModel) { self.model = model }

    func show() {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 760, height: 720),
                            styleMask: [.titled, .closable, .resizable, .miniaturizable, .utilityWindow], backing: .buffered, defer: false)
            p.title = "字幕"
            p.isFloatingPanel = true
            p.hidesOnDeactivate = false
            p.isReleasedWhenClosed = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.contentViewController = NSHostingController(rootView: SubtitleView(model: model))
            p.setFrameAutosaveName("MDASubtitles")
            if p.frame.origin == .zero { p.center() }
            panel = p
        }
        NSApp.activate()
        panel?.makeKeyAndOrderFront(nil)
        model.countUsage(.subtitles)
        SelfTest.log("subtitle_window shown window=\(panel?.windowNumber ?? -1)")
    }
    var windowNumber: Int? { panel?.isVisible == true ? panel?.windowNumber : nil }
}

struct SubtitleView: View {
    let model: AppModel
    @State private var dayOffset = 0
    @State private var rows: [SubtitleLogRow] = []
    @State private var filter = ""
    @State private var editError: String?
    @State private var hideAway = false
    @State private var showDifferences = false
    @State private var loading = false

    @State private var period: DayPeriod?
    /// Noon of the shown day's label (the wake's date), for the caption.
    var dayStart: Date { period.flatMap { WakingPeriods.noon(of: $0.day) } ?? model.now() }
    var shown: [SubtitleLogRow] {
        rows.filter { r in
            (!hideAway || !r.isAway) && (!showDifferences || r.earlierEstimate != nil) &&
            (filter.isEmpty || (r.activityKind?.label.localizedCaseInsensitiveContains(filter) == true) || r.text.localizedCaseInsensitiveContains(filter) || (r.sphereName ?? "").localizedCaseInsensitiveContains(filter))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.s2) {
                Button { dayOffset -= 1 } label: { Image(systemName: "chevron.left") }
                Text(Fmt.dateBar(dayStart) + (dayOffset == 0 ? "（今天）" : "")).font(Theme.num(.body, .semibold)).frame(minWidth: 128)
                Button { dayOffset += 1 } label: { Image(systemName: "chevron.right") }.disabled(dayOffset >= 0)
                TextField("搜索 App、标题、工作线", text: $filter).textFieldStyle(.roundedBorder).frame(maxWidth: 220).font(Theme.font(.body))
                Toggle("隐藏离开", isOn: $hideAway).toggleStyle(.checkbox).font(Theme.font(.body))
                Toggle("归属有分歧",isOn:$showDifferences).toggleStyle(.checkbox).font(Theme.font(.body))
                    .help("只看即时归类与日梦在字幕中点的工作线不同的记录")
                Spacer()
                Text("\(shown.count) 行").font(Theme.num(.caption)).foregroundStyle(Theme.dim)
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }.disabled(loading)
            }
            .padding(.horizontal, Space.s3).frame(height: 40)
            Divider()
            if rows.isEmpty {
                Text(loading ? "读取中…" : "这一天没有记录").foregroundStyle(Theme.dim).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    List(shown) { r in
                        // Four columns: time range 88 · duration 48 · 4pt colour bar · text.
                        HStack(alignment: .top, spacing: Space.s2) {
                            Text("\(Self.hm(r.start, rows.first?.start))–\(Fmt.hm(r.end))").font(Theme.num(.body)).foregroundStyle(Theme.dim)
                                .frame(width: Self.timeW, alignment: .leading)
                            Text(Self.dur(r.end.timeIntervalSince(r.start))).font(Theme.num(.caption)).foregroundStyle(Theme.faint).frame(width: Self.durW, alignment: .trailing)
                            RoundedRectangle(cornerRadius: 2).fill(r.isAway ? Color.clear : r.sphereName != nil ? Theme.sphere(r.colorToken) : TimelineStyle().activity(r.activityKind ?? .unknown)).frame(width: 4)
                            VStack(alignment: .leading, spacing: Space.s1) {
                                if let prior=r.earlierEstimate {
                                    Text("即时估计为「\(prior)」 · 日梦判断不同，右键可修正")
                                        .font(Theme.font(.caption)).foregroundStyle(Theme.warning)
                                }
                                Text(r.text).font(Theme.font(.body)).foregroundStyle(r.isAway ? Theme.dim : Theme.ink).textSelection(.enabled)
                                if let n = r.sphereName {
                                    Text(n + sourceLabel(r.source))
                                        .font(Theme.font(.caption)).foregroundStyle(Theme.sphere(r.colorToken))
                                } else if !r.isAway {
                                    Text(r.kindDetail ?? r.activityKind?.label ?? "待确认").font(Theme.font(.caption)).foregroundStyle(Theme.faint)
                                }
                            }
                        }
                        .padding(.vertical, Space.s1)
                        .listRowBackground(Color.clear)
                        .contextMenu {
                            if !r.isAway {
                                Menu("修正这段时间的归属") {
                                    ForEach(model.snapshot?.allActiveCards ?? []) { c in
                                        Button(c.name) { correct(r, to: c.id) }
                                    }
                                    Button(Leisure.name) { correct(r, to: Leisure.id) }
                                    Button("未归线") { correct(r, to: nil) }
                                }
                                if let app = r.app {
                                    Button(r.excluded ? "允许「" + app + "」计入项目" : "「" + app + "」不计入项目") {
                                        guard let core = model.core else { return }
                                        do {
                                            try core.db.writer.write { try AttentionRules.setPrivate($0, app: app, excluded: !r.excluded) }
                                            model.countUsage(r.excluded ? .includeApp : .excludeApp)
                                            Task { await model.refresh(); await load() }
                                        } catch { editError = error.localizedDescription }
                                    }
                                }
                            }
                        }
                        .id(r.id)
                    }
                    .scrollContentBackground(.hidden)
                    .onAppear { scrollToEnd(proxy) }
                    .onChange(of: rows) { scrollToEnd(proxy) }
                }
            }
            Text(editError ?? "右键修正归属或设置应用规则。规则影响所有日期的统计，不影响采集。")
                .font(Theme.font(.caption)).foregroundStyle(Theme.faint).padding(Space.s2)
        }
        .frame(minWidth: 560, minHeight: 360)
        .themedPanel()
        .task(id: dayOffset) { await load() }
    }

    func sourceLabel(_ source: String?) -> String {
        switch source {
        case "skydive": "（Skydive 协助）"
        case "chat_channel": "（沟通渠道）"
        case "chat_correction": "（历史纠正）"
        case "wechat_chat": "（微信同名会话）"
        case "unverified_window": "（会话未确认）"
        case "tool_window": "（工具维护）"
        case "codex_topic": "（已识别工作区的正文线索）"
        case "codex_continuity": "（工作区连续证据）"
        case "lark_chat": "（飞书同名会话）"
        case "codex_semantic": "（会话内容推测）"
        case "codex_workspace": "（Codex 工作区）"
        case "user": "（手动修正）"
        case "private_app": "（应用规则）"
        case "rule_live": "（暂估）"
        case "daydream": "（日梦推测）"
        case "claim": "（已认领）"
        default: "（AI 推测）"
        }
    }

    func correct(_ row: SubtitleLogRow, to sphere: String?) {
        guard let core = model.core else { return }
        let time = model.now()
        do {
            try core.db.writer.write { try AttentionRules.correct($0, start: row.start, end: row.end, sphereID: sphere, now: time) }
            model.countUsage(.editSubtitle)
            Task { await model.refresh(); await load() }
        } catch { editError = error.localizedDescription }
    }

    func scrollToEnd(_ proxy: ScrollViewProxy) {
        guard dayOffset == 0, let last = shown.last else { return }
        DispatchQueue.main.async { proxy.scrollTo(last.id, anchor: .bottom) }
    }

    func load() async {
        guard let core = model.core else { return }
        loading = true
        let off = dayOffset, now = model.now()
        let loaded = try? await core.db.writer.read { db -> (DayPeriod, [SubtitleLogRow])? in
            guard let p = try WakingPeriods.period(db, offset: off, from: now) else { return nil }
            return (p, try SubtitleLog.day(db, period: p, now: now))
        }
        if let (p, r) = loaded ?? nil { period = p; rows = r } else { rows = [] }
        loading = false
        SelfTest.log("subtitle_window loaded day=\(period?.day ?? "-") rows=\(rows.count)")
    }

    /// Start time; a line past midnight (a waking period crossing it) carries its date.
    static func hm(_ d: Date, _ first: Date?) -> String {
        var c = Calendar(identifier: .gregorian); c.timeZone = Fmt.bj
        guard let first, !c.isDate(d, inSameDayAs: first) else { return Fmt.hm(d) }
        return "\(Fmt.md(d)) \(Fmt.hm(d))"
    }
    static let timeW: CGFloat = 124, durW: CGFloat = 48
    static func dur(_ s: Double) -> String { s >= 3600 ? String(format: "%dh%02dm", Int(s) / 3600, Int(s) % 3600 / 60) : "\(Int(s) / 60)m\(Int(s) % 60)s" }
}
