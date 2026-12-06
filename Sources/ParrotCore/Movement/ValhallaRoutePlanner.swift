import Foundation
import os

public struct StraightLineRoutePlanner: RoutePlanner {
    public init() {}

    public func plan(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute {
        let points = try validWaypoints(waypoints)
        return try makeRoute(
            mode: mode, waypoints: points, shape: points, segments: [], source: .straightLine
        )
    }
}

private let maximumRoutePoints = 50_000
private let maximumRouteDistance = 2_000_000.0

private func checkPlanningCancellation() throws(ParrotError) {
    guard !Task.isCancelled else {
        throw ParrotError(code: "cancelled", message: "Route planning was cancelled.")
    }
}

private func validWaypoints(_ waypoints: [Coordinate]) throws(ParrotError) -> [Coordinate] {
    var points: [Coordinate] = []
    var distance = 0.0
    for point in waypoints {
        try checkPlanningCancellation()
        guard point.isValid else { continue }
        if let previous = points.last {
            distance += MovementGeodesy.distance(from: previous, to: point)
        }
        guard points.count < maximumRoutePoints, distance <= maximumRouteDistance else {
            throw routeTooLong
        }
        points.append(point)
    }
    try checkPlanningCancellation()
    guard points.count >= 2 else {
        throw ParrotError(code: "invalid_route", message: "A route needs at least two valid waypoints.")
    }
    return points
}

private let routeTooLong = ParrotError(code: "invalid_route", message:
    "This route is too long or has too many points. Try closer stops or split it into shorter routes.")

/// Shared by the settings model and every planner that sends coordinates to road services.
public final class RoutePlanningConsent: Sendable {
    private struct State {
        var allowed = false
        var generation: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func setAllowed(_ allowed: Bool) {
        state.withLock { state in
            if state.allowed && !allowed { state.generation += 1 }
            state.allowed = allowed
        }
    }

    fileprivate var allowedGeneration: UInt64? {
        state.withLock { $0.allowed ? $0.generation : nil }
    }

    fileprivate func allows(_ generation: UInt64?) -> Bool {
        state.withLock { $0.allowed && $0.generation == generation }
    }
}

public struct ValhallaRoutePlanner: RoutePlanner {
    private let baseURL: URL
    private let session: URLSession
    private let usesMPH: Bool
    private let stopSigns: OverpassStopSigns
    private let consent: RoutePlanningConsent?
    private let isAllowed: @Sendable () -> Bool

    private static let routingSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    public init(baseURL: URL = URL(string: "https://valhalla1.openstreetmap.de")!,
                session: URLSession? = nil, locale: Locale = .current,
                overpassURL: URL = URL(string: "https://overpass-api.de/api/interpreter")!,
                isAllowed: @escaping @Sendable () -> Bool = { true }) {
        self.init(baseURL: baseURL, session: session, locale: locale, overpassURL: overpassURL,
                  consent: nil, isAllowed: isAllowed)
    }

    public init(baseURL: URL = URL(string: "https://valhalla1.openstreetmap.de")!,
                session: URLSession? = nil, locale: Locale = .current,
                overpassURL: URL = URL(string: "https://overpass-api.de/api/interpreter")!,
                consent: RoutePlanningConsent) {
        self.init(baseURL: baseURL, session: session, locale: locale, overpassURL: overpassURL,
                  consent: consent, isAllowed: { true })
    }

    private init(baseURL: URL, session: URLSession?, locale: Locale, overpassURL: URL,
                 consent: RoutePlanningConsent?, isAllowed: @escaping @Sendable () -> Bool) {
        self.baseURL = baseURL
        self.session = session ?? Self.routingSession
        usesMPH = locale.measurementSystem != .metric
        stopSigns = OverpassStopSigns(url: overpassURL, session: session)
        self.consent = consent
        self.isAllowed = isAllowed
    }

