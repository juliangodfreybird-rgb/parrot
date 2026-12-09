import Foundation

final class TownWander: AmbientSource {
    private struct Stop {
        let place: TownPlace
        let node: Int
        let doorstep: Coordinate
        var indoors = false
        let minutes: ClosedRange<Double>
        let weight: Double
        let hours: TownOpeningHours
    }

    private struct StreetLeg {
        let from: Coordinate
        let to: Coordinate
        let edge: Int
        let speed: Double?

        init(from: Coordinate, to: Coordinate, edge: Int, speed: Double? = nil) {
            self.from = from
            self.to = to
            self.edge = edge
            self.speed = speed
        }

        var length: Double { MovementGeodesy.distance(from: from, to: to) }
        var reversed: Self { Self(from: to, to: from, edge: edge) }

        func point(at distance: Double) -> Coordinate {
            if distance <= 0 { return from }
            if distance >= length { return to }
            return MovementGeodesy.destination(from: from,
                bearing: MovementGeodesy.bearing(from: from, to: to), distance: distance)
        }
    }

    private struct Visit {
        let stop: Int
        let until: Double
        var trail: [StreetLeg]
    }

    private enum Movement {
        case street, entering(Int), leaving, park, appleLeg
    }

    let request: StreetRequest
    let start: Date
    private let preservingStart: Bool
    private let calendar: Calendar
    private let favorites: [FavoriteSpot]
    private let pace: Double
    private let seed: UInt64
    private let signal: SignalLevel?
    private var settings: MovementSettings
    private var random: SplitMix64
    private var motion: AmbientMotion
    private var graph: StreetGraph?
    private var pending: (StreetGraph, StreetGraph.Snap)?
    private var node = 0
    private var startingEdge: Int?
    private var continuingEdge: Int?
    private var previousEdge: Int?
    private var insideNodes: [Int] = []
    private var insideSet: Set<Int> = []
    private var stops: [Stop] = []
    private var windows: TownCoordinateIndex
    private var history = TownVisitHistory()
    private var exploredEdges: [Int: Int] = [:]
    private var storefrontCounts: [Int: Int] = [:]
    private var explorationTarget: Coordinate?
    private var explorationSeconds = 0.0
    private var approachSeconds = 0.0
    private var exploreUntil = 0.0
    private var shortNetwork = false
    private var enteringCircle = false
    private var osmPlaces: [TownPlace] = []
    private var applePlaces: [TownPlace] = []
    private var fallback = false
    private var appleLeg: TownDirections.Leg?
    private var applePath: [Coordinate]?
    private var fallbackRetryAt = 0.0
    private var consecutiveLegFailures = 0
    private var startedApplePath = false
    private var lastExploreBearing: Double?
    private var destination: Int?
    private var route: ArraySlice<Int> = []
    private var visit: Visit?
    private var movement: Movement?
    private var crossingUntil: Double?
    private var waitAtEnd = false
    private var cooldown: [Int: Double] = [:]
    private var clock = 0.0
    private var walkingUntilTurnaround: Double
    private var walked: [StreetLeg] = []
    private var nextWindow = 0.0
    private var streetSpans: [(end: Double, name: String?)] = []
    private var span = 0
    private var distanceBase = 0.0

    init(area: WanderArea, settings: MovementSettings, seed: UInt64, start: Date,
         signal: SignalLevel?, timeZone: TimeZone? = nil, preservingStart: Bool = false) throws(ParrotError) {
        guard area.center.isValid else {
            throw ParrotLog.recorded(.wander, code: "wander_bad_area", message: "Pick a valid spot on the map to wander around.")
        }
        let range = WanderArea.radiusRange
        let radius = area.radiusMeters.isFinite
            ? min(range.upperBound, max(range.lowerBound, area.radiusMeters)) : range.lowerBound
        if let point = area.startPoint,
           !point.isValid || MovementGeodesy.distance(from: area.center, to: point) > radius + 805 {
            throw ParrotLog.recorded(.wander, code: "wander_start_too_far", message:
                "Choose a starting point within half a mile of the Wander circle.")
        }

        let request = StreetRequest(center: area.center, radius: radius, mode: area.mode, startPoint: area.startPoint)
        self.request = request
        self.preservingStart = preservingStart
        windows = TownCoordinateIndex(frame: WanderPlane(origin: area.center))
        favorites = area.favorites.filter { request.contains($0.coordinate) }
        self.settings = settings
        self.start = start
        self.signal = signal
        self.seed = seed ^ 0x1234_5678
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone ?? TownTimeZone.at(area.center)
        self.calendar = calendar
        var rng = SplitMix64(state: seed ^ 0x57414E4445520001)
        pace = area.mode == .bike ? rng.uniform(in: 3.5...5) : rng.uniform(in: 0.85...1.15)
        walkingUntilTurnaround = rng.uniform(in: 1_800...3_600)
        random = rng
        motion = AmbientMotion(mode: area.mode, at: area.startPoint ?? area.center,
                               settings: settings, seed: self.seed, signal: signal)
        motion.useCalmRefixes()
    }

    var isAwaitingStreets: Bool { graph == nil && !fallback }
    var hasAdoptedStreets: Bool { graph != nil || startedApplePath }
    var walkingDirectionsExhausted: Bool { consecutiveLegFailures >= 4 }

    func useApplePlaces(_ places: [TownPlace]) {
        applePlaces = places
        storefrontCounts.removeAll()
        if let graph {
            let merged = TownPlace.merging(osm: osmPlaces, apple: places)
            addStreetStops(Array(merged.dropFirst(osmPlaces.count)), in: graph)
        } else if fallback {
            addFallbackStops(Array(TownPlace.merging(osm: osmPlaces, apple: places).dropFirst(osmPlaces.count)))
        }
    }

