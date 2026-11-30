import CoreLocation
import Foundation

/// Turns raw GPS fixes into the same segmented, simplified paths the server returns from
/// `/coordinates`, so the local ghost trail matches Replay. Mirrors `_segment_trips` and
/// `_douglas_peucker` in incognita's `gps_trips_renderer.py`; keep the constants in sync.
enum TodayTrail {
    struct Fix {
        let latitude: Double
        let longitude: Double
        let timestamp: Date
    }

    static let maxGapSeconds: TimeInterval = 60
    static let maxGapMeters: Double = 100
    static let minPointsPerSegment = 10
    static let simplifyToleranceMeters: Double = 5
    private static let metersPerDegree: Double = 111_000
    private static let earthRadiusMeters: Double = 6_371_000

    /// `fixes` must be sorted by timestamp.
    static func segments(from fixes: [Fix]) -> [[CLLocationCoordinate2D]] {
        split(fixes)
            .filter { $0.count >= minPointsPerSegment }
            .map { simplify($0).map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) } }
    }

    private static func split(_ fixes: [Fix]) -> [ArraySlice<Fix>] {
        guard !fixes.isEmpty else { return [] }
        var result: [ArraySlice<Fix>] = []
        var start = fixes.startIndex
        for i in fixes.indices.dropFirst() {
            let previous = fixes[i - 1]
            let current = fixes[i]
            let isGap = current.timestamp.timeIntervalSince(previous.timestamp) > maxGapSeconds
                || haversineMeters(previous, current) > maxGapMeters
            if isGap {
                result.append(fixes[start..<i])
                start = i
            }
        }
        result.append(fixes[start..<fixes.endIndex])
        return result
    }

    /// Douglas-Peucker in plain lon/lat degrees, exactly as the server does it.
    private static func simplify(_ segment: ArraySlice<Fix>) -> [Fix] {
        let points = Array(segment)
        guard points.count > 2 else { return points }

        let toleranceDegrees = simplifyToleranceMeters / metersPerDegree
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        var stack = [(0, points.count - 1)]

        while let (startIndex, endIndex) = stack.popLast() {
            guard endIndex - startIndex > 1 else { continue }
            let start = points[startIndex]
            let dx = points[endIndex].longitude - start.longitude
            let dy = points[endIndex].latitude - start.latitude
            let length = (dx * dx + dy * dy).squareRoot()
            guard length > 0 else { continue }

            var farthestIndex = startIndex + 1
            var farthestDistance = -1.0
            for i in (startIndex + 1)..<endIndex {
                let vx = points[i].longitude - start.longitude
                let vy = points[i].latitude - start.latitude
                let distance = abs(dx * vy - dy * vx) / length
                if distance > farthestDistance {
                    farthestDistance = distance
                    farthestIndex = i
                }
            }
            if farthestDistance > toleranceDegrees {
                keep[farthestIndex] = true
                stack.append((startIndex, farthestIndex))
                stack.append((farthestIndex, endIndex))
            }
        }

        return points.indices.filter { keep[$0] }.map { points[$0] }
    }

    private static func haversineMeters(_ a: Fix, _ b: Fix) -> Double {
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let dLat = lat2 - lat1
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * earthRadiusMeters * asin(min(1, h.squareRoot()))
    }
}
