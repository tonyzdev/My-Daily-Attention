import SwiftUI
import MDACore

struct ProjectDeskView: View {
    @State private var drafts: [String: ProjectDraft] = [:]
    let model: AppModel
    @Bindable var desk: ProjectDesk

    var body: some View {
        let cards = model.snapshot?.allActiveCards ?? []
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text("工作线").font(.headline).padding(.horizontal, 12)
                ScrollView {
                    VStack(spacing: 3) {
                        ForEach(cards) { card in
                            Button {
                                desk.selected = card.id
                            } label: {
                                HStack(spacing: 8) {
                                    Circle().fill(Theme.sphere(card.colorToken)).frame(width: 8, height: 8)
                                    Text(card.name).lineLimit(1)
                                    Spacer(minLength: 0)
                                    let count = desk.events.filter { desk.bindings[$0.folder] == card.id }.count
                                    if count > 0 { Text(String(count)).monospacedDigit().foregroundStyle(Theme.dim) }
                                }
                                .padding(9).padding(.leading, card.parentID == nil ? 0 : 16).contentShape(Rectangle())
                                .background(card.id == desk.selected ? Theme.selection : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                            }.buttonStyle(.plain).help(card.name)
                        }
                    }
                }
                Divider()
                Toggle("安静模式", isOn: $desk.quiet).toggleStyle(.switch).controlSize(.small)
                    .help("暂停主动提示，仍可在这里查看项目。")
            }.padding(12).frame(width: 192)
            Divider()
            if let card = cards.first(where: { $0.id == desk.selected }) ?? cards.first {
                ProjectDetail(model: model, desk: desk, card: card, note: Binding(
                    get: { drafts[card.id] ?? ProjectDraft() },
                    set: { drafts[card.id] = $0 }
                )).id(card.id)
            } else {
                ContentUnavailableView("暂无活跃工作线", systemImage: "rectangle.stack", description: Text("先在小组件确认一条工作线。"))
            }
        }
        .frame(minWidth: 700, minHeight: 480)
        .themedPanel()
    }
}

private struct ProjectDraft {
    var draft = ""
    var origin: String?
    var proposalID: String?
    var kind = ProjectMemory.Kind.progress
}

private struct ProjectDetail: View {
    let model: AppModel
    let desk: ProjectDesk
    let card: SphereCard
    @State private var history: [ProjectMemory.Note] = []
    @State private var recalls: [ProjectRecall] = []
    @Binding var note: ProjectDraft
    @State private var editing = false
    @State private var followNote: ProjectMemory.Note?
    @State private var foldersOpen = false
    @State private var showAll = false
    @State private var showHistory = false
    @State private var includeChildren = true
    @FocusState private var typing: Bool

