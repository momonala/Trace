import UIKit
import UserNotifications

/// Registers this phone for the server's heartbeat alerts, schedules the stationary prompt, and
/// handles snoozing from either notification.
@Observable
@MainActor
final class PushManager: NSObject {
    static let shared = PushManager()
    private static let logger = LoggerUtil(category: "PushManager")
    /// Must match the category the server sends (`apns.py` in incognita).
    private static let snoozableCategory = "HEARTBEAT_LOST"
    /// Must match the `apns-collapse-id` the server sends. iOS uses it as the notification's identifier.
    private static let heartbeatLostIdentifier = "heartbeat"
    private static let stationaryIdentifier = "stationary"
    private static let stationaryPromptDelay: TimeInterval = 5 * 60
    static let snoozeHours = [1, 8]

    /// Set when Trace is opened by tapping a heartbeat or stationary notification.
    var isAskingToSnooze = false

    private let center = UNUserNotificationCenter.current()

    func register() {
        let snoozeActions = Self.snoozeHours.map {
            UNNotificationAction(
                identifier: String($0),
                title: "Snooze \($0) h",
                icon: UNNotificationActionIcon(systemImageName: "zzz")
            )
        }
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.snoozableCategory, actions: snoozeActions, intentIdentifiers: [])
        ])
        center.delegate = self
        UIApplication.shared.registerForRemoteNotifications()
    }

    func requestPermission() async {
        do {
            let isGranted = try await center.requestAuthorization(options: [.alert, .sound])
            Self.logger.info("Notification permission granted: \(isGranted)")
        } catch {
            Self.logger.error("Notification permission request failed: \(error.localizedDescription)")
        }
    }

    func upload(deviceToken: Data) async {
        do {
            try await ServerAPIManager.shared.sendPushToken(deviceToken.map { String(format: "%02x", $0) }.joined())
        } catch {
            Self.logger.error("Push token upload failed: \(error.localizedDescription)")
        }
    }

    func clearHeartbeatLostAlert() {
        center.removeDeliveredNotifications(withIdentifiers: [Self.heartbeatLostIdentifier])
    }

    /// Asks whether to snooze once the phone has stayed still for a while, unless alerts are snoozed until then.
    func scheduleStationaryPrompt() async {
        let promptDate = Date().addingTimeInterval(Self.stationaryPromptDelay)
        if let snoozedUntil = SnoozeStore.snoozedUntil, snoozedUntil > promptDate { return }

        let content = UNMutableNotificationContent()
        content.title = "Stationary for 5 min"
        content.body = "Snooze alerts?"
        content.sound = .default
        content.categoryIdentifier = Self.snoozableCategory
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: Self.stationaryPromptDelay, repeats: false)
        do {
            try await center.add(
                UNNotificationRequest(identifier: Self.stationaryIdentifier, content: content, trigger: trigger)
            )
        } catch {
            Self.logger.error("Scheduling the stationary prompt failed: \(error.localizedDescription)")
        }
    }

    func cancelStationaryPrompt() {
        center.removePendingNotificationRequests(withIdentifiers: [Self.stationaryIdentifier])
        center.removeDeliveredNotifications(withIdentifiers: [Self.stationaryIdentifier])
    }

    func clearDeliveredAlerts() {
        center.removeAllDeliveredNotifications()
    }

    private func notifySnoozeFailed() async {
        let content = UNMutableNotificationContent()
        content.title = "Snooze failed"
        try? await center.add(UNNotificationRequest(identifier: "snooze-failed", content: content, trigger: nil))
    }
}

extension PushManager: @preconcurrency UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        notification.request.identifier == Self.stationaryIdentifier ? [.banner, .list, .sound] : []
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let category = response.notification.request.content.categoryIdentifier
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           category == Self.snoozableCategory {
            isAskingToSnooze = true
            return
        }
        guard let hours = Int(response.actionIdentifier) else { return }
        do {
            try await ServerAPIManager.shared.snoozeAlerts(minutes: hours * 60)
        } catch {
            Self.logger.error("Snooze from notification failed: \(error.localizedDescription)")
            await notifySnoozeFailed()
        }
    }
}
