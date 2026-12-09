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
            "shape", "edge.begin_shape_index", "edge.end_shape_index", "edge.length", "edge.way_id",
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
        let wayID: Int64?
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
            case wayID = "way_id"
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
            wayID = (ParrotLog.optional(.planner, "ValhallaTraceAttributes.init", operation: { try values.decode(Int64.self, forKey: .wayID) }))
                ?? (ParrotLog.optional(.planner, "ValhallaTraceAttributes.init", operation: { try values.decode(String.self, forKey: .wayID) })).flatMap(Int64.init)
            length = try values.decodeIfPresent(Double.self, forKey: .length)
            roadClass = try values.decodeIfPresent(String.self, forKey: .roadClass)
            use = try values.decodeIfPresent(String.self, forKey: .use)
            tunnel = try values.decodeIfPresent(Bool.self, forKey: .tunnel)
            trafficSignal = try values.decodeIfPresent(Bool.self, forKey: .trafficSignal)
            stopSign = try values.decodeIfPresent(Bool.self, forKey: .stopSign)
            endNode = try values.decodeIfPresent(Node.self, forKey: .endNode)
            targetPercentAlong = try values.decodeIfPresent(Double.self, forKey: .targetPercentAlong)
            postedKPH = ParrotLog.optional(.planner, "ValhallaTraceAttributes.init", operation: { try values.decode(Double.self, forKey: .speedLimit) })
            unlimited = (ParrotLog.optional(.planner, "ValhallaTraceAttributes.init", operation: { try values.decode(String.self, forKey: .speedLimit) })) == "unlimited"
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

    let shape: String
    let edges: [Edge]

    struct MatchedEdge {
        let start: Double
        let end: Double
        let wayID: Int64?
    }

    func enrich(_ route: PlannedRoute, routedShape: [Coordinate], usesMPH: Bool,
                pointLimit: Int) -> (route: PlannedRoute, edges: [MatchedEdge])? {
        guard routedShape.count >= 2, !edges.isEmpty, edges.count < pointLimit,
              let matchedShape = Polyline6.decode(shape, limit: pointLimit), matchedShape.count >= 2 else {
            return nil
        }
        let alignmentTolerance = 2.0

        let routedDistances = PathDistances(routedShape)
        let traceDistances = PathDistances(matchedShape)
        guard routedDistances.length > 0, traceDistances.length > 0 else { return nil }
        let scale = routedDistances.length / traceDistances.length
        // The indices belong to the response shape. Check the geometry before mapping
        // by distance, which also handles different vertex spacing on the same road.
        if matchedShape != routedShape {
            guard abs(routedDistances.length - traceDistances.length) <= 3,
                  matchedShape.indices.allSatisfy({
                      MovementGeodesy.distance(from: matchedShape[$0], to:
                          routedDistances.coordinate(at: traceDistances.values[$0] * scale)) <= alignmentTolerance
                  }),
                  routedShape.indices.allSatisfy({
                      MovementGeodesy.distance(from: routedShape[$0], to:
                          traceDistances.coordinate(at: routedDistances.values[$0] / scale)) <= alignmentTolerance
                  }) else { return nil }
        }

        guard let start = route.path.first, let finish = route.path.last else { return nil }
        let path = PathDistances(route.path)
        let snappedStart = MovementGeodesy.distance(from: start, to: routedShape[0]) <= 0.1
        let snappedFinish = MovementGeodesy.distance(from: finish, to: routedShape[routedShape.count - 1]) <= 0.1
        var nextPathIndex = 0
        var routedAnchors: [Double] = []
        for (index, point) in routedShape.enumerated() {
            guard !Task.isCancelled else { return nil }
            let anchor: Coordinate
            if index == 0, snappedStart {
                anchor = start
            } else if index == routedShape.count - 1, snappedFinish {
                anchor = finish
            } else {
                anchor = point
            }
            guard let match = route.path[nextPathIndex...].firstIndex(of: anchor) else { return nil }
            routedAnchors.append(path.values[match])
            nextPathIndex = match + 1
        }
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
        func addControl(_ kind: TrafficControl.Kind, at node: Double) {
            if controls[node] == nil || kind == .trafficSignal { controls[node] = kind }
        }

        var previousEndIndex = 0
        for edge in edges {
            guard !Task.isCancelled, edge.beginShapeIndex >= previousEndIndex,
                  edge.endShapeIndex > edge.beginShapeIndex,
                  edge.endShapeIndex < matchedShape.count else { return nil }
            previousEndIndex = edge.endShapeIndex
            let begin = distance(at: edge.beginShapeIndex)
            let end = distance(at: edge.endShapeIndex)
            guard end > begin,
                  MovementGeodesy.distance(from: matchedShape[edge.beginShapeIndex],
                                           to: path.coordinate(at: begin)) <= alignmentTolerance,
                  MovementGeodesy.distance(from: matchedShape[edge.endShapeIndex],
                                           to: path.coordinate(at: end)) <= alignmentTolerance else { return nil }
            ranges.append((begin, end, edge))
            if let control = edge.endControl { addControl(control, at: end) }
            if edge.use == "pedestrian_crossing", route.mode == .walk {
                addControl(.pedestrianCrossing, at: begin)
            }
        }

        let cuts = Set(ranges.flatMap { [$0.start, $0.end] }).union(controls.keys).sorted()
        guard let (cutPath, oldIndices, cutIndices) = path.inserting(cuts, pointLimit: pointLimit) else { return nil }
        var enriched = route
        enriched.path = cutPath
        var rangeIndex = 0
        enriched.segments = []
        for segment in route.segments {
            var cursor = oldIndices[segment.startIndex]
            let end = oldIndices[segment.endIndex]
            if cursor == end { continue }
            while cursor < end {
                guard !Task.isCancelled else { return nil }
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
        enriched.segments.append(contentsOf: enriched.trafficControls.map { MovementTraffic.marker(at: $0.pathIndex) })
        return (enriched, ranges.map { MatchedEdge(start: $0.start, end: $0.end, wayID: $0.edge.wayID) })
    }
}

