import Foundation

extension TravelMode {
    var valhallaCosting: String {
        switch self {
        case .walk: "pedestrian"
        case .bike: "bicycle"
        case .drive: "auto"
        }
    }

    var valhallaCostingOptions: [String: [String: String]]? {
        self == .bike ? ["bicycle": ["bicycle_type": "Hybrid"]] : nil
    }
}

struct ValhallaTraceRequest: Encodable {
    struct Filters: Encodable {
        let action = "include"
        let attributes = [
            "shape", "edge.begin_shape_index", "edge.end_shape_index", "edge.length",
            "edge.speed_limit", "edge.road_class", "edge.use", "edge.tunnel",
            "edge.traffic_signal", "node.traffic_signal",
        ]
    }

    let costing: String
    let costing_options: [String: [String: String]]?
    let encoded_polyline: String
    let units = "kilometers"
    let shape_match = "edge_walk"
    let filters = Filters()

    init(mode: TravelMode, encoded_polyline: String) {
        costing = mode.valhallaCosting
        costing_options = mode.valhallaCostingOptions
        self.encoded_polyline = encoded_polyline
    }
}

struct ValhallaTraceAttributes: Decodable, Sendable {
    struct Edge: Decodable, Sendable {
        struct Node: Decodable, Sendable {
            let trafficSignal: Bool?
            let stopSign: Bool?

            enum CodingKeys: String, CodingKey {
                case trafficSignal = "traffic_signal"
                case stopSign = "stop_sign"
            }
        }

        let beginShapeIndex: Int
        let endShapeIndex: Int
        let length: Double?
        let roadClass: String?
        let use: String?
        let tunnel: Bool?
        let trafficSignal: Bool?
        let stopSign: Bool?
        let endNode: Node?
        let targetPercentAlong: Double?
        let postedKPH: Double?
        let unlimited: Bool

        enum CodingKeys: String, CodingKey {
            case beginShapeIndex = "begin_shape_index"
            case endShapeIndex = "end_shape_index"
            case roadClass = "road_class"
            case trafficSignal = "traffic_signal"
            case stopSign = "stop_sign"
            case endNode = "end_node"
            case targetPercentAlong = "target_percent_along"
            case speedLimit = "speed_limit"
            case length, use, tunnel
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            beginShapeIndex = try values.decode(Int.self, forKey: .beginShapeIndex)
            endShapeIndex = try values.decode(Int.self, forKey: .endShapeIndex)
            length = try values.decodeIfPresent(Double.self, forKey: .length)
            roadClass = try values.decodeIfPresent(String.self, forKey: .roadClass)
            use = try values.decodeIfPresent(String.self, forKey: .use)
            tunnel = try values.decodeIfPresent(Bool.self, forKey: .tunnel)
            trafficSignal = try values.decodeIfPresent(Bool.self, forKey: .trafficSignal)
            stopSign = try values.decodeIfPresent(Bool.self, forKey: .stopSign)
            endNode = try values.decodeIfPresent(Node.self, forKey: .endNode)
            targetPercentAlong = try values.decodeIfPresent(Double.self, forKey: .targetPercentAlong)
            postedKPH = try? values.decode(Double.self, forKey: .speedLimit)
            unlimited = (try? values.decode(String.self, forKey: .speedLimit)) == "unlimited"
        }

        var endControl: TrafficControl.Kind? {
            guard (targetPercentAlong ?? 1) >= 1 else { return nil }
            if trafficSignal == true || endNode?.trafficSignal == true { return .trafficSignal }
            // Stock trace_attributes does not serialize stop signs. Some servers expose
            // explicit flags; node.stop_impact is a turn-cost factor, not a stop sign.
            if stopSign == true || endNode?.stopSign == true { return .stopSign }
            return nil
        }

