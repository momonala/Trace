import CoreLocation

/// Watches the area around home and prompts to snooze on arriving in the evening.
@Observable
@MainActor
final class HomeMonitor {
    static let shared = HomeMonitor()
    private static let logger = LoggerUtil(category: "HomeMonitor")
    private static let identifier = "home"
    private static let lastPromptKey = "homePromptedAt"
    private static let isAtHomeKey = "isAtHome"
    static let radius: CLLocationDistance = 100
    private static let maximumFixAccuracy: CLLocationAccuracy = 50
    private static let fixTimeout = Duration.seconds(15)
    private static let promptHours = 18..<23
    private static let wakeHour = 7

    private(set) var homeCoordinate: CLLocationCoordinate2D?
    /// Kept apart from the monitor's record, which may already show an arrival before its event is delivered.
    private var isAtHome = UserDefaults.standard.bool(forKey: isAtHomeKey) {
        didSet { UserDefaults.standard.set(isAtHome, forKey: Self.isAtHomeKey) }
    }
    /// iOS persists the monitored area, so the coordinates are never stored by the app.
    private let monitor = Task { await CLMonitor("HomeMonitor") }

    static var nextWakeTime: Date {
        Calendar.current.nextDate(after: Date(), matching: DateComponents(hour: wakeHour), matchingPolicy: .nextTime)!
    }

    private init() {
        Task { await observe() }
    }

    /// Returns false when no accurate fix arrives in time.
    func setHomeToCurrentLocation() async -> Bool {
        guard let location = await accurateLocation() else { return false }
        let condition = CLMonitor.CircularGeographicCondition(center: location.coordinate, radius: Self.radius)
        await monitor.value.add(condition, identifier: Self.identifier, assuming: .satisfied)
        homeCoordinate = condition.center
        isAtHome = true
        Self.logger.info("Home set")
        return true
    }

    private func hasPrompted(on date: Date) -> Bool {
        guard let lastPrompt = UserDefaults.standard.object(forKey: Self.lastPromptKey) as? Date else { return false }
        return Calendar.current.isDate(lastPrompt, inSameDayAs: date)
    }

    func unsetHome() async {
        await monitor.value.remove(Self.identifier)
        homeCoordinate = nil
        isAtHome = false
        Self.logger.info("Home unset")
    }

    private func observe() async {
        let monitor = await monitor.value
        let condition = await monitor.record(for: Self.identifier)?.condition
        homeCoordinate = (condition as? CLMonitor.CircularGeographicCondition)?.center
        do {
            for try await event in await monitor.events where event.identifier == Self.identifier {
                await handle(event)
            }
        } catch {
            Self.logger.error("Home monitoring failed: \(error.localizedDescription)")
        }
    }

    private func handle(_ event: CLMonitor.Event) async {
        guard event.state == .satisfied || event.state == .unsatisfied else { return }
        let wasAtHome = isAtHome
        isAtHome = event.state == .satisfied
        guard isAtHome, !wasAtHome else { return }
        Self.logger.info("Arrived home")
        guard shouldPrompt(at: event.date) else { return }
        UserDefaults.standard.set(event.date, forKey: Self.lastPromptKey)
        await PushManager.shared.promptHomeForTheNight()
    }

    private func shouldPrompt(at date: Date) -> Bool {
        guard Self.promptHours.contains(Calendar.current.component(.hour, from: date)), !hasPrompted(on: date) else {
            return false
        }
        guard let snoozedUntil = SnoozeStore.snoozedUntil else { return true }
        return snoozedUntil < Self.nextWakeTime
    }

    private func accurateLocation() async -> CLLocation? {
        let fix = Task<CLLocation?, Error> {
            for try await update in CLLocationUpdate.liveUpdates() {
                if let location = update.location, location.horizontalAccuracy <= Self.maximumFixAccuracy {
                    return location
                }
            }
            return nil
        }
        let timeout = Task {
            try await Task.sleep(for: Self.fixTimeout)
            fix.cancel()
        }
        defer { timeout.cancel() }
        do {
            return try await fix.value
        } catch {
            Self.logger.error("Locating home failed: \(error.localizedDescription)")
            return nil
        }
    }
}
