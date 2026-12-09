import Foundation

struct OverpassStopSigns: Sendable {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 15
        return URLSession(configuration: configuration)
    }()

    private static let maximumDistance = 50_000.0

    struct WayPosition: Sendable {
        let id: Int64
        let path: PathDistances
        let position: Double
    }

    struct Node: Sendable {
        let id: Int64
        let coordinate: Coordinate
        let tags: [String: String]
        let ways: [WayPosition]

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
        struct Element: Decodable {
            let type: String
            let id: Int64
            let lat: Double?
            let lon: Double?
            let tags: [String: String]?
            let nodes: [Int64]?
        }

        let elements: [Element]
        let remark: String?

        func stops() -> [Node] {
            var coordinates: [Int64: Coordinate] = [:]
            var tags: [Int64: [String: String]] = [:]
            for element in elements where element.type == "node" {
                guard let lat = element.lat, let lon = element.lon else { continue }
                let coordinate = Coordinate(latitude: lat, longitude: lon)
                guard coordinate.isValid else { continue }
                coordinates[element.id] = coordinate
                if let stopTags = element.tags, stopTags["highway"] == "stop" {
                    tags[element.id] = stopTags
                }
            }

            var ways: [Int64: [WayPosition]] = [:]
            for element in elements where element.type == "way" {
                guard !Task.isCancelled else { return [] }
                guard let ids = element.nodes, ids.count >= 2 else { continue }
                let points = ids.compactMap { coordinates[$0] }
                guard points.count == ids.count else { continue }
                let path = PathDistances(points)
                for (index, id) in ids.enumerated() where tags[id] != nil {
                    ways[id, default: []].append(WayPosition(id: element.id, path: path, position: path.values[index]))
                }
            }

            return ways.compactMap { id, ways in
                guard let coordinate = coordinates[id], let tags = tags[id] else { return nil }
                return Node(id: id, coordinate: coordinate, tags: tags, ways: ways)
            }
        }
    }

    let url: URL
    let session: URLSession

    init(url: URL, session: URLSession?) {
        self.url = url
        self.session = session ?? Self.session
    }

    func fetch(around shape: [Coordinate], ticket: RoutePlanningConsent.Ticket) async -> [Node] {
        guard !Task.isCancelled else { return [] }
        guard ticket.check() else {
            ParrotLog.write(.network, "Overpass stop signs consent revoked", level: .warning)
            return []
        }
        var length = 0.0
        for (start, end) in zip(shape, shape.dropFirst()) {
            guard !Task.isCancelled else { return [] }
            length += MovementGeodesy.distance(from: start, to: end)
            if length > Self.maximumDistance {
                ParrotLog.write(.planner, "Skipped Overpass stop signs because the routed path exceeds 50 km.")
                return []
            }
        }
        guard let box = Self.boundingBox(around: shape) else {
            ParrotLog.write(.planner, "Skipped Overpass stop signs because the route bounding box exceeds 50 km.")
            return []
        }

        let query = """
            [out:json][timeout:15];
            node["highway"="stop"](\(box))->.stops;
            way(bn.stops)["highway"]->.roads;
            (.stops;.roads;node(w.roads););
            out body;
            """
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("Parrot/0.3 (open-source location simulator)", forHTTPHeaderField: "User-Agent")
        request.httpBody = Data("data=\(encoded)".utf8)

        let diagnostic = NetworkDiagnostics(request, purpose: "Overpass stop signs")
        do {
            let (data, response) = try await session.roadData(for: request, ticket: ticket)
            diagnostic.received(data, response: response)
            guard !Task.isCancelled, (response as? HTTPURLResponse)?.statusCode == 200 else { return [] }
            let result = try JSONDecoder().decode(Response.self, from: data)
            guard result.remark == nil else { return [] }
            let stops = result.stops()
            ParrotLog.write(.planner, "Overpass stop signs count=\(stops.count)")
            return stops
        } catch {
            diagnostic.failed(error)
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
        guard east - west < 360, hypot(north - south, width) * metersPerDegree <= maximumDistance else {
            return nil
        }
        // Overpass accepts west > east for a box that crosses the antimeridian.
        return [south, west.remainder(dividingBy: 360), north, east.remainder(dividingBy: 360)]
            .map { String(format: "%.7f", locale: Locale(identifier: "en_US_POSIX"), $0) }
            .joined(separator: ",")
    }
}
