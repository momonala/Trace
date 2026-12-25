import CoreLocation
import CoreMotion
import SwiftUI
import CoreData

enum MotionType: String {
    case walking, running, cycling, automotive, stationary, unknown

    init(_ activity: CMMotionActivity) {
        self = activity.cycling ? .cycling
            : activity.automotive ? .automotive
            : activity.walking ? .walking
            : activity.running ? .running
            : activity.stationary ? .stationary
            : .unknown
    }

    var isMoving: Bool { self != .stationary }

    /// Stricter than `isMoving`: CoreMotion often reports `unknown` when the phone is just picked up.
    var isTravelling: Bool { isMoving && self != .unknown }
}

private enum TrackingState {
    case idle
    case arming
    case tracking
    case disarming

    var usesContinuousGPS: Bool {
        switch self {
        case .idle, .arming: false
        case .tracking, .disarming: true
        }
    }
}

@Observable
@MainActor
class LocationManager: NSObject {
    static let shared = LocationManager()
    private static let logger = LoggerUtil(category: "LocationManager")
    private static let todayPathReloadInterval: TimeInterval = 30

    private let locationManager = CLLocationManager()
    private let motionManager = CMMotionActivityManager()
    private let fileManager = ServerAPIManager.shared
    private let audioManager = AudioManager.shared

    // Non-persisted properties
    var currentLocation: CLLocation?
    var currentMotionType = MotionType.stationary
    var isTracking: Bool { trackingState.usesContinuousGPS }
    var error: Error?
    var todayPath: [[CLLocationCoordinate2D]] = []
    private var lastTodayPathLoad: Date?

    // Persisted settings — didSet writes to UserDefaults
    var minimumAccuracy: Double {
        didSet { UserDefaults.standard.set(minimumAccuracy, forKey: "minimumAccuracy") }
    }
    var lookbackDays: Double {
        didSet { UserDefaults.standard.set(lookbackDays, forKey: "lookbackDays") }
    }
    var requiredMotionSeconds: Double {
        didSet { UserDefaults.standard.set(requiredMotionSeconds, forKey: "requiredMotionSeconds") }
    }

    private var trackingState = TrackingState.idle {
        didSet {
            guard oldValue.usesContinuousGPS != trackingState.usesContinuousGPS else { return }
            applyGPSMode()
            if !isTracking { scheduleStationaryPromptAfterTrip() }
            Task { await LiveActivityManager.shared.update() }
        }
    }
    private var pendingTransition: Task<Void, Never>?
    private var hasTravelledSincePrompt = false

    private override init() {
        let savedAccuracy = UserDefaults.standard.double(forKey: "minimumAccuracy")
        minimumAccuracy = savedAccuracy != 0 ? savedAccuracy : 150.0

        let savedLookback = UserDefaults.standard.double(forKey: "lookbackDays")
        lookbackDays = savedLookback != 0 ? savedLookback : 1.0

        let savedMotionSeconds = UserDefaults.standard.double(forKey: "requiredMotionSeconds")
        requiredMotionSeconds = savedMotionSeconds != 0 ? savedMotionSeconds : 3.0


        super.init()

        // Setup location manager
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBest
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.activityType = .fitness
        locationManager.showsBackgroundLocationIndicator = true

        // Setup motion manager and start background audio
        if CMMotionActivityManager.isActivityAvailable() {
            setupMotionManager()
            audioManager.startPlayingInBackground()
        }

        applyGPSMode()
        Self.logger.info("Started with significant location changes...")
    }

    /// Rebuilds the ghost trail from today's points in Core Data, uploaded or not. No server call.
    func loadTodayPath() async {
        lastTodayPathLoad = Date()
        let context = PersistenceController.shared.newBackgroundContext()
        let startOfToday = Calendar.current.startOfDay(for: Date())
        do {
            let (segments, fixCount) = try await context.perform {
                let request: NSFetchRequest<LocationPoint> = LocationPoint.fetchRequest()
                request.predicate = NSPredicate(format: "timestamp >= %@", startOfToday as NSDate)
                request.sortDescriptors = [NSSortDescriptor(keyPath: \LocationPoint.timestamp, ascending: true)]
                let fixes = try context.fetch(request).compactMap { point in
                    point.timestamp.map {
                        TodayTrail.Fix(latitude: point.latitude, longitude: point.longitude, timestamp: $0)
                    }
                }
                return (TodayTrail.segments(from: fixes), fixes.count)
            }
            todayPath = segments
            Self.logger.info("Today path built from \(fixCount) local points into \(segments.count) segments")
        } catch {
            Self.logger.error("Failed to load today path: \(error.localizedDescription)")
        }
    }

    private func reloadTodayPathIfDue() {
        guard UIApplication.shared.applicationState == .active else { return }
        let sinceLastLoad = Date().timeIntervalSince(lastTodayPathLoad ?? .distantPast)
        guard sinceLastLoad >= Self.todayPathReloadInterval else { return }
        Task { await loadTodayPath() }
    }

    deinit {
        audioManager.stopPlayingInBackground()
    }

    private func lookbackHours() -> Int {
        if lookbackDays == 0 {
            let midnight = Calendar.current.startOfDay(for: Date())
            return Int(ceil(Date().timeIntervalSince(midnight) / 3600))
        }
        return Int(lookbackDays * 24)
    }

