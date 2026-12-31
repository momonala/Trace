import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    private static let logger = LoggerUtil(category: "AppDelegate")

    /// Read by UIKit on every rotation. Portrait until the Live tab says otherwise.
    static var supportedOrientations: UIInterfaceOrientationMask = .portrait

    /// A background relaunch (e.g. for a location event) builds no SwiftUI views, so the
    /// tracking pipeline has to be started here rather than from the first view that touches it.
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        _ = LocationManager.shared
        PushManager.shared.register()
        HealthManager.shared.startAutoRefresh()
        _ = HomeMonitor.shared
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        Task { await PushManager.shared.upload(deviceToken: deviceToken) }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        Self.logger.error("Push registration failed: \(error.localizedDescription)")
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        AppDelegate.supportedOrientations
    }
}
