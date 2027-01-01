import Foundation
import MapKit
import CoreData

enum HealthUploadError: Error, LocalizedError {
    case clientError(Int)
    case serverError(Int)

    var errorDescription: String? {
        switch self {
        case .clientError(let code): return "Health upload client error: HTTP \(code)"
        case .serverError(let code): return "Health upload server error: HTTP \(code)"
        }
    }
}

enum APITokenCheck {
    case accepted
    case rejected
    case unreachable
}

struct HealthSummary: Decodable {
    let date: String
    let steps: Int?
    let kcals: Double?
    let km: Double?
    let flightsClimbed: Int?
    let weight: Double?

    enum CodingKeys: String, CodingKey {
        case date, steps, kcals, km, weight
        case flightsClimbed = "flights_climbed"
    }
}

struct MotionStats: Decodable {
    struct MotionTypeBreakdown: Decodable {
        let distanceKm: Double
        let timeSeconds: Double

        enum CodingKeys: String, CodingKey {
            case distanceKm = "distance_km"
            case timeSeconds = "time_seconds"
        }
    }

    let date: String
    let totalKm: Double
    let maxSpeedMS: Double
    let avgSpeedMS: Double
    let timeSpentSeconds: Double
    let altitudeAscendedM: Double
    let altitudeDescendedM: Double
    let motionType: [String: MotionTypeBreakdown]

    enum CodingKeys: String, CodingKey {
        case date
        case totalKm = "total_km"
        case maxSpeedMS = "max_speed_m_s"
        case avgSpeedMS = "avg_speed_m_s"
        case timeSpentSeconds = "time_spent_seconds"
        case altitudeAscendedM = "altitude_ascended_m"
        case altitudeDescendedM = "altitude_descended_m"
        case motionType = "motion_type"
    }
}

struct MotionStatsRange: Decodable {
    let days: Int
    let stats: [MotionStats]
}

struct HealthSummaryRange: Decodable {
    let days: Int
    let health: [HealthSummary]
}

struct LocationFeature: Encodable {
    struct Geometry: Encodable {
        let type = "Point"
        let coordinates: [Double]
    }

    struct Properties: Encodable {
        let speed: Double
        let motion: [String]
        let timestamp: Date
        let speed_accuracy: Double
        let horizontal_accuracy: Double
        let vertical_accuracy: Double
        let wifi: String
        let course: Double
        let altitude: Double
        let course_accuracy: Double
    }

    let type = "Feature"
    let geometry: Geometry
    let properties: Properties
}

struct LocationsPayload: Encodable {
    let locations: [LocationFeature]
}

@Observable
@MainActor
class ServerAPIManager {
    static let shared = ServerAPIManager()
    private static let logger = LoggerUtil(category: "ServerAPIManager")

    // API Configuration
    private static let baseURL = "https://trace.mnalavadi.org/"

    var serverBaseURL: String { Self.baseURL }
    private var apiEndpoint: String { "\(Self.baseURL)/dump" }
    private var heartbeatEndpoint: String { "\(Self.baseURL)/heartbeat" }
    private var healthDataEndpoint: String { "\(Self.baseURL)health-data" }
    private var healthBatchEndpoint: String { "\(Self.baseURL)ios-dump" }
    private var motionStatsEndpoint: String { "\(Self.baseURL)motion-stats" }
    private var motionStatsRangeEndpoint: String { "\(Self.baseURL)motion-stats-range" }
    private var healthDataRangeEndpoint: String { "\(Self.baseURL)health-data-range" }
    private var snoozeEndpoint: String { "\(Self.baseURL)snooze" }
    private var pushTokenEndpoint: String { "\(Self.baseURL)push-token" }
    private var coordinatesEndpoint: String { "\(Self.baseURL)coordinates" }
    private let heartbeatIntervalSeconds: TimeInterval = 3.0
    private static let maxConcurrentUploads = 4
    private static let pendingStatus = "pending"
    private static let uploadedStatus = "uploaded"