    func fetchMapPaths() async throws -> [[MapCoordinate]] {
        guard var components = URLComponents(string: "\(fileManager.serverBaseURL)/coordinates") else {
            throw URLError(.badURL)
        }
        components.queryItems = [URLQueryItem(name: "lookback_hours", value: String(lookbackHours()))]
        guard let url = components.url else { throw URLError(.badURL) }

        do {
            let (data, response) = try await URLSession.shared.data(for: APITokenStore.authorizedRequest(url))
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                throw NSError(domain: "com.trace", code: code, userInfo: [NSLocalizedDescriptionKey: "Server error: HTTP \(code)"])
            }
            let payload = try JSONDecoder().decode(CoordinatesResponse.self, from: data)
            guard payload.status == "success" else {
                throw NSError(domain: "com.trace", code: 6, userInfo: [NSLocalizedDescriptionKey: "Server returned error status"])
            }
            Self.logger.info(
                "Loaded \(payload.count) points across \(payload.paths.count) paths from API (lookback: \(payload.lookbackHours.map { "\($0)h" } ?? "?"))"
            )
            return payload.paths
        } catch {
            Self.logger.error("Map refresh failed: \(error.localizedDescription)")
            throw error
        }
    }

    private func setupMotionManager() {
        motionManager.startActivityUpdates(to: .main) { [weak self] activity in
            guard let self, let activity else { return }
            let motionType = MotionType(activity)
            guard motionType != self.currentMotionType else { return }
            self.currentMotionType = motionType
            self.handleMotionTypeChange(motionType)
            self.recordTravel()
        }
    }

    private func handleMotionTypeChange(_ motionType: MotionType) {
        pendingTransition?.cancel()
        pendingTransition = nil

        switch (trackingState, motionType.isMoving) {
        case (.idle, true), (.arming, true):
            arm(for: motionType)
        case (.tracking, true):
            break
        case (.disarming, true):
            trackingState = .tracking
            Self.logger.info("Motion resumed (\(motionType.rawValue)), staying on continuous updates")
        case (.idle, false):
            break
        case (.arming, false):
            trackingState = .idle
            Self.logger.info("Stationary before motion was sustained, staying on significant changes")
        case (.tracking, false), (.disarming, false):
            disarm()
        }
    }

    private func arm(for motionType: MotionType) {
        guard requiredMotionSeconds > 0 else {
            trackingState = .tracking
            Self.logger.info("Motion detected (\(motionType.rawValue)), starting updates immediately")
            return
        }
        trackingState = .arming
        Self.logger.info("Motion detected (\(motionType.rawValue)), waiting \(Int(requiredMotionSeconds))s before tracking")
        schedulePendingTransition()
    }

    private func disarm() {
        guard requiredMotionSeconds > 0 else {
            trackingState = .idle
            Self.logger.info("Motion stopped, switching to significant changes")
            return
        }
        trackingState = .disarming
        Self.logger.info("Stationary detected, waiting \(Int(requiredMotionSeconds))s before stopping")
        schedulePendingTransition()
    }

    private func schedulePendingTransition() {
        let delay = requiredMotionSeconds
        pendingTransition = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.completePendingTransition()
            self?.recordTravel()
        }
    }

    private func completePendingTransition() {
        pendingTransition = nil
        switch trackingState {
        case .arming:
            trackingState = .tracking
            Self.logger.info("Motion (\(currentMotionType.rawValue)) sustained, starting updates")
        case .disarming:
            trackingState = .idle
            Self.logger.info("Stationary sustained, switching to significant changes")
        case .idle, .tracking:
            break
        }
    }

    func requestPermissions() {
        locationManager.requestAlwaysAuthorization()
    }

    private func recordTravel() {
        guard isTracking, currentMotionType.isTravelling else { return }
        hasTravelledSincePrompt = true
        PushManager.shared.cancelStationaryPrompt()
    }

    private func scheduleStationaryPromptAfterTrip() {
        guard hasTravelledSincePrompt else { return }
        hasTravelledSincePrompt = false
        Task { await PushManager.shared.scheduleStationaryPrompt() }
    }

    private func applyGPSMode() {
        if trackingState.usesContinuousGPS {
            locationManager.stopMonitoringSignificantLocationChanges()
            locationManager.startUpdatingLocation()
        } else {
            locationManager.stopUpdatingLocation()
            locationManager.startMonitoringSignificantLocationChanges()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .authorizedAlways {
            locationManager.allowsBackgroundLocationUpdates = true
            Self.logger.info("Location access granted with background updates enabled")
        }
    }
}

extension LocationManager: @preconcurrency CLLocationManagerDelegate {
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }

        currentLocation = location
        Task { await LiveActivityManager.shared.update() }

        guard currentMotionType.isMoving else { return }
        guard location.horizontalAccuracy <= minimumAccuracy else { return }

        let motionType = currentMotionType
        Task {
            let file = await fileManager.getFileForDate(location.timestamp)
            let fileObjectID = file.objectID

            let bgContext = PersistenceController.shared.newBackgroundContext()
            do {
                try await bgContext.perform {
                    guard let fileInBg = try bgContext.existingObject(with: fileObjectID) as? HourlyFile else {
                        throw NSError(domain: "com.trace", code: 0, userInfo: [NSLocalizedDescriptionKey: "File not found in background context"])
                    }
                    let locationPoint = LocationPoint(context: bgContext)
                    locationPoint.timestamp = location.timestamp
                    locationPoint.latitude = location.coordinate.latitude
                    locationPoint.longitude = location.coordinate.longitude
                    locationPoint.altitude = location.altitude
                    locationPoint.speed = location.speed
                    locationPoint.horizontalAccuracy = location.horizontalAccuracy
                    locationPoint.verticalAccuracy = location.verticalAccuracy
                    locationPoint.motionType = motionType.rawValue
                    locationPoint.hourlyFile = fileInBg
                    try bgContext.save()
                }
                await fileManager.pointAdded()
                reloadTodayPathIfDue()
            } catch {
                Self.logger.error("Error saving location: \(String(describing: error))")
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        self.error = error
        Self.logger.error("Location manager error: \(error.localizedDescription)")
    }
}
