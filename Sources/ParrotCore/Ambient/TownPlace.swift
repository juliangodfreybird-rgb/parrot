import Foundation

struct TownPlace: Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case favorite, cafe = "café", restaurant, shop, bakery, iceCream = "ice cream shop"
        case pharmacy, library, bench, park

        var indoor: Bool { ![.favorite, .bench, .park].contains(self) }
        var shopfront: Bool { [.shop, .bakery, .iceCream, .pharmacy].contains(self) }
        var label: String { self == .iceCream ? "an ice cream shop" : "a \(rawValue)" }

        var dwellMinutes: ClosedRange<Double> {
            switch self {
            case .favorite, .shop: 5...20
            case .cafe, .library: 15...40
            case .restaurant: 30...60
            case .bakery, .iceCream: 4...12
            case .pharmacy: 4...10
            case .bench: 5...15
            case .park: 10...30
            }
        }

        var defaultHours: Range<Int> {
            switch self {
            case .favorite: 0..<1440
            case .shop, .pharmacy, .library: 540..<1200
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

    struct Bounds: Decodable, Sendable {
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

    let coordinate: Coordinate
    let kind: Kind
    var name: String? = nil
    var openingHours: String? = nil
    var bounds: Bounds? = nil
}

struct TownOpeningHours: Sendable {
    private struct Rule: Sendable {
        let days: Set<Int>
        let start: Int
        let end: Int
        var closed = false
    }

    private static let days = ["Su", "Mo", "Tu", "We", "Th", "Fr", "Sa"]
    private let rules: [Rule]

    init(_ text: String?, defaults: Range<Int>) {
        rules = text.flatMap(Self.parse) ?? [
            Rule(days: Set(0..<7), start: defaults.lowerBound, end: defaults.upperBound),
        ]
    }

    func isOpen(weekday: Int, minute: Int) -> Bool {
        for rule in rules.reversed() {
            if rule.end > rule.start {
                if rule.days.contains(weekday), (rule.start..<rule.end).contains(minute) { return !rule.closed }
            } else if (rule.days.contains(weekday) && minute >= rule.start)
                        || (rule.days.contains((weekday + 6) % 7) && minute < rule.end) {
                return true
            }
        }
        return false
    }

    private static func parse(_ text: String) -> [Rule]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "24/7" { return [Rule(days: Set(0..<7), start: 0, end: 1440)] }
        var rules: [Rule] = []
        for group in trimmed.split(separator: ";") {
            let fields = group.split(whereSeparator: \.isWhitespace)
            guard fields.count == 1 || fields.count == 2, let times = fields.last else { return nil }
            var weekdays = Set(0..<7)
            if fields.count == 2 {
                weekdays.removeAll()
                for selection in fields[0].split(separator: ",") {
                    let range = selection.split(separator: "-", omittingEmptySubsequences: false)
                    guard (1...2).contains(range.count), let first = days.firstIndex(of: String(range[0])),
                          let last = days.firstIndex(of: String(range[range.count - 1])) else { return nil }
                    for offset in 0...((last - first + 7) % 7) { weekdays.insert((first + offset) % 7) }
                }
                guard !weekdays.isEmpty else { return nil }
            }
            if times == "off" || times == "closed" {
                rules.append(Rule(days: weekdays, start: 0, end: 1440, closed: true))
                continue
            }
            for interval in times.split(separator: ",", omittingEmptySubsequences: false) {
                let ends = interval.split(separator: "-", omittingEmptySubsequences: false)
                guard ends.count == 2, let start = parseTime(ends[0]), let end = parseTime(ends[1]),
                      start < 1440, start != end else { return nil }
                rules.append(Rule(days: weekdays, start: start, end: end))
            }
        }
        return trimmed.isEmpty ? nil : rules
    }

    private static func parseTime(_ text: Substring) -> Int? {
        let fields = text.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2, let hour = Int(fields[0]), let minute = Int(fields[1]),
              (0...24).contains(hour), (0..<60).contains(minute), hour != 24 || minute == 0 else { return nil }
        return 60 * hour + minute
    }
}
