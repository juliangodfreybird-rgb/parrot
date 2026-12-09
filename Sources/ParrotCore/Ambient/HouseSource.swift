import Foundation

/// A flat metre-based frame around a point, accurate enough at house scale.
struct AmbientPlane {
    let origin: Coordinate
    private let metersPerDegree = MovementGeodesy.earthRadius * .pi / 180
    private let longitudeScale: Double

    init(origin: Coordinate) {
        self.origin = origin
        longitudeScale = max(0.01, cos(origin.latitude * .pi / 180))
    }

    func local(_ coordinate: Coordinate) -> SIMD2<Double> {
        SIMD2((coordinate.longitude - origin.longitude) * metersPerDegree * longitudeScale,
              (coordinate.latitude - origin.latitude) * metersPerDegree)
    }

    func coordinate(_ point: SIMD2<Double>) -> Coordinate {
        Coordinate(latitude: origin.latitude + point.y / metersPerDegree,
                   longitude: origin.longitude + point.x / (metersPerDegree * longitudeScale))
    }
}

/// A simple polygon in a local metre frame, with the geometry the house needs.
struct AmbientPolygon {
    typealias Point = SIMD2<Double>
    static let maximumSegmentSteps = 200
    let points: [Point]
    let minimum: Point
    let maximum: Point

    init(_ points: [Point]) {
        self.points = points
        minimum = Point(points.map(\.x).min() ?? 0, points.map(\.y).min() ?? 0)
        maximum = Point(points.map(\.x).max() ?? 0, points.map(\.y).max() ?? 0)
    }

    var area: Double {
        var sum = 0.0
        for index in points.indices {
            let a = points[index], b = points[(index + 1) % points.count]
            sum += a.x * b.y - b.x * a.y
        }
        return abs(sum) / 2
    }

