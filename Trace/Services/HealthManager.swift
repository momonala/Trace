import Foundation
import HealthKit
import UIKit

@Observable
@MainActor
class HealthManager {
    static let shared = HealthManager()
    private static let logger = LoggerUtil(category: "HealthManager")

    private static let refreshIntervalSeconds: TimeInterval = 60

    var steps: Int = 0
    var kcal: Int = 0
    var km: Double = 0.0
    var flights: Int = 0
    var isAvailable: Bool = false

    private let store = HKHealthStore()

    private init() {}

    /// HealthKit can't be read while the phone is locked, so totals catch up on unlock.
    func startAutoRefresh() {
        Timer.scheduledTimer(withTimeInterval: Self.refreshIntervalSeconds, repeats: true) { _ in
            Task { @MainActor in await HealthManager.shared.refresh() }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in await HealthManager.shared.refresh() }
        }
        Task { await refresh() }
    }

    func requestPermissionsAndLoad() async {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        do {
            try await store.requestAuthorization(toShare: [], read: HealthKitExportType.readTypes)
            await refresh()
        } catch {
            Self.logger.error("HealthKit authorization failed: \(error.localizedDescription)")
        }
    }

    func refresh() async {
        let now = Date()
        let startOfDay = Calendar.current.startOfDay(for: now)
        let predicate = HKQuery.predicateForSamples(withStart: startOfDay, end: now)

        async let stepsVal   = querySum(type: HKQuantityType(.stepCount),              unit: .count(),               predicate: predicate)
        async let kcalVal    = querySum(type: HKQuantityType(.activeEnergyBurned),     unit: .kilocalorie(),         predicate: predicate)
        async let kmVal      = querySum(type: HKQuantityType(.distanceWalkingRunning), unit: .meterUnit(with: .kilo), predicate: predicate)
        async let flightsVal = querySum(type: HKQuantityType(.flightsClimbed),        unit: .count(),               predicate: predicate)

        let (s, k, d, f) = await (stepsVal, kcalVal, kmVal, flightsVal)
        guard let s, let k, let d, let f else {
            Self.logger.warning("HealthKit query failed — keeping last known values")
            return
        }
        steps   = Int(s)
        kcal    = Int(k)
        km      = d
        flights = Int(f)
        isAvailable = true
        await LiveActivityManager.shared.update()
    }

    private func querySum(type: HKQuantityType, unit: HKUnit, predicate: NSPredicate) async -> Double? {
        await withCheckedContinuation { continuation in
            let query = HKStatisticsQuery(
                quantityType: type,
                quantitySamplePredicate: predicate,
                options: .cumulativeSum
            ) { _, stats, error in
                if let error {
                    let hasNoSamples = (error as? HKError)?.code == .errorNoData
                    continuation.resume(returning: hasNoSamples ? 0 : nil)
                } else {
                    continuation.resume(returning: stats?.sumQuantity()?.doubleValue(for: unit) ?? 0)
                }
            }
            store.execute(query)
        }
    }
}
