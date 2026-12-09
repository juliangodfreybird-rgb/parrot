import Foundation

enum TownTimeZone {
    // Approximate regional bounds. Overlapping boxes are checked in this order
    // so coastal and irregular zones can use several smaller boxes.
    private static let regions: [(ClosedRange<Double>, ClosedRange<Double>, String)] = [
        (18...23, -161 ... -154, "Pacific/Honolulu"),
        (51...72, 172...180, "America/Adak"),
        (51...72, -180 ... -169, "America/Adak"),
        (51...72, -169 ... -130, "America/Anchorage"),
        (32...49, -125 ... -120, "America/Los_Angeles"),
        (34...49, -120 ... -117, "America/Los_Angeles"),
        (35...43, -117 ... -114.99, "America/Los_Angeles"),
        (31...37, -114.99 ... -109.04, "America/Phoenix"),
        (31...49, -114 ... -102, "America/Denver"),
        (43...49, -117 ... -114, "America/Denver"),
        (38...47, -86 ... -82, "America/New_York"),
        (25...49, -107 ... -85, "America/Chicago"),
        (25...37, -85 ... -75, "America/New_York"),
        (37...49, -85 ... -66, "America/New_York"),
        (49...61, -8.7...2, "Europe/London"),
        (34...71, 22...33, "Europe/Athens"),
        (47...71, 21...33, "Europe/Helsinki"),
        (36...71, -10...22, "Europe/Paris"),
    ]

    static func at(_ coordinate: Coordinate) -> TimeZone {
        guard coordinate.isValid else { return .gmt }
        for (latitudes, longitudes, identifier) in regions
            where latitudes.contains(coordinate.latitude) && longitudes.contains(coordinate.longitude) {
            if let zone = TimeZone(identifier: identifier) { return zone }
        }
        return TimeZone(secondsFromGMT: Int((coordinate.longitude / 15).rounded()) * 3600) ?? .gmt
    }
}
