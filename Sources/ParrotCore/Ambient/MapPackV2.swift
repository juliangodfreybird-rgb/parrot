import Foundation

/// Expands the compact wire representation into the same town used by v1 and Overpass.
struct MapPackV2: Decodable {
    private typealias InvalidPack = MapPackSource.InvalidPack
    private typealias RawTown = OverpassStreets.RawTown
    private static let high = ["", "bridleway", "cycleway", "footway", "living_street", "path", "pedestrian",
                               "primary", "primary_link", "residential", "secondary", "secondary_link", "service",
                               "steps", "tertiary", "tertiary_link", "track", "unclassified"]
    private static let services = ["", "other", "driveway", "parking_aisle", "drive-through", "emergency_access",
                                   "alley", "parking", "drive_through"]
    private static let access = ["", "yes", "designated", "permissive", "official", "no", "private", "other"]

    struct IDs {
        var nextPoint: Int64 = -1
        var nextWay: Int64 = 0
        var outlines: [[Coordinate]: Int64] = [:]
    }

    private let version: Int
    private let points: [Int]
    private let border: [[Int64]]
    private let strings: [String]
    private let ways: [[[Int]]]
    private let places: [TownPlace]
    private let buildings: [[Int]]

    private static func origin(_ tile: String) throws -> (lat: Int, lon: Int) {
        let labels = tile.split(separator: "_")
        func fixed(_ label: Substring, negative: Character, limit: Double) throws -> Int {
            guard let value = Double(label.dropFirst()), (0...limit).contains(value) else {
                throw InvalidPack.format
            }
            return Int((value * 1_000_000).rounded()) * (label.first == negative ? -1 : 1)
        }
        guard labels.count == 2 else { throw InvalidPack.format }
        return try (fixed(labels[0], negative: "s", limit: 90), fixed(labels[1], negative: "w", limit: 180))
    }

    static func cellID(_ tile: String) throws -> String {
        let origin = try origin(tile)
        func label(_ fixed: Int, _ positive: String, _ negative: String) -> String {
            let degree = Int(floor(Double(fixed) / 1_000_000))
            return degree < 0 ? "\(negative)\(-degree)" : "\(positive)\(degree)"
        }
        return "\(label(origin.lat, "n", "s"))_\(label(origin.lon, "e", "w"))"
    }

    func town(in tile: String, ids: inout IDs) throws -> OverpassStreets.RawTown {
        guard version == 2 else { throw InvalidPack.format }
        let origin = try Self.origin(tile)
        let coordinates = try Self.coordinates(points, from: origin)
        var shared: [Int: Int64] = [:]
        var usedKeys: Set<Int64> = []
        for entry in border {
            guard entry.count == 2, coordinates.indices.contains(Int(entry[0])), entry[1] > 0,
                  shared[Int(entry[0])] == nil, usedKeys.insert(entry[1]).inserted else {
                throw InvalidPack.format
            }
            shared[Int(entry[0])] = entry[1]
        }

        var pointIDs: [Int64] = []
        var rawPoints: [Int64: Coordinate] = [:]
        for (index, coordinate) in coordinates.enumerated() {
            let id = shared[index] ?? ids.nextPoint
            if id < 0 { ids.nextPoint -= 1 }
            pointIDs.append(id)
            rawPoints[id] = coordinate
        }
        let rawWays = try ways.map { row in
            guard row.count == 2, row[1].count >= 2 else { throw InvalidPack.format }
            let tags = try roadTags(row[0])
            let nodes = try row[1].map { index in
                guard pointIDs.indices.contains(index) else { throw InvalidPack.format }
                return pointIDs[index]
            }
            ids.nextWay += 1
            return RawTown.Way(id: ids.nextWay, nodes: nodes, tags: tags)
        }
        let rawBuildings = try buildings.map { ring in
            let outline = try Self.coordinates(ring, from: origin)
            guard outline.count >= 3 else { throw InvalidPack.format }
            let id = ids.outlines[outline] ?? Int64(ids.outlines.count)
            ids.outlines[outline] = id
            return TownBuilding(id: id, outline: outline)
        }
        let rawPlaces = try places.map { place in
            var place = place
            if let local = place.buildingID {
                guard rawBuildings.indices.contains(Int(local)) else { throw InvalidPack.format }
                place.buildingID = rawBuildings[Int(local)].id
            }
            return place
        }
        return .init(points: rawPoints, ways: rawWays, places: rawPlaces, buildings: rawBuildings, osmTimestamp: nil)
    }

    private func roadTags(_ codes: [Int]) throws -> [String: String] {
        guard codes.count == 7, (0...3).contains(codes[6]), codes[0] > 0 else { throw InvalidPack.format }
        let fields = [("highway", Self.high), ("name", strings), ("service", Self.services),
                      ("access", Self.access), ("foot", Self.access), ("bicycle", Self.access)]
        var tags: [String: String] = [:]
        for (index, (key, table)) in fields.enumerated() {
            let code = codes[index]
            guard table.indices.contains(code) else { throw InvalidPack.format }
            if code != 0 { tags[key] = table[code] }
        }
        if codes[6] & 1 != 0 { tags["tunnel"] = "yes" }
        if codes[6] & 2 != 0 { tags["footway"] = "sidewalk" }
        return tags
    }

    private static func coordinates(_ deltas: [Int], from origin: (lat: Int, lon: Int)) throws -> [Coordinate] {
        guard deltas.count.isMultiple(of: 2) else { throw InvalidPack.format }
        var (lat, lon) = origin
        var result: [Coordinate] = []
        result.reserveCapacity(deltas.count / 2)
        for index in stride(from: 0, to: deltas.count, by: 2) {
            let dy = deltas[index], dx = deltas[index + 1]
            guard (-180_000_000...180_000_000).contains(dy),
                  (-180_000_000..<180_000_000).contains(dx) else { throw InvalidPack.format }
            lat += dy
            guard (-90_000_000...90_000_000).contains(lat) else { throw InvalidPack.format }
            lon += dx
            if lon < -180_000_000 { lon += 360_000_000 }
            if lon >= 180_000_000 { lon -= 360_000_000 }
            result.append(Coordinate(latitude: Double(lat) / 1e6, longitude: Double(lon) / 1e6))
        }
        return result
    }
}
