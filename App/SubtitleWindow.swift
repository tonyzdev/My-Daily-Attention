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
            p.appearance = NSAppearance(named: .darkAqua)
            p.backgroundColor = NSColor(Theme.glass)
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
        SelfTest.log("subtitle_window shown window=\(panel?.windowNumber ?? -1)")
    }
    var windowNumber: Int? { panel?.isVisible == true ? panel?.windowNumber : nil }
}

struct SubtitleView: View {
    let model: AppModel
    @State private var dayOffset = 0
    @State private var rows: [SubtitleLogRow] = []
    @State private var filter = ""
    @State private var hideAway = false
    @State private var loading = false

    @State private var period: DayPeriod?
    /// Noon of the shown day's label (the wake's date), for the caption.
    var dayStart: Date { period.flatMap { WakingPeriods.noon(of: $0.day) } ?? model.now() }
    var shown: [SubtitleLogRow] {
        rows.filter { r in
            (!hideAway || !r.isAway) &&
            (filter.isEmpty || r.text.localizedCaseInsensitiveContains(filter) || (r.sphereName ?? "").localizedCaseInsensitiveContains(filter))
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
                Spacer()
                Text("\(shown.count) 行").font(Theme.num(.caption)).foregroundStyle(.secondary)
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }.disabled(loading)
            }
            .padding(.horizontal, Space.s3).frame(height: 40)
            Divider()
            if rows.isEmpty {
                Text(loading ? "读取中…" : "这一天没有记录").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    List(shown) { r in
                        // Four columns: time range 88 · duration 48 · 4pt colour bar · text.
                        HStack(alignment: .top, spacing: Space.s2) {
                            Text("\(Self.hm(r.start, rows.first?.start))–\(Fmt.hm(r.end))").font(Theme.num(.body)).foregroundStyle(.secondary)
                                .frame(width: Self.timeW, alignment: .leading)
                            Text(Self.dur(r.end.timeIntervalSince(r.start))).font(Theme.num(.caption)).foregroundStyle(.tertiary).frame(width: Self.durW, alignment: .trailing)
                            RoundedRectangle(cornerRadius: 2).fill(r.isAway ? Color.clear : Theme.sphere(r.colorToken)).frame(width: 4)
                            VStack(alignment: .leading, spacing: Space.s1) {
                                Text(r.text).font(Theme.font(.body)).foregroundStyle(r.isAway ? .secondary : .primary).textSelection(.enabled)
                                if let n = r.sphereName {
                                    Text(n + (r.source == "rule_live" ? "（粗略，待 AI 归线）" : r.source == "daydream" ? "（日梦）" : ""))
                                        .font(Theme.font(.caption)).foregroundStyle(Theme.sphere(r.colorToken))
                                } else if !r.isAway {
                                    Text("未归线").font(Theme.font(.caption)).foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .padding(.vertical, Space.s1)
                        .listRowBackground(Color.clear)
                        .id(r.id)
                    }
                    .scrollContentBackground(.hidden)
                    .onAppear { scrollToEnd(proxy) }
                    .onChange(of: rows) { scrollToEnd(proxy) }
                }
            }
            Text("字幕由窗口片段和截图 OCR 生成，和 AI 归线时看到的一样；进行中的一段每分钟写入一次。")
                .font(Theme.font(.caption)).foregroundStyle(.tertiary).padding(Space.s2)
        }
        .frame(minWidth: 560, minHeight: 360)
        .background(Theme.glass)
        .environment(\.colorScheme, .dark)
        .task(id: dayOffset) { await load() }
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
