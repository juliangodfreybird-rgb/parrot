import Foundation

struct TownPlace: Codable, Sendable, Hashable {
    enum Kind: String, CaseIterable, Codable, Sendable {
        case favorite, cafe = "café", restaurant, shop, bakery, iceCream = "ice cream shop"
        case pharmacy, library, museum, bench, park

        var indoor: Bool { ![.favorite, .bench, .park].contains(self) }
        var shopfront: Bool { [.shop, .bakery, .iceCream, .pharmacy].contains(self) }
        var label: String { self == .iceCream ? "an ice cream shop" : "a \(rawValue)" }

        var dwellMinutes: ClosedRange<Double> {
            switch self {
            case .favorite: 5...20
            case .shop: 4...10
            case .cafe: 12...30
            case .library, .museum: 15...40
            case .restaurant: 30...55
            case .bakery, .iceCream: 4...10
            case .pharmacy: 4...10
            case .bench: 5...12
            case .park: 10...25
            }
        }

        func dwell(random: inout SplitMix64, minutes: ClosedRange<Double>) -> Double {
            let range = self == .shop && random.uniform() < 0.2 ? 10...18 : minutes
            return random.uniform(in: range) * 60
        }

        var defaultHours: Range<Int> {
            switch self {
            case .favorite: 0..<1440
            case .shop, .pharmacy, .library, .museum: 540..<1200
            case .cafe, .bakery: 420..<1080
            case .iceCream: 660..<1260
            case .restaurant: 660..<1320
            case .bench, .park: 420..<1260
            }
        }

        func preference(at minute: Int) -> Double {
            switch self {
            case .cafe, .bakery: minute < 660 ? 2.6 : 1
            case .restaurant: (690..<840).contains(minute) || (1050..<1260).contains(minute) ? 2.8 : 0.55
            case .bench, .park: (480..<1080).contains(minute) ? 1.5 : 0.5
            default: 1
            }
        }
    }

    struct Bounds: Codable, Sendable, Hashable {
        let minlat: Double
        let minlon: Double
        let maxlat: Double
        let maxlon: Double

        func contains(_ point: Coordinate) -> Bool {
            guard point.latitude >= minlat, point.latitude <= maxlat else { return false }
            if minlon <= maxlon { return point.longitude >= minlon && point.longitude <= maxlon }
            return point.longitude >= minlon || point.longitude <= maxlon
        }
    }

    private static let excludedNameFragments = ["funeral", "mortuary", "bail", "storage"]

    static func allowsStopName(_ name: String?) -> Bool {
        guard let name else { return true }
        let lowercase = name.lowercased()
        return !excludedNameFragments.contains { lowercase.contains($0) }
    }

    let coordinate: Coordinate
    let kind: Kind
    var name: String? = nil
    var openingHours: String? = nil
    var bounds: Bounds? = nil
    var entrance: Coordinate? = nil
    var buildingID: Int64? = nil
}

struct TownOpeningHours: Sendable {
    private struct Rule: Sendable {
        let days: Set<Int>
        let times: [Range<Int>]
        var closed = false
    }

    private static let days = ["Su", "Mo", "Tu", "We", "Th", "Fr", "Sa"]
    private static let allDays = Set(0..<7)
    private let rules: [Rule]

    init(_ text: String?, defaults: Range<Int>) {
        rules = text.flatMap(Self.parse) ?? [Rule(days: Self.allDays, times: [defaults])]
    }

    func isOpen(weekday: Int, minute: Int) -> Bool {
        var canCarryFromYesterday = true
        for rule in rules.reversed() {
            if rule.days.contains(weekday) {
                if rule.times.contains(where: { $0.contains(minute) }) { return !rule.closed }
            }
            if canCarryFromYesterday, rule.days.contains((weekday + 6) % 7) {
                if rule.times.contains(where: { $0.contains(minute + 1440) }) { return !rule.closed }
                if !rule.closed { canCarryFromYesterday = false }
            }
            // A later opening schedule replaces earlier schedules for the
            // selected day. A timed closure affects only its own intervals.
            if !rule.closed, rule.days.contains(weekday) { return false }
        }
        return false
    }

    private static func parse(_ text: String) -> [Rule]? {
        var rules: [Rule] = []
        for raw in text.split(separator: ";") {
            let group = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: #"\s*([,-])\s*"#, with: "$1", options: .regularExpression)
            let fields = group.split(whereSeparator: \.isWhitespace)
            guard let first = fields.first else { return nil }
            if fields.count == 1, first == "24/7" {
                rules.append(Rule(days: allDays, times: [0..<1440]))
                continue
            }
            var weekdays = allDays
            var schedule = fields[...]
            if first.first?.isLetter == true, first != "off", first != "closed" {
                weekdays = []
                for selection in first.split(separator: ",", omittingEmptySubsequences: false) {
                    if selection == "PH" { continue }
                    let range = selection.split(separator: "-", omittingEmptySubsequences: false)
                    guard (1...2).contains(range.count), let first = days.firstIndex(of: String(range[0])),
                          let last = days.firstIndex(of: String(range[range.count - 1])) else { return nil }
                    for offset in 0...((last - first + 7) % 7) { weekdays.insert((first + offset) % 7) }
                }
                schedule.removeFirst()
                if weekdays.isEmpty { continue }
            }
            let closed = schedule.last == "off" || schedule.last == "closed"
            if closed { schedule.removeLast() }
            if closed, schedule.isEmpty {
                rules.append(Rule(days: weekdays, times: [0..<1440], closed: true))
                continue
            }
            guard schedule.count == 1, let intervals = schedule.first else { return nil }
            var times: [Range<Int>] = []
            for interval in intervals.split(separator: ",", omittingEmptySubsequences: false) {
                let ends = interval.split(separator: "-", omittingEmptySubsequences: false)
                guard ends.count == 2, let start = parseTime(ends[0]), let end = parseTime(ends[1]),
                      start < 1440, start != end else { return nil }
                times.append(start..<(end < start ? end + 1440 : end))
            }
            rules.append(Rule(days: weekdays, times: times, closed: closed))
        }
        return rules.isEmpty ? nil : rules
    }

    private static func parseTime(_ text: Substring) -> Int? {
        let fields = text.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2, (1...2).contains(fields[0].count), fields[1].count == 2,
              fields.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let hour = Int(fields[0]), let minute = Int(fields[1]),
              (0...48).contains(hour), (0..<60).contains(minute), hour != 48 || minute == 0 else { return nil }
        return 60 * hour + minute
    }
}
