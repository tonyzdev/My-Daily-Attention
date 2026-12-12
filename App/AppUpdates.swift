import Combine
import Sparkle
import SwiftUI

/// One updater per running app, independent of the lifetime of the settings window.
@MainActor @Observable
final class AppUpdates: NSObject, @MainActor SPUStandardUserDriverDelegate {
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
    private(set) var pendingVersion: String?
    private(set) var failure: String?
    private var controller: SPUStandardUpdaterController?
    var updater: SPUUpdater? { controller?.updater }
    private(set) var canCheck = false
    private(set) var checks = true
    private(set) var installs = false
    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()

    func start() {
        guard controller == nil else { return }
        let new = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: self)
        do {
            try new.updater.start()
            controller = new
            // Sparkle owns persistence. Reflect changes from its own install dialog too.
            new.updater.publisher(for: \.canCheckForUpdates)
                .sink { [weak self] in self?.canCheck = $0 }.store(in: &subscriptions)
            new.updater.publisher(for: \.automaticallyChecksForUpdates)
                .sink { [weak self] in self?.checks = $0 }.store(in: &subscriptions)
            new.updater.publisher(for: \.automaticallyDownloadsUpdates)
                .sink { [weak self] in self?.installs = $0 }.store(in: &subscriptions)
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    func check() {
        start()
        controller?.checkForUpdates(nil)
    }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        pendingVersion = update.displayVersionString
    }

    func standardUserDriverWillFinishUpdateSession() { pendingVersion = nil }
}

struct UpdateRow: View {
    let updates: AppUpdates

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s2) {
            HStack(spacing: Space.s3) {
                Image(systemName: "info.circle").frame(width: 20).foregroundStyle(Theme.dim)
                Text("当前版本")
                Text("v\(updates.version) (\(updates.build))")
                    .font(Theme.num(.body)).foregroundStyle(Theme.dim).textSelection(.enabled)
                Spacer()
                Button(updates.pendingVersion.map { "更新至 v" + $0 } ?? "检查更新") { updates.check() }
                    .buttonStyle(DashboardButtonStyle(color: Theme.accent))
                    .disabled(!updates.canCheck && updates.failure == nil)
            }
            .frame(minHeight: 32)
            if let failure = updates.failure {
                Text(failure).font(Theme.font(.caption)).foregroundStyle(Theme.error)
            } else {
                HStack(spacing: Space.s4) {
                    Toggle("自动检查更新", isOn: Binding(get: { updates.checks }, set: {
                        updates.updater?.automaticallyChecksForUpdates = $0
                    }))
                    .help("每天检查一次正式版")
                    Toggle("自动下载并安装", isOn: Binding(get: { updates.installs }, set: {
                        updates.updater?.automaticallyDownloadsUpdates = $0
                    }))
                    .disabled(!updates.checks)
                    .help("后台下载更新，退出应用时安装")
                }
                .toggleStyle(.checkbox)
                .disabled(updates.updater == nil)
                .padding(.leading, 32)
            }
        }
    }
}