    private let jsonEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    var healthSummary: HealthSummary?
    var currentHourlyFile: HourlyFile?
    var queuedFiles: Int = 0
    var bufferSize: Int = 0
    var isUploading = false
    var lastPointTime: Date?
    var lastUploadAttempt: Date? {
        didSet {
            if let date = lastUploadAttempt {
                UserDefaults.standard.set(date, forKey: "lastUploadAttempt")
            }
        }
    }
    var isAutoUploadEnabled: Bool {
        didSet {
            if isAutoUploadEnabled {
                startAutoUploadTimer()
            } else {
                autoUploadTimer?.invalidate()
                autoUploadTimer = nil
            }
            UserDefaults.standard.set(isAutoUploadEnabled, forKey: "isAutoUploadEnabled")
        }
    }
    var nextScheduledUpload: Date?

    private let calendar = Calendar.current
    private var autoUploadTimer: Timer?
    private var heartbeatTimer: Timer?

    private init() {
        self.isAutoUploadEnabled = UserDefaults.standard.bool(forKey: "isAutoUploadEnabled")
        if let date = UserDefaults.standard.object(forKey: "lastUploadAttempt") as? Date {
            self.lastUploadAttempt = date
        }

        Task {
            await deleteStaleEmptyFiles()
            await deleteUploadedFilesBeforeToday()
            await refreshQueuedFilesCount()
            if isAutoUploadEnabled {
                startAutoUploadTimer()
            }
        }

        startHeartbeat()
    }

    private func startAutoUploadTimer() {
        autoUploadTimer?.invalidate()

        autoUploadTimer = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
            Task { [weak self] in
                guard let self = self else { return }
                if await self.queuedFiles > 0 {
                    await Self.logger.info("Starting scheduled auto-upload")
                    try? await self.uploadAllFiles()
                }
            }
        }

