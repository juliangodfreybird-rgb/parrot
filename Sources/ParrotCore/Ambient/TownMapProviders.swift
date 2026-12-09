import Foundation

protocol WalkingDirectionsProvider: Sendable {
    func walkingPath(from: Coordinate, to: Coordinate, ticket: RoutePlanningConsent.Ticket) async throws -> [Coordinate]
}

protocol PlacesProvider: Sendable {
    func places(in area: StreetRequest, ticket: RoutePlanningConsent.Ticket) async throws -> [TownPlace]
}

enum TownMapError: Error {
    case throttled
}

struct TownMapProviders: Sendable {
    let directions: any WalkingDirectionsProvider
    let places: any PlacesProvider

    static var live: Self? {
        #if canImport(MapKit)
        let mapKit = AppleTownMaps()
        return Self(directions: mapKit, places: mapKit)
        #else
        return nil
        #endif
    }
}

struct TownMapAccess: Sendable {
    let providers: TownMapProviders
    let ticket: RoutePlanningConsent.Ticket

    func places(in area: StreetRequest) async -> [TownPlace] {
        guard ticket.check(), !Task.isCancelled else { return [] }
        let started = ContinuousClock.now
        do {
            let results = try await providers.places.places(in: area, ticket: ticket)
            let places = results.filter { area.contains($0.coordinate) }
            ParrotLog.write(.network, "provider=Apple MapKit town POIs duration=\(started.duration(to: .now)) count=\(places.count)")
            return !Task.isCancelled && ticket.check() ? places : []
        } catch {
            ParrotLog.failure(.network, "provider=Apple MapKit town POIs duration=\(started.duration(to: .now)) count=0", error)
            return []
        }
    }
}

actor TownDirections {
    struct Leg: Hashable, Sendable {
        let from: Coordinate
        let to: Coordinate
    }

    private let access: TownMapAccess
    private let now: @Sendable () -> Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private var cache: [Leg: [Coordinate]] = [:]
    private var order: [Leg] = []
    private var retryAt: Duration?
    private var throttleCount = 0

    init(access: TownMapAccess, now: (@Sendable () -> Duration)? = nil,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.access = access
        let origin = ContinuousClock.now
        self.now = now ?? { origin.duration(to: .now) }
        self.sleep = sleep
    }

    /// One request per leg. A throttled leg keeps the walker waiting before
    /// another request can be sent. Cache is bounded and lives only for the outing.
    func path(for leg: Leg) async -> [Coordinate]? {
        guard access.ticket.check(), !Task.isCancelled else { return nil }
        if let points = cache[leg] { return points }
        if let retryAt, retryAt > now() {
            do { try await sleep(retryAt - now()) }
            catch { return nil }
        }
        guard access.ticket.check(), !Task.isCancelled else { return nil }
        let started = ContinuousClock.now
        do {
            let points = try await access.providers.directions.walkingPath(from: leg.from, to: leg.to, ticket: access.ticket)
            ParrotLog.write(.network, "provider=Apple MapKit walking directions duration=\(started.duration(to: .now)) count=\(points.count >= 2 ? 1 : 0) vertices=\(points.count)")
            guard access.ticket.check(), !Task.isCancelled else { return nil }
            throttleCount = 0
            retryAt = nil
            guard points.count >= 2, points.allSatisfy(\.isValid) else {
                retryAt = now() + .seconds(5)
                return nil
            }
            if order.count >= 32 { cache.removeValue(forKey: order.removeFirst()) }
            order.append(leg)
            cache[leg] = points
            return points
        } catch {
            ParrotLog.failure(.network, "provider=Apple MapKit walking directions duration=\(started.duration(to: .now)) count=0", error)
            if case TownMapError.throttled = error {
                let seconds = [30, 60, 120][min(throttleCount, 2)]
                retryAt = now() + .seconds(seconds)
                throttleCount = min(throttleCount + 1, 2)
                ParrotLog.write(.network, "provider=Apple MapKit walking directions throttled backoffSeconds=\(seconds)", level: .warning)
            } else {
                retryAt = now() + .seconds(5)
            }
            return nil
        }
    }
}