    func useWalkingDirections(osm: [TownPlace]) {
        guard isAwaitingStreets else { return }
        osmPlaces = osm.filter { TownPlace.allowsStopName($0.name) }
        fallback = true
        addFallbackStops(TownPlace.merging(osm: osmPlaces, apple: applePlaces))
        for favorite in favorites { stops.append(favoriteStop(favorite, node: 0, doorstep: favorite.coordinate)) }
        beginExploring()
        waitForDirections()
        ParrotLog.write(.wander, "Town using Apple MapKit walking directions")
    }

    func holdForStreets() {
        guard isAwaitingStreets else { return }
        motion.hold(seed: random.nextSeed())
    }

    func useStreets(_ streets: StreetGraph) -> Bool {
        guard isAwaitingStreets else { return false }
        let graph = streets.addingInteriorJunctions(in: request)
        let inside = Set(graph.nodes.indices.filter { !graph.adjacent[$0].isEmpty && request.contains(graph.nodes[$0]) })
        let snap: StreetGraph.Snap?
        if let point = request.startPoint {
            var rejected = Set<Int>()
            snap = graph.snaps(near: point, within: 150).sorted { $0.distance < $1.distance }.first { candidate in
                guard !rejected.contains(candidate.node) else { return false }
                let component = graph.reachableNodes(from: candidate.node)
                if !inside.isDisjoint(with: component) { return true }
                rejected.formUnion(component)
                return false
            }
        } else {
            let candidates = inside.sorted().map { id in
                StreetGraph.Snap(point: graph.nodes[id], edge: graph.adjacent[id][0],
                                 distance: MovementGeodesy.distance(from: request.center, to: graph.nodes[id]), node: id)
            }
            let band = candidates.filter { (0.25...0.9).contains($0.distance / request.radius) }
            if let nearest = band.min(by: { $0.distance < $1.distance }) {
                // Pick the nearest component with a start in the usual band,
                // then vary the starting node along that connected network.
                let component = graph.reachableNodes(from: nearest.node)
                var preferred = (snap: nearest, score: -Double.infinity)
                for candidate in band where component.contains(candidate.node) {
                    let cost = graph.adjacent[candidate.node].map { graph.edges[$0].walkingCost }.min() ?? 1
                    let score = random.uniform() / cost
                    if score > preferred.score { preferred = (candidate, score) }
                }
                snap = preferred.snap
            } else {
                snap = candidates.min { $0.distance < $1.distance }
            }
        }
        guard let snap else {
            ParrotLog.write(.wander, "Town start failed: no connected street for the Wander circle", level: .error)
            return false
        }
        ParrotLog.write(.wander, "Town start chosen method=\(request.startPoint == nil ? "default" : "start point") snapMeters=\(snap.distance)")
        pending = (graph, snap)
        return true
    }

    var activity: AmbientActivity? {
        if isAwaitingStreets { return AmbientActivity(kind: .planning, description: "Loading streets…") }
        if let crossingUntil {
            return AmbientActivity(kind: .lingering, description: "Crossing", until: start.addingTimeInterval(crossingUntil))
        }
        if let visit {
            let place = stops[visit.stop].place
            let description: String
            switch place.kind {
            case .bench: description = "Sitting on a bench"
            case .favorite: description = "Hanging out at \(place.name ?? "a favourite spot")"
            default:
                description = place.name.map { "At \($0) (\(place.kind.rawValue))" } ?? "At \(place.kind.label)"
            }
            return AmbientActivity(kind: .lingering, description: description, until: start.addingTimeInterval(visit.until))
        }
        if fallback, movement == nil {
            return AmbientActivity(kind: .lingering, description: "Looking around while waiting for walking directions")
        }
        if let destination {
            let place = stops[destination].place
            let label = place.kind == .favorite ? "a favourite spot" : place.kind.label
            return AmbientActivity(kind: .moving, description: "Walking to \(place.name ?? label)")
        }
        let name = streetSpans.indices.contains(span) ? streetSpans[span].name : nil
        return AmbientActivity(kind: .moving, description: name.map { "Strolling down \($0)" } ?? "Strolling through town")
    }

    func update(settings: MovementSettings) {
        self.settings = settings
        motion.update(settings: settings)
    }

    func advance(by dt: TimeInterval) -> MovementSample {
        let adopting = pending != nil
        let adoptingApplePath = !startedApplePath && applePath != nil
        if let (graph, snap) = pending { adopt(graph, at: snap) }
        var remaining = !adopting && !adoptingApplePath && dt.isFinite ? max(0, dt) : 0
        var sample: MovementSample
        repeat {
            let step = min(1, remaining)
            if !adopting, movement == nil {
                if let graph { prepare(in: graph) }
                else if fallback { prepareFallback() }
            }
            clock += step
            remaining -= step
            sample = motion.advance(by: step, clock: clock)
            if let movement {
                if request.mode == .walk, case .street = movement {
                    walkingUntilTurnaround -= step
                }
                if sample.speedMps > 0 {
                    switch movement {
                    case .street where !enteringCircle:
                        if destination == nil { explorationSeconds += step } else { approachSeconds += step }
                    case .appleLeg:
                        if destination == nil { explorationSeconds += step } else { approachSeconds += step }
                    case .entering, .leaving: approachSeconds += step
                    default: break
                    }
                }
                if sample.finished { finish(movement) }
            }
            while span + 1 < streetSpans.count,
                  sample.distanceCoveredMeters - distanceBase >= streetSpans[span].end {
                span += 1
            }
        } while remaining > 1e-9
        if adopting || adoptingApplePath || !hasAdoptedStreets { sample.reported = sample.onPath }
        sample.finished = false
        sample.progress = 0
        return sample
    }

