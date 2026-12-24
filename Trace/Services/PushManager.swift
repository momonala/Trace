import UIKit
import UserNotifications

/// Registers this phone for the server's heartbeat alerts and handles their Snooze buttons.
@MainActor
final class PushManager: NSObject {
    static let shared = PushManager()
    private static let logger = LoggerUtil(category: "PushManager")
    /// Must match the category the server sends (`apns.py` in incognita).
    private static let heartbeatLostCategory = "HEARTBEAT_LOST"
    /// Must match the `apns-collapse-id` the server sends. iOS uses it as the notification's identifier.
    private static let heartbeatLostIdentifier = "heartbeat"
    private static let snoozeHoursByAction = ["SNOOZE_1H": 1, "SNOOZE_8H": 8]

    private let center = UNUserNotificationCenter.current()

    func register() {
        let snoozeActions = Self.snoozeHoursByAction
            .sorted { $0.value < $1.value }
            .map {
                UNNotificationAction(
                    identifier: $0.key,
                    title: "Snooze \($0.value) h",
                    icon: UNNotificationActionIcon(systemImageName: "zzz")
                )
            }
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Self.heartbeatLostCategory, actions: snoozeActions, intentIdentifiers: []
            )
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
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard let hours = Self.snoozeHoursByAction[response.actionIdentifier] else { return }
        do {
            try await ServerAPIManager.shared.snoozeAlerts(minutes: hours * 60)
        } catch {
            Self.logger.error("Snooze from notification failed: \(error.localizedDescription)")
            await notifySnoozeFailed()
        }
    }
}
