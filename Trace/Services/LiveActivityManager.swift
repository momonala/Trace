import ActivityKit
import UIKit
import WidgetKit

/// Shows Trace's status on the Lock Screen. Each update expires a few minutes after it's made, or,
/// while snoozed and not tracking, when the snooze ends. iOS then marks it stale and the widget
/// changes the row, even if Trace is dead.
@MainActor
final class LiveActivityManager {
    static let shared = LiveActivityManager()
    private static let logger = LoggerUtil(category: "LiveActivityManager")
    private static let assumedQuitAfter: TimeInterval = 4 * 60

    /// Nil until Trace is on screen, because iOS refuses to start an activity from the background.
    /// Until then, updates go to the one left by an earlier launch.
    private var current: Activity<TraceActivityAttributes>?

    /// Persisted because a snooze usually comes just before Trace is quit.
    var snoozedUntil: Date? {
        get { SnoozeStore.snoozedUntil }
        set {
            SnoozeStore.snoozedUntil = newValue
            WidgetCenter.shared.reloadTimelines(ofKind: SnoozeStore.launcherWidgetKind)
        }
    }

    private init() {}

    func update() async {
        // Whole minutes, so an otherwise unchanged row is only sent once a minute.
        let updatedAt = Date(timeIntervalSinceReferenceDate: (Date().timeIntervalSinceReferenceDate / 60).rounded(.down) * 60)
        let assumedQuitAt = updatedAt.addingTimeInterval(Self.assumedQuitAfter)
        let isTracking = LocationManager.shared.isTracking
        let activeSnooze = snoozedUntil.flatMap { $0 > (isTracking ? assumedQuitAt : Date()) ? $0 : nil }
        let state = makeState(updatedAt: updatedAt, snoozedUntil: activeSnooze)
        let expiry = isTracking ? assumedQuitAt : activeSnooze ?? assumedQuitAt

        let content = ActivityContent(state: state, staleDate: expiry)
        if needsNewActivity {
            await start(with: content)
        } else if let activity = current ?? Activity.activities.first,
                  activity.content.state != state || activity.content.staleDate != expiry {
            await activity.update(content)
        }
    }

    /// The next update starts a new activity, which resets iOS's 8-hour limit.
    func restart() {
        current = nil
    }

    private var needsNewActivity: Bool {
        current == nil
            && UIApplication.shared.applicationState == .active
            && ActivityAuthorizationInfo().areActivitiesEnabled
    }

    private func start(with content: ActivityContent<TraceActivityAttributes.ContentState>) async {
        let previous = Activity<TraceActivityAttributes>.activities
        do {
            current = try Activity.request(attributes: TraceActivityAttributes(), content: content)
            Self.logger.info("Started Live Activity")
        } catch {
            Self.logger.error("Failed to start Live Activity: \(error.localizedDescription)")
            return
        }
        for activity in previous {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    private func makeState(updatedAt: Date, snoozedUntil: Date?) -> TraceActivityAttributes.ContentState {
        let location = LocationManager.shared
        let health = HealthManager.shared
        return TraceActivityAttributes.ContentState(
            updatedAt: updatedAt,
            lastFix: location.currentLocation?.timestamp ?? updatedAt,
            isTracking: location.isTracking,
            snoozedUntil: snoozedUntil,
            health: health.isAvailable
                ? .init(steps: health.steps, kcal: health.kcal, km: health.km, flights: health.flights)
                : nil
        )
    }
}