    public func plan(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute {
        let generation = consent?.allowedGeneration
        let points = try validWaypoints(waypoints)
        // Once a request is denied, keep this plan offline even if consent changes again.
        let denied = OSAllocatedUnfairLock(initialState: false)
        let allowsRequest: @Sendable () -> Bool = {
            denied.withLock { denied in
                if !denied { denied = !(consent?.allows(generation) ?? true) || !isAllowed() }
                return !denied
            }
        }
        let trip = await fetchTrip(mode: mode, points: points, isAllowed: allowsRequest)
        try checkPlanningCancellation()
        if let trip, allowsRequest(), let routed = try roadRoute(trip: trip, mode: mode, waypoints: points) {
            async let trace = fetchTrace(mode: mode, shape: routed.shape, isAllowed: allowsRequest)
            async let stops = mode == .walk ? [] : stopSigns.fetch(around: routed.shape, isAllowed: allowsRequest)
            let (attributes, nodes) = await (trace, stops)
            try checkPlanningCancellation()
            if allowsRequest() {
                let enriched = attributes?.enrich(routed.route, routedShape: routed.shape, usesMPH: usesMPH,
                                                  pointLimit: maximumRoutePoints)
                let route = StopSignMatching.insert(nodes, into: enriched?.route ?? routed.route,
                                                    traceEdges: enriched?.edges ?? [], roadSpan: routed.roadSpan,
                                                    pointLimit: maximumRoutePoints)
                try checkPlanningCancellation()
                if allowsRequest() { return route }
            }
        }
        return try makeRoute(mode: mode, waypoints: points, shape: points, segments: [], source: .straightLine)
    }

    private func fetchTrip(
        mode: TravelMode, points: [Coordinate], isAllowed: @Sendable () -> Bool
    ) async -> RouteResponse.Trip? {
        let response: RouteResponse? = await post("route", body: RouteRequest(mode: mode, waypoints: points),
                                                   isAllowed: isAllowed)
        return response?.trip
    }

    private func fetchTrace(
        mode: TravelMode, shape: [Coordinate], isAllowed: @escaping @Sendable () -> Bool
    ) async -> ValhallaTraceAttributes? {
        guard !Task.isCancelled else { return nil }
        let body = ValhallaTraceRequest(mode: mode, encoded_polyline: Polyline6.encode(shape))
        return await withTaskGroup(of: ValhallaTraceAttributes?.self) { group in
            group.addTask { await post("trace_attributes", body: body, isAllowed: isAllowed) }
            group.addTask {
                try? await Task.sleep(for: .seconds(10))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func post<Response: Decodable>(
        _ endpoint: String, body: some Encodable, isAllowed: @Sendable () -> Bool
    ) async -> Response? {
        do {
            var request = URLRequest(url: baseURL.appendingPathComponent(endpoint), timeoutInterval: 10)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Parrot/0.2 (open-source location simulator)", forHTTPHeaderField: "User-Agent")
            request.httpBody = try JSONEncoder().encode(body)
            guard !Task.isCancelled, isAllowed() else { return nil }
            let (data, response) = try await session.data(for: request, delegate: RejectRedirects())
            guard !Task.isCancelled, (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            return nil
        }
    }

    private func roadRoute(
        trip: RouteResponse.Trip, mode: TravelMode, waypoints: [Coordinate]
    ) throws(ParrotError) -> (route: PlannedRoute, shape: [Coordinate], roadSpan: ClosedRange<Double>)? {
        guard trip.status == nil || trip.status == 0 else { return nil }
        var shape: [Coordinate] = []
        var segments: [RouteSegment] = []
        for leg in trip.legs {
            try checkPlanningCancellation()
            let remaining = maximumRoutePoints - shape.count
            let decoded = Polyline6.decode(leg.shape, limit: remaining + 1)
            try checkPlanningCancellation()
            guard let points = decoded, let first = points.first, points.count >= 2 else { return nil }
            if let last = shape.last, MovementGeodesy.distance(from: last, to: first) > 1.5 {
                return nil
            }
            let joinsPreviousLeg = shape.last == first
            guard points.count - (joinsPreviousLeg ? 1 : 0) <= remaining else { return nil }
            let offset = shape.count - (joinsPreviousLeg ? 1 : 0)
            shape.append(contentsOf: points.dropFirst(joinsPreviousLeg ? 1 : 0))
            for maneuver in leg.maneuvers ?? [] {
                try checkPlanningCancellation()
                guard maneuver.beginShapeIndex >= 0, maneuver.endShapeIndex < points.count,
                      maneuver.beginShapeIndex <= maneuver.endShapeIndex else { continue }
                segments.append(RouteSegment(
                    startIndex: offset + maneuver.beginShapeIndex,
                    endIndex: offset + maneuver.endShapeIndex,
                    typicalSpeedMps: maneuver.speed, roadKind: maneuver.roadKind(for: mode)
                ))
            }
        }
        guard let first = shape.first, let last = shape.last,
              let start = waypoints.first, let end = waypoints.last else { return nil }

        let routedShape = shape

        // Preserve the routed geometry when Valhalla snaps a waypoint to a distant road.
        // A difference within polyline6 rounding precision needs no connector.
        let snappedStart = MovementGeodesy.distance(from: start, to: first) <= 0.1
        let snappedFinish = MovementGeodesy.distance(from: last, to: end) <= 0.1
        if snappedStart {
            shape[0] = start
        } else {
            shape.insert(start, at: 0)
            for index in segments.indices {
                try checkPlanningCancellation()
                segments[index].startIndex += 1
                segments[index].endIndex += 1
            }
        }
        if snappedFinish {
            shape[shape.count - 1] = end
        } else {
            shape.append(end)
        }

        guard shape.count <= maximumRoutePoints else { return nil }
        let route = try makeRoute(mode: mode, waypoints: waypoints, shape: shape, segments: segments, source: .roads)
        let startConnector = snappedStart ? 0 : MovementGeodesy.distance(from: start, to: first)
        let endConnector = snappedFinish ? 0 : MovementGeodesy.distance(from: last, to: end)
        return (route, routedShape, startConnector...max(startConnector, route.distanceMeters - endConnector))
    }
}

private func makeRoute(
    mode: TravelMode, waypoints: [Coordinate], shape: [Coordinate], segments: [RouteSegment], source: RouteSource
) throws(ParrotError) -> PlannedRoute {
    var distances = [0.0]
    var total = 0.0
    for (start, end) in zip(shape, shape.dropFirst()) {
        try checkPlanningCancellation()
        total += MovementGeodesy.distance(from: start, to: end)
        guard total <= maximumRouteDistance else { throw routeTooLong }
        distances.append(total)
    }

    var extraPoints = maximumRoutePoints - shape.count
    // Each leg adds fewer interior points than its distance divided by the spacing.
    let spacing = max(10, total / Double(max(1, extraPoints)))
    var path = [shape[0]]
    var densifiedIndices = [0]
    for index in 1..<shape.count {
        try checkPlanningCancellation()
        let start = shape[index - 1]
        let end = shape[index]
        let distance = distances[index] - distances[index - 1]
        let interiorPoints = min(extraPoints, max(0, Int(ceil(distance / spacing)) - 1))
        if interiorPoints > 0 {
            let bearing = MovementGeodesy.bearing(from: start, to: end)
            for step in 1...interiorPoints {
                try checkPlanningCancellation()
                path.append(MovementGeodesy.destination(
                    from: start, bearing: bearing, distance: distance * Double(step) / Double(interiorPoints + 1)
                ))
            }
            extraPoints -= interiorPoints
        }
        path.append(end)
        densifiedIndices.append(path.count - 1)
    }

    var denseSegments: [RouteSegment] = []
    var duration = 0.0
    var coveredIndex = 0
    func appendSegment(through end: Int, maneuver: RouteSegment? = nil) {
        guard end > coveredIndex || (maneuver != nil && end == coveredIndex) else { return }
        let distance = distances[end] - distances[coveredIndex]
        let usableSpeed: Double? = maneuver?.typicalSpeedMps.flatMap { value in
            // Keep the total representable as a Duration even if the server returns an extreme speed.
            value > 0 && distance / value < Double(Int64.max) / Double(maximumRoutePoints) ? value : nil
        }
        let speedLimit = mode == .drive ? usableSpeed.map { min(36, max(8, $0 / 0.85)) } : nil
        denseSegments.append(RouteSegment(
            startIndex: densifiedIndices[coveredIndex], endIndex: densifiedIndices[end],
            typicalSpeedMps: usableSpeed, speedLimitMps: speedLimit, roadKind: maneuver?.roadKind ?? .unknown
        ))
        duration += distance / (usableSpeed ?? mode.defaultSpeedMps)
        coveredIndex = end
    }
    for segment in segments.sorted(by: { $0.startIndex < $1.startIndex }) {
        try checkPlanningCancellation()
        appendSegment(through: segment.startIndex)
        appendSegment(through: segment.endIndex, maneuver: segment)
    }
    appendSegment(through: shape.count - 1)
    try checkPlanningCancellation()

    return PlannedRoute(
        mode: mode, waypoints: waypoints, path: path, segments: denseSegments,
        distanceMeters: total, expectedDuration: duration, source: source
    )
}

final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private struct RouteRequest: Encodable {
    struct Location: Encodable {
        let lat: Double
        let lon: Double
        let type: String
    }

    let locations: [Location]
    let costing: String
    let costing_options: [String: [String: String]]?
    let units = "kilometers"
    let shape_format = "polyline6"

    init(mode: TravelMode, waypoints: [Coordinate]) {
        locations = waypoints.enumerated().map { index, point in
            Location(
                lat: point.latitude, lon: point.longitude,
                type: index == 0 || index == waypoints.count - 1 ? "break" : "through"
            )
        }
        costing = mode.valhallaCosting
        costing_options = mode.valhallaCostingOptions
    }
}

private struct RouteResponse: Decodable {
    struct Trip: Decodable {
        let status: Int?
        let legs: [Leg]
    }

    struct Leg: Decodable {
        let shape: String
        let maneuvers: [Maneuver]?
    }

    struct Maneuver: Decodable {
        let beginShapeIndex: Int
        let endShapeIndex: Int
        let length: Double
        let time: Double
        let highway: Bool?
        let ferry: Bool?
        let rough: Bool?
        let tunnel: Bool?
        let unpaved: Bool?
        let travelType: String?
        let roadClass: String?
        let use: String?
        let surface: String?

        enum CodingKeys: String, CodingKey {
            case beginShapeIndex = "begin_shape_index"
            case endShapeIndex = "end_shape_index"
            case length, time, highway, ferry, rough, tunnel, unpaved, use, surface
            case travelType = "travel_type"
            case roadClass = "road_class"
        }

        func roadKind(for mode: TravelMode) -> RoadKind {
            let kinds = [travelType, roadClass, use].compactMap { $0?.lowercased() }
            if tunnel == true || kinds.contains("tunnel") { return .tunnel }
            if ferry == true || kinds.contains("ferry") || kinds.contains("rail_ferry") { return .ferry }
            if rough == true || unpaved == true || kinds.contains("track") ||
                ["unpaved", "gravel", "dirt", "ground", "path", "impassable"].contains(surface?.lowercased() ?? "") {
                return .track
            }
            if highway == true || kinds.contains("motorway") { return .highway }
            if mode != .drive {
                let paths = ["footway", "footpath", "pedestrian", "path", "cycleway", "steps", "bridleway", "trail"]
                return kinds.contains(where: paths.contains) ? .footpath : .unknown
            }
            guard let speed, speed > 0 else { return .unknown }
            if speed >= 22 { return .highway }
            return speed < 14 ? .urbanStreet : .ruralRoad
        }

        var speed: Double? {
            guard time > 0 else { return nil }
            let speed = length * 1_000 / time
            return speed.isFinite && speed >= 0 ? speed : nil
        }
    }

    let trip: Trip
}