        func apply(to segment: inout RouteSegment, usesMPH: Bool) {
            if unlimited {
                segment.speedLimitMps = nil
            } else if let postedKPH, postedKPH > 0 {
                segment.speedLimitMps = postedKPH / 3.6
                segment.speedLimitSource = .posted
            } else if let roadClass, let speeds = Self.defaultSpeeds[roadClass], !isPathOrFerry {
                segment.speedLimitMps = usesMPH ? speeds.mph * 0.44704 : speeds.kph / 3.6
                segment.speedLimitSource = .roadDefault
            }

            let majorClass = ["motorway", "trunk", "primary"].contains(roadClass ?? "")
            let fast = segment.speedLimitMps ?? segment.typicalSpeedMps ?? 0
            segment.isMajorRoad = !isPathOrFerry && (majorClass || (length ?? 0) > 2 && fast >= 22)
            segment.roadKind = roadKind ?? segment.roadKind
        }

        private var isPathOrFerry: Bool {
            switch roadKind {
            case .footpath, .ferry, .track: true
            default: false
            }
        }

        private var roadKind: RoadKind? {
            if tunnel == true { return .tunnel }
            switch use {
            case "ferry", "rail-ferry": return .ferry
            case "track": return .track
            case "footway", "sidewalk", "path", "pedestrian", "pedestrian_crossing",
                 "bridleway", "steps", "cycleway", "mountain_bike": return .footpath
            case "living_street", "driveway", "alley", "parking_aisle", "service_road": return .urbanStreet
            default: break
            }
            switch roadClass {
            case "motorway", "trunk": return .highway
            case "primary", "secondary", "tertiary", "unclassified": return .ruralRoad
            case "residential", "service_other": return .urbanStreet
            default: return nil
            }
        }

        private static let defaultSpeeds: [String: (mph: Double, kph: Double)] = [
            "motorway": (70, 120), "trunk": (65, 100), "primary": (55, 90),
            "secondary": (45, 80), "tertiary": (35, 70), "unclassified": (30, 60),
            "residential": (25, 50), "service_other": (15, 30),
        ]
    }

    let shape: String?
    let edges: [Edge]

