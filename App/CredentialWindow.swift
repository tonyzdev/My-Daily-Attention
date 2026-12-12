import AppKit
import SwiftUI

struct CredentialSettings: View {
    let model: AppModel

    var body: some View {
        Form {
            Section {
                CredentialEditor(model: model, credential: model.deepseekKey, icon: "sparkles")
            } footer: {
                Text("用于 DeepSeek 模型。保存后，等待密钥的 AI 任务会继续。")
            }
            if model.phone != nil {
                Section {
                    CredentialEditor(model: model, credential: model.relayToken, icon: "iphone")
                } footer: {
                    Text("请填入与手机中转服务相同的口令。中转地址可在设置的「手机」中设置。")
                }
            }
            Section {
                Label("凭据加密保存在本机，随当前登录账号自动解锁。同一账号下有文件访问权限的程序也可能解密。Codex 登录由 Codex CLI 管理。", systemImage: "lock.shield")
                    .font(.callout).foregroundStyle(Theme.dim)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .themedPanel()
    }
}

private struct CredentialEditor: View {
    let model: AppModel
    let credential: Credential
    let icon: String
    @State private var editing = false
    @State private var draft = ""
    @State private var confirming = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack {
            Label(credential.title, systemImage: icon).fontWeight(.medium)
            Spacer()
            if credential.busy { ProgressView().controlSize(.small) }
            Text(credential.status.rawValue).foregroundStyle(Theme.dim)
        }
        if credential.status == .environment {
            Text("当前由 \(credential.variable) 提供。移除环境变量并重新启动后可管理本机凭据。")
                .font(.callout).foregroundStyle(Theme.dim)
        } else if editing {
            SecureField("输入新的\(credential.title)", text: $draft)
                .textFieldStyle(.roundedBorder).focused($focused)
                .onAppear { focused = true }
                .onSubmit { save() }
                .disabled(credential.busy)
            HStack {
                Spacer()
                Button("取消") { clear() }
                Button("保存") { save() }.buttonStyle(.borderedProminent).disabled(!valid)
            }.disabled(credential.busy)
        } else {
            HStack {
                if credential.status == .missing && !model.isDemo {
                    Button("从旧钥匙串导入") { perform(.importLegacy) }
                        .help("可能需要一次系统授权。导入后保留旧条目。")
                } else {
                    Button("重新读取") { perform(.refresh) }
                }
                Spacer()
                if credential.status == .saved {
                    Button("移除…", role: .destructive) { confirming = true }
                        .alert("移除\(credential.title)？", isPresented: $confirming) {
                            Button("取消", role: .cancel) {}
                            Button("移除", role: .destructive) { perform(.delete) }
                        } message: {
                            Text("仅删除本应用保存的本机副本。旧钥匙串和服务端不受影响。")
                        }
                }
                if credential.status != .pending {
                    Button(credential.status == .missing ? "添加…" : "更换…") { editing = true }
                }
            }.disabled(credential.busy)
        }
        if let error = credential.error {
            Text(error).font(.callout).foregroundStyle(Theme.error)
        }
    }

    private var valid: Bool {
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && !value.contains(where: \.isNewline)
    }

    private func save() {
        guard valid else { return }
        perform(.save(draft))
    }

    private func clear() { draft = ""; editing = false }

    private func perform(_ action: Credential.Action) {
        Task {
            if await model.updateCredential(credential, action) { clear() }
        }
    }
}