    private func adopt(_ graph: StreetGraph, at snap: StreetGraph.Snap) {
        pending = nil
        self.graph = graph
        node = snap.node
        startingEdge = snap.point == graph.nodes[node] ? nil : snap.edge
        if preservingStart, motion.position != snap.point {
            moveDirectly(to: snap.point, movement: .leaving)
        } else {
            motion = AmbientMotion(mode: request.mode, at: snap.point, settings: settings, seed: seed, signal: signal)
            motion.useCalmRefixes()
        }
        let reachable = graph.reachableNodes(from: node).sorted()
        insideNodes = reachable.filter { request.contains(graph.nodes[$0]) }
        insideSet = Set(insideNodes)
        let inside = insideSet
        shortNetwork = graph.edges.lazy.filter { inside.contains($0.a) && inside.contains($0.b) }
            .reduce(0) { $0 + $1.length } < 300
        enteringCircle = !request.contains(snap.point) || !insideSet.contains(node)
        beginExploring(first: true)
        osmPlaces = graph.places.filter { TownPlace.allowsStopName($0.name) }
        addStreetStops(TownPlace.merging(osm: osmPlaces, apple: applePlaces), in: graph, includeFavorites: true)
        let counts = Dictionary(grouping: stops, by: { $0.place.kind.rawValue })
            .map { "\($0.key)=\($0.value.count)" }.sorted().joined(separator: " ")
        ParrotLog.write(.wander, "Town streets adopted nodes=\(graph.nodes.count) edges=\(graph.edges.count) reachable=\(insideNodes.count) POIs \(counts)")
        if stops.isEmpty {
            ParrotLog.write(.wander, "Town has no reachable places; falling back to strolling", level: .warning)
        }
    }

    private func addStreetStops(_ places: [TownPlace], in graph: StreetGraph, includeFavorites: Bool = false) {
        let frame = WanderPlane(origin: request.center)
        var nodes = TownCoordinateIndex(frame: frame)
        for id in insideNodes { nodes.insert(graph.nodes[id], id: id) }
        let buildingMap = TownBuildingMap(graph.buildings, frame: frame)
        for place in places where request.contains(place.coordinate) {
            if place.kind.shopfront { windows.insert(place.coordinate, id: 0) }
            let target = place.entrance.flatMap { request.contains($0) ? $0 : nil } ?? place.coordinate
            guard let nearest = nodes.nearest(to: target, within: 80) else { continue }
            let limit = place.entrance == nil ? 25.0 : 80.0
            var entryNode = nearest.id
            var indoors = false
            if place.kind.indoor, nearest.distance <= limit {
                let clear = buildingMap.obstructionCheck(for: place, entry: target)
                if clear(graph.nodes[nearest.id]) {
                    indoors = true
                } else if let alternate = nodes.nearest(to: target, within: limit, allowing: { clear(graph.nodes[$0]) }) {
                    entryNode = alternate.id
                    indoors = true
                }
            }
            stops.append(Stop(place: place, node: entryNode, doorstep: indoors ? target : graph.nodes[entryNode],
                              indoors: indoors, minutes: place.kind.dwellMinutes, weight: 1,
                              hours: TownOpeningHours(place.openingHours, defaults: place.kind.defaultHours)))
        }
        if includeFavorites {
            for favorite in favorites {
                guard let nearest = nodes.nearest(to: favorite.coordinate, within: 150) else { continue }
                stops.append(favoriteStop(favorite, node: nearest.id, doorstep: graph.nodes[nearest.id]))
            }
        }
    }

    private func favoriteStop(_ favorite: FavoriteSpot, node: Int, doorstep: Coordinate) -> Stop {
        let place = TownPlace(coordinate: favorite.coordinate, kind: .favorite, name: favorite.name)
        let weight = min(5, max(1, favorite.weight))
        let ranges: [ClosedRange<Double>] = [3...8, 6...12, 10...20, 15...30, 25...45]
        return Stop(place: place, node: node, doorstep: doorstep, minutes: ranges[weight - 1],
                    weight: Double(weight), hours: TownOpeningHours(nil, defaults: place.kind.defaultHours))
    }

    private func addFallbackStops(_ places: [TownPlace]) {
        for place in places where request.contains(place.coordinate) {
            stops.append(Stop(place: place, node: 0, doorstep: place.coordinate, minutes: place.kind.dwellMinutes,
                              weight: 1, hours: TownOpeningHours(place.openingHours, defaults: place.kind.defaultHours)))
        }
    }

    private func localTime(at elapsed: Double) -> (weekday: Int, minute: Int) {
        let time = calendar.dateComponents([.weekday, .hour, .minute], from: start.addingTimeInterval(elapsed))
        return ((time.weekday ?? 1) - 1, (time.hour ?? 0) * 60 + (time.minute ?? 0))
    }

    private var estimatedPace: Double {
        pace * Double(min(300, max(10, settings.speedPercent))) / 100
    }

    private func beginExploring(first: Bool = false) {
        // A short isolated street has nowhere to explore before the first visit.
        exploreUntil = explorationSeconds + (first && shortNetwork ? 0 : history.exploreDuration(
            explored: explorationSeconds, approached: approachSeconds, random: &random))
        explorationTarget = nil
    }

