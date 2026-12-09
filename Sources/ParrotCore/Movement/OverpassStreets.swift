import Foundation

struct StreetLookup: Sendable {
    let isAllowed: @Sendable () -> Bool
    struct Result: Sendable {
        var graph: StreetGraph?
        var places: [TownPlace] = []
    }

    var places: TownMapAccess? = nil
    let result: @Sendable (StreetRequest) async -> Result

    func fetch(_ area: StreetRequest) async -> StreetGraph? { await result(area).graph }
}

/// Bounded live town queries and tiled offline downloads through the shared Overpass rotation.
public struct OverpassStreets: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let maxNodes = 20_000
    private static let maxWays = 20_000
    private static let maxPlaces = 400
    private static let placeCandidatesPerGroup = 400
    private static let maxResponseBytes = 16 * 1024 * 1024
    private static let timeout: TimeInterval = 25
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 90
        return URLSession(configuration: configuration)
    }()

    private let consent: RoutePlanningConsent
    private let endpoints: OverpassEndpoints
    private let transport: OverpassEndpoints.Transport

    public init(consent: RoutePlanningConsent, session: URLSession? = nil) {
        self.consent = consent
        endpoints = .shared
        mapProviders = TownMapProviders.live
        let session = session ?? Self.session
        transport = { request, ticket in
            try await session.roadData(for: request, ticket: ticket, byteLimit: Self.maxResponseBytes)
        }
    }

    init(consent: RoutePlanningConsent, endpoints: OverpassEndpoints = OverpassEndpoints(),
         mapProviders: TownMapProviders? = nil, transport: @escaping Transport) {
        self.consent = consent
        self.endpoints = endpoints
        self.mapProviders = mapProviders
        self.transport = { request, ticket in
            guard !Task.isCancelled, ticket.check() else { throw CancellationError() }
            return try await transport(request)
        }
    }

    func lookup() -> StreetLookup? {
        guard let ticket = consent.capture() else {
            ParrotLog.write(.network, "Overpass streets consent denied", level: .warning)
            return nil
        }
        return StreetLookup(isAllowed: ticket.check, places: mapAccess(ticket), result: { area in
            guard let town = await fetch(area, ticket: ticket) else { return .init() }
            let graph = town.graph(in: area)
            guard !Task.isCancelled, ticket.check() else { return .init() }
            return .init(graph: graph, places: town.places)
        })
    }

    private let mapProviders: TownMapProviders?

    private func mapAccess(_ ticket: RoutePlanningConsent.Ticket) -> TownMapAccess? {
        mapProviders.map { TownMapAccess(providers: $0, ticket: ticket) }
    }

    func downloadLookup() -> (@Sendable (StreetRequest, @escaping TownCache.Progress) async -> RawTown?)? {
        guard let ticket = consent.capture() else { return nil }
        return { area, progress in
            guard area.center.isValid, area.radius.isFinite, (50...3_002).contains(area.radius) else { return nil }
            let box = Self.boundingBox(center: area.center, radius: area.streetRadius)
            let tiles = box.tiles(divisions: Int(ceil(area.streetRadius / 1_100)))
            let highways = Array(Set(Self.commonHighways + Self.walkHighways + Self.bikeHighways)).sorted()
            var elements: [Response.Element] = []
            var timestamp: String?
            for (index, tile) in tiles.enumerated() {
                guard let body = await query(streetBox: tile, placeBox: tile, highways: highways,
                                             ticket: ticket, download: true) else { return nil }
                elements += body.elements
                if let date = body.osm3s?.timestamp_osm_base {
                    timestamp = min(timestamp ?? date, date)
                }
                await progress(Double(index + 1) / Double(tiles.count + 1))
            }
            guard !Task.isCancelled, ticket.check() else { return nil }
            let town = Response(elements: elements, osm3s: timestamp.map(Response.Metadata.init))
                .rawTown(in: area, download: true)
            return !Task.isCancelled && ticket.check() ? town : nil
        }
    }

    private func fetch(_ area: StreetRequest, ticket: RoutePlanningConsent.Ticket) async -> RawTown? {
        guard area.center.isValid, WanderArea.radiusRange.contains(area.radius), area.mode != .drive else { return nil }
        if let start = area.startPoint, !start.isValid
            || MovementGeodesy.distance(from: area.center, to: start) > area.radius + 805 { return nil }
        let highways = Self.commonHighways + (area.mode == .walk ? Self.walkHighways : Self.bikeHighways)
        let streetBox = Self.boundingBox(center: area.center, radius: area.streetRadius, alsoCovering: area.startPoint)
        let placeBox = Self.boundingBox(center: area.center, radius: area.radius)
        guard let body = await query(streetBox: streetBox, placeBox: placeBox, highways: highways,
                                     ticket: ticket, download: false) else { return nil }
        return body.rawTown(in: area, download: false)
    }

    private func query(streetBox: Box, placeBox: Box, highways: [String],
                       ticket: RoutePlanningConsent.Ticket, download: Bool) async -> Response? {
        let highways = highways.joined(separator: "|")
        let timeout = download ? 90 : Int(Self.timeout)
        func limit(_ count: Int) -> String { download ? "" : " \(count)" }
        let services = Self.excludedServices.joined(separator: "|")
        let amenities = ["cafe", "restaurant", "fast_food", "ice_cream", "library", "pharmacy", "bench"]
        let amenityQueries = amenities.map {
            "nwr[\"amenity\"=\"\($0)\"](\(placeBox)); out center\(limit(150));"
        }.joined(separator: "\n")
        let query = """
            [out:json][timeout:\(timeout)][maxsize:67108864];
            way["highway"~"^(\(highways))$"]["area"!="yes"]["access"!~"^(private|no)$"]["service"!~"^(\(services))$"](\(streetBox))->.streets;
            .streets out body\(limit(Self.maxWays));
            node(w.streets);
            out skel\(limit(Self.maxNodes));
            \(amenityQueries)
            nwr["tourism"="museum"](\(placeBox));
            out center\(limit(150));
            nwr["shop"](\(placeBox));
            out center\(limit(Self.placeCandidatesPerGroup));
            nwr["leisure"~"^(park|garden)$"](\(placeBox))->.parks;
            .parks out center\(limit(Self.placeCandidatesPerGroup));
            .parks out bb\(limit(Self.placeCandidatesPerGroup));
            node["entrance"](\(placeBox));
            out body\(limit(1200));
            way["building"]["building"!="no"](\(placeBox));
            out geom\(limit(1200));
            """
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        var request = URLRequest(url: OverpassEndpoints.urls[0], timeoutInterval: Double(timeout))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("Parrot/0.3 (open-source location simulator)", forHTTPHeaderField: "User-Agent")
        request.httpBody = Data("data=\(encoded)".utf8)

        return await endpoints.fetch(Response.self, request: request,
            purpose: download ? "Overpass town download" : "Overpass streets",
            budget: download ? .seconds(360) : OverpassEndpoints.streetBudget, ticket: ticket, transport: transport)
    }

    private static let commonHighways = [
        "primary", "primary_link", "secondary", "secondary_link", "tertiary", "tertiary_link",
        "unclassified", "residential", "living_street", "service", "track", "path", "cycleway",
    ]
    /// Driveways, parking aisles and the like lead into yards and lots, never explore them.
    private static let excludedServices = ["driveway", "parking_aisle", "drive-through", "emergency_access", "alley"]
    private static let walkHighways = ["pedestrian", "footway", "steps"]
    private static let bikeHighways = ["pedestrian", "footway", "bridleway"]

    private struct Box: CustomStringConvertible {
        let south: Double
        let west: Double
        let north: Double
        let east: Double

        var description: String {
            let fullLongitude = east - west >= 360
            return [south, fullLongitude ? -180 : west.remainder(dividingBy: 360),
                    north, fullLongitude ? 180 : east.remainder(dividingBy: 360)]
                .map { String(format: "%.7f", locale: Locale(identifier: "en_US_POSIX"), $0) }
                .joined(separator: ",")
        }

        func tiles(divisions: Int) -> [Self] {
            let lat = (north - south) / Double(divisions)
            let lon = (east - west) / Double(divisions)
            return (0..<divisions).flatMap { row in
                (0..<divisions).map { col in
                    Self(south: south + Double(row) * lat, west: west + Double(col) * lon,
                         north: south + Double(row + 1) * lat, east: west + Double(col + 1) * lon)
                }
            }
        }
    }

    private static func boundingBox(center: Coordinate, radius: Double, alsoCovering start: Coordinate? = nil) -> Box {
        func envelope(around point: Coordinate, radius: Double) -> (south: Double, north: Double, longitudeDelta: Double) {
            let angular = radius / MovementGeodesy.earthRadius
            let latitudeDelta = angular * 180 / .pi
            let south = max(-90, point.latitude - latitudeDelta)
            let north = min(90, point.latitude + latitudeDelta)
            let longitudeDelta = south == -90 || north == 90 ? 180
                : asin(min(1, sin(angular) / cos(point.latitude * .pi / 180))) * 180 / .pi
            return (south, north, longitudeDelta)
        }
        let circle = envelope(around: center, radius: radius)
        var south = circle.south, north = circle.north
        var west = -circle.longitudeDelta, east = circle.longitudeDelta
        if let start, start.isValid {
            let departure = envelope(around: start, radius: 150)
            let longitude = (start.longitude - center.longitude).remainder(dividingBy: 360)
            south = min(south, departure.south)
            north = max(north, departure.north)
            west = min(west, longitude - departure.longitudeDelta)
            east = max(east, longitude + departure.longitudeDelta)
        }
        return Box(south: south, west: center.longitude + west, north: north, east: center.longitude + east)
    }

    private struct Response: Decodable {
        struct Element: Decodable {
            let type: String
            let id: Int64
            let lat: Double?
            let lon: Double?
            let nodes: [Int64]?
            let tags: [String: String]?
            let center: Point?
            let bounds: TownPlace.Bounds?
            let geometry: [Point]?

            struct Point: Decodable {
                let lat: Double
                let lon: Double
            }
        }
        struct Metadata: Decodable { let timestamp_osm_base: String? }
        let elements: [Element]
        let osm3s: Metadata?

        func rawTown(in area: StreetRequest, download: Bool) -> RawTown? {
            var points: [Int64: Coordinate] = [:]
            var considered = 0
            for node in elements where node.type == "node" {
                guard !Task.isCancelled else { return nil }
                guard download || considered < OverpassStreets.maxNodes else { break }
                considered += 1
                guard let lat = node.lat, let lon = node.lon else { continue }
                let point = Coordinate(latitude: lat, longitude: lon)
                if area.containsStreet(point) { points[node.id] = point }
            }
            var seenWays = Set<Int64>()
            var ways: [RawTown.Way] = []
            let relevant = Set(["highway", "name", "area", "motorroad", "foot", "bicycle", "access",
                                "service", "tunnel", "footway"])
            for way in elements where way.type == "way" {
                guard !Task.isCancelled else { return nil }
                guard download || ways.count < OverpassStreets.maxWays else { break }
                guard let nodes = way.nodes, let tags = way.tags, tags["highway"] != nil,
                      seenWays.insert(way.id).inserted else { continue }
                ways.append(RawTown.Way(id: way.id, nodes: nodes, tags: tags.filter { relevant.contains($0.key) }))
            }
            ways.sort { $0.id < $1.id }
            let buildingWays = elements.filter { $0.type == "way" && $0.geometry != nil && $0.tags?["building"] != nil }
            var seenBuildings = Set<Int64>()
            let buildings: [TownBuilding] = buildingWays.compactMap { way in
                guard let points = way.geometry, way.nodes?.first == way.nodes?.last,
                      seenBuildings.insert(way.id).inserted else { return nil }
                let outline = points.map { Coordinate(latitude: $0.lat, longitude: $0.lon) }
                guard outline.count >= 4, outline.allSatisfy(\.isValid) else { return nil }
                return TownBuilding(id: way.id, outline: Array(outline.dropLast()))
            }
            return RawTown(points: points, ways: ways,
                           places: places(in: area, buildingWays: buildingWays, download: download),
                           buildings: buildings, osmTimestamp: osm3s?.timestamp_osm_base)
        }

        private func places(in area: StreetRequest, buildingWays: [Element], download: Bool) -> [TownPlace] {
            var entrances: [Int64: Coordinate] = [:]
            for element in elements where element.type == "node" {
                guard let tags = element.tags, let entrance = tags["entrance"],
                      entrance != "no", entrance != "exit", tags["access"] != "private", tags["access"] != "no",
                      let lat = element.lat, let lon = element.lon else { continue }
                let point = Coordinate(latitude: lat, longitude: lon)
                if area.contains(point) { entrances[element.id] = point }
            }
            var buildingNodes: [Int64: [Int64]] = [:]
            for way in buildingWays { buildingNodes[way.id] = way.nodes }
            var bounds: [String: TownPlace.Bounds] = [:]
            for element in elements {
                if let envelope = element.bounds { bounds["\(element.type)/\(element.id)"] = envelope }
            }
            var seen = Set<String>()
            var groups: [TownPlace.Kind: [(place: TownPlace, distance: Double)]] = [:]
            for element in elements {
                guard let tags = element.tags, let kind = Self.placeKind(tags),
                      let lat = element.center?.lat ?? element.lat, let lon = element.center?.lon ?? element.lon,
                      tags["access"] != "private", tags["access"] != "no" else { continue }
                let key = "\(element.type)/\(element.id)"
                let coordinate = Coordinate(latitude: lat, longitude: lon)
                guard area.contains(coordinate), seen.insert(key).inserted else { continue }
                let name = tags["name"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                let entranceNodes: [Int64]
                switch element.type {
                case "node": entranceNodes = [element.id]
                case "way": entranceNodes = element.nodes ?? buildingNodes[element.id] ?? []
                default: entranceNodes = []
                }
                let entrance = kind.indoor ? entranceNodes.compactMap { entrances[$0] }.min {
                    MovementGeodesy.distance(from: coordinate, to: $0) < MovementGeodesy.distance(from: coordinate, to: $1)
                } : nil
                let place = TownPlace(coordinate: coordinate, kind: kind, name: name == "" ? nil : name,
                                      openingHours: tags["opening_hours"], bounds: bounds[key], entrance: entrance,
                                      buildingID: element.type == "way" && buildingNodes[element.id] != nil ? element.id : nil)
                groups[kind, default: []].append((place, MovementGeodesy.distance(from: area.center, to: coordinate)))
            }
            let ranked = TownPlace.Kind.allCases.compactMap { kind in
                groups[kind]?.sorted { $0.distance < $1.distance }.map(\.place)
            }
            if download { return ranked.flatMap { $0 } }
            var places: [TownPlace] = []
            // Take the nearest of each kind first so shops do not crowd out benches and parks.
            for rank in 0..<(ranked.map(\.count).max() ?? 0) {
                for group in ranked where group.indices.contains(rank) {
                    places.append(group[rank])
                    if places.count == OverpassStreets.maxPlaces { return places }
                }
            }
            return places
        }

        private static func placeKind(_ tags: [String: String]) -> TownPlace.Kind? {
            switch tags["amenity"] {
            case "cafe": return .cafe
            case "restaurant", "fast_food": return .restaurant
            case "ice_cream": return .iceCream
            case "library": return .library
            case "pharmacy": return .pharmacy
            case "bench": return .bench
            default: break
            }
            if tags["leisure"] == "park" || tags["leisure"] == "garden" { return .park }
            if tags["tourism"] == "museum" { return .museum }
            switch tags["shop"] {
            case "bakery": return .bakery
            case "ice_cream": return .iceCream
            case "chemist", "pharmacy": return .pharmacy
            case nil, "no", "vacant": return nil
            default: return .shop
            }
        }

    }

    struct RawTown: Codable, Sendable {
        struct Way: Codable, Sendable {
            let id: Int64
            let nodes: [Int64]
            let tags: [String: String]
        }

        let points: [Int64: Coordinate]
        let ways: [Way]
        let places: [TownPlace]
        let buildings: [TownBuilding]
        let osmTimestamp: String?

        func graph(in area: StreetRequest) -> StreetGraph? {
            var builder = StreetGraph.Builder()
            var ids: [Int64: Int] = [:]
            for way in ways {
                guard !Task.isCancelled else { return nil }
                let tags = way.tags
                guard let kind = Self.roadKind(tags, mode: area.mode) else {
                    continue
                }
                let name = tags["name"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                var previous: Int?
                for id in way.nodes {
                    guard let point = points[id], area.containsStreet(point) else { previous = nil; continue }
                    let node: Int
                    if let known = ids[id] {
                        node = known
                    } else {
                        node = builder.node(point)
                        ids[id] = node
                    }
                    if let previous {
                        let highway = tags["highway"] ?? ""
                        let road = highway.replacingOccurrences(of: "_link", with: "")
                        builder.connect(previous, node, name: name == "" ? nil : name, kind: kind,
                                        drawn: false, walkingCost: Self.walkingCost(road),
                                        busyRoad: ["primary", "secondary", "tertiary"].contains(road),
                                        parkTrail: ["footway", "path", "pedestrian", "steps"].contains(road)
                                            && tags["footway"] != "sidewalk")
                    }
                    previous = node
                }
            }
            let graph = builder.build(places: places.filter { area.contains($0.coordinate) },
                                      buildings: buildings)
            return graph.edges.isEmpty ? nil : graph
        }

        private static func walkingCost(_ highway: String) -> Double {
            switch highway {
            case "footway", "pedestrian", "living_street", "residential": 1
            case "tertiary", "unclassified", "cycleway": 1.2
            case "primary", "secondary": 1.65
            case "service", "steps": 2
            case "path", "bridleway": 2.6
            case "track": 3.2
            default: 1.2
            }
        }

        private static func roadKind(_ tags: [String: String], mode: TravelMode) -> RoadKind? {
            guard let highway = tags["highway"],
                  (OverpassStreets.commonHighways + (mode == .walk ? OverpassStreets.walkHighways : OverpassStreets.bikeHighways))
                    .contains(highway), tags["area"] != "yes", tags["motorroad"] != "yes" else { return nil }
            let modeAccess = tags[mode == .walk ? "foot" : "bicycle"]
            if tags["access"] == "private" || tags["access"] == "no" { return nil }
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
