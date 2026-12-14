import AppKit
import MDACore
import SwiftUI

extension LocalCredential {
  static func connection(_ id: UUID, _ address: String) -> LocalCredential {
    LocalCredential(
      root: AppPaths.supportDir, slot: .connection(id, address),
      accountDirectory: AppModel.credentialDirectory)
  }
}

extension AppModel {
  func updateRoutes(_ routes: ModelRoutes, builtin: BackendChoice? = nil) throws {
    guard let core else { throw ConnectionError.response }
    try routes.save(core.settings, builtin: builtin ?? backend)
    if let builtin { backend = builtin }
    modelRoutes = routes
    checkConnectionKeys()
    refreshCodexHealth()
    Task {
      do { try await core.resumeRoutes() } catch { lastError = error.localizedDescription }
      await refreshCounts()
    }
  }
}

struct ConnectionSettings: View {
  @Bindable var model: AppModel
  @State private var editing: ModelConnection?
  @State private var removal: ModelConnection?
  @State private var issue: String?
  private var routes: ModelRoutes { model.modelRoutes }

  private func selection(_ job: String?) -> Binding<String> {
    Binding(
      get: {
        if let job { return routes.overrides[job] ?? "" }
        return routes.primary ?? model.backend.rawValue
      },
      set: { id in
        var next = routes
        var selected: BackendChoice?
        if let job {
          next.overrides[job] = id.isEmpty ? nil : id
        } else if let builtin = BackendChoice(rawValue: id) {
          next.primary = nil
          selected = builtin
        } else {
          next.primary = id
        }
        do {
          try model.updateRoutes(next, builtin: selected)
          issue = nil
        } catch { issue = error.localizedDescription }
      })
  }
  @ViewBuilder private var providers: some View {
    Text("Codex").tag("codex")
    Text("DeepSeek").tag("deepseek")
    ForEach(routes.connections) { c in Text(c.title).tag(c.id) }
  }
  var body: some View {
    Section("模型连接") {
      Picker("默认连接", selection: selection(nil)) { providers }
      if let c = model.customDefault {
        Text("\(c.baseURL) · 快速档 \(c.fast) · 日梦档 \(c.model(.deep))").textSelection(.enabled).font(
          .caption)
      }
      ForEach(routes.connections) { c in
        HStack {
          VStack(alignment: .leading) {
            Text(c.title)
            Text(c.baseURL).foregroundStyle(.secondary).font(.caption).lineLimit(1).truncationMode(
              .middle)
          }
          Spacer()
          Button("编辑") { editing = c }
          Button("移除", role: .destructive) { removal = c }
            .disabled(routes.primary == c.id || routes.overrides.values.contains(c.id))
            .help("先解除此连接的默认和任务分配")
        }
      }
      Button("添加 OpenAI 兼容连接", systemImage: "plus") { editing = ModelConnection() }
      DisclosureGroup("按任务分配 · \(routes.overrides.count) 项自定义") {
        ForEach(ModelRoutes.jobs, id: \.0) { job in
          Picker(job.1, selection: selection(job.0)) {
            Text("跟随默认").tag("")
            providers
          }
        }
      }
      Text("更改后，后续请求和等待中的任务使用所选服务。任务分配优先于默认连接。不可用时不会自动转发到其他服务。").font(.caption).foregroundStyle(
        .secondary)
      if let issue { Text(issue).foregroundStyle(.red) }
    }
    .sheet(item: $editing) { value in ConnectionEditor(model: model, original: value) }
    .alert(
      "移除此连接和保存的密钥？",
      isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
      presenting: removal
    ) { c in
      Button("取消", role: .cancel) {}
      Button("移除", role: .destructive) {
        var next = routes
        next.connections.removeAll { $0.id == c.id }
        do {
          try model.updateRoutes(next)
          if let id = c.credential { try LocalCredential.connection(id, c.baseURL).delete() }
        } catch { issue = error.localizedDescription }
      }
    }
  }
}