    private func canVisit(_ id: Int, at elapsed: Double) -> Bool {
        let stop = stops[id]
        let time = localTime(at: elapsed)
        let date = start.addingTimeInterval(elapsed)
        return elapsed >= cooldown[id, default: 0]
            && stop.hours.isOpen(weekday: time.weekday, minute: time.minute)
            && history.allows(stop.place.kind, at: date, minute: time.minute, calendar: calendar)
    }

    private func samePlace(_ a: Stop, _ b: Stop) -> Bool {
        // OSM can represent the same storefront as a tagged entrance and a building.
        let matchingKind = a.place.kind == b.place.kind || a.place.kind == .favorite || b.place.kind == .favorite
        return matchingKind && MovementGeodesy.distance(from: a.place.coordinate, to: b.place.coordinate) < 15
            && (a.place.name == b.place.name || a.place.name == nil || b.place.name == nil)
    }

    private func prepare(in graph: StreetGraph) {
        if let crossingUntil {
            guard clock >= crossingUntil else { return }
            self.crossingUntil = nil
        }
        if let visit {
            if !visit.trail.isEmpty {
                startParkStretch(in: graph)
                return
            }
            guard clock >= visit.until else { return }
            ParrotLog.write(.wander, "Town departed \(stops[visit.stop].place.kind.rawValue)")
            self.visit = nil
            beginExploring()
            motion.useCalmRefixes()
            let street = graph.nodes[node]
            if motion.position != street {
                moveDirectly(to: street, movement: .leaving)
                return
            }
        }
        if route.isEmpty, let destination, startingEdge == nil, continuingEdge == nil {
            let stop = stops[destination]
            guard canVisit(destination, at: clock) else {
                self.destination = nil
                exploreUntil = explorationSeconds + 60
                return
            }
            if motion.position != stop.doorstep {
                moveDirectly(to: stop.doorstep, movement: .entering(destination))
            } else {
                arrive(at: destination)
            }
            return
        }
        if route.isEmpty, destination == nil, continuingEdge == nil { chooseRoute(in: graph) }
        if movement == nil { startStreetStretch(in: graph) }
    }

    private func chooseRoute(in graph: StreetGraph) {
        if !insideSet.contains(node) {
            enteringCircle = true
            let paths = graph.paths(from: node)
            let nearest = insideNodes.min { paths.costs[$0, default: .infinity] < paths.costs[$1, default: .infinity] }
            if let nearest, let path = paths.route(to: nearest, in: graph) { route = path[...] }
            return
        }
        if startingEdge == nil, enteringCircle {
            enteringCircle = false
            walked = []
        }
        guard !enteringCircle, !stops.isEmpty, explorationSeconds >= exploreUntil else { return }
        let paths = graph.paths(from: node, within: insideSet)
        let chosen = chooseStop { paths.lengths[$0.node] }
        if let chosen, let path = paths.route(to: stops[chosen].node, in: graph) {
            route = path[...]
            destination = chosen
        } else {
            exploreUntil = explorationSeconds + random.uniform(in: 45...90)
        }
    }

    private func chooseStop(distance: (Stop) -> Double?) -> Int? {
        let visitTarget = max(0, explorationSeconds - approachSeconds)
        var nearby = TownCoordinateIndex(frame: WanderPlane(origin: request.center))
        let candidates = stops.indices.compactMap { id -> (id: Int, approach: Double, minute: Int)? in
            guard let length = distance(stops[id]) else { return nil }
            let approach = length / estimatedPace
            let eta = clock + approach
            guard canVisit(id, at: eta) else { return nil }
            nearby.insert(stops[id].place.coordinate, id: id)
            return (id, approach, localTime(at: eta).minute)
        }

        var chosen: Int?
        var best = Double.infinity
        for candidate in candidates {
            let stop = stops[candidate.id]
            let density = shortNetwork ? 1 : nearby.count(near: stop.place.coordinate, within: 100)
            let weight = stop.weight * history.stopWeight(stop.place, minute: candidate.minute,
                approach: candidate.approach, target: visitTarget, compact: shortNetwork)
                / pow(Double(max(1, density)), 0.8)
            let score = -log(max(1e-12, random.uniform())) / weight
            if score < best { chosen = candidate.id; best = score }
        }
        return chosen
    }

    /// Called after a playback tick. The player owns the task and delivers its result
    /// only to the same session. No subsequent leg is built until this one finishes.
    func requestWalkingLeg() -> TownDirections.Leg? {
        guard fallback, !walkingDirectionsExhausted, movement == nil, visit == nil, appleLeg == nil, applePath == nil,
              clock >= fallbackRetryAt else { return nil }
        let from = motion.position
        if request.contains(from), explorationSeconds >= exploreUntil {
            destination = chooseStop { stop in
                let distance = MovementGeodesy.distance(from: from, to: stop.doorstep)
                return distance >= 10 ? distance * 1.3 : nil
            }
            if destination == nil { exploreUntil = explorationSeconds + 60 }
        }
        let to = destination.map { stops[$0].doorstep } ?? explorePoint(from: from)
        let leg = TownDirections.Leg(from: from, to: to)
        appleLeg = leg
        waitForDirections()
        return leg
    }

    func useWalkingPath(_ points: [Coordinate]?, for leg: TownDirections.Leg) {
        guard appleLeg == leg else { return }
        appleLeg = nil
        guard let points, let path = connectedPath(points, for: leg) else {
            if let destination { cooldown[destination] = clock + 180 }
            destination = nil
            fallbackRetryAt = clock + 20
            consecutiveLegFailures += 1
            ParrotLog.write(.wander, "Town walking leg unavailable, disconnected or outside Wander circle", level: .debug)
            return
        }
        consecutiveLegFailures = 0
        applePath = path
    }

