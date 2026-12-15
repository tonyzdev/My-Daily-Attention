import AppKit
import MDACore
import SwiftUI

@MainActor @Observable
final class ProjectDesk {
    private var monitor: AgentMonitor?
    private var panel: NSPanel?
    private var revision = 0
    var selected: String?
    var bindings: [String:String] = [:]
    var events: [AgentActivity] = []
    var hint: Intervention.Hint?
    var problem: String?
    var reload = 0
    var runningDemo = false
    var quiet = UserDefaults.standard.bool(forKey: "projects.quiet") {
        didSet {
            if !runningDemo { UserDefaults.standard.set(quiet, forKey: "projects.quiet") }
            if quiet { hint = nil }
        }
    }

    func show(_ model: AppModel, sphere: String? = nil, viaHint: Bool = false) {
        model.usage.projectOpened(model, viaHint: viaHint || sphere == nil ? hint?.id : nil, fromCard: sphere != nil)
        selected = sphere ?? hint?.sphere ?? selected ?? model.snapshot?.active.first?.id
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0,y: 0,width: 780,height: 610),
                            styleMask: [.titled,.closable,.resizable], backing: .buffered, defer: false)
            p.title = "工作线与 Agent"
            p.isReleasedWhenClosed = false
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            p.contentViewController = NSHostingController(rootView: ProjectDeskView(model: model, desk: self))
            p.center()
            panel = p
        }
        reload += 1
        NSApp.activate()
        panel?.makeKeyAndOrderFront(nil)
        SelfTest.log("projects_window=\(panel?.windowNumber ?? -1)")
    }

    func pause() {
        revision += 1
        events = []
        hint = nil
        Task { [monitor] in _ = await monitor?.scan(folders: [], now: Date()) }
    }

    func refresh(_ model: AppModel, snap: TodaySnapshot) async {
        guard let core = model.core, !runningDemo else { return }
        revision += 1
        let ticket = revision
        do {
            let folders = try await core.db.writer.read { try ProjectMemory.folders($0) }
            guard revision == ticket else { return }
            bindings = folders
            if model.recordingPaused || model.isDemo { model.digests.resetContext(); pause(); return }
            monitor = core.agents
            let recent = await core.agents.scan(folders: Set(folders.keys), now: snap.now)
            guard revision == ticket else { return }
            model.digests.updateContext(model,day:snap,bindings:folders)
            let list = recent.sorted { $0.time > $1.time }
            if events != list { events = list; reload += 1 }
            guard !list.isEmpty else { hint = nil; return }
            let quieter = model.usage.enabled && model.usage.book.week(ending:snap.now).quieterHints
            let suggestion = try await core.db.writer.write { db in
                try Intervention.observe(db, events: list, bindings: folders, snap: snap, quieter:quieter)
            }
            guard revision == ticket else { return }
            let previous = hint?.id
            hint = quiet || model.recordingPaused ? nil : suggestion
            if let hint, previous != hint.id { respond(model, hint: hint, .shown) }
        } catch { hint = nil; problem = error.localizedDescription }
    }

    func respond(_ model: AppModel, hint h: Intervention.Hint, _ response: Intervention.Response, feedback: UsageBook.Event? = nil) {
        guard let core = model.core else { return }
        let time = model.now()
        do {
            try core.db.writer.write { try Intervention.respond($0, event: h.id, sphere: h.sphere, response: response, now: time) }
            switch response {
            case .shown: model.usage.hintPresented(model)
            case .later: model.countUsage(.later)
            case .seen: model.countUsage(feedback ?? .acknowledge)
            }
            if response != .shown { hint = nil; revision += 1 }
        } catch { problem = error.localizedDescription }
    }

    func connect(_ model: AppModel, sphere: String) {
        guard let core = model.core, !model.isDemo else { return }
        let chooser = NSOpenPanel()
        chooser.canChooseDirectories = true
        chooser.canChooseFiles = false
        chooser.allowsMultipleSelection = true
        chooser.message = "选择 Agent 实际使用的项目目录。用于查看 Agent 动态，并为前台 Codex 活动匹配工作线。不会向 Agent 发送指令。"
        chooser.prompt = "关联目录"
        guard chooser.runModal() == .OK else { return }
        let paths = chooser.urls.map { $0.standardizedFileURL.path }
        let now = model.now()
        do {
            try core.db.writer.write { db in
                for path in paths { try ProjectMemory.link(db, sphere: sphere, path: path, now: now) }
            }
            problem = nil
            Task { await model.refresh() }
        } catch { problem = "无法关联，请检查目录是否已被其他工作线使用。 " + error.localizedDescription }
    }

    func disconnect(_ model: AppModel, sphere: String, path: String) {
        guard let core = model.core else { return }
        do {
            try core.db.writer.write { try ProjectMemory.unlink($0, sphere: sphere, path: path) }
            revision += 1
            bindings[path] = nil
            events.removeAll { $0.folder == path }
            if hint?.activity.folder == path { hint = nil }
            Task { await model.refresh() }
        } catch { problem = error.localizedDescription }
    }

    func seedDemo(_ model: AppModel) {
        guard model.isDemo, let card = model.snapshot?.active.first, let core = model.core else { return }
        runningDemo = true
        let time = model.now()
        bindings = ["/Demo/Study":card.id]
        events = [
            AgentActivity(client: "Claude", session: "6c9d40", folder: "/Demo/Study", phase: .decision,
                          time: time.addingTimeInterval(-120), detail: "两组结果的样本范围不同，请确认是否统一验证集后再比较。"),
            AgentActivity(client: "Codex", session: "b3f822", folder: "/Demo/Study", phase: .running,
                          time: time.addingTimeInterval(-195), detail: "正在核对实验配置和缺失结果。"),
            AgentActivity(client: "Claude", session: "f974bd", folder: "/Demo/Study", phase: .completed,
                          time: time.addingTimeInterval(-2900), detail: "已导出两组指标的对照表。")
        ]
        events[0].title = "核对两组验证结果"
        events[1].title = "复查实验配置"
        events[2].title = "整理基线指标"
        do {
            try core.db.writer.write { db in
                try ProjectMemory.add(db, sphere: card.id, kind: .decision, text: "固定评估集，只改变采样方式。", now: time.addingTimeInterval(-3600))
                try ProjectMemory.add(db, sphere: card.id, kind: .progress, text: "已跑完第一轮基线，保留原始日志。", now: time.addingTimeInterval(-3000))
            }
        } catch { problem = error.localizedDescription }
    }
}

struct ProjectHintBar: View {
    let model: AppModel
    let hint: Intervention.Hint
    let snap: TodaySnapshot

    var body: some View {
        HStack(spacing: Space.s2) {
            Image(systemName: "bell.badge")
            Text(hint.activity.phase.label).foregroundStyle(Theme.warning)
            Text(snap.allActiveCards.first { $0.id == hint.sphere }?.name ?? hint.activity.client).widgetContent().lineLimit(1)
            Text(hint.activity.client).foregroundStyle(Theme.dim)
            Spacer(minLength: 0)
            Button("查看") { model.projects.show(model, sphere: hint.sphere, viaHint: true) }.buttonStyle(MiniButton(color: Theme.ink))
            Button("30 分钟后") { model.projects.respond(model, hint: hint, .later) }.buttonStyle(MiniButton(color: Theme.dim))
            Button("知道了") { model.projects.respond(model, hint: hint, .seen) }.buttonStyle(MiniButton(color: Theme.dim))
        }
        .font(Theme.font(.body)).foregroundStyle(Theme.ink).padding(.horizontal, Space.margin)
        .frame(height: WidgetGrid.band).widgetHelp(hint.reason)
    }
}
