import Foundation

/// Serialize refreshes on the main actor. A burst during a suspended read
/// leaves one trailing request, and every caller waits through that read.
@MainActor
final class RefreshCoordinator {
    private var polling: Task<Void, Never>?
    private var running: Task<Void, Never>?
    private var pending: (@MainActor () async -> Void)?

    deinit { polling?.cancel() }

    func stopPolling() {
        polling?.cancel()
        polling = nil
    }

    func start(busy: @escaping @MainActor () -> Bool, refresh: @escaping @MainActor () async -> Void) {
        polling?.cancel()
        polling = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(busy() ? 3 : 15)) } catch { return }
                await refresh()
            }
        }
    }

    func request(_ read: @escaping @MainActor () async -> Void) async {
        pending = read
        if let running { await running.value; return }
        let worker = Task {
            while let next = pending {
                pending = nil
                await next()
            }
            running = nil
        }
        running = worker
        await worker.value
    }
}