    private func connectedPath(_ points: [Coordinate], for leg: TownDirections.Leg) -> [Coordinate]? {
        guard let first = points.first, let last = points.last, points.count >= 2,
              points.allSatisfy(\.isValid),
              MovementGeodesy.distance(from: last, to: leg.to) <= (destination == nil ? 65 : 30),
              request.contains(last) else { return nil }
        let path: [Coordinate]
        if first == leg.from {
            path = points
        } else if !startedApplePath {
            // The provider may snap the first leg to a nearby path.
            guard MovementGeodesy.distance(from: leg.from, to: first) <= 40 else { return nil }
            path = preservingStart ? [leg.from] + points : points
        } else {
            // MapKit may include a short prefix behind the current endpoint.
            // Trim at that endpoint if it lies on the polyline to within a centimetre.
            guard let start = matchingSegment(in: points, from: leg.from) else { return nil }
            path = [leg.from] + points[(start + 1)...]
        }
        guard let firstInside = path.firstIndex(where: request.contains),
              (!request.contains(leg.from) || firstInside == 0),
              path[firstInside...].allSatisfy(request.contains),
              zip(path, path.dropFirst()).reduce(0, {
                  $0 + MovementGeodesy.distance(from: $1.0, to: $1.1)
              }) >= 1 else { return nil }
        return path
    }

    private func matchingSegment(in points: [Coordinate], from origin: Coordinate) -> Int? {
        let frame = WanderPlane(origin: origin)
        for index in points.indices.dropLast() {
            let a = frame.point(points[index])
            let b = frame.point(points[index + 1])
            let edge = b - a
            let lengthSquared = edge.x * edge.x + edge.y * edge.y
            guard lengthSquared > 0 else { continue }
            let fraction = min(1, max(0, -(a.x * edge.x + a.y * edge.y) / lengthSquared))
            let nearest = a + edge * fraction
            if hypot(nearest.x, nearest.y) <= 0.01 { return index }
        }
        return nil
    }

    private func explorePoint(from point: Coordinate) -> Coordinate {
        if !request.contains(point) {
            return MovementGeodesy.destination(from: request.center, bearing: random.uniform(in: 0...360),
                                                distance: request.radius * 0.35)
        }
        var farthest = request.center
        var farthestDistance = MovementGeodesy.distance(from: point, to: farthest)
        for _ in 0..<32 {
            let bearing = random.uniform(in: 0...360)
            let distance = random.uniform(in: 150...400)
            let target = MovementGeodesy.destination(from: point, bearing: bearing, distance: distance)
            if request.contains(target),
               lastExploreBearing.map({ abs(($0 - bearing).remainder(dividingBy: 360)) > 40 }) != false {
                lastExploreBearing = bearing
                return target
            }
            // Tight circles may have no point 150 m away from the current position.
            let closer = MovementGeodesy.destination(from: request.center, bearing: bearing, distance: request.radius * 0.8)
            let gap = MovementGeodesy.distance(from: point, to: closer)
            if gap > farthestDistance { farthest = closer; farthestDistance = gap }
        }
        return farthest
    }

    private func prepareFallback() {
        if let visit {
            guard clock >= visit.until else { return }
            self.visit = nil
            beginExploring()
            waitForDirections()
        }
        guard let points = applePath, let first = points.first else { return }
        if !startedApplePath {
            startedApplePath = true
            if first != motion.position {
                motion = AmbientMotion(mode: request.mode, at: first, settings: settings, seed: seed, signal: signal)
                motion.useCalmRefixes()
            }
        }
        applePath = nil
        let length = zip(points, points.dropFirst()).reduce(0) {
            $0 + MovementGeodesy.distance(from: $1.0, to: $1.1)
        }
        let route = PlannedRoute(mode: request.mode, waypoints: [first, points[points.count - 1]],
            path: points, segments: [RouteSegment(startIndex: 0, endIndex: points.count - 1,
                                                 typicalSpeedMps: pace, roadKind: .footpath)],
            distanceMeters: length, expectedDuration: length / pace, source: .roads)
        movement = .appleLeg
        motion.move(route: route, speedFactor: 1, seed: random.nextSeed(), useWalkingSpeedLimits: true)
    }

    private func waitForDirections() {
        motion.useCalmRefixes()
        motion.refixInterval = 30...90
        motion.refixMeters = 1...3
        motion.hold(seed: random.nextSeed())
    }

    private func explorationEdge(in graph: StreetGraph) -> Int? {
        let options = graph.adjacent[node].filter { insideSet.contains(graph.edges[$0].other(than: node)) }
        let alternatives = options.filter { $0 != previousEdge }
        let choices = alternatives.isEmpty ? options : alternatives
        guard !choices.isEmpty else { return nil }

        let point = graph.nodes[node]
        if explorationTarget.map({ MovementGeodesy.distance(from: point, to: $0) < 85 }) ?? true {
            explorationTarget = MovementGeodesy.destination(from: request.center,
                bearing: random.uniform(in: 0...360), distance: request.radius * random.uniform(in: 0.45...0.85))
        }
        let wanderBearing = explorationTarget.map { MovementGeodesy.bearing(from: point, to: $0) } ?? 0
        let incoming = previousEdge.map {
            MovementGeodesy.bearing(from: graph.nodes[graph.edges[$0].other(than: node)], to: point)
        }
        var best: (edge: Int, score: Double)?
        for id in choices {
            let edge = graph.edges[id]
            let end = graph.nodes[edge.other(than: node)]
            let bearing = MovementGeodesy.bearing(from: point, to: end)
            let alignment = incoming.map { cos(($0 - bearing) * .pi / 180) } ?? 0
            let drift = cos((wanderBearing - bearing) * .pi / 180)
            let storefronts: Int
            if let count = storefrontCounts[id] {
                storefronts = count
            } else {
                storefronts = edge.name == nil ? 0 : windows.shopCount(from: point, to: end)
                storefrontCounts[id] = storefronts
            }
            let score = random.uniform() + 0.65 * alignment + 0.35 * drift
                - 0.65 * log2(1 + Double(exploredEdges[id, default: 0]))
                - 0.55 * (edge.walkingCost - 1) + 0.18 * Double(min(4, storefronts))
            if score > (best?.score ?? -.infinity) { best = (id, score) }
        }
        return best?.edge
    }