    var paths: [String] { desk.bindings.filter { $0.value == card.id }.keys.sorted() }
    var tasks: [AgentActivity] {
        desk.events.filter { desk.bindings[$0.folder] == card.id }.sorted {
            let a = $0.phase(at: model.snapshot?.now ?? Date()), b = $1.phase(at: model.snapshot?.now ?? Date())
            if a == .decision && b != a { return true }
            if b == .decision && a != b { return false }
            return $0.time > $1.time
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    heading
                    if let issue = desk.problem { Text(issue).foregroundStyle(Theme.error).textSelection(.enabled) }
                    if let hint = desk.hint, hint.sphere == card.id {
                        HStack {
                            Text(hint.reason).foregroundStyle(Theme.dim)
                            Spacer()
                            if model.usage.enabled && !model.recordingPaused {
                                Button("有用") { desk.respond(model, hint: hint, .seen, feedback: .useful) }
                                Button("打扰了我") { desk.respond(model, hint: hint, .seen, feedback: .interrupt) }
                            }
                            Button("30 分钟后") { desk.respond(model, hint: hint, .later) }
                            Button("知道了") { desk.respond(model, hint: hint, .seen) }
                        }.controlSize(.small)
                    }
                    if model.recordingPaused {
                        Label("已暂停记录与会话读取", systemImage: "pause.circle").foregroundStyle(Theme.dim)
                    } else if !tasks.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Agent 动态").font(.headline)
                            ForEach(tasks.prefix(showAll ? tasks.count : 4)) { event in
                                taskRow(event)
                            }
                            if tasks.count > 4 {
                                Button(showAll ? "收起" : "查看全部 \(tasks.count) 个会话") { showAll.toggle() }.buttonStyle(.link)
                            }
                            Text("状态按最近事件估计。本轮结束只表示 Agent 停止回复，任务结果需单独确认。")
                                .font(.caption).foregroundStyle(Theme.dim)
                        }
                    } else if !paths.isEmpty {
                        Text("还没有找到近 14 天的匹配会话。请确认目录与会话的工作目录一致。").foregroundStyle(Theme.dim)
                    }
                    Divider()
                    composer.id("compose")
                    if !recalls.isEmpty && !model.blurWidgetContent && !model.recordingPaused {
                        DisclosureGroup("本机记住的细节 · \(recalls.count)") {
                            VStack(alignment:.leading,spacing:8) {
                                Text("这是之前提取的线索，不代表当前进展。可填入上方编辑，点「记下」后才会用于排程。").font(.caption).foregroundStyle(Theme.dim)
                                ForEach(recalls) { recall in
                                    if let focus=recall.focus {
                                        HStack {
                                            Text(recall.at.formatted(.dateTime.month().day().hour().minute())).foregroundStyle(Theme.dim)
                                            Text(focus).textSelection(.enabled)
                                            Spacer()
                                            Button("填入") {
                                                note=ProjectDraft()
                                                note.draft=focus
                                                note.origin="本机记忆"
                                                typing=true
                                            }.disabled(!note.draft.isEmpty)
                                            Button("忘记") { model.digests.forget(recall,model:model) }
                                        }.controlSize(.small)
                                    }
                                }
                            }.padding(.top,6)
                        }
                    }
                    timeline
                }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: typing) { _, active in if active { proxy.scrollTo("compose", anchor: .center) } }
            .onChange(of: card.id) { _, _ in proxy.scrollTo("heading", anchor: .top) }
        }
        .popover(item:$followNote) { entry in NewFollowUp(model:model,card:card,note:entry) }
        .task(id: desk.reload) { await load() }
        .onChange(of: model.snapshot?.briefs[card.id]) { desk.reload += 1 }
        .onChange(of: card.children.map { [$0.id, $0.name] }) { desk.reload += 1 }
        .onChange(of: card.children.flatMap(\.doneSteps)) { desk.reload += 1 }
        .onChange(of: includeChildren) { desk.reload += 1 }
        .onChange(of: card.doneSteps) { desk.reload += 1 }
    }

    var heading: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(card.name).font(.title2.bold()).lineLimit(2)
                Spacer()
                Button("目标与等待") { editing = true }
                    .popover(isPresented: $editing) { BriefEditor(model: model, card: card) }
            }.id("heading")
            if let brief = model.snapshot?.briefs[card.id] {
                if !brief.goal.isEmpty { Text(brief.goal).textSelection(.enabled) }
                if !brief.waiting.isEmpty { Label("等待 · " + brief.waiting, systemImage: "hourglass").foregroundStyle(Theme.warning) }
            }
            if let step = card.nextStep { Label(step, systemImage: "arrow.right.circle").foregroundStyle(Theme.dim) }
            HStack {
                Button { desk.connect(model, sphere: card.id) } label: { Label("关联目录", systemImage: "folder.badge.plus") }
                    .disabled(model.isDemo)
                if !paths.isEmpty {
                    Button("已关联 \(paths.count) 个目录") { foldersOpen.toggle() }.buttonStyle(.link)
                }
            }.controlSize(.small)
            if foldersOpen || paths.isEmpty {
                Text("选择 Codex 或 Claude Code 使用的目录。前台 Codex 活动会按工作区归线。会话摘录仅在本机显示，解除关联后停止读取。")
                    .font(.caption).foregroundStyle(Theme.dim)
                ForEach(paths, id: \.self) { path in
                    HStack {
                        Text(path).truncationMode(.middle).lineLimit(1).help(path)
                        Spacer()
                        Button("解除关联") { desk.disconnect(model, sphere: card.id, path: path) }.disabled(model.isDemo)
                    }.controlSize(.small)
                }
            }
        }
    }

    func taskRow(_ event: AgentActivity) -> some View {
        let phase = event.phase(at: model.snapshot?.now ?? Date())
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(phase.label).fontWeight(.semibold)
                    .foregroundStyle(phase == .blocked ? Theme.error : phase == .decision ? Theme.warning : phase == .running ? Theme.success : Theme.dim)
                Text(event.client + " · " + (event.title.isEmpty ? String(event.session.suffix(6)) : event.title))
                    .lineLimit(1).foregroundStyle(Theme.dim).help(event.session)
                    .contextMenu {
                        Button("复制会话标识") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(event.client == "Codex" ? String(event.session.suffix(36)) : event.session, forType: .string)
                        }
                    }
                Spacer()
                Text(Fmt.dateBar(event.time) + " " + Fmt.hm(event.time)).font(.caption).foregroundStyle(Theme.dim)
                Button("整理为记录") {
                    note.proposalID = nil
                    note.origin = event.client + " · " + String(event.session.suffix(6))
                    note.draft = event.detail
                    note.kind = phase == .blocked ? .blocker : .progress
                    typing = true
                }.controlSize(.small).disabled(!note.draft.isEmpty)
            }
            if !event.detail.isEmpty {
                Text(event.detail).lineLimit(4).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } else { Text("请在原会话中查看详情。").foregroundStyle(Theme.dim) }
        }.padding(12).background(Theme.ink.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
    }

    var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("项目记忆").font(.headline)
                Spacer()
                Picker("类型", selection: $note.kind) {
                    ForEach([ProjectMemory.Kind.progress,.decision,.blocker], id: \.self) { k in Text(k.label).tag(k) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 176)
            }
            TextField("记录结果、决定的原因，或在等什么条件", text: $note.draft, axis: .vertical)
                .lineLimit(2...6).textFieldStyle(.roundedBorder).focused($typing)
            HStack {
                Text("确认后用于日梦与排程。请先移除敏感内容。").font(.caption).foregroundStyle(Theme.dim)
                Spacer()
                if !note.draft.isEmpty { Button("清空") { note.draft = ""; note.origin = nil; note.proposalID = nil } }
                Button("记下") { save() }.buttonStyle(.borderedProminent)
                    .disabled(note.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.controlSize(.small)
        }
    }

    var timeline: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !card.children.isEmpty || !includeChildren || history.contains(where: { $0.childID != nil }) {
                Toggle("包含子项目记录", isOn: $includeChildren).controlSize(.small)
            }
            ForEach(history.prefix(showHistory ? history.count : 8)) { entry in
                Divider()
                HStack {
                    Text(entry.kind.label).fontWeight(.medium)
                    if let origin = entry.origin { Text(origin).foregroundStyle(Theme.dim) }
                    Text(entry.at.formatted(.dateTime.month().day().hour().minute())).foregroundStyle(Theme.dim)
                    Spacer()
                    if entry.retired { Text("已失效").foregroundStyle(Theme.dim) }
                    if let id = entry.childID, let name = entry.childName {
                        if card.children.contains(where: { $0.id == id && $0.status == "active" }) {
                            Button(name) { desk.selected = id }.buttonStyle(.link).lineLimit(1)
                                .help("前往子项目「\(name)」查看和管理记录")
                        } else {
                            Text(name).foregroundStyle(Theme.dim).lineLimit(1).help(name)
                        }
                    } else if !entry.retired, let proposed = entry.proposal {
                        Button("核实") {
                            note.draft = entry.text; note.kind = proposed; note.origin = entry.origin; note.proposalID = entry.id; typing = true
                        }.disabled(!note.draft.isEmpty)
                        Button("忽略") { retire(entry.id) }
                    } else if !entry.retired, entry.editable {
                        Button("跟进"){followNote=entry}.controlSize(.small).disabled(model.blurWidgetContent)
                        Button(entry.kind == .blocker ? "已解除" : "不再采用") { retire(entry.id) }.controlSize(.small)
                    }
                }.font(.caption)
                Text(entry.text).textSelection(.enabled).strikethrough(entry.retired)
                    .foregroundStyle(entry.retired ? Theme.dim : Theme.ink).fixedSize(horizontal: false, vertical: true)
            }
            if history.count > 8 { Button(showHistory ? "收起" : "展开记录") { showHistory.toggle() }.buttonStyle(.link) }
        }
    }

    func load() async {
        guard let core = model.core else { return }
        let id = card.id, include = includeChildren
        do {
            let entries = try await core.db.writer.read { try ProjectMemory.history($0, sphere: id, includeChildren: include) }
            let saved = try await core.db.writer.read {try ProjectRecall.read($0,line:id)}
            if !Task.isCancelled { history = entries; recalls=saved }
        }
        catch { desk.problem = error.localizedDescription }
    }

    func save() {
        guard let core = model.core else { return }
        let time = model.now()
        do {
            try core.db.writer.write { db in
                if let id = note.proposalID { try ProjectMemory.retire(db, note: id, now: time) }
                try ProjectMemory.add(db, sphere: card.id, kind: note.kind, text: note.draft, now: time, origin: note.origin)
            }
            model.countUsage(note.proposalID != nil ? .approvedDraft : (note.origin == nil ? .manualNote : .agentNote))
            note.proposalID = nil
            note.draft = ""; note.origin = nil; desk.reload += 1
        } catch { desk.problem = error.localizedDescription }
    }

    func retire(_ id: String) {
        guard let core = model.core else { return }
        let time = model.now()
        do {
            try core.db.writer.write { try ProjectMemory.retire($0, note: id, now: time) }
            if history.contains(where: { $0.id == id && $0.proposal != nil }) { model.countUsage(.dismissedDraft) }
            desk.reload += 1
        } catch { desk.problem = error.localizedDescription }
    }
}
