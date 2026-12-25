import UserNotifications

/// Handles the server's silent downtime updates, even while Trace isn't running. An update to a
/// notification that was dismissed is shown again instead of going quietly to Notification Center.
final class NotificationService: UNNotificationServiceExtension {
    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
            let isStillShown = delivered.contains { $0.request.identifier == request.identifier }
            guard !isStillShown, let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
                contentHandler(request.content)
                return
            }
            content.interruptionLevel = .active
            contentHandler(content)
        }
    }
}