    private func paceAlongStreet(in graph: StreetGraph) {
        // Find the longest local stretch inside the circle, including sub-metre
        // stretches on very small graphs. Reverse along the same street.
        let limit = random.uniform(in: 55...110)
        let options = graph.adjacent[node].map { id in
            let leg = StreetLeg(from: graph.nodes[node], to: graph.nodes[graph.edges[id].other(than: node)], edge: id)
            var low = 0.0
            var high = min(leg.length, limit)
            if request.contains(leg.point(at: high)) {
                low = high
            } else {
                for _ in 0..<20 {
                    let middle = (low + high) / 2
                    if request.contains(leg.point(at: middle)) { low = middle } else { high = middle }
                }
            }
            return (leg: leg, length: low)
        }
        guard let best = options.max(by: { $0.length < $1.length }) else { return }
        guard best.length > 0.001 else { return }
        let distance = best.length
        let spur = StreetLeg(from: best.leg.from, to: best.leg.point(at: distance), edge: best.leg.edge)
        move([spur, spur.reversed], in: graph, pace: pace, movement: .street)
    }

    private func startStreetStretch(in graph: StreetGraph) {
        var legs: [StreetLeg] = []
        var length = 0.0
        var cursor = motion.position
        waitAtEnd = false
        while length < pace * 155, legs.count < 128 {
            let id: Int
            if let continuingEdge {
                id = continuingEdge
                self.continuingEdge = nil
            } else if let startingEdge {
                // If the route doubles back over the snap, head straight
                // toward the other endpoint from the snapped point.
                if route.first == startingEdge {
                    node = graph.edges[startingEdge].other(than: node)
                    route.removeFirst()
                }
                self.startingEdge = nil
                id = startingEdge
            } else {
                if let next = route.popFirst() {
                    id = next
                } else {
                    guard destination == nil, !enteringCircle, let next = explorationEdge(in: graph) else { break }
                    id = next
                }
                node = graph.edges[id].other(than: node)
            }
            let leg = StreetLeg(from: cursor, to: graph.nodes[node], edge: id)
            if id != previousEdge { exploredEdges[id, default: 0] += 1 }
            let target = max(85, (walkingUntilTurnaround + 15) * estimatedPace)
            if request.mode == .walk, walkingUntilTurnaround > 0,
               leg.length > (target - length) + 35, target - length > 20 {
                // Long OSM edges can span many minutes between junctions.
                // Stop on the edge near the turnaround time and resume it next.
                legs.append(StreetLeg(from: cursor, to: leg.point(at: target - length), edge: id))
                continuingEdge = id
                break
            }
            if request.mode == .walk, walkingUntilTurnaround <= 0, leg.length > 120 {
                legs.append(StreetLeg(from: cursor, to: leg.point(at: 85), edge: id))
                continuingEdge = id
                break
            }
            legs.append(leg)
            length += leg.length
            cursor = leg.to
            previousEdge = id
            if request.mode == .walk, (!route.isEmpty || (destination == nil && !enteringCircle)),
               graph.adjacent[node].count >= 3,
               graph.adjacent[node].contains(where: { graph.edges[$0].busyRoad }), random.uniform() < 0.27 {
                waitAtEnd = true
                break
            }
        }
        if legs.isEmpty, destination == nil, !enteringCircle { paceAlongStreet(in: graph); return }
        if request.mode == .walk, !enteringCircle { legs = walkingVariations(legs) }
        move(legs, in: graph, pace: pace * random.uniform(in: 0.96...1.04), movement: .street)
    }

    private func walkingVariations(_ legs: [StreetLeg]) -> [StreetLeg] {
        var result: [StreetLeg] = []
        var elapsed = 0.0
        for leg in legs {
            let length = leg.length
            if clock + elapsed >= nextWindow, length >= 10,
               let fraction = windows.shopFraction(from: leg.from, to: leg.to), random.uniform() < 0.32 {
                let slow = min(length, random.uniform(in: 10...25))
                let begin = max(0, min(length - slow, fraction * length - slow / 2))
                let a = leg.point(at: begin), b = leg.point(at: begin + slow)
                if a != leg.from { result.append(StreetLeg(from: leg.from, to: a, edge: leg.edge)) }
                result.append(StreetLeg(from: a, to: b, edge: leg.edge, speed: 0.5))
                if b != leg.to { result.append(StreetLeg(from: b, to: leg.to, edge: leg.edge)) }
                nextWindow = clock + elapsed + random.uniform(in: 100...240)
            } else {
                result.append(leg)
            }
            elapsed += length / estimatedPace
        }
        let history = walked + legs
        if walkingUntilTurnaround <= 0 {
            var remaining = random.uniform(in: 30...80)
            var back: [StreetLeg] = []
            for leg in history.reversed() where remaining > 0 {
                back.append(StreetLeg(from: leg.to, to: leg.point(at: leg.length - remaining), edge: leg.edge))
                remaining -= leg.length
            }
            if remaining <= 0 {
                ParrotLog.write(.wander, "Town backtrack legs=\(back.count)", level: .debug)
                result += back + back.reversed().map(\.reversed)
                walkingUntilTurnaround = random.uniform(in: 1_800...3_600)
            }
        }
        var remembered = 0.0
        walked = Array(history.reversed().prefix { leg in
            let needed = remembered < 80
            remembered += leg.length
            return needed
        }.reversed())
        return result
    }

