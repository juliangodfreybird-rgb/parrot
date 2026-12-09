import Foundation

struct TownVisitHistory {
    private var recentStops: [Coordinate] = []
    private var lastMeal: Date?
    private var lastMealWindow: Date?
    private var lastRefreshment: Date?

    func exploreDuration(explored: Double, approached: Double, random: inout SplitMix64) -> Double {
        // Build up exploration time when approaches have been long, and keep
        // the next phase toward the short end when most walking was exploratory.
        let target = 425 + 0.65 * (approached - explored)
        return min(1_200, max(300, target + random.uniform(in: -110...180)))
    }

    func stopWeight(_ place: TownPlace, minute: Int, approach: Double, target: Double, compact: Bool = false) -> Double {
        let spread = recentStops.reduce(1.0) { weight, coordinate in
            let distance = MovementGeodesy.distance(from: coordinate, to: place.coordinate)
            return weight * min(1, max(0.08, pow(distance / 155, 4)))
        }
        let distanceWeight = compact ? 1 / (1 + approach / 350)
            : 1 / (1 + pow((approach - target) / 220, 2))
        return place.kind.preference(at: minute) * distanceWeight * spread
    }

    func allows(_ kind: TownPlace.Kind, at date: Date, minute: Int, calendar: Calendar) -> Bool {
        if kind == .restaurant {
            guard let window = mealWindow(at: date, minute: minute, calendar: calendar) else { return false }
            return window != lastMealWindow && lastMeal.map { date.timeIntervalSince($0) >= 9_000 } != false
        }
        if [.cafe, .bakery, .iceCream].contains(kind) {
            return lastRefreshment.map { date.timeIntervalSince($0) >= 5_400 } != false
        }
        return true
    }

    mutating func record(_ place: TownPlace, at date: Date, minute: Int, calendar: Calendar) {
        recentStops = Array((recentStops + [place.coordinate]).suffix(2))
        if place.kind == .restaurant {
            lastMeal = date
            lastMealWindow = mealWindow(at: date, minute: minute, calendar: calendar)
        } else if [.cafe, .bakery, .iceCream].contains(place.kind) {
            lastRefreshment = date
        }
    }

    private func mealWindow(at date: Date, minute: Int, calendar: Calendar) -> Date? {
        let hour: Int
        if (690..<840).contains(minute) { hour = 11 }
        else if (1050..<1260).contains(minute) { hour = 17 }
        else { return nil }
        return calendar.date(bySettingHour: hour, minute: 30, second: 0, of: date)
    }
}