    func contains(_ p: Point) -> Bool {
        var inside = false
        var j = points.count - 1
        for i in points.indices {
            let a = points[i], b = points[j]
            if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    func distanceToEdge(_ p: Point) -> Double {
        var best = Double.infinity
        for i in points.indices {
            best = min(best, Self.distance(p, from: points[i], to: points[(i + 1) % points.count]))
        }
        return best
    }

    /// 0 inside, otherwise how far outside.
    func outsideDistance(_ p: Point) -> Double { contains(p) ? 0 : distanceToEdge(p) }

    func segmentIsInside(_ a: Point, _ b: Point) -> Bool {
        let length = Self.length(b - a)
        // Capped so one check is always cheap, however large the outline is.
        let steps = min(Self.maximumSegmentSteps, max(2, Int((length / 0.2).rounded(.up))))
        for step in 0...steps {
            let p = a + (b - a) * (Double(step) / Double(steps))
            if !contains(p) && distanceToEdge(p) > 0.12 { return false }
        }
        return true
    }

    /// Point farthest from every edge (pole of inaccessibility), by grid refinement.
    func poleOfInaccessibility() -> Point {
        var best = (point: points[0], clearance: -Double.infinity)
        var lower = minimum, upper = maximum
        for _ in 0..<5 {
            let step = (upper - lower) / 24
            for i in 0...24 {
                for j in 0...24 {
                    let p = Point(lower.x + step.x * Double(i), lower.y + step.y * Double(j))
                    guard contains(p) else { continue }
                    let clearance = distanceToEdge(p)
                    if clearance > best.clearance { best = (p, clearance) }
                }
            }
            lower = Point(max(minimum.x, best.point.x - step.x * 2), max(minimum.y, best.point.y - step.y * 2))
            upper = Point(min(maximum.x, best.point.x + step.x * 2), min(maximum.y, best.point.y + step.y * 2))
        }
        return best.point
    }

    /// Points just inside each corner, used to route around concave outlines.
    func cornerNodes(inset: Double = 0.4) -> [Point] {
        var nodes: [Point] = []
        for i in points.indices {
            let previous = points[(i + points.count - 1) % points.count]
            let next = points[(i + 1) % points.count]
            let a = Self.unit(previous - points[i]), b = Self.unit(next - points[i])
            let bisector = Self.unit(a + b)
            for direction in [bisector, -bisector] {
                let candidate = points[i] + direction * inset
                if contains(candidate) {
                    nodes.append(candidate)
                    break
                }
            }
        }
        return nodes
    }

    static func length(_ v: Point) -> Double { (v.x * v.x + v.y * v.y).squareRoot() }

    static func unit(_ v: Point) -> Point {
        let l = length(v)
        return l > 1e-9 ? v / l : Point(0, 0)
    }

    static func distance(_ p: Point, from a: Point, to b: Point) -> Double {
        let ab = b - a
        let denominator = ab.x * ab.x + ab.y * ab.y
        let t = denominator > 0 ? min(1, max(0, ((p - a).x * ab.x + (p - a).y * ab.y) / denominator)) : 0
        return length(p - (a + ab * t))
    }
}

/// House: someone at home, drifting slowly between spots strictly inside an outline.
/// Never uses the network. Sleeps in the bedroom (if set) from about 23:00 to 07:00
/// local solar time at the house.
final class HouseSource: AmbientSource {
    typealias Point = AmbientPolygon.Point
    static let maximumWobble = 4.0
    static let noShuffle = Double.infinity

    /// Daytime behaviour per activity level (1 very calm ... 5 very active), in seconds and metres.
    struct DayBehaviour {
        let refix: ClosedRange<Double>
        let refixMeters: ClosedRange<Double>
        let stay: ClosedRange<Double>
    }

    static func dayBehaviour(level: Int) -> DayBehaviour {
        switch min(5, max(1, level)) {
        case 1: DayBehaviour(refix: 120...300, refixMeters: 1...5, stay: 1_800...3_600)
        case 2: DayBehaviour(refix: 60...180, refixMeters: 1...4, stay: 900...1_800)
        case 3: DayBehaviour(refix: 10...30, refixMeters: 0.3...1.8, stay: 360...900)
        case 4: DayBehaviour(refix: 5...15, refixMeters: 0.3...1.8, stay: 180...480)
        default: DayBehaviour(refix: 5...15, refixMeters: 0.3...1.8, stay: 60...180)
        }
    }
    static let maximumOutsideReport = 1.5
    /// A house outline is bigger than this (metres across) or has more corners than this: refuse it.
    static let maximumOutlineSize = 200.0
    static let maximumCorners = 64
    /// Most segment checks one route search may make, so a tick can never take long.
    static let routeCheckBudget = 600

    private enum Phase {
        case moving(toBed: Bool)
        case lingering(until: Double, nextShuffle: Double)
        case sleeping(nextShuffle: Double)
    }

    private let plane: AmbientPlane
    private let polygon: AmbientPolygon
    private let nodes: [Point]
    private let bedroom: Point?
    private let longitude: Double
    private let day: DayBehaviour
    private let start: Date
    private var random: SplitMix64
    private var motion: AmbientMotion
    private var phase: Phase
    private var clock = 0.0

    init(area: HouseArea, settings: MovementSettings, seed: UInt64, start: Date,
         signal: SignalLevel? = nil, startingAt entry: Coordinate? = nil) throws(ParrotError) {
        let invalid = ParrotError(code: "house_bad_outline", message:
            "Draw the outline of the house with at least three corners on the map, then press Start.")
        var corners = area.outline.filter(\.isValid)
        if corners.count >= 2, corners.first == corners.last { corners.removeLast() }
        guard corners.count >= 3 else {
            ParrotLog.failure(.ambient, "House start rejected", invalid)
            throw invalid
        }
        let tooBig = ParrotError(code: "house_bad_outline", message:
            "That outline is too big for a house. Outline just the building (up to about 200 m across).")
        guard corners.count <= Self.maximumCorners else {
            ParrotLog.failure(.ambient, "House start rejected", tooBig)
            throw tooBig
        }
        let origin = Coordinate(latitude: corners.map(\.latitude).reduce(0, +) / Double(corners.count),
                                longitude: corners.map(\.longitude).reduce(0, +) / Double(corners.count))
        let plane = AmbientPlane(origin: origin)
        let polygon = AmbientPolygon(corners.map(plane.local))
        guard polygon.area >= 1 else {
            ParrotLog.failure(.ambient, "House start rejected", invalid)
            throw invalid
        }
        guard max(polygon.maximum.x - polygon.minimum.x, polygon.maximum.y - polygon.minimum.y)
                <= Self.maximumOutlineSize else {
            ParrotLog.failure(.ambient, "House start rejected", tooBig)
            throw tooBig
        }
        self.plane = plane
        self.polygon = polygon
        longitude = origin.longitude
        self.start = start
        random = SplitMix64(state: seed ^ 0x484F555345000001)
        let pole = polygon.poleOfInaccessibility()
        var graph = polygon.cornerNodes()
        graph.append(pole)
        nodes = graph
        var bed: Point?
        if let bedroom = area.bedroom, bedroom.isValid {
            let candidate = plane.local(bedroom)
            bed = polygon.contains(candidate) ? candidate : graph.min {
                AmbientPolygon.length($0 - candidate) < AmbientPolygon.length($1 - candidate)
            }
        }
        self.bedroom = bed
        let night = bed != nil && Self.isNight(at: start, longitude: origin.longitude)
        let day = Self.dayBehaviour(level: area.activityLevel)
        self.day = day
        let firstStay = random.uniform(in: day.stay.lowerBound...((day.stay.lowerBound + day.stay.upperBound) / 2))
        let begin = entry ?? plane.coordinate(night ? (bed ?? pole) : pole)
        motion = AmbientMotion(mode: .walk, at: begin, settings: settings, seed: seed ^ 0x4242, signal: signal)
        phase = night && entry == nil ? .sleeping(nextShuffle: Self.noShuffle)
            : .lingering(until: firstStay, nextShuffle: Self.noShuffle)
    }

    // MARK: AmbientSource

    func update(settings: MovementSettings) { motion.update(settings: settings) }

    var activity: AmbientActivity? {
        switch phase {
        case .moving:
            return AmbientActivity(kind: .moving, description: "Moving around the house")
        case let .lingering(until, _):
            return AmbientActivity(kind: .lingering, description: "Hanging out", until: start.addingTimeInterval(until))
        case .sleeping:
            return AmbientActivity(kind: .sleeping, description: "Asleep in the bedroom", until: wakeTime())
        }
    }

    func advance(by dt: TimeInterval) -> MovementSample {
        if dt.isFinite && dt > 0 { clock += dt }
        let night = bedroom != nil && Self.isNight(at: now, longitude: longitude)
        // At night: a re-fix only every 20-60 minutes, at most ~2 m, and no weak-signal extras.
        motion.refixInterval = night ? 1_200...3_600 : day.refix
        motion.refixMeters = night ? 0.5...2 : day.refixMeters
        motion.weakSignalSensitive = !night
        var sample = motion.advance(by: dt, clock: clock)
        let here = plane.local(sample.onPath)
        switch phase {
        case .sleeping(let nextShuffle):
            if !night {
                phase = .lingering(until: clock + random.uniform(in: 5...20), nextShuffle: Self.noShuffle)
            } else if clock >= nextShuffle {
                shuffle(from: here, around: bedroom ?? here, range: 0.3...1.0)
                phase = .sleeping(nextShuffle: Self.noShuffle)
            }
        case let .moving(toBed):
            if sample.finished {
                if toBed && night { phase = .sleeping(nextShuffle: Self.noShuffle) } else { startLinger() }
            } else if night && !toBed {
                goToBed(from: here)
            }
        case let .lingering(until, nextShuffle):
            if night {
                goToBed(from: here)
            } else if clock >= until {
                moveSomewhere(from: here)
            } else if clock >= nextShuffle {
                shuffle(from: here, around: here, range: 0.3...1.5)
                phase = .lingering(until: until, nextShuffle: Self.noShuffle)
            }
        }
        sample.finished = false
        sample.progress = 0
        constrain(&sample)
        return sample
    }

    // MARK: Behaviour

    private var now: Date { start.addingTimeInterval(clock) }

    private func startLinger() {
        // How long until the next walk to another spot depends on the activity level.
        let skew = random.uniform()
        let duration = day.stay.lowerBound + (day.stay.upperBound - day.stay.lowerBound) * skew * skew
        phase = .lingering(until: clock + duration, nextShuffle: Self.noShuffle)
    }

    private func goToBed(from here: Point) {
        guard let bedroom else { return startLinger() }
        if AmbientPolygon.length(bedroom - here) < 0.5 {
            phase = .sleeping(nextShuffle: Self.noShuffle)
        } else if let path = route(from: here, to: bedroom) {
            go(along: path, speed: random.uniform(in: 0.5...0.9))
            phase = .moving(toBed: true)
        } else {
            phase = .sleeping(nextShuffle: Self.noShuffle)
        }
    }

    private func moveSomewhere(from here: Point) {
        var path: [Point]?
        if random.uniform() < 0.8 {
            for _ in 0..<20 {
                let angle = random.uniform(in: 0...(2 * .pi))
                let distance = random.uniform(in: 1...8)
                let target = here + Point(cos(angle), sin(angle)) * distance
                if polygon.contains(target), polygon.distanceToEdge(target) >= 0.3, polygon.segmentIsInside(here, target) {
                    path = [here, target]
                    break
                }
            }
        }
        if path == nil {
            for _ in 0..<12 {
                let target = Point(random.uniform(in: polygon.minimum.x...polygon.maximum.x),
                                   random.uniform(in: polygon.minimum.y...polygon.maximum.y))
                if polygon.contains(target), polygon.distanceToEdge(target) >= 0.3,
                   AmbientPolygon.length(target - here) > 1, let found = route(from: here, to: target) {
                    path = found
                    break
                }
            }
        }
        guard let path else { return startLinger() }
        go(along: path, speed: random.uniform(in: 0.3...0.9))
        phase = .moving(toBed: false)
    }

    private func shuffle(from here: Point, around center: Point, range: ClosedRange<Double>) {
        for _ in 0..<8 {
            let angle = random.uniform(in: 0...(2 * .pi))
            let target = center + Point(cos(angle), sin(angle)) * random.uniform(in: range)
            if polygon.contains(target), polygon.distanceToEdge(target) >= 0.2, polygon.segmentIsInside(here, target) {
                go(along: [here, target], speed: random.uniform(in: 0.3...0.5))
                return
            }
        }
    }

    private func go(along path: [Point], speed: Double) {
        let route = AmbientRoutes.straight(mode: .walk, points: path.map(plane.coordinate))
        motion.move(route: route, speedFactor: speed / TravelMode.walk.defaultSpeedMps, seed: random.nextSeed())
    }

    /// Shortest path that stays inside the outline, bending around concave corners.
    func route(from a: Point, to b: Point) -> [Point]? {
        if polygon.segmentIsInside(a, b) { return [a, b] }
        let all = [a, b] + nodes
        var distance = [Double](repeating: .infinity, count: all.count)
        var previous = [Int?](repeating: nil, count: all.count)
        var done = [Bool](repeating: false, count: all.count)
        distance[0] = 0
        var checks = 0
        search: for _ in all.indices {
            var current: Int?
            for index in all.indices where !done[index] && distance[index].isFinite {
                if current == nil || distance[index] < distance[current!] { current = index }
            }
            guard let current else { break }
            done[current] = true
            if current == 1 { break }
            for next in all.indices where !done[next] {
                checks += 1
                if checks > Self.routeCheckBudget { break search }
                guard polygon.segmentIsInside(all[current], all[next]) else { continue }
                let candidate = distance[current] + AmbientPolygon.length(all[next] - all[current])
                if candidate < distance[next] {
                    distance[next] = candidate
                    previous[next] = current
                }
            }
        }
        guard distance[1].isFinite else { return nil }
        var path = [all[1]]
        var cursor = 1
        while let before = previous[cursor] {
            path.append(all[before])
            cursor = before
        }
        return path.reversed()
    }

    /// Modest indoor wobble, and the reported point never strays outside the outline.
    private func constrain(_ sample: inout MovementSample) {
        let onPath = plane.local(sample.onPath)
        var offset = plane.local(sample.reported) - onPath
        let length = AmbientPolygon.length(offset)
        if length > Self.maximumWobble { offset *= Self.maximumWobble / length }
        var scale = 1.0
        var candidate = onPath + offset
        for _ in 0..<12 where polygon.outsideDistance(candidate) > Self.maximumOutsideReport {
            scale *= 0.5
            candidate = onPath + offset * scale
        }
        if polygon.outsideDistance(candidate) > Self.maximumOutsideReport { candidate = onPath }
        sample.reported = plane.coordinate(candidate)
    }

    // MARK: Local time

    static func localSecondsOfDay(_ date: Date, longitude: Double) -> Double {
        let local = date.timeIntervalSince1970 + (longitude / 15).rounded() * 3_600
        let day = 86_400.0
        return local - (local / day).rounded(.down) * day
    }

    static func isNight(at date: Date, longitude: Double) -> Bool {
        let seconds = localSecondsOfDay(date, longitude: longitude)
        return seconds >= 23 * 3_600 || seconds < 7 * 3_600
    }

    private func wakeTime() -> Date {
        let seconds = Self.localSecondsOfDay(now, longitude: longitude)
        var wait = 7 * 3_600 - seconds
        if wait <= 0 { wait += 86_400 }
        return now.addingTimeInterval(wait)
    }
}
