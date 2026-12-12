import AppKit
import SwiftUI

@MainActor
final class CredentialWindow: NSObject, NSWindowDelegate {
    private var panel: NSPanel?

    func show(_ model: AppModel) {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 470, height: 380),
                            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            p.title = "密钥与口令"
            p.isReleasedWhenClosed = false
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.delegate = self
            p.contentViewController = NSHostingController(rootView: CredentialSettings(model: model))
            p.center()
            panel = p
        }
        NSApp.activate()
        panel?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        panel = nil // Destroy the hosting view and any unsaved drafts.
    }
}

private struct CredentialSettings: View {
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
                    Text("请填入与手机中转服务相同的口令。中转地址可在菜单的「手机」中设置。")
                }
            }
            Section {
                Label("凭据保存在 macOS 钥匙串中，已有值不会显示。Codex 登录由 Codex CLI 管理。", systemImage: "lock.shield")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .themedPanel()
        .frame(minWidth: 460, idealWidth: 480, minHeight: 360, idealHeight: 420)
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
            Text(credential.status.rawValue).foregroundStyle(.secondary)
        }
        if credential.status == .environment {
            Text("当前由 \(credential.variable) 提供。移除环境变量并重新启动后可管理钥匙串中的值。")
                .font(.callout).foregroundStyle(.secondary)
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
                Button("重新读取") { perform(.refresh) }
                Spacer()
                if credential.status == .saved {
                    Button("移除…", role: .destructive) { confirming = true }
                        .alert("移除\(credential.title)？", isPresented: $confirming) {
                            Button("取消", role: .cancel) {}
                            Button("移除", role: .destructive) { perform(.delete) }
                        } message: {
                            Text("将从本机钥匙串删除，无法撤销。服务端凭据仍然有效。")
                        }
                }
                if credential.status == .missing || credential.status == .saved {
                    Button(credential.status == .saved ? "更换…" : "添加…") { editing = true }
                }
            }.disabled(credential.busy)
        }
        if let error = credential.error {
            Text(error).font(.callout).foregroundStyle(Theme.now)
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
