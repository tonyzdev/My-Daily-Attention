import AppKit
import ApplicationServices

enum PermissionPane: String {
    case accessibility = "com.apple.preference.security?Privacy_Accessibility"
    case automation = "com.apple.preference.security?Privacy_Automation"
    case screen = "com.apple.preference.security?Privacy_ScreenCapture"
    case notifications = "com.apple.Notifications-Settings.extension"

    @MainActor @discardableResult
    func open() -> Bool {
        guard let url = URL(string: "x-apple.systempreferences:" + rawValue) else { return false }
        return NSWorkspace.shared.open(url)
    }
}

enum PermissionStatus: Equatable {
    case allowed, denied, notDetermined, unavailable, unchecked, error(OSStatus)

    static func automation(_ status: OSStatus) -> Self {
        switch status {
        case noErr: .allowed
        case OSStatus(errAEEventNotPermitted): .denied
        case OSStatus(errAEEventWouldRequireUserConsent): .notDetermined
        case OSStatus(procNotFound): .unavailable
        default: .error(status)
        }
    }

    var label: String {
        switch self {
        case .allowed: "已允许"
        case .denied: "已拒绝"
        case .notDetermined: "未询问"
        case .unavailable: "请先启动 ego lite"
        case .unchecked: "未允许"
        case .error(let code): "状态 \(code)"
        }
    }

    enum Action { case request, settings, refresh }

    func action(attempted: Bool) -> Action? {
        switch self {
        case .allowed: nil
        case .denied: .settings
        case .unavailable, .error: .refresh
        // Screen capture and accessibility preflight cannot distinguish denial from first use.
        case .unchecked, .notDetermined: attempted ? .settings : .request
        }
    }
}
