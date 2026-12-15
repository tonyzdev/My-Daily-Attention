import Foundation
import Observation
import MDACore
import UserNotifications

/// Turns pending reminders (from pastes like "明天 3 点提醒我打电话") into macOS notifications.
/// Reminders may also wait for a state (睡醒后, 回到电脑前, 这段计划结束后); see ReminderPolicy.
@MainActor @Observable
final class ReminderNotifier: NSObject, UNUserNotificationCenterDelegate {
    @ObservationIgnored private lazy var center: UNUserNotificationCenter = {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // Earlier builds scheduled reminders ahead by clock time; those would fire regardless of the user's state.
        // This build only sends what ReminderPolicy lets out now, so anything still pending is a leftover.
        center.removeAllPendingNotificationRequests()
        return center
    }()

    private(set) var authorized: Bool?
    private var attemptedAutomaticRequest = false

    private(set) var requesting = false

    func refreshAuthorization() async {
        let settings = await center.notificationSettings()
        guard !requesting else { return }
        switch settings.authorizationStatus {
        case .notDetermined: authorized = nil
        case .denied: authorized = false
        default: authorized = true
        }
    }

    func requestAuthorization() async {
        guard !requesting else { return }
        requesting = true
        defer { requesting = false }
        do {
            authorized = try await center.requestAuthorization(options: [.alert, .sound])
        } catch {
            authorized = false
            SelfTest.log("notify auth error \(error)")
        }
        SelfTest.log("notify authorized=\(authorized ?? false)")
    }

    /// Without notification permission nothing is sent or marked: due reminders stay pending and the widget shows
    /// them itself (DueRemindersCard) until the user says 知道了.
    /// Each refresh asks ReminderPolicy what may go out now (conditions met; not in a focus block; at the computer)
    /// and sends it at once. Nothing is scheduled ahead: whether a reminder may go out depends on the user's state.
    private var lastCleanup = Date.distantPast
    func sync(_ store: InboxStore, now: Date) async -> [String] {
        let due = await Task.detached(priority: .utility) {
            (try? store.dueReminders(now: now)) ?? []
        }.value
        let since=lastCleanup
        if let cancelled=await Task.detached(priority:.utility,operation:{try? store.cancelledReminderIDs(since:since)}).value {
            let ids=cancelled.filter{$0.hasPrefix("follow-")}
            if !ids.isEmpty {
                center.removePendingNotificationRequests(withIdentifiers:ids)
                center.removeDeliveredNotifications(withIdentifiers:ids)
            }
            lastCleanup=now
        }
        guard !due.isEmpty else { return [] }
        // The widget can open System Settings without the dashboard ever becoming key.
        await refreshAuthorization()
        #if !DEBUG
        if authorized == nil, !requesting, !attemptedAutomaticRequest,
           Bundle.main.bundleIdentifier == "com.example.MyDailyAttention" {
            attemptedAutomaticRequest = true
            await requestAuthorization()
        }
        #endif
        guard authorized == true else { return due.map(\.id) }
        var fallback=[String]()
        for r in due {
            guard (try? store.reserveDelivery(r.id,at:now)) == true else {continue}
            if !(await add(r)) {
                try? store.releaseDelivery(r.id,at:now)
                fallback.append(r.id)
            }
        }
        return fallback
    }

    private func add(_ r: InboxStore.Due) async -> Bool {
        let missed = r.missed
        let c = UNMutableNotificationContent()
        c.title = missed ? "错过的提醒" : "提醒"
        c.body = r.text
        c.sound = .default
        let req = UNNotificationRequest(identifier:r.id,content:c,trigger:nil)
        do { try await center.add(req); return true }
        catch { SelfTest.log("notify add error \(error)");return false }
    }

    // Show banners even while the app is frontmost.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions { [.banner, .sound] }
}
