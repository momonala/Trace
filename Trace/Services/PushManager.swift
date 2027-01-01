import UIKit
import UserNotifications

/// Registers this phone for the server's heartbeat alerts, posts the stationary alert and home prompt, and
/// handles snoozing from the notifications.
@Observable
@MainActor
final class PushManager: NSObject {
    static let shared = PushManager()
    private static let logger = LoggerUtil(category: "PushManager")
    /// Must match the category the server sends (`apns.py` in incognita).
    private static let heartbeatLostCategory = "HEARTBEAT_LOST"
    private static let stationaryCategory = "STATIONARY"
    /// Shared by the heartbeat and stationary alerts, so each replaces the other. Must match the
    /// `apns-collapse-id` the server sends, which iOS uses as the notification's identifier.
    private static let statusIdentifier = "heartbeat"
    private static let homeIdentifier = "home"
    private static let stationaryAlertDelay: TimeInterval = 5 * 60
    private static let snoozeHours = [1, 8]

    /// Where the snooze wheel starts. Set when Trace is opened by tapping a notification.
    var requestedWakeTime: Date?
    /// The `stationarySince` of the stop whose alert was swiped away.
    private var dismissedStop: Date?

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
            UNNotificationCategory(
                identifier: Self.heartbeatLostCategory, actions: snoozeActions, intentIdentifiers: []
            ),
            UNNotificationCategory(
                identifier: Self.stationaryCategory, actions: snoozeActions, intentIdentifiers: [],
                options: .customDismissAction
            ),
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

    /// Shows, updates or removes the stationary alert. Leaves a heartbeat alert alone until a heartbeat gets through.
    func updateStatusAlert(isHeartbeatDelivered: Bool) async {
        let shown = await center.deliveredNotifications()
            .first { $0.request.identifier == Self.statusIdentifier }?.request.content
        if !isHeartbeatDelivered, shown?.categoryIdentifier == Self.heartbeatLostCategory { return }
        guard let stop = stopToShow else {
            center.removeDeliveredNotifications(withIdentifiers: [Self.statusIdentifier])
            return
        }

        let content = UNMutableNotificationContent()
        content.title = "Stationary for \(Self.durationLabel(since: stop))"
        content.body = "Since \(stop.formatted(.dateTime.day().month(.abbreviated).hour().minute()))"
        content.categoryIdentifier = Self.stationaryCategory
        content.interruptionLevel = .passive
        guard content.title != shown?.title else { return }
        do {
            try await center.add(
                UNNotificationRequest(identifier: Self.statusIdentifier, content: content, trigger: nil)
            )
        } catch {
            Self.logger.error("Posting the stationary alert failed: \(error.localizedDescription)")
        }
    }

    private var stopToShow: Date? {
        guard UIApplication.shared.applicationState == .background,
              let stop = LocationManager.shared.stationarySince,
              stop != dismissedStop,
              Date().timeIntervalSince(stop) >= Self.stationaryAlertDelay
        else { return nil }
        if let snoozedUntil = SnoozeStore.snoozedUntil, snoozedUntil > Date() { return nil }
        return stop
    }

    /// Two largest units, like the server's heartbeat alert: 59m, 23h 5m, 2d 3h.
    private static func durationLabel(since date: Date) -> String {
        let minutes = Int(Date().timeIntervalSince(date)) / 60
        switch minutes {
        case ..<60: return "\(minutes)m"
        case ..<(24 * 60): return "\(minutes / 60)h \(minutes % 60)m"
        default: return "\(minutes / (24 * 60))d \(minutes / 60 % 24)h"
        }
    }

    func promptHomeForTheNight() async {
        let content = UNMutableNotificationContent()
        content.title = "Home for the day?"
        content.body = "Snooze alerts?"
        content.sound = .default
        do {
            try await center.add(UNNotificationRequest(identifier: Self.homeIdentifier, content: content, trigger: nil))
        } catch {
            Self.logger.error("Posting the home prompt failed: \(error.localizedDescription)")
        }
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
        notification.request.identifier == Self.homeIdentifier ? [.banner, .list, .sound] : []
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            switch response.notification.request.identifier {
            case Self.homeIdentifier: requestedWakeTime = HomeMonitor.nextWakeTime
            case Self.statusIdentifier: requestedWakeTime = Date().addingTimeInterval(3600)
            default: break
            }
            return
        }
        if response.actionIdentifier == UNNotificationDismissActionIdentifier {
            dismissedStop = LocationManager.shared.stationarySince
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