private struct ConnectionEditor: View {
  let model: AppModel
  let original: ModelConnection
  @Environment(\.dismiss) private var dismiss
  @State private var draft: ModelConnection
  @State private var secret = ""
  @State private var publicAccess = false
  @State private var makeDefault = false
  @State private var options = [String]()
  @State private var busy = false
  @State private var note = ""
  @State private var verified = false
  @State private var failed = false
  init(model: AppModel, original: ModelConnection) {
    self.model = model
    self.original = original
    _draft = State(initialValue: original)
  }
  private var reuse: Bool {
    original.credential != nil
      && (try? ModelConnection.normalize(draft.baseURL)) == original.baseURL && secret.isEmpty
      && !publicAccess
  }
  private func normalized() throws -> ModelConnection {
    var c = draft
    c.baseURL = try ModelConnection.normalize(c.baseURL)
    c.title = c.title.trimmingCharacters(in: .whitespacesAndNewlines)
    c.fast = c.fast.trimmingCharacters(in: .whitespacesAndNewlines)
    c.deep = c.deep.trimmingCharacters(in: .whitespacesAndNewlines)
    if !reuse { c.credential = nil }
    return c
  }
  private func client(_ c: ModelConnection, _ name: String) throws -> CompatibleBackend {
    var key = secret.isEmpty || publicAccess ? nil : secret
    if let id = c.credential { key = try LocalCredential.connection(id, c.baseURL).read() }
    return CompatibleBackend(c, model: name, key: key)
  }
  private func reset() {
    verified = false
    failed = false
    note = ""
    draft.visionModels = []
    draft.jsonModels = []
  }
  private func check(list: Bool) async {
    busy = true
    defer { busy = false }
    failed = false
    do {
      var c = try normalized()
      if list {
        options = try await client(c, c.fast).models()
        note = "获取到 \(options.count) 个模型，也可手动填写。"
        return
      }
      verified = false
      c.jsonModels = []
      c.visionModels = []
      var reports = [String]()
      for name in [c.fast] + (c.model(.deep) == c.fast ? [] : [c.deep]) {
        let api = try client(c, name)
        if try await api.probe() { c.jsonModels.insert(name) }
        var detail = c.jsonModels.contains(name) ? "JSON 模式" : "提示词 JSON"
        if c.shareImages {
          do {
            _ = try await client(c, name).probe(image: Self.testImage())
            c.visionModels.insert(name)
            detail += " · 图片通过"
          } catch { detail += " · 图片未通过，仅用文字" }
        }
        reports.append(name + " · " + detail)
      }
      draft.jsonModels = c.jsonModels
      draft.visionModels = c.visionModels
      note = reports.joined(separator: "\n")
      verified = true
    } catch {
      failed = true
      note = error.localizedDescription
    }
  }
  private static func testImage() throws -> (uri: String, digits: String) {
    let digits = String(Int.random(in: 10000...99999))
    let image = NSImage(size: NSSize(width: 240, height: 100))
    image.lockFocus()
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: 240, height: 100).fill()
    (digits as NSString).draw(
      at: NSPoint(x: 30, y: 20),
      withAttributes: [.font: NSFont.systemFont(ofSize: 52), .foregroundColor: NSColor.black])
    image.unlockFocus()
    guard let data = image.tiffRepresentation,
      let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
    else { throw ConnectionError.response }
    return ("data:image/png;base64," + png.base64EncodedString(), digits)
  }
  private func save() {
    do {
      var c = try normalized()
      var next = model.modelRoutes
      guard !next.connections.contains(where: { $0.id != c.id && $0.title == c.title }),
        !["Codex", "DeepSeek"].contains(c.title)
      else {
        failed = true
        note = "请换一个连接名称"
        return
      }
      if makeDefault { next.primary = c.id }
      if !reuse && !publicAccess && !secret.isEmpty {
        let id = UUID()
        try LocalCredential.connection(id, c.baseURL).save(secret, replace: false)
        c.credential = id
      }
      if let i = next.connections.firstIndex(where: { $0.id == c.id }) {
        next.connections[i] = c
      } else {
        next.connections.append(c)
      }
      do { try model.updateRoutes(next) } catch {
        if let id = c.credential, id != original.credential {
          try? LocalCredential.connection(id, c.baseURL).delete()
        }
        throw error
      }
      if let id = original.credential, id != c.credential {
        do { try LocalCredential.connection(id, original.baseURL).delete() } catch {
          model.lastError = "旧凭据清理失败"
        }
      }
      dismiss()
    } catch {
      failed = true
      note = error.localizedDescription
    }
  }
  private func field(_ title: String, _ value: Binding<String>, _ hint: String) -> some View {
    HStack {
      TextField(title, text: value, prompt: Text(hint))
      if !options.isEmpty {
        Menu("选择") { ForEach(options, id: \.self) { id in Button(id) { value.wrappedValue = id } } }
          .fixedSize()
      }
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("OpenAI 兼容连接").font(.title2.bold())
      Form {
        Section {
          TextField("名称", text: $draft.title, prompt: Text("本地模型"))
          TextField("API 地址", text: $draft.baseURL, prompt: Text("http://localhost:11434/v1"))
          if let url = try? ModelConnection.normalize(draft.baseURL) {
            Text("请求将发往 " + url + "/chat/completions").font(.caption).textSelection(.enabled)
          }
          SecureField("API Key", text: $secret, prompt: Text(reuse ? "已保存，留空沿用" : "本地无鉴权可留空"))
            .disabled(publicAccess)
          if original.credential != nil { Toggle("不用已保存的密钥", isOn: $publicAccess) }
          if original.credential != nil && draft.baseURL != original.baseURL {
            Text("更换地址后不会沿用原密钥。").font(.caption)
          }
        }
        Section {
          Button("获取模型列表") { Task { await check(list: true) } }
          field("快速档", $draft.fast, "模型 ID")
          field("日梦档", $draft.deep, "默认与快速档相同")
          Toggle("允许通过视觉测试的模型接收图片", isOn: $draft.shareImages)
          Text("测试只发送合成内容。实际启用后，所分配任务的窗口标题、网址、OCR 文字和相关记录会发往此地址。允许图片后可能包含截图。").font(.caption)
            .foregroundStyle(.secondary)
        }
      }.formStyle(.grouped).disabled(busy)
      if original.id != model.modelRoutes.primary {
        Toggle("保存后设为默认连接（保留单独分配的任务）", isOn: $makeDefault)
      }
      if !note.isEmpty {
        Text(note).font(.callout).foregroundStyle(failed ? Color.red : Color.secondary).lineLimit(4)
      }
      HStack {
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        if busy { ProgressView().controlSize(.small) }
        Button("测试连接") { Task { await check(list: false) } }.disabled(
          busy || draft.fast.trimmingCharacters(in: .whitespaces).isEmpty)
        Button("保存") { save() }.keyboardShortcut(.defaultAction).disabled(
          !verified || busy || draft.title.trimmingCharacters(in: .whitespaces).isEmpty)
      }
    }.padding(20).frame(width: 530, height: 610)
      .onChange(of: draft.baseURL) { _, _ in
        options = []
        secret = ""
        reset()
      }
      .onChange(of: secret) { _, _ in reset() }
      .onChange(of: publicAccess) { _, _ in
        secret = ""
        reset()
      }
      .onChange(of: draft.fast) { _, _ in reset() }
      .onChange(of: draft.deep) { _, _ in reset() }
      .onChange(of: draft.shareImages) { _, _ in reset() }
  }
}
