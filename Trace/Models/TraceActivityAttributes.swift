import ActivityKit
import Foundation

struct TraceActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var lastHeartbeat: Date
        var lastFix: Date
        var isTracking: Bool
        var snoozedUntil: Date?
        var health: Health?
    }

    struct Health: Codable, Hashable {
        var steps: Int
        var kcal: Int
        var km: Double
        var flights: Int
    }
}
