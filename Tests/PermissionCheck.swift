// swiftc -swift-version 6 App/PermissionStatus.swift Tests/PermissionCheck.swift -o build/permission-check && build/permission-check
import ApplicationServices

@main
struct PermissionCheck {
    static func main() {
        let fresh = PermissionStatus.automation(OSStatus(errAEEventWouldRequireUserConsent))
        for status in [fresh, .unchecked] {
            precondition(status.action(attempted: false) == .request)
            precondition(status.action(attempted: true) == .settings)
        }
        for attempted in [true, false] {
            precondition(PermissionStatus.automation(noErr).action(attempted: attempted) == nil)
            precondition(PermissionStatus.automation(OSStatus(errAEEventNotPermitted)).action(attempted: attempted) == .settings)
            precondition(PermissionStatus.automation(OSStatus(procNotFound)).action(attempted: attempted) == .refresh)
            precondition(PermissionStatus.automation(-1).action(attempted: attempted) == .refresh)
        }
        print("Permission action checks passed")
    }
}
