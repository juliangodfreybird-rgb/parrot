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
        var result = osm.filter { Self.allowsStopName($0.name) }
        var names = result.map { normalizedName($0.name) }
        for place in apple where Self.allowsStopName(place.name) && Self.appleKinds.contains(place.kind) {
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

    private static let appleKinds: Set<Kind> = [
        .cafe, .restaurant, .bakery, .shop, .park, .library, .pharmacy, .museum,
    ]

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

    private enum RequestKind: Hashable { case places, directions }

    private actor Requests {
        private var active: Set<RequestKind> = []
        private var next: [RequestKind: ContinuousClock.Instant] = [:]
        private var throttleUntil: ContinuousClock.Instant?
        private var throttleCounts: [RequestKind: Int] = [:]

        func run<Value: Sendable>(_ kind: RequestKind, ticket: RoutePlanningConsent.Ticket,
                                  operation: @Sendable () async throws -> Value) async throws -> Value {
            guard ticket.check(), active.insert(kind).inserted else { throw CancellationError() }
            defer { active.remove(kind) }
            while let ready = [next[kind], throttleUntil].compactMap({ $0 }).max(), ready > .now {
                try await Task.sleep(until: ready, clock: .continuous)
            }
            try Task.checkCancellation()
            guard ticket.check() else { throw CancellationError() }
            next[kind] = .now + .seconds(15)
            do {
                let result = try await operation()
                throttleCounts[kind] = nil
                return result
            } catch {
                if (error as? MKError)?.code == .loadingThrottled {
                    let count = throttleCounts[kind, default: 0]
                    let retryAt = ContinuousClock.now + .seconds([30, 60, 120][count])
                    throttleUntil = max(throttleUntil ?? retryAt, retryAt)
                    throttleCounts[kind] = min(2, count + 1)
                    throw TownMapError.throttled
                }
                throw error
            }
        }
    }

    private static let requests = Requests()

    func places(in area: StreetRequest, ticket: RoutePlanningConsent.Ticket) async throws -> [TownPlace] {
        try await Self.requests.run(.places, ticket: ticket) {
            let request = MKLocalPointsOfInterestRequest(center: location(area.center),
                                                        radius: min(area.radius, MKLocalPointsOfInterestRequest.maxRadius))
            request.pointOfInterestFilter = MKPointOfInterestFilter(including: Array(Self.categories.keys))
            let search = MKLocalSearch(request: request)
            return try await Self.perform(ticket: ticket, cancel: { search.cancel() }) { complete in
                search.start { response, error in
                    if let error { complete(.failure(error)); return }
                    let places = response?.mapItems.prefix(400).compactMap { item -> TownPlace? in
                        guard let category = item.pointOfInterestCategory, let kind = Self.categories[category],
                              TownPlace.allowsStopName(item.name) else { return nil }
                        return TownPlace(coordinate: coordinate(item.placemark.coordinate), kind: kind, name: item.name)
                    } ?? []
                    complete(.success(places))
                }
            }
        }
    }

    func walkingPath(from: Coordinate, to: Coordinate, ticket: RoutePlanningConsent.Ticket) async throws -> [Coordinate] {
        try await Self.requests.run(.directions, ticket: ticket) {
            let request = MKDirections.Request()
            request.source = MKMapItem(placemark: MKPlacemark(coordinate: location(from)))
            request.destination = MKMapItem(placemark: MKPlacemark(coordinate: location(to)))
            request.transportType = .walking
            let directions = MKDirections(request: request)
            return try await Self.perform(ticket: ticket, cancel: { directions.cancel() }) { complete in
                directions.calculate { response, error in
                    if let error { complete(.failure(error)); return }
                    guard let line = response?.routes.first?.polyline, (2...20_000).contains(line.pointCount) else {
                        complete(.success([]))
                        return
                    }
                    var points = Array(repeating: CLLocationCoordinate2D(), count: line.pointCount)
                    line.getCoordinates(&points, range: NSRange(location: 0, length: points.count))
                    complete(.success(points.map(coordinate)))
                }
            }
        }
    }

    private static func perform<Value: Sendable>(
        ticket: RoutePlanningConsent.Ticket, cancel: @escaping @Sendable () -> Void,
        start: @escaping @Sendable (@escaping @Sendable (Result<Value, any Error>) -> Void) -> Void
    ) async throws -> Value {
        let pending = MapCompletion<Value>()
        return try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        pending.start(continuation, ticket: ticket, request: start)
                    }
                } onCancel: {
                    pending.cancel(cancel)
                }
            }
            group.addTask {
                let deadline = ContinuousClock.now + .seconds(20)
                while ticket.check(), .now < deadline {
                    try await Task.sleep(until: min(deadline, .now + .milliseconds(250)), clock: .continuous)
                }
                if !ticket.check() { throw CancellationError() }
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func location(_ point: Coordinate) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude)
    }

    private func coordinate(_ point: CLLocationCoordinate2D) -> Coordinate {
        Coordinate(latitude: point.latitude, longitude: point.longitude)
    }
}

/// Cancellation releases the waiter even if MapKit never calls back.
private final class MapCompletion<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?
    private var cancelled = false

    func start(_ continuation: CheckedContinuation<Value, any Error>, ticket: RoutePlanningConsent.Ticket,
               request: @Sendable (@escaping @Sendable (Result<Value, any Error>) -> Void) -> Void) {
        let submitted = lock.withLock {
            guard !cancelled, !Task.isCancelled else { return false }
            self.continuation = continuation
            let allowed = ticket.withConsent {
                request { result in
                    // Schedule completion outside the submission and consent locks.
                    Task { self.takeContinuation()?.resume(with: result) }
                }
                return true
            }
            if allowed != true { self.continuation = nil }
            return allowed == true
        }
        if !submitted { continuation.resume(throwing: CancellationError()) }
    }

    func cancel(_ cancelRequest: () -> Void) {
        let continuation = lock.withLock {
            cancelled = true
            defer { self.continuation = nil }
            return self.continuation
        }
        guard let continuation else { return }
        cancelRequest()
        continuation.resume(throwing: CancellationError())
    }

    private func takeContinuation() -> CheckedContinuation<Value, any Error>? {
        lock.withLock {
            defer { continuation = nil }
            return continuation
        }
    }
}
#endif
