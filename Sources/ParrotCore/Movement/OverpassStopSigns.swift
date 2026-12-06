import Foundation
import OSLog

struct OverpassStopSigns: Sendable {
    private static let logger = Logger(subsystem: "app.parrot.Parrot", category: "RoutePlanning")
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 15
        return URLSession(configuration: configuration)
    }()

    struct Node: Decodable, Sendable {
        let type: String
        let id: Int64
        let lat: Double
        let lon: Double
        let tags: [String: String]

        var coordinate: Coordinate { Coordinate(latitude: lat, longitude: lon) }
        var isAllWay: Bool { tags["stop"] == "all" }
        var wayForward: Bool? {
            switch tags["direction"] {
            case "forward": true
            case "backward": false
            default: nil
            }
        }
    }

    private struct Response: Decodable {
        let elements: [Node]
        let remark: String?
    }

    let url: URL
    let session: URLSession

    init(url: URL, session: URLSession?) {
        self.url = url
        self.session = session ?? Self.session
    }

    func fetch(around shape: [Coordinate]) async -> [Node] {
        guard !Task.isCancelled else { return [] }
        guard let box = Self.boundingBox(around: shape) else {
            Self.logger.info("Skipped Overpass stop signs because the route bounding box exceeds 50 km.")
            return []
        }

        let query = "[out:json][timeout:15];\nnode[\"highway\"=\"stop\"](\(box));\nout body;"
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("Parrot/0.3 (open-source location simulator)", forHTTPHeaderField: "User-Agent")
        request.httpBody = Data("data=\(encoded)".utf8)

        do {
            let (data, response) = try await session.data(for: request, delegate: RejectRedirects())
            guard !Task.isCancelled, (response as? HTTPURLResponse)?.statusCode == 200 else { return [] }
            let result = try JSONDecoder().decode(Response.self, from: data)
            guard result.remark == nil else { return [] }
            return result.elements.filter { $0.type == "node" && $0.tags["highway"] == "stop" && $0.coordinate.isValid }
        } catch {
            return []
        }
    }

    private static func boundingBox(around shape: [Coordinate]) -> String? {
        guard let first = shape.first else { return nil }
        let metersPerDegree = MovementGeodesy.earthRadius * .pi / 180
        let padding = 50 / metersPerDegree
        var south = first.latitude
        var north = first.latitude
        var west = first.longitude
        var east = first.longitude
        for point in shape {
            south = min(south, point.latitude)
            north = max(north, point.latitude)
            let longitude = first.longitude + (point.longitude - first.longitude).remainder(dividingBy: 360)
            west = min(west, longitude)
            east = max(east, longitude)
        }
        south = max(-90, south - padding)
        north = min(90, north + padding)
        let longitudeScale = cos(max(abs(south), abs(north)) * .pi / 180)
        let longitudePadding = padding / longitudeScale
        west -= longitudePadding
        east += longitudePadding

        let closestLatitudeToEquator = south <= 0 && north >= 0 ? 0 : min(abs(south), abs(north))
        let width = (east - west) * cos(closestLatitudeToEquator * .pi / 180)
        guard east - west < 360, hypot(north - south, width) * metersPerDegree <= 50_000 else {
            return nil
        }
        // Overpass accepts west > east for a box that crosses the antimeridian.
        return [south, west.remainder(dividingBy: 360), north, east.remainder(dividingBy: 360)]
            .map { String(format: "%.7f", locale: Locale(identifier: "en_US_POSIX"), $0) }
            .joined(separator: ",")
    }
}