    private func move(_ streetLegs: [StreetLeg], in graph: StreetGraph, pace: Double, movement: Movement) {
        let legs = easingTurnarounds(streetLegs)
        guard let first = legs.first else { return }
        let points = [first.from] + legs.map(\.to)
        var length = 0.0
        streetSpans = []
        span = 0
        distanceBase = motion.lastSample?.distanceCoveredMeters ?? 0
        let segments = legs.enumerated().map { index, leg in
            let edge = graph.edges[leg.edge]
            length += leg.length
            streetSpans.append((length, edge.name))
            return RouteSegment(startIndex: index, endIndex: index + 1,
                                typicalSpeedMps: leg.speed ?? pace, roadKind: edge.kind)
        }
        let planned = PlannedRoute(mode: request.mode, waypoints: [first.from, points[points.count - 1]],
                                   path: points, segments: segments, distanceMeters: length,
                                   expectedDuration: length / pace, source: .roads)
        self.movement = movement
        motion.move(route: planned, speedFactor: 1, seed: random.nextSeed(), useWalkingSpeedLimits: true)
    }

    private func easingTurnarounds(_ legs: [StreetLeg]) -> [StreetLeg] {
        var result: [StreetLeg] = []
        for (index, leg) in legs.enumerated() {
            let turnsIn = index > 0 && reverses(legs[index - 1], leg)
            let turnsOut = index + 1 < legs.count && reverses(leg, legs[index + 1])
            let length = leg.length
            let ease = min(1.5, length / 2)
            let a = turnsIn ? leg.point(at: ease) : leg.from
            let b = turnsOut ? leg.point(at: length - ease) : leg.to
            if turnsIn { result.append(StreetLeg(from: leg.from, to: a, edge: leg.edge, speed: 0.3)) }
            if a != b { result.append(StreetLeg(from: a, to: b, edge: leg.edge, speed: leg.speed)) }
            if turnsOut { result.append(StreetLeg(from: b, to: leg.to, edge: leg.edge, speed: 0.3)) }
        }
        return result
    }

    private func reverses(_ incoming: StreetLeg, _ outgoing: StreetLeg) -> Bool {
        guard incoming.edge == outgoing.edge else { return false }
        let back = MovementGeodesy.bearing(from: incoming.to, to: incoming.from)
        let forward = MovementGeodesy.bearing(from: outgoing.from, to: outgoing.to)
        return abs((back - forward).remainder(dividingBy: 360)) < 10
    }

    private func moveDirectly(to point: Coordinate, movement: Movement) {
        walked = []
        self.movement = movement
        let planned = AmbientRoutes.straight(mode: request.mode, from: motion.position, to: point)
        motion.move(route: planned, speedFactor: min(pace, 0.9) / request.mode.defaultSpeedMps, seed: random.nextSeed())
    }

    private func finish(_ movement: Movement) {
        self.movement = nil
        switch movement {
        case .street:
            if waitAtEnd {
                waitAtEnd = false
                let dwell = random.uniform(in: 5...40)
                crossingUntil = clock + dwell
                ParrotLog.write(.wander, "Town crossing wait seconds=\(Int(dwell))", level: .debug)
                motion.hold(seed: random.nextSeed())
            }
        case let .entering(stop): arrive(at: stop)
        case .park: motion.hold(seed: random.nextSeed())
        case .appleLeg:
            if let destination, canVisit(destination, at: clock) { arrive(at: destination) }
            else {
                destination = nil
                waitForDirections()
            }
        case .leaving: break
        }
    }

    private func arrive(at id: Int) {
        let stop = stops[id]
        let time = localTime(at: clock)
        history.record(stop.place, at: start.addingTimeInterval(clock), minute: time.minute, calendar: calendar)
        let until = clock + stop.place.kind.dwell(random: &random, minutes: stop.minutes)
        // Hold the cooldown from departure so a long meal does not exhaust it.
        for index in stops.indices where index == id || samePlace(stop, stops[index]) {
            cooldown[index] = until + 45 * 60
        }
        destination = nil
        walked = []
        var trail: [StreetLeg] = []
        if stop.place.kind == .park, let graph {
            trail = parkTrail(for: stop, in: graph, dwell: until - clock)
        }
        ParrotLog.write(.wander, "Town arrived \(stop.place.kind.rawValue) dwellSeconds=\(Int(until - clock))")
        visit = Visit(stop: id, until: until, trail: trail)
        motion.useCalmRefixes()
        if stop.indoors {
            motion.refixInterval = 20...90
            motion.refixMeters = 3...12
        }
        motion.hold(seed: random.nextSeed(), refixImmediately: stop.indoors)
    }

