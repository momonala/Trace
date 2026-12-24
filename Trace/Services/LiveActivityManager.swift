import ActivityKit
import UIKit
import WidgetKit

/// Shows Trace's status on the Lock Screen. Each update expires shortly after the last successful
/// heartbeat, or, while snoozed and not tracking, when the snooze ends. iOS then marks it stale and
/// the widget changes the row, even if Trace is dead.
@MainActor
final class LiveActivityManager {
    static let shared = LiveActivityManager()
    private static let logger = LoggerUtil(category: "LiveActivityManager")
    /// Matches the server's first alert (`ALERT_SCHEDULE_SEC` in incognita).
    private static let heartbeatLostAfter: TimeInterval = 60

    /// Nil until Trace is on screen, because iOS refuses to start an activity from the background.
    /// Until then, updates go to the one left by an earlier launch.
    private var current: Activity<TraceActivityAttributes>?
    private var lastHeartbeat: Date?

    /// Persisted because a snooze usually comes just before Trace is quit.
    var snoozedUntil: Date? {
        get { SnoozeStore.snoozedUntil }
        set {
            SnoozeStore.snoozedUntil = newValue
            WidgetCenter.shared.reloadTimelines(ofKind: SnoozeStore.launcherWidgetKind)
        }
    }

    private init() {}

    func heartbeatSucceeded() async {
        lastHeartbeat = Date()
        await update()
    }

    /// Shows the latest tracking data. Does nothing once the heartbeat is lost, so new GPS fixes
    /// can't hide that.
    func update() async {
        guard let lastHeartbeat else { return }
        let heartbeatLostAt = lastHeartbeat.addingTimeInterval(Self.heartbeatLostAfter)
        let activeSnooze = snoozedUntil.flatMap { $0 > heartbeatLostAt ? $0 : nil }
        let state = makeState(lastHeartbeat: lastHeartbeat, snoozedUntil: activeSnooze)
        let expiry = state.isTracking ? heartbeatLostAt : activeSnooze ?? heartbeatLostAt
        guard expiry > Date() else { return }

        let content = ActivityContent(state: state, staleDate: expiry)
        if needsNewActivity {
            await start(with: content)
        } else {
            await (current ?? Activity.activities.first)?.update(content)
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

    private func makeState(lastHeartbeat: Date, snoozedUntil: Date?) -> TraceActivityAttributes.ContentState {
        let location = LocationManager.shared
        let health = HealthManager.shared
        return TraceActivityAttributes.ContentState(
            lastHeartbeat: lastHeartbeat,
            lastFix: location.currentLocation?.timestamp ?? lastHeartbeat,
            isTracking: location.isTracking,
            snoozedUntil: snoozedUntil,
            health: health.isAvailable
                ? .init(steps: health.steps, kcal: health.kcal, km: health.km, flights: health.flights)
                : nil
        )
    }
}
