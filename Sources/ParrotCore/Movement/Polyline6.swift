enum Polyline6 {
    static func decode(_ encoded: String, limit: Int = 50_000) -> [Coordinate]? {
        var bytes = encoded.utf8.makeIterator()
        var latitude: Int64 = 0
        var longitude: Int64 = 0
        var points: [Coordinate] = []

        while let first = bytes.next() {
            guard !Task.isCancelled, points.count < limit,
                  let latitudeDelta = readDelta(startingWith: first, bytes: &bytes),
                  let second = bytes.next(),
                  let longitudeDelta = readDelta(startingWith: second, bytes: &bytes) else {
                return nil
            }
            latitude += latitudeDelta
            longitude += longitudeDelta
            let point = Coordinate(
                latitude: Double(latitude) / 1_000_000, longitude: Double(longitude) / 1_000_000
            )
            guard point.isValid else { return nil }
            points.append(point)
        }
        return points.isEmpty ? nil : points
    }

    private static func readDelta(startingWith first: UInt8, bytes: inout String.UTF8View.Iterator) -> Int64? {
        var value: Int64 = 0
        var byte = first
        // Six groups hold the largest possible delta between valid coordinates.
        for shift in stride(from: 0, through: 25, by: 5) {
            guard (63...126).contains(byte) else { return nil }
            let chunk = byte - 63
            value |= Int64(chunk & 31) << shift
            if chunk < 32 {
                let magnitude = value >> 1
                return value & 1 == 0 ? magnitude : -magnitude - 1
            }
            guard let next = bytes.next() else { return nil }
            byte = next
        }
        return nil
    }
}