    private func parkTrail(for stop: Stop, in graph: StreetGraph, dwell: Double) -> [StreetLeg] {
        guard let bounds = stop.place.bounds, bounds.contains(graph.nodes[node]) else { return [] }
        // The OSM envelope limits this to nearby mapped trails. Retain time
        // to return to the arrival node before the end of the visit.
        let parkPace = min(0.65, pace) * estimatedPace / pace
        let budget = min(160, dwell * parkPace * 0.25)
        var offered = [(node: node, path: [StreetLeg](), length: 0.0)]
        var visited = Set([node])
        var head = 0
        while head < offered.count, head < 128 {
            let entrance = offered[head]
            head += 1
            let point = graph.nodes[entrance.node]
            let options = graph.adjacent[entrance.node].filter { id in
                let next = graph.edges[id].other(than: entrance.node)
                return bounds.contains(graph.nodes[next]) && insideSet.contains(next)
            }
            if let trail = options.first(where: { graph.edges[$0].parkTrail }) {
                let edge = graph.edges[trail]
                let leg = StreetLeg(from: point, to: graph.nodes[edge.other(than: entrance.node)], edge: trail)
                let end = leg.point(at: budget - entrance.length)
                let outward = entrance.path + [StreetLeg(from: point, to: end, edge: trail)]
                return outward + outward.reversed().map(\.reversed)
            }
            for id in options {
                let edge = graph.edges[id]
                let next = edge.other(than: entrance.node)
                let length = entrance.length + edge.length
                guard length < budget / 2, visited.insert(next).inserted else { continue }
                let leg = StreetLeg(from: point, to: graph.nodes[next], edge: id)
                offered.append((next, entrance.path + [leg], length))
            }
        }
        return []
    }

    private func startParkStretch(in graph: StreetGraph) {
        guard let trail = visit?.trail else { return }
        visit?.trail = []
        move(trail, in: graph, pace: min(0.65, pace), movement: .park)
    }

}

/// Fixed-size metre cells keep snapping and storefront lookups local, even on large maps.
private struct TownCoordinateIndex {
    private struct Cell: Hashable {
        let x: Int
        let y: Int

        init(_ point: SIMD2<Double>) {
            self.init(x: Int(floor(point.x / 50)), y: Int(floor(point.y / 50)))
        }

        init(x: Int, y: Int) {
            self.x = x
            self.y = y
        }
    }

    private struct Entry {
        let id: Int
        let coordinate: Coordinate
        let point: SIMD2<Double>
    }

    let frame: WanderPlane
    private var cells: [Cell: [Entry]] = [:]

    init(frame: WanderPlane) { self.frame = frame }

    mutating func insert(_ coordinate: Coordinate, id: Int) {
        let point = frame.point(coordinate)
        cells[Cell(point), default: []].append(Entry(id: id, coordinate: coordinate, point: point))
    }

    func nearest(to coordinate: Coordinate, within radius: Double,
                 allowing: (Int) -> Bool = { _ in true }) -> (id: Int, distance: Double)? {
        let point = frame.point(coordinate)
        let low = Cell(point - SIMD2(repeating: radius + 1))
        let high = Cell(point + SIMD2(repeating: radius + 1))
        var best: (id: Int, distance: Double)?
        for x in low.x...high.x {
            for y in low.y...high.y {
                let cell = Cell(x: x, y: y)
                for entry in cells[cell] ?? [] {
                    let distance = MovementGeodesy.distance(from: coordinate, to: entry.coordinate)
                    guard distance <= radius, distance < (best?.distance ?? .infinity), allowing(entry.id) else { continue }
                    best = (entry.id, distance)
                }
            }
        }
        return best
    }

    func count(near coordinate: Coordinate, within radius: Double) -> Int {
        let point = frame.point(coordinate)
        let low = Cell(point - SIMD2(repeating: radius + 1))
        let high = Cell(point + SIMD2(repeating: radius + 1))
        var count = 0
        for x in low.x...high.x {
            for y in low.y...high.y {
                for entry in cells[Cell(x: x, y: y)] ?? [] {
                    let offset = point - entry.point
                    if offset.x * offset.x + offset.y * offset.y <= radius * radius { count += 1 }
                }
            }
        }
        return count
    }

    func shopCount(from: Coordinate, to: Coordinate) -> Int {
        shops(from: from, to: to).count
    }

    func shopFraction(from: Coordinate, to: Coordinate) -> Double? {
        shops(from: from, to: to).min { $0.distance < $1.distance }?.fraction
    }

    private func shops(from: Coordinate, to: Coordinate) -> [(distance: Double, fraction: Double)] {
        guard !cells.isEmpty else { return [] }
        let a = frame.point(from), delta = frame.point(to) - a
        let squaredLength = delta.x * delta.x + delta.y * delta.y
        guard squaredLength > 0 else { return [] }
        let steps = max(1, Int(ceil(sqrt(squaredLength) / 40)))
        var seen = Set<Cell>()
        var matches: [(distance: Double, fraction: Double)] = []
        for step in 0...steps {
            let cell = Cell(a + delta * (Double(step) / Double(steps)))
            for x in (cell.x - 1)...(cell.x + 1) {
                for y in (cell.y - 1)...(cell.y + 1) {
                    let neighbor = Cell(x: x, y: y)
                    guard seen.insert(neighbor).inserted else { continue }
                    for entry in cells[neighbor] ?? [] {
                        let offset = entry.point - a
                        let fraction = min(1, max(0, (offset.x * delta.x + offset.y * delta.y) / squaredLength))
                        let gap = offset - fraction * delta
                        let meters = hypot(gap.x, gap.y)
                        if meters <= 15 { matches.append((meters, fraction)) }
                    }
                }
            }
        }
        return matches
    }
}
