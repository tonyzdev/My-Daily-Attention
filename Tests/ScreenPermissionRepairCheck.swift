// swiftc -swift-version 6 App/ScreenPermissionRepair.swift Tests/ScreenPermissionRepairCheck.swift -o build/screen-check && build/screen-check
import Foundation

@main
struct ScreenPermissionRepairCheck {
    struct Failure: Error {}

    @MainActor static func main() async {
        let repair = ScreenPermissionRepair()
        let id = "example.test.app"
        let unexpected: @Sendable ([String]) async throws -> Void = { _ in fatalError("Unexpected reset") }
        let noRequest: @Sendable () -> Void = { () -> Void in fatalError("Unexpected permission prompt") }
        for invalid in [nil, "", " ", "Not An Identifier", "-all"] {
            await repair.repair(bundleID: invalid, allowed: { false }, reset: unexpected, request: noRequest)
            precondition(repair.outcome == .failed && !repair.running)
        }
        await repair.repair(bundleID: id, allowed: { true }, reset: unexpected, request: noRequest)
        precondition(repair.outcome == .allowed)
        await repair.repair(bundleID: id, allowed: { false }, reset: { _ in throw Failure() }, request: noRequest)
        precondition(repair.outcome == .failed && !repair.running)

        var requests = 0
        await repair.repair(bundleID: id, allowed: { false }, reset: { args in
            precondition(args == ["reset", "ScreenCapture", id])
            await repair.repair(bundleID: id, allowed: { false }, reset: unexpected, request: noRequest)
        }, request: { requests += 1 })
        precondition(requests == 1 && repair.outcome == .requested && !repair.running)
        repair.clearResult()
        precondition(repair.outcome == nil)
        var permitted = false
        await repair.repair(bundleID: id, allowed: { permitted }, reset: { _ in }, request: { permitted = true })
        precondition(repair.outcome == .allowed && !repair.running)
        print("Screen permission repair checks passed")
    }
}
