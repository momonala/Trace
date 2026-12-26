import CoreLocation
import Foundation

/// One vertex of a server-returned trip path.
struct MapCoordinate: Decodable {
    let timestamp: String
    let latitude: Double
    let longitude: Double
}

/// Response from `GET /coordinates`. The server echoes back whichever scope was requested —
/// `lookback_hours` for a window ending now, `date` for a single calendar day — so exactly
/// one of those two is present.
struct CoordinatesResponse: Decodable {
    let status: String
    let count: Int
    let lookbackHours: Int?
    let date: String?
    let paths: [[MapCoordinate]]

    private enum CodingKeys: String, CodingKey {
        case status
        case count
        case lookbackHours = "lookback_hours"
        case date
        case paths
    }
}

/// Response from `GET /coordinates/area`: every trip that crosses a box, across all time.
/// `paths` is nil when the area holds more points than the server returns without `allow_large`.
struct AreaTrips: Decodable {
    let tripCount: Int
    let pointCount: Int
    let paths: [[CLLocationCoordinate2D]]?

    private enum CodingKeys: String, CodingKey {
        case tripCount = "trip_count"
        case pointCount = "point_count"
        case paths
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tripCount = try container.decode(Int.self, forKey: .tripCount)
        pointCount = try container.decode(Int.self, forKey: .pointCount)
        let lonLatPaths = try container.decode([[[Double]]]?.self, forKey: .paths)
        paths = lonLatPaths?.map { path in
            path.map { CLLocationCoordinate2D(latitude: $0[1], longitude: $0[0]) }
        }
    }
}

/// What the Live map's draw button loads.
enum MapDrawMode: String, CaseIterable {
    case recent, area

    static let storageKey = "mapDrawMode"

    var label: String {
        switch self {
        case .recent: "Recent"
        case .area: "Area"
        }
    }

    var icon: String {
        switch self {
        case .recent: "arrow.clockwise"
        case .area: "point.topleft.down.to.point.bottomright.curvepath"
        }
    }
}
