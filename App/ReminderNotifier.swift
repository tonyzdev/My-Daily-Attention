import Foundation
import MDACore
import UserNotifications

/// Turns pending reminders (from pastes like "明天 3 点提醒我打电话") into macOS notifications.
/// Each refresh: schedule what isn't scheduled yet (id = reminder id, so re-adding replaces), withdraw cancelled
/// ones, and mark the ones whose time has passed as notified so they are never scheduled again.
@MainActor
final class ReminderNotifier: NSObject, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    private var scheduled: [String: Date] = [:]
    private var lastSync = Date.distantPast
    private(set) var authorized: Bool?
    /// A reminder that was due while the app wasn't running is still shown if it is at most this old.
    static let missedGrace: TimeInterval = 12 * 3600

    override init() {
        super.init()
        center.delegate = self
    }

    func requestAuthorization() async {
        do {
            authorized = try await center.requestAuthorization(options: [.alert, .sound])
        } catch {
            authorized = false
            SelfTest.log("notify auth error \(error)")
        }
        SelfTest.log("notify authorized=\(authorized ?? false)")
    }

    /// Without notification permission nothing is scheduled or marked: due reminders stay pending and the widget
    /// shows them itself (DueReminderRow) until the user says 知道了.
    func sync(_ store: InboxStore, now: Date) async {
        guard authorized == true else { return }
        let since = lastSync
        lastSync = now
        if let gone = try? store.cancelledReminderIDs(since: since.addingTimeInterval(-60)), !gone.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: gone)
            for id in gone { scheduled[id] = nil }
        }
        guard let pending = try? store.pendingReminders() else { return }
        var fired: [String] = []
        for r in pending {
            let wait = r.due.timeIntervalSince(now)
            if wait <= 0 {
                // Its time has come: the scheduled notification has fired (or fire now if it was missed while closed).
                if scheduled[r.id] == nil, -wait < Self.missedGrace { await add(r, after: 1, missed: -wait > 120) }
                fired.append(r.id)
                scheduled[r.id] = nil
            } else if scheduled[r.id] != r.due {
                await add(r, after: wait, missed: false)
                scheduled[r.id] = r.due
            }
        }
        try? store.markNotified(fired, at: now)
    }

    private func add(_ r: InboxStore.Pending, after: TimeInterval, missed: Bool) async {
        let c = UNMutableNotificationContent()
        c.title = missed ? "错过的提醒" : "提醒"
        c.body = r.text
        c.sound = .default
        let req = UNNotificationRequest(identifier: r.id, content: c,
                                        trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(1, after), repeats: false))
        do { try await center.add(req) } catch { SelfTest.log("notify add error \(error)") }
        SelfTest.log("notify scheduled id=\(r.id) in=\(Int(after))s")
    }

    // Show banners even while the app is frontmost.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions { [.banner, .sound] }
}