extension TownPlace {
    /// Keep the OSM record, which can carry hours, a mapped entrance and a building outline.
    static func merging(osm: [Self], apple: [Self]) -> [Self] {
        var result = osm
        var names = osm.map { normalizedName($0.name) }
        for place in apple {
            let name = normalizedName(place.name)
            let duplicate = result.indices.contains { index in
                guard let name, let other = names[index],
                      MovementGeodesy.distance(from: result[index].coordinate, to: place.coordinate) <= 40 else { return false }
                if name == other { return true }
                let shorter = min(name.count, other.count)
                return shorter >= 5 && (name.hasPrefix(other + " ") || other.hasPrefix(name + " "))
            }
            if !duplicate {
                result.append(place)
                names.append(name)
            }
        }
        return result
    }

    private static func normalizedName(_ name: String?) -> String? {
        guard let name else { return nil }
        let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let words = folded.split { !$0.isLetter && !$0.isNumber }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }
}

#if canImport(MapKit)
@preconcurrency import MapKit

private struct AppleTownMaps: WalkingDirectionsProvider, PlacesProvider {
    private static let categories: [MKPointOfInterestCategory: TownPlace.Kind] = [
        .cafe: .cafe, .restaurant: .restaurant, .bakery: .bakery, .store: .shop,
        .park: .park, .library: .library, .pharmacy: .pharmacy, .foodMarket: .shop, .museum: .museum,
    ]

    func places(in area: StreetRequest, ticket: RoutePlanningConsent.Ticket) async throws -> [TownPlace] {
        let request = MKLocalPointsOfInterestRequest(center: location(area.center),
                                                    radius: min(area.radius, MKLocalPointsOfInterestRequest.maxRadius))
        request.pointOfInterestFilter = MKPointOfInterestFilter(including: Array(Self.categories.keys))
        let search = MKLocalSearch(request: request)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let submitted = ticket.withConsent {
                    guard !Task.isCancelled else { return false }
                    search.start { response, error in
                        if let error { continuation.resume(throwing: error); return }
                        let places = response?.mapItems.compactMap { item -> TownPlace? in
                            guard let category = item.pointOfInterestCategory, let kind = Self.categories[category] else { return nil }
                            return TownPlace(coordinate: coordinate(item.placemark.coordinate), kind: kind, name: item.name)
                        } ?? []
                        continuation.resume(returning: places)
                    }
                    return true
                }
                if submitted != true { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: { search.cancel() }
    }

    func walkingPath(from: Coordinate, to: Coordinate, ticket: RoutePlanningConsent.Ticket) async throws -> [Coordinate] {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: location(from)))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: location(to)))
        request.transportType = .walking
        let directions = MKDirections(request: request)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let submitted = ticket.withConsent {
                    guard !Task.isCancelled else { return false }
                    directions.calculate { response, error in
                        if let error {
                            let failure = (error as? MKError)?.code == .loadingThrottled ? TownMapError.throttled : error
                            continuation.resume(throwing: failure)
                            return
                        }
                        guard let line = response?.routes.first?.polyline else {
                            continuation.resume(returning: [])
                            return
                        }
                        var points = Array(repeating: CLLocationCoordinate2D(), count: line.pointCount)
                        line.getCoordinates(&points, range: NSRange(location: 0, length: points.count))
                        continuation.resume(returning: points.map(coordinate))
                    }
                    return true
                }
                if submitted != true { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: { directions.cancel() }
    }

    private func location(_ point: Coordinate) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude)
    }

    private func coordinate(_ point: CLLocationCoordinate2D) -> Coordinate {
        Coordinate(latitude: point.latitude, longitude: point.longitude)
    }
}
#endif
