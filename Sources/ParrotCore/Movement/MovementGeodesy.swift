import Foundation

enum MovementGeodesy {
    static let earthRadius = 6_371_008.8
    private static let radians = Double.pi / 180

    static func distance(from start: Coordinate, to end: Coordinate) -> Double {
        let latitude1 = start.latitude * radians
        let latitude2 = end.latitude * radians
        let latitudeSine = sin((latitude2 - latitude1) / 2)
        let longitudeSine = sin((end.longitude - start.longitude) * radians / 2)
        let haversine = latitudeSine * latitudeSine
            + cos(latitude1) * cos(latitude2) * longitudeSine * longitudeSine
        return 2 * earthRadius * asin(sqrt(min(1, max(0, haversine))))
    }

    static func bearing(from start: Coordinate, to end: Coordinate) -> Double {
        let latitude1 = start.latitude * radians
        let latitude2 = end.latitude * radians
        let longitudeDelta = (end.longitude - start.longitude) * radians
        let east = sin(longitudeDelta) * cos(latitude2)
        let north = cos(latitude1) * sin(latitude2)
            - sin(latitude1) * cos(latitude2) * cos(longitudeDelta)
        return (atan2(east, north) / radians + 360).truncatingRemainder(dividingBy: 360)
    }

    static func destination(from start: Coordinate, bearing: Double, distance: Double) -> Coordinate {
        guard distance > 0 else { return start }
        let latitude = start.latitude * radians
        let longitude = start.longitude * radians
        let heading = bearing * radians
        let angle = distance / earthRadius
        // Resolve the destination unit vector in the start point's east-north-up frame.
        let north = sin(angle) * cos(heading)
        let east = sin(angle) * sin(heading)
        let up = cos(angle)
        let horizontal = up * cos(latitude) - north * sin(latitude)
        let latitude2 = atan2(up * sin(latitude) + north * cos(latitude), hypot(horizontal, east))
        let longitude2 = longitude + atan2(east, horizontal)
        return Coordinate(
            latitude: latitude2 / radians,
            longitude: (longitude2 / radians + 540).truncatingRemainder(dividingBy: 360) - 180
        )
    }

    static func offset(from start: Coordinate, east: Double, north: Double) -> Coordinate {
        destination(from: start, bearing: atan2(east, north) / radians, distance: hypot(east, north))
    }
}

extension TravelMode {
    var defaultSpeedMps: Double {
        switch self {
        case .walk: 1.4
        case .bike: 5
        case .drive: 13.9
        }
    }
}

struct PathDistances {
    let points: [Coordinate]
    let values: [Double]
    var length: Double { values.last ?? 0 }

    init(_ points: [Coordinate]) {
        self.points = points
        var values = [0.0]
        var distance = 0.0
        for (start, end) in zip(points, points.dropFirst()) {
            distance += MovementGeodesy.distance(from: start, to: end)
            values.append(distance)
        }
        self.values = values
    }

    func coordinate(at distance: Double) -> Coordinate {
        var lower = 0
        var upper = values.count - 1
        while lower < upper {
            let middle = (lower + upper) / 2
            if values[middle] < distance { lower = middle + 1 } else { upper = middle }
        }
        if lower == 0 || distance >= values[lower] { return points[lower] }
        let start = points[lower - 1]
        return MovementGeodesy.destination(from: start,
                                          bearing: MovementGeodesy.bearing(from: start, to: points[lower]),
                                          distance: distance - values[lower - 1])
    }
}
