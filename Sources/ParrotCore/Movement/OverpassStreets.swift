import Foundation

struct StreetLookup: Sendable {
    let isAllowed: @Sendable () -> Bool
    let fetch: @Sendable (StreetRequest) async -> StreetGraph?
}

/// One bounded Overpass query for a town Wander session.
public struct OverpassStreets: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let maxNodes = 20_000
    private static let maxWays = 20_000
    private static let maxResponseBytes = 16 * 1024 * 1024
    private static let timeout: TimeInterval = 25
    private static let endpoint = URL(string: "https://overpass-api.de/api/interpreter")!
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = timeout
        return URLSession(configuration: configuration)
    }()

    private let consent: RoutePlanningConsent
    private let transport: @Sendable (URLRequest, RoutePlanningConsent.Ticket) async throws -> (Data, URLResponse)

    public init(consent: RoutePlanningConsent, session: URLSession? = nil) {
        self.consent = consent
        let session = session ?? Self.session
        transport = { request, ticket in
            try await session.roadData(for: request, ticket: ticket, byteLimit: Self.maxResponseBytes)
        }
    }

    init(consent: RoutePlanningConsent, transport: @escaping Transport) {
        self.consent = consent
        self.transport = { request, ticket in
            guard !Task.isCancelled, ticket.check() else { throw CancellationError() }
            return try await transport(request)
        }
    }

    func lookup() -> StreetLookup? {
        guard let ticket = consent.capture() else { return nil }
        return StreetLookup(isAllowed: ticket.check, fetch: { area in
            await fetch(area, ticket: ticket)
        })
    }

    private func fetch(_ area: StreetRequest, ticket: RoutePlanningConsent.Ticket) async -> StreetGraph? {
        guard area.center.isValid, WanderArea.radiusRange.contains(area.radius), area.mode != .drive else { return nil }
        let highways = (Self.commonHighways + (area.mode == .walk ? Self.walkHighways : Self.bikeHighways))
            .joined(separator: "|")
        let services = Self.excludedServices.joined(separator: "|")
        let query = """
            [out:json][timeout:25][maxsize:67108864];
            way["highway"~"^(\(highways))$"]["area"!="yes"]["service"!~"^(\(services))$"](\(Self.boundingBox(area)))->.streets;
            .streets out body \(Self.maxWays);
            node(w.streets);
            out skel \(Self.maxNodes);
            """
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        var request = URLRequest(url: Self.endpoint, timeoutInterval: Self.timeout)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("Parrot/0.3 (open-source location simulator)", forHTTPHeaderField: "User-Agent")
        request.httpBody = Data("data=\(encoded)".utf8)

        // Also cancel if consent changes without going through RoutePlayer (or is
        // revoked and granted again while this generation's request is running).
        return await withTaskGroup(of: StreetGraph?.self) { group in
            group.addTask { [request] in
                do {
                    let (data, response) = try await transport(request, ticket)
                    guard !Task.isCancelled, ticket.check(), (response as? HTTPURLResponse)?.statusCode == 200,
                          data.count < Self.maxResponseBytes else { return nil }
                    let responseBody = try JSONDecoder().decode(Response.self, from: data)
                    guard responseBody.remark == nil else { return nil }
                    let graph = responseBody.graph(in: area)
                    return !Task.isCancelled && ticket.check() ? graph : nil
                } catch {
                    return nil
                }
            }
            group.addTask {
                while !Task.isCancelled, ticket.check() {
                    do { try await Task.sleep(for: .milliseconds(100)) }
                    catch { break }
                }
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    private static let commonHighways = [
        "primary", "primary_link", "secondary", "secondary_link", "tertiary", "tertiary_link",
        "unclassified", "residential", "living_street", "service", "track", "path", "cycleway",
    ]
    /// Driveways, parking aisles and the like lead into yards and lots, never explore them.
    private static let excludedServices = ["driveway", "parking_aisle", "drive-through", "emergency_access"]
    private static let walkHighways = ["pedestrian", "footway", "steps"]
    private static let bikeHighways = ["pedestrian", "footway", "bridleway"]

    private static func boundingBox(_ area: StreetRequest) -> String {
        let latitude = area.center.latitude * .pi / 180
        let angular = area.radius / MovementGeodesy.earthRadius
        let latitudeDelta = angular * 180 / .pi
        let south = max(-90, area.center.latitude - latitudeDelta)
        let north = min(90, area.center.latitude + latitudeDelta)
        let longitudeDelta = asin(min(1, sin(angular) / cos(latitude))) * 180 / .pi
        let west = south == -90 || north == 90 ? -180 : (area.center.longitude - longitudeDelta).remainder(dividingBy: 360)
        let east = south == -90 || north == 90 ? 180 : (area.center.longitude + longitudeDelta).remainder(dividingBy: 360)
        return [south, west, north, east]
            .map { String(format: "%.7f", locale: Locale(identifier: "en_US_POSIX"), $0) }
            .joined(separator: ",")
    }

    private struct Response: Decodable {
        struct Element: Decodable {
            let type: String
            let id: Int64
            let lat: Double?
            let lon: Double?
            let nodes: [Int64]?
            let tags: [String: String]?
        }
        let elements: [Element]
        let remark: String?

        func graph(in area: StreetRequest) -> StreetGraph? {
            var points: [Int64: Coordinate] = [:]
            var considered = 0
            for node in elements where node.type == "node" {
                guard !Task.isCancelled, considered < OverpassStreets.maxNodes else { break }
                considered += 1
                guard let lat = node.lat, let lon = node.lon else { continue }
                let point = Coordinate(latitude: lat, longitude: lon)
                if area.contains(point) { points[node.id] = point }
            }
            var builder = StreetGraph.Builder()
            var ids: [Int64: Int] = [:]
            let ways = elements.lazy.filter { $0.type == "way" }.prefix(OverpassStreets.maxWays).sorted { $0.id < $1.id }
            for way in ways {
                guard !Task.isCancelled else { return nil }
                guard let nodes = way.nodes, let tags = way.tags, let kind = Self.roadKind(tags, mode: area.mode) else {
                    continue
                }
                let name = tags["name"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                var previous: Int?
                for id in nodes {
                    guard let point = points[id] else { previous = nil; continue }
                    let node: Int
                    if let known = ids[id] {
                        node = known
                    } else {
                        node = builder.node(point)
                        ids[id] = node
                    }
                    if let previous {
                        builder.connect(previous, node, name: name == "" ? nil : name, kind: kind)
                    }
                    previous = node
                }
            }
            let graph = builder.build().largestComponent(near: area.center)
            return graph.edges.isEmpty ? nil : graph
        }

        private static func roadKind(_ tags: [String: String], mode: TravelMode) -> RoadKind? {
            guard let highway = tags["highway"],
                  (OverpassStreets.commonHighways + (mode == .walk ? OverpassStreets.walkHighways : OverpassStreets.bikeHighways))
                    .contains(highway), tags["area"] != "yes", tags["motorroad"] != "yes" else { return nil }
            let modeAccess = tags[mode == .walk ? "foot" : "bicycle"]
            if highway == "service", tags["service"] != "alley" { return nil }
            if let service = tags["service"], OverpassStreets.excludedServices.contains(service) { return nil }
            let allowed = ["yes", "designated", "permissive", "official"]
            if let modeAccess, !allowed.contains(modeAccess) { return nil }
            if modeAccess == nil {
                if let access = tags["access"], !allowed.contains(access) { return nil }
                if mode == .bike && ["footway", "bridleway", "pedestrian"].contains(highway) { return nil }
            }
            if tags["tunnel"] == "yes" { return .tunnel }
            switch highway {
            case "footway", "steps", "pedestrian", "path", "cycleway", "bridleway": return .footpath
            case "track": return .track
            default: return .urbanStreet
            }
        }
    }
}