    func enrich(_ route: PlannedRoute, routedShape: [Coordinate], usesMPH: Bool, pointLimit: Int) -> PlannedRoute {
        guard !edges.isEmpty, edges.count < pointLimit else { return route }
        let matchedShape: [Coordinate]
        if let shape {
            guard let decoded = Polyline6.decode(shape), decoded.count >= 2 else { return route }
            matchedShape = decoded
        } else {
            matchedShape = routedShape
        }

        let routedDistances = PathDistances(routedShape)
        let traceDistances = PathDistances(matchedShape)
        guard routedDistances.length > 0, traceDistances.length > 0 else { return route }
        let scale = routedDistances.length / traceDistances.length
        // The indices belong to the response shape. Check the geometry before mapping
        // by distance, which also handles different vertex spacing on the same road.
        if matchedShape != routedShape {
            guard abs(routedDistances.length - traceDistances.length) <= 3,
                  matchedShape.indices.allSatisfy({
                      MovementGeodesy.distance(from: matchedShape[$0], to:
                          routedDistances.coordinate(at: traceDistances.values[$0] * scale)) <= 2
                  }),
                  routedShape.indices.allSatisfy({
                      MovementGeodesy.distance(from: routedShape[$0], to:
                          traceDistances.coordinate(at: routedDistances.values[$0] / scale)) <= 2
                  }) else { return route }
        }

        guard let start = route.path.first, let finish = route.path.last else { return route }
        let path = PathDistances(route.path)
        let snappedStart = MovementGeodesy.distance(from: start, to: routedShape[0]) <= 0.1
        let snappedFinish = MovementGeodesy.distance(from: finish, to: routedShape[routedShape.count - 1]) <= 0.1
        var nextPathIndex = 0
        var routedAnchors: [Double] = []
        for (index, point) in routedShape.enumerated() {
            guard !Task.isCancelled else { return route }
            let anchor: Coordinate
            if index == 0, snappedStart {
                anchor = start
            } else if index == routedShape.count - 1, snappedFinish {
                anchor = finish
            } else {
                anchor = point
            }
            guard let match = route.path[nextPathIndex...].firstIndex(of: anchor) else { return route }
            routedAnchors.append(path.values[match])
            nextPathIndex = match + 1
        }
        let offset = routedAnchors[0]
        var routedIndex = 0
        func distance(at index: Int) -> Double {
            let position = traceDistances.values[index] * scale
            while routedIndex + 1 < routedShape.count, routedDistances.values[routedIndex + 1] <= position {
                routedIndex += 1
            }
            if routedIndex == routedShape.count - 1 { return routedAnchors[routedIndex] }
            let start = routedDistances.values[routedIndex]
            let length = routedDistances.values[routedIndex + 1] - start
            let fraction = (position - start) / length
            return routedAnchors[routedIndex]
                + (routedAnchors[routedIndex + 1] - routedAnchors[routedIndex]) * fraction
        }

        var ranges: [(start: Double, end: Double, edge: Edge)] = []
        var controls: [Double: TrafficControl.Kind] = [:]
        func addControl(_ kind: TrafficControl.Kind, before node: Double) {
            let stopLine = max(offset, node - 4)
            guard stopLine > 0, stopLine < path.length else { return }
            if controls[stopLine] == nil || kind == .trafficSignal { controls[stopLine] = kind }
        }

        var previousEndIndex = 0
        for edge in edges {
            guard !Task.isCancelled, edge.beginShapeIndex >= previousEndIndex,
                  edge.endShapeIndex > edge.beginShapeIndex,
                  edge.endShapeIndex < matchedShape.count else { return route }
            previousEndIndex = edge.endShapeIndex
            let begin = distance(at: edge.beginShapeIndex)
            let end = distance(at: edge.endShapeIndex)
            if end > begin { ranges.append((begin, end, edge)) }
            if let control = edge.endControl { addControl(control, before: end) }
            if edge.use == "pedestrian_crossing", route.mode == .walk {
                addControl(.pedestrianCrossing, before: begin)
            }
        }

        let cuts = Set(ranges.flatMap { [$0.start, $0.end] }).union(controls.keys).sorted()
        var enriched = route
        enriched.path = []
        var oldIndices: [Int] = []
        var cutIndices: [Double: Int] = [:]
        var cutIndex = 0
        for (index, coordinate) in route.path.enumerated() {
            guard !Task.isCancelled else { return route }
            let distance = path.values[index]
            while cutIndex < cuts.count && cuts[cutIndex] < distance - 1e-6 {
                let cut = cuts[cutIndex]
                cutIndices[cut] = enriched.path.count
                enriched.path.append(path.coordinate(at: cut))
                cutIndex += 1
            }
            while cutIndex < cuts.count && cuts[cutIndex] <= distance + 1e-6 {
                cutIndices[cuts[cutIndex]] = enriched.path.count
                cutIndex += 1
            }
            oldIndices.append(enriched.path.count)
            enriched.path.append(coordinate)
        }
        guard enriched.path.count <= pointLimit else { return route }

        var rangeIndex = 0
        enriched.segments = []
        for segment in route.segments {
            var cursor = oldIndices[segment.startIndex]
            let end = oldIndices[segment.endIndex]
            if cursor == end { continue }
            while cursor < end {
                guard !Task.isCancelled else { return route }
                var stretch = segment
                stretch.startIndex = cursor
                stretch.endIndex = end
                while rangeIndex < ranges.count {
                    let range = ranges[rangeIndex]
                    let lower = cutIndices[range.start]!
                    let upper = cutIndices[range.end]!
                    if upper <= cursor {
                        rangeIndex += 1
                        continue
                    }
                    if cursor < lower {
                        stretch.endIndex = min(end, lower)
                    } else {
                        stretch.endIndex = min(end, upper)
                        range.edge.apply(to: &stretch, usesMPH: usesMPH)
                    }
                    break
                }
                enriched.segments.append(stretch)
                cursor = stretch.endIndex
            }
        }
        enriched.trafficControls = controls.sorted { $0.key < $1.key }.compactMap { distance, kind in
            cutIndices[distance].map { TrafficControl(pathIndex: $0, kind: kind) }
        }
        return enriched
    }
}

