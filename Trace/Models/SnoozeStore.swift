import Foundation

/// The snooze end time, shared with the widget extension through the App Group.
enum SnoozeStore {
    static let launcherWidgetKind = "TraceLauncher"
    private static let key = "snoozedUntil"
    private static var defaults: UserDefaults { UserDefaults(suiteName: "group.org.mnalavadi.Trace")! }

    static var snoozedUntil: Date? {
        get { defaults.object(forKey: key) as? Date }
        set { defaults.set(newValue, forKey: key) }
    }
}