        Task {
            if queuedFiles > 0 {
                Self.logger.info("Starting initial auto-upload")
                try? await uploadAllFiles()
            }
        }
    }

    private func startHeartbeat() {
        Self.logger.info("Starting heartbeat timer")
        Task {
            await sendHeartbeat()
        }

        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: heartbeatIntervalSeconds, repeats: true) { [weak self] _ in
            Task {
                await self?.sendHeartbeat()
            }
        }
    }

    private func sendHeartbeat() async {
        await LiveActivityManager.shared.update()
        let isDelivered = await postHeartbeat()
        await PushManager.shared.updateStatusAlert(isHeartbeatDelivered: isDelivered)
    }

    private func postHeartbeat() async -> Bool {
        guard let url = URL(string: heartbeatEndpoint) else {
            Self.logger.error("Invalid heartbeat URL")
            return false
        }

        var request = APITokenStore.authorizedRequest(url)
        request.httpMethod = "POST"

        do {
            let (_, response) = try await URLSession.shared.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                Self.logger.error("Invalid heartbeat response")
                return false
            }

            guard (200...299).contains(httpResponse.statusCode) else {
                Self.logger.warning("Heartbeat failed with status: \(httpResponse.statusCode)")
                return false
            }
            return true
        } catch {
            Self.logger.error("Heartbeat error: \(error.localizedDescription)")
            return false
        }
    }

    @MainActor
    private func createNewHourlyFile(context: NSManagedObjectContext, for date: Date) async {
        let startOfMinute = calendar.date(from: calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date))!
        let endOfMinute = calendar.date(byAdding: .minute, value: 1, to: startOfMinute)!

        let request: NSFetchRequest<HourlyFile> = HourlyFile.fetchRequest()
        request.predicate = NSPredicate(
            format: "startTime == %@ AND uploadStatus != %@", startOfMinute as NSDate, Self.uploadedStatus
        )
        request.fetchLimit = 1

        do {
            if let existingFile = try context.fetch(request).first {
                currentHourlyFile = existingFile
                await updateBufferSize()
                Self.logger.info("Using existing file for minute: \(String(describing: existingFile.fileName))")
                return
            }
        } catch {
            Self.logger.error("Error checking for existing file: \(String(describing: error.localizedDescription))")
        }

        let hourlyFile = HourlyFile(context: context)
        hourlyFile.startTime = startOfMinute
        hourlyFile.endTime = endOfMinute
        hourlyFile.fileName = "trace_\(ISO8601DateFormatter().string(from: startOfMinute)).json"
        hourlyFile.uploadStatus = Self.pendingStatus

        do {
            try context.save()
            currentHourlyFile = hourlyFile
            bufferSize = 0
        } catch {
            Self.logger.error("Error creating minute file: \(String(describing: error.localizedDescription))")
        }
    }

    @MainActor
    func getFileForDate(_ date: Date) async -> HourlyFile {
        let context = PersistenceController.shared.container.viewContext

        if let current = currentHourlyFile,
           let startTime = current.startTime,
           let endTime = current.endTime,
           date >= startTime && date < endTime {
            return current
        }

        await createNewHourlyFile(context: context, for: date)
        let file = currentHourlyFile!
        await refreshQueuedFilesCount()
        return file
    }

    private func updateBufferSize() async {
        guard let currentFile = currentHourlyFile, let points = currentFile.points else {
            bufferSize = 0
            return
        }
        bufferSize = points.count
    }

    func pointAdded() async {
        bufferSize += 1
        lastPointTime = Date()
    }

    private func queuedFilesPredicate() -> NSPredicate {
        let notUploaded = NSPredicate(format: "points.@count > 0 AND uploadStatus != %@", Self.uploadedStatus)
        guard let current = currentHourlyFile else { return notUploaded }
        return NSCompoundPredicate(andPredicateWithSubpredicates: [
            notUploaded,
            NSPredicate(format: "self != %@", current.objectID),
        ])
    }

    private func refreshQueuedFilesCount() async {
        let context = PersistenceController.shared.newBackgroundContext()
        let predicate = queuedFilesPredicate()

        do {
            queuedFiles = try await context.perform {
                let request: NSFetchRequest<HourlyFile> = HourlyFile.fetchRequest()
                request.predicate = predicate
                return try context.count(for: request)
            }
        } catch {
            Self.logger.error("Error counting queued files: \(error.localizedDescription)")
        }
    }

    private func deleteStaleEmptyFiles() async {
        let context = PersistenceController.shared.newBackgroundContext()
        let cutoff = Date().addingTimeInterval(-3600)

        do {
            let deletedIDs = try await context.perform {
                let request: NSFetchRequest<NSFetchRequestResult> = HourlyFile.fetchRequest()
                request.predicate = NSPredicate(format: "points.@count == 0 AND startTime < %@", cutoff as NSDate)
                let delete = NSBatchDeleteRequest(fetchRequest: request)
                delete.resultType = .resultTypeObjectIDs
                let result = try context.execute(delete) as? NSBatchDeleteResult
                return result?.result as? [NSManagedObjectID] ?? []
            }
            guard !deletedIDs.isEmpty else { return }
            NSManagedObjectContext.mergeChanges(
                fromRemoteContextSave: [NSDeletedObjectsKey: deletedIDs],
                into: [PersistenceController.shared.container.viewContext]
            )
            Self.logger.info("Deleted \(deletedIDs.count) empty minute files")
        } catch {
            Self.logger.error("Error deleting empty minute files: \(error.localizedDescription)")
        }
    }

    func uploadAllFiles() async throws {
        guard !isUploading else { return }
        isUploading = true
        defer { isUploading = false }

        Self.logger.info("Starting upload of completed files")

        let context = PersistenceController.shared.container.viewContext
        let request: NSFetchRequest<HourlyFile> = HourlyFile.fetchRequest()
        request.predicate = queuedFilesPredicate()
        request.sortDescriptors = [NSSortDescriptor(keyPath: \HourlyFile.startTime, ascending: true)]

        var failure: Error?
        do {
            let filesToUpload = try context.fetch(request)
            Self.logger.info("Found \(String(describing: filesToUpload.count)) files with points to upload")

            try await withThrowingTaskGroup(of: (Int, Error?).self) { group in
                var sentPoints: [Int: [LocationPoint]] = [:]
                var nextIndex = 0
                while true {
                    while sentPoints.count < Self.maxConcurrentUploads, nextIndex < filesToUpload.count {
                        let index = nextIndex
                        nextIndex += 1
                        let points = filesToUpload[index].points?.allObjects as? [LocationPoint] ?? []
                        let uploadRequest: URLRequest?
                        do {
                            uploadRequest = try makeUploadRequest(points)
                        } catch {
                            failure = error
                            continue
                        }
                        sentPoints[index] = points
                        group.addTask { (index, await Self.send(uploadRequest)) }
                    }

                    guard let (index, error) = try await group.next() else { break }
                    let points = sentPoints.removeValue(forKey: index) ?? []
                    if let error {
                        failure = error
                        continue
                    }
                    let file = filesToUpload[index]
                    file.uploadStatus = Self.uploadedStatus
                    if file == currentHourlyFile {
                        currentHourlyFile = nil
                    }
                    let unsent = (file.points as? Set<LocationPoint> ?? []).subtracting(points)
                    if !unsent.isEmpty {
                        requeue(unsent, from: file, in: context)
                    }
                    try context.save()
                    queuedFiles -= 1
                }
            }

            if !filesToUpload.isEmpty, failure == nil {
                Self.logger.info("Successfully processed all files")
                lastUploadAttempt = Date()
                await deleteUploadedFilesBeforeToday()
            }
        } catch {
            Self.logger.error("Error during upload: \(String(describing: error.localizedDescription))")
            failure = error
        }

        await refreshQueuedFilesCount()
        if let failure { throw failure }
    }

    /// Points saved into a file while its upload was in flight weren't sent; move them to a
    /// fresh pending file for the same minute so the next cycle uploads them.
    private func requeue(_ points: Set<LocationPoint>, from file: HourlyFile, in context: NSManagedObjectContext) {
        let pending = HourlyFile(context: context)
        pending.startTime = file.startTime
        pending.endTime = file.endTime
        pending.fileName = file.fileName
        pending.uploadStatus = Self.pendingStatus
        points.forEach { $0.hourlyFile = pending }
        Self.logger.info("Requeued \(points.count) points added during upload")
    }

    private func deleteUploadedFilesBeforeToday() async {
        let context = PersistenceController.shared.newBackgroundContext()
        let startOfToday = calendar.startOfDay(for: Date())
        let uploadedStatus = Self.uploadedStatus

        do {
            let deletedCount = try await context.perform {
                let request: NSFetchRequest<HourlyFile> = HourlyFile.fetchRequest()
                request.predicate = NSPredicate(
                    format: "uploadStatus == %@ AND startTime < %@", uploadedStatus, startOfToday as NSDate
                )
                let files = try context.fetch(request)
                files.forEach(context.delete)
                try context.save()
                return files.count
            }
            if deletedCount > 0 {
                Self.logger.info("Deleted \(deletedCount) uploaded minute files from before today")
            }
        } catch {
            Self.logger.error("Error deleting uploaded minute files: \(error.localizedDescription)")
        }
    }

    func uploadHealthBatch(_ payload: HealthBatchPayload) async throws {
        guard let url = URL(string: healthBatchEndpoint) else { return }
        let data = try jsonEncoder.encode(payload)

        var request = APITokenStore.authorizedRequest(url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data

        do {
            try await performHealthBatchRequest(request)
        } catch HealthUploadError.serverError {
            Self.logger.warning("Health upload server error, retrying once")
            try await performHealthBatchRequest(request)
        } catch is URLError {
            Self.logger.warning("Health upload transport error, retrying once")
            try await performHealthBatchRequest(request)
        }
    }

    private func performHealthBatchRequest(_ request: URLRequest) async throws {
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw HealthUploadError.serverError(502)
        }
        guard (200...299).contains(http.statusCode) else {
            throw http.statusCode >= 500
                ? HealthUploadError.serverError(http.statusCode)
                : HealthUploadError.clientError(http.statusCode)
        }
    }

    func fetchHealthSummary(for date: String = "today") async {
        guard let url = URL(string: "\(healthDataEndpoint)?date=\(date)") else { return }
        do {
            let (data, _) = try await URLSession.shared.data(for: APITokenStore.authorizedRequest(url))
            healthSummary = try JSONDecoder().decode(HealthSummary.self, from: data)
            Self.logger.info("Health summary fetched for \(date)")
        } catch {
            Self.logger.error("Failed to fetch health summary: \(error.localizedDescription)")
        }
    }

    func fetchMotionStats(for date: String = "today") async throws -> MotionStats {
        guard let url = URL(string: "\(motionStatsEndpoint)?date=\(date)") else {
            throw URLError(.badURL)
        }
        let (data, response) = try await URLSession.shared.data(for: APITokenStore.authorizedRequest(url))
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw NSError(
                domain: "com.trace",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: "Motion stats request failed (HTTP \(code))"]
            )
        }
        let stats = try JSONDecoder().decode(MotionStats.self, from: data)
        Self.logger.info("Motion stats fetched for \(stats.date)")
        return stats
    }

    /// Fetch one calendar day of trip paths for the replay map. Day boundaries are resolved
    /// server-side so this stays consistent with `/motion-stats` and `/health-data`.
    func fetchCoordinates(dayKey: String) async throws -> [[MapCoordinate]] {
        guard let url = URL(string: "\(coordinatesEndpoint)?date=\(dayKey)") else {
            throw URLError(.badURL)
        }
        let (data, response) = try await URLSession.shared.data(for: APITokenStore.authorizedRequest(url))
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw NSError(
                domain: "com.trace",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: "Coordinates request failed (HTTP \(code))"]
            )
        }
        let payload = try JSONDecoder().decode(CoordinatesResponse.self, from: data)
        guard payload.status == "success" else {
            throw NSError(
                domain: "com.trace",
                code: 0,
                userInfo: [NSLocalizedDescriptionKey: "Server could not load coordinates for \(dayKey)"]
            )
        }
        Self.logger.info("Coordinates fetched for \(dayKey): \(payload.count) points")
        return payload.paths
    }

    func fetchAreaTrips(in rect: MKMapRect, allowLarge: Bool) async throws -> AreaTrips {
        let area = rect.intersection(.world)
        let northWest = area.origin.coordinate
        let southEast = MKMapPoint(x: area.maxX, y: area.maxY).coordinate
        var components = URLComponents(string: "\(coordinatesEndpoint)/area")
        components?.queryItems = [
            URLQueryItem(name: "min_lat", value: String(southEast.latitude)),
            URLQueryItem(name: "max_lat", value: String(northWest.latitude)),
            URLQueryItem(name: "min_lon", value: String(northWest.longitude)),
            URLQueryItem(name: "max_lon", value: String(southEast.longitude)),
            URLQueryItem(name: "allow_large", value: String(allowLarge)),
        ]
        guard let url = components?.url else { throw URLError(.badURL) }

        let (data, response) = try await URLSession.shared.data(for: APITokenStore.authorizedRequest(url))
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw NSError(
                domain: "com.trace",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: "Area request failed (HTTP \(code))"]
            )
        }
        let trips = try await Task.detached { try JSONDecoder().decode(AreaTrips.self, from: data) }.value
        Self.logger.info("Area fetched: \(trips.tripCount) trips, \(trips.pointCount) points")
        return trips
    }

    func fetchMotionStatsRange(days: Int) async throws -> [MotionStats] {
        guard let url = URL(string: "\(motionStatsRangeEndpoint)?days=\(days)") else {
            throw URLError(.badURL)
        }
        let (data, response) = try await URLSession.shared.data(for: APITokenStore.authorizedRequest(url))
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw NSError(
                domain: "com.trace",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: "Motion stats range request failed (HTTP \(code))"]
            )
        }
        let range = try JSONDecoder().decode(MotionStatsRange.self, from: data)
        Self.logger.info("Motion stats range fetched for \(range.days) days")
        return range.stats
    }

    func fetchHealthSummaryRange(days: Int) async throws -> [HealthSummary] {
        guard let url = URL(string: "\(healthDataRangeEndpoint)?days=\(days)") else {
            throw URLError(.badURL)
        }
        let (data, response) = try await URLSession.shared.data(for: APITokenStore.authorizedRequest(url))
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw NSError(
                domain: "com.trace",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: "Health range request failed (HTTP \(code))"]
            )
        }
        let range = try JSONDecoder().decode(HealthSummaryRange.self, from: data)
        Self.logger.info("Health summary range fetched for \(range.days) days")
        return range.health
    }

    func fetchDailyStats(days: Int) async throws -> [DailyStats] {
        async let motionRows = fetchMotionStatsRange(days: days)
        async let healthRows = fetchHealthSummaryRange(days: days)
        let motion = try await motionRows
        let health = try await healthRows
        let healthByDate = Dictionary(uniqueKeysWithValues: health.map { ($0.date, $0) })
        return motion.map { DailyStats(motion: $0, health: healthByDate[$0.date]) }
    }

    /// Tell the server the phone is intentionally going offline so missing heartbeats
    /// don't trigger alerts for the next `minutes` (1–1440).
    func snoozeAlerts(minutes: Int) async throws {
        try await postJSON(["minutes": minutes], to: snoozeEndpoint, action: "Snooze")
        Self.logger.info("Alerts snoozed for \(minutes)m")
        LiveActivityManager.shared.snoozedUntil = Date().addingTimeInterval(Double(minutes) * 60)
        await sendHeartbeat()
    }

    func checkAPIToken(_ token: String) async -> APITokenCheck {
        guard let url = URL(string: motionStatsEndpoint) else { return .unreachable }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200: return .accepted
            case 401: return .rejected
            default: return .unreachable
            }
        } catch {
            Self.logger.warning("Token check failed: \(error.localizedDescription)")
            return .unreachable
        }
    }

    func sendPushToken(_ token: String) async throws {
        try await postJSON(["token": token], to: pushTokenEndpoint, action: "Push token")
    }

    private func postJSON(_ body: [String: Any], to endpoint: String, action: String) async throws {
        guard let url = URL(string: endpoint) else { throw URLError(.badURL) }
        var request = APITokenStore.authorizedRequest(url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw NSError(
                domain: "com.trace",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: "\(action) request failed (HTTP \(code))"]
            )
        }
    }

    private func makeUploadRequest(_ points: [LocationPoint]) throws -> URLRequest? {
        guard let url = URL(string: apiEndpoint) else {
            throw NSError(domain: "com.trace", code: 400, userInfo: [NSLocalizedDescriptionKey: "Server error: HTTP 400"])
        }

        if points.isEmpty {
            Self.logger.warning("Skipping file with no points")
            return nil
        }

        let locationFeatures = points.map { point in
            LocationFeature(
                geometry: .init(coordinates: [point.longitude, point.latitude]),
                properties: .init(
                    speed: point.speed,
                    motion: [point.motionType ?? "unknown"],
                    timestamp: point.timestamp ?? Date(),
                    speed_accuracy: 0.07,
                    horizontal_accuracy: point.horizontalAccuracy,
                    vertical_accuracy: point.verticalAccuracy,
                    wifi: "unknown",
                    course: -1,
                    altitude: point.altitude,
                    course_accuracy: -1
                )
            )
        }

        let payload = LocationsPayload(locations: locationFeatures)

        guard let jsonData = try? jsonEncoder.encode(payload) else {
            throw NSError(domain: "com.trace", code: 400, userInfo: [NSLocalizedDescriptionKey: "Server error: HTTP 400"])
        }

        var request = APITokenStore.authorizedRequest(url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = jsonData
        return request
    }

    private nonisolated static func send(_ request: URLRequest?) async -> Error? {
        guard let request else { return nil }
        do {
            let (_, response) = try await URLSession.shared.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                return NSError(domain: "com.trace", code: 502, userInfo: [NSLocalizedDescriptionKey: "Server error: HTTP 502"])
            }

            if (200...299).contains(httpResponse.statusCode) {
                return nil
            } else {
                return NSError(domain: "com.trace", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "Server error: HTTP \(httpResponse.statusCode)"])
            }
        } catch {
            return NSError(domain: "com.trace", code: 503, userInfo: [NSLocalizedDescriptionKey: "Server error: HTTP 503"])
        }
    }
}
