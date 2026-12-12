import CoreGraphics
import Foundation
import Observation

/// Reset only after an explicit user action. A failed preflight alone cannot diagnose a stale signature.
@MainActor @Observable
final class ScreenPermissionRepair {
    enum Outcome: Equatable {
        case allowed, requested, failed
    }

    private(set) var running = false
    private(set) var outcome: Outcome?

    func clearResult() {
        if !running { outcome = nil }
    }

    func repair(
        bundleID: String? = Bundle.main.bundleIdentifier,
        allowed: () -> Bool = { CGPreflightScreenCaptureAccess() },
        reset: @Sendable ([String]) async throws -> Void = ScreenPermissionRepair.reset,
        request: () -> Void = { _ = CGRequestScreenCaptureAccess() }
    ) async {
        guard !running else { return }
        guard !allowed() else { outcome = .allowed; return }
        guard let bundleID, bundleID.range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil
        else { outcome = .failed; return }
        running = true
        outcome = nil
        defer { running = false }
        do {
            try await reset(["reset", "ScreenCapture", bundleID])
            if !allowed() { request() }
            outcome = allowed() ? .allowed : .requested
        } catch {
            outcome = .failed
        }
    }

    private struct ResetFailed: Error {}

    private nonisolated static func reset(_ arguments: [String]) async throws {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            process.arguments = arguments
            process.environment = [:]
            process.standardInput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationReason == .exit, process.terminationStatus == 0 else {
                throw ResetFailed()
            }
        }.value
    }
}
