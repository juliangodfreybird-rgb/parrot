import Foundation
import CoreFoundation

public struct AssistantPlace: Sendable, Equatable {
    public let name: String
    public let coordinate: Coordinate
    public let address: String?
    public let openingHours: String?
    public let locality: String?
    public let country: String?
    public let isCurrentLocation: Bool

    public init(name: String, coordinate: Coordinate, address: String? = nil, openingHours: String? = nil,
                locality: String? = nil, country: String? = nil, isCurrentLocation: Bool = false) {
        self.name = name
        self.coordinate = coordinate
        self.address = address
        self.openingHours = openingHours
        self.locality = locality
        self.country = country
        self.isCurrentLocation = isCurrentLocation
    }
}

public enum AssistantSetup: Sendable, Equatable {
    case teleport(AssistantPlace)
    case route(stops: [AssistantPlace], mode: TravelMode, speedPercent: Int?)
    // Plan-only actions. A tab route has explicit waypoints, while travel starts from the confirmed fix.
    case travel(to: AssistantPlace, mode: TravelMode)
    case stay(at: AssistantPlace)
    case wander(WanderArea)
    case house(HouseArea)

    public var title: String {
        switch self {
        case let .teleport(place): "Teleport to \(place.name)"
        case let .route(stops, mode, _):
            "\(mode.rawValue.capitalized) to \(stops.last?.name ?? "destination")"
        case let .travel(place, mode): "\(mode.rawValue.capitalized) to \(place.name)"
        case let .stay(place): "Stay at \(place.name)"
        case let .wander(area):
            switch area.style {
            case .town: "Town Wander"
            case .park: "Park Wander"
            }
        case .house: "House"
        }
    }

    public var endsOnArrival: Bool {
        switch self {
        case .route, .travel: true
        default: false
        }
    }
}

public struct AssistantStep: Sendable, Equatable {
    public let setup: AssistantSetup
    /// Zero means no travel estimate or an immediate Teleport step.
    public let minutes: Int

    public init(setup: AssistantSetup, minutes: Int) {
        self.setup = setup
        self.minutes = minutes
    }

    static let countRange = 1...8
    static let minuteRange = 1...720
    static let maximumTotalMinutes = 960
    private static let maximumTravelMinutes = 120

    public static func estimatedTravelMinutes(mode: TravelMode, waypoints: [Coordinate]) -> Int {
        let kilometersPerHour: Double = switch mode {
        case .walk: 5
        case .bike: 15
        case .drive: 40
        }
        return max(1, Int((travelMeters(waypoints) * 1.3 * 60 / (kilometersPerHour * 1_000)).rounded(.up)))
    }

    private static func travelMeters(_ waypoints: [Coordinate]) -> Double {
        zip(waypoints, waypoints.dropFirst()).reduce(0.0) {
            $0 + MovementGeodesy.distance(from: $1.0, to: $1.1)
        }
    }

    private static func travelSummary(
        number: Int, mode: TravelMode, waypoints: [Coordinate], from: String, to: String, minutes: Int
    ) -> String {
        var distance = ""
        if waypoints.count >= 2, waypoints.allSatisfy(\.isValid) {
            let kilometers = Int((travelMeters(waypoints) / 1_000).rounded())
            distance = kilometers == 0 ? " <1 km" : " \(kilometers) km"
        }
        let duration = switch (minutes / 60, minutes % 60) {
        case (0, let remainder): "\(remainder) min"
        case (let hours, 0): "\(hours) h"
        case (let hours, let remainder): "\(hours) h \(remainder) min"
        }
        return "Leg \(number): \(mode.rawValue)\(distance) from \(from) to \(to) ≈ \(duration)."
    }

    @discardableResult
    public static func validate(_ steps: [Self], from origin: Coordinate? = nil) throws(AssistantToolError) -> [Self] {
        guard countRange.contains(steps.count) else {
            throw AssistantToolError("A plan needs 1–8 steps.")
        }
        var arrival: Coordinate?
        var position = origin
        var positionName = "the current location"
        var travelSummaries: [String] = []
        var hasLongTravel = false
        var validated: [Self] = []
        for step in steps {
            var minutes = step.minutes
            switch step.setup {
            case let .travel(place, mode):
                let start = position.flatMap { $0.isValid ? $0 : nil }
                guard minutes != 0 || start != nil else {
                    throw AssistantToolError("Parrot couldn’t estimate travel from your current location. Allow location access or start with a Teleport step.")
                }
                let points = [start].compactMap { $0 } + [place.coordinate]
                if minutes >= 0, start != nil {
                    minutes = max(minutes, estimatedTravelMinutes(mode: mode, waypoints: points))
                }
                travelSummaries.append(travelSummary(number: travelSummaries.count + 1, mode: mode, waypoints: points,
                                                     from: positionName, to: place.name, minutes: minutes))
                arrival = place.coordinate
                position = arrival
                positionName = place.name
            case let .teleport(place):
                arrival = place.coordinate
                position = arrival
                positionName = place.name
            case let .stay(place):
                guard arrival == place.coordinate else {
                    throw AssistantToolError("Put a travel step to the same place before a stay.")
                }
            case let .route(stops, mode, _):
                let points = [position].compactMap { $0 } + stops.map(\.coordinate)
                if minutes == 0 {
                    minutes = estimatedTravelMinutes(mode: mode, waypoints: points)
                }
                let destination = stops.last?.name ?? "the destination"
                travelSummaries.append(travelSummary(number: travelSummaries.count + 1, mode: mode, waypoints: points,
                                                     from: position == nil ? stops.first?.name ?? positionName : positionName,
                                                     to: destination, minutes: minutes))
                arrival = stops.last?.coordinate
                position = arrival
                positionName = destination
            case let .wander(area):
                arrival = nil
                position = area.startPoint ?? area.center
                positionName = "the wander area"
            case let .house(area):
                arrival = nil
                position = area.outline.first
                positionName = "the house"
            }
            if step.setup.endsOnArrival {
                guard minutes >= 1 else { throw AssistantToolError("Travel estimates must be positive.") }
                hasLongTravel = hasLongTravel || minutes > maximumTravelMinutes
            } else if !minuteRange.contains(minutes) {
                guard minutes == 0, case .teleport = step.setup else {
                    throw AssistantToolError("Step durations must be from 1 minute to 12 hours.")
                }
            }
            validated.append(Self(setup: step.setup, minutes: minutes))
        }
        let exceedsPlanCap = validated.reduce(0) { $0 + min($1.minutes, maximumTotalMinutes + 1) } > maximumTotalMinutes
        if exceedsPlanCap || hasLongTravel {
            let reason = exceedsPlanCap
                ? "Keep the plan to 16 hours or less."
                : "Keep each travel leg to 2 hours or less."
            guard !travelSummaries.isEmpty else { throw AssistantToolError(reason) }
            let guidance = "Use mode \"drive\" for legs longer than about 5 km unless the user asked to walk or bike that far. Shorten the itinerary if needed."
            throw AssistantToolError(([reason] + travelSummaries + [guidance]).joined(separator: "\n"))
        }
        return validated
    }
}

/// The only app-wide settings available to the assistant.
public enum AssistantSetting: String, CaseIterable, Sendable {
    case units, signalBars = "signal_bars", followRealRoads = "follow_real_roads"

    public var label: String {
        switch self {
        case .units: "Units"
        case .signalBars: "Signal bars"
        case .followRealRoads: "Use real roads"
        }
    }

    var values: [String] {
        switch self {
        case .units: ["mph", "kmh"]
        case .signalBars: ["auto", "1", "2", "3", "4"]
        case .followRealRoads: ["true", "false"]
        }
    }
}

public struct AssistantSettingChange: Sendable, Equatable {
    public let setting: AssistantSetting
    public let before: String
    public let after: String
}

public struct AssistantSavedItem: Sendable, Equatable {
    public enum Kind: String, CaseIterable, Sendable {
        case favorite, route, wander, house, home
    }

    public let id: String
    public let kind: Kind
    public let name: String
    public let setup: AssistantSetup

    public init(id: String, kind: Kind, name: String, setup: AssistantSetup) {
        self.id = id
        self.kind = kind
        self.name = name
        self.setup = setup
    }
}

public struct AssistantToolError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// The tool adapter can prepare drafts, read/write a small set of preferences and manage saves.
@MainActor
public protocol AssistantApp {
    var canMakeChanges: Bool { get }
    var canUndoSettings: Bool { get }
    func currentLocation() async -> Coordinate?
    /// A nil anchor requests a global search without a device or map region.
    func findPlaces(_ query: String, near: Coordinate?, geocode: Bool) async throws -> [AssistantPlace]
    func houseOutline(at coordinate: Coordinate) async -> [Coordinate]
    func prepare(_ setup: AssistantSetup) throws
    func setting(_ setting: AssistantSetting) -> String
    func set(_ setting: AssistantSetting, value: String)
    func savedItems() -> [AssistantSavedItem]
    func createSave(name: String, setup: AssistantSetup) throws -> AssistantSavedItem
    func deleteSave(_ item: AssistantSavedItem) throws
}

public extension AssistantApp {
    var canUndoSettings: Bool { canMakeChanges }
    func currentLocation() async -> Coordinate? { nil }
}

/// Create one for each user submission. Handles and deletion rights never carry to another request.
@MainActor
public final class AssistantTools {
    private let app: any AssistantApp
    private let onSettingChange: (AssistantSettingChange) -> Void
    private var places: [String: AssistantPlace] = [:]
    private var listedSaves: [String: AssistantSavedItem] = [:]
    private var created: [String: AssistantSavedItem] = [:]
    private var prepared: AssistantSetup?
    var hasSetup: Bool { prepared != nil || !steps.isEmpty }
    public private(set) var steps: [AssistantStep] = []
    public private(set) var changes: [AssistantSettingChange] = []

    public init(app: any AssistantApp, onSettingChange: @escaping (AssistantSettingChange) -> Void = { _ in }) {
        self.app = app
        self.onSettingChange = onSettingChange
    }

    /// Returns false while changes are locked. Preserve newer edits made outside this request.
    @discardableResult
    public static func undoSettings(_ changes: [AssistantSettingChange], in app: any AssistantApp) -> Bool {
        guard app.canUndoSettings else { return false }
        for setting in AssistantSetting.allCases {
            let edits = changes.filter { $0.setting == setting }
            var value = app.setting(setting)
            let original = value
            for edit in edits.reversed() {
                guard edit.after == value else { break }
                value = edit.before
            }
            if original != value { app.set(setting, value: value) }
        }
        return true
    }

    func call(_ name: String, arguments: [String: Any]) async -> [String: Any] {
        do {
            try Task.checkCancellation()
            return try await run(name, arguments)
        } catch let error as AssistantToolError {
            return ["error": error.message]
        } catch {
            return ["error": "Parrot couldn’t complete that tool request."]
        }
    }

    private func run(_ name: String, _ args: [String: Any]) async throws -> [String: Any] {
        switch name {
        case "search_places", "geocode":
            return try await search(args, geocode: name == "geocode")
        case "current_place":
            let current = try await currentPlace()
            return ["places": register([current], distanceFrom: current.coordinate, searchResult: true)]
        case "find_house_outline":
            let center = try place(try text(args, "place_id"))
            let outline = await app.houseOutline(at: center.coordinate)
            try Task.checkCancellation()
            guard !outline.isEmpty else {
                throw AssistantToolError("No downloaded building outline covers that place. Use a saved House or ask the user to draw the outline.")
            }
            return ["corners": register(labeled(outline, name: center.name, kind: "corner"))]
        case "list_settings":
            return ["settings": AssistantSetting.allCases.map {
                ["setting": $0.rawValue, "value": app.setting($0), "allowed_values": $0.values]
            }]
        case "change_setting":
            try requireEditable()
            guard let setting = (args["setting"] as? String).flatMap(AssistantSetting.init(rawValue:)),
                  let value = args["value"] as? String, setting.values.contains(value) else {
                throw AssistantToolError("That setting or value is unavailable. Use list_settings.")
            }
            let old = app.setting(setting)
            if value != old {
                app.set(setting, value: value)
                let change = AssistantSettingChange(setting: setting, before: old, after: value)
                changes.append(change)
                onSettingChange(change)
            }
            return ["setting": setting.rawValue, "value": value]
        case "list_saved":
            let kind = try text(args, "kind")
            guard kind == "all" || AssistantSavedItem.Kind(rawValue: kind) != nil else {
                throw AssistantToolError("Choose a supported saved item kind.")
            }
            let items = app.savedItems().filter { kind == "all" || $0.kind.rawValue == kind }
            let offset = try integer(args, "offset", range: 0...Int.max) ?? 0
            let page = items.dropFirst(offset).prefix(50)
            for item in page { listedSaves[item.id] = item }
            var result: [String: Any] = ["items": page.map(summary)]
            if offset < items.count, items.count - offset > page.count {
                result["next_offset"] = offset + page.count
            }
            return result
        case "get_saved":
            let item = try saved(args)
            return ["item": summary(item), "places": register(Array(points(in: item.setup, named: item.name).prefix(150)))]
        case "load_saved":
            try requireEditable()
            let item = try saved(args)
            try app.prepare(item.setup)
            prepared = item.setup
            steps = []
            return ["loaded": summary(item)]
        case "set_up":
            try requireEditable()
            let origin = if args["to"] != nil, args["kind"] as? String == "route", args["saved_id"] == nil {
                try await currentPlace(isRouteOrigin: true)
            } else { nil as AssistantPlace? }
            let setup = try parseSetup(args, routeOrigin: origin)
            let duration = try integer(args, "duration_minutes", range: AssistantStep.minuteRange)
            try requireEditable()
            if let duration {
                guard case .wander = setup else {
                    throw AssistantToolError("A setup duration is available for Wander.")
                }
                steps = [AssistantStep(setup: setup, minutes: duration)]
            } else {
                try app.prepare(setup)
                steps = []
            }
            prepared = setup
            var result: [String: Any] = ["prepared": setup.title]
            result["duration_minutes"] = duration
            return result
        case "create_save":
            try requireEditable()
            let name = try text(args, "name")
            let setup = try args["setup"].map { value in
                guard let data = value as? [String: Any] else { throw AssistantToolError("Provide a valid setup.") }
                return try self.parseSetup(data)
            } ?? prepared
            guard let setup else { throw AssistantToolError("Provide a setup or prepare one first.") }
            let item = try app.createSave(name: name, setup: setup)
            created[item.id] = item
            listedSaves[item.id] = item
            return ["created": summary(item)]
        case "delete_save":
            try requireEditable()
            let id = try text(args, "id")
            guard let item = created[id] else {
                throw AssistantToolError("Only items created during this request can be deleted.")
            }
            try app.deleteSave(item)
            created[id] = nil
            listedSaves[id] = nil
            return ["deleted": id]
        case "propose_plan":
            try requireEditable()
            guard let entries = args["steps"] as? [[String: Any]], AssistantStep.countRange.contains(entries.count) else {
                throw AssistantToolError("Provide 1–8 steps.")
            }
            let proposed = try entries.map(parseStep)
            let origin = if proposed.first?.setup.endsOnArrival == true {
                await app.currentLocation()
            } else { nil as Coordinate? }
            try requireEditable()
            steps = try AssistantStep.validate(proposed, from: origin)
            return ["steps": steps.map { ["setup": $0.setup.title, "minutes": $0.minutes] }]
        default:
            throw AssistantToolError("Unknown tool. Only setup tools are available.")
        }
    }

    private func search(_ args: [String: Any], geocode: Bool) async throws -> [String: Any] {
        let queries: [String]
        let batched = args["queries"] != nil
        if batched {
            guard !geocode, args["query"] == nil, let entries = args["queries"] as? [String],
                  (1...8).contains(entries.count) else {
                throw AssistantToolError("Provide one query or an array of 1–8 search queries.")
            }
            queries = try entries.map { try searchText(["query": $0], "query") }
        } else {
            queries = [try searchText(args, "query")]
        }
        let near: Coordinate?
        if args["near"] != nil {
            let region = try searchText(args, "near")
            near = try await app.findPlaces(region, near: nil, geocode: true)
                .first(where: { $0.coordinate.isValid })?.coordinate
            guard near != nil else { throw AssistantToolError("Couldn’t find that region. Try a city and country.") }
        } else {
            near = try optionalPlace(args, "near_id")?.coordinate
        }
        let user = await app.currentLocation().flatMap { $0.isValid ? $0 : nil }
        var groups: [[String: Any]] = []
        for query in queries {
            try Task.checkCancellation()
            do {
                let found = try await candidates(for: query, near: near, user: user, geocode: geocode)
                try Task.checkCancellation()
                groups.append(["query": query, "places": register(found, distanceFrom: user, searchResult: true)])
            } catch {
                try Task.checkCancellation()
                guard batched else { throw error }
                groups.append(["query": query, "error": (error as? AssistantToolError)?.message ?? "Place search failed."])
            }
        }
        return batched ? ["results": groups] : groups[0]
    }

    private func candidates(for query: String, near: Coordinate?, user: Coordinate?,
                            geocode: Bool) async throws -> [AssistantPlace] {
        if query.localizedCaseInsensitiveCompare("Home") == .orderedSame {
            guard let home = app.savedItems().first(where: { $0.kind == .home }),
                  case let .teleport(place) = home.setup else {
                throw AssistantToolError("There’s no saved Home. Ask for an address.")
            }
            return [place]
        }
        if let near {
            return unique(try await app.findPlaces(query, near: near, geocode: geocode), limit: 5)
        }
        // One provider request can fail without suppressing results from the other region.
        let global: [AssistantPlace]
        do {
            global = try await app.findPlaces(query, near: nil, geocode: geocode)
        } catch {
            try Task.checkCancellation()
            guard let user else { throw error }
            return unique(try await app.findPlaces(query, near: user, geocode: geocode), limit: 5)
        }
        guard let user else { return unique(global, limit: 5) }
        let local: [AssistantPlace]
        do {
            local = try await app.findPlaces(query, near: user, geocode: geocode)
                .filter { $0.coordinate.isValid }
                .sorted { MovementGeodesy.distance(from: user, to: $0.coordinate)
                    < MovementGeodesy.distance(from: user, to: $1.coordinate) }
        } catch {
            try Task.checkCancellation()
            if global.isEmpty { throw error }
            return unique(global, limit: 5)
        }
        // Reserve space for both sources, then fill any slots left by overlapping matches.
        return unique(unique(global, limit: 2) + unique(local, limit: 3) + global + local, limit: 5)
    }

    private func unique(_ results: [AssistantPlace], limit: Int) -> [AssistantPlace] {
        var found: [AssistantPlace] = []
        for result in results where result.coordinate.isValid {
            if found.contains(where: {
                $0.name.compare(result.name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                    && MovementGeodesy.distance(from: $0.coordinate, to: result.coordinate) < 40
            }) { continue }
            found.append(result)
            if found.count == limit { break }
        }
        return found
    }

    private func searchText(_ args: [String: Any], _ key: String) throws -> String {
        let query = try text(args, key)
        let tokens = query.split { $0.isWhitespace || $0 == "," }
        if tokens.count == 2, tokens.allSatisfy({ Double($0) != nil }) {
            throw AssistantToolError("Search for a named place or street address.")
        }
        return query
    }

    private func currentPlace(isRouteOrigin: Bool = false) async throws -> AssistantPlace {
        guard let coordinate = await app.currentLocation(), coordinate.isValid else {
            throw AssistantToolError("Parrot couldn’t find your current location. Allow location access or specify a place.")
        }
        try Task.checkCancellation()
        return AssistantPlace(name: "Current location", coordinate: coordinate, isCurrentLocation: isRouteOrigin)
    }

    private func requireEditable() throws {
        try Task.checkCancellation()
        guard app.canMakeChanges else { throw AssistantToolError("Wait until playback or location changes finish.") }
    }

    private func parseStep(_ args: [String: Any]) throws -> AssistantStep {
        let setup: AssistantSetup
        let requiresDuration: Bool
        switch try text(args, "kind") {
        case "travel":
            setup = .travel(to: try place(try text(args, "to")), mode: try mode(args))
            requiresDuration = false
        case "stay":
            setup = .stay(at: try place(try text(args, "at")))
            requiresDuration = true
        case "teleport":
            setup = .teleport(try place(try text(args, "to")))
            requiresDuration = false
        case "wander", "house":
            setup = try parseSetup(args)
            if case .wander = setup, args["kind"] as? String == "wander" {
                requiresDuration = true
            } else if case .house = setup, args["kind"] as? String == "house" {
                requiresDuration = true
            } else {
                throw AssistantToolError("The saved setup must match the step kind.")
            }
        default: throw AssistantToolError("Choose travel, stay, wander, house or teleport.")
        }
        let minutes: Int?
        if args["duration_minutes"] != nil {
            guard case .wander = setup, args["minutes"] == nil else {
                throw AssistantToolError("Use minutes or duration_minutes for a Wander, and minutes for other steps.")
            }
            minutes = try integer(args, "duration_minutes", range: AssistantStep.minuteRange)
        } else {
            minutes = try integer(args, "minutes", range: AssistantStep.minuteRange)
        }
        if requiresDuration, minutes == nil { throw AssistantToolError("This step needs a duration in minutes.") }
        return AssistantStep(setup: setup, minutes: minutes ?? 0)
    }

    private func parseSetup(_ args: [String: Any], routeOrigin: AssistantPlace? = nil) throws -> AssistantSetup {
        if let savedID = args["saved_id"] as? String {
            return try saved(["id": savedID]).setup
        }
        switch try text(args, "kind") {
        case "teleport": return .teleport(try place(try text(args, "place_id")))
        case "route":
            let stops: [AssistantPlace]
            if let routeOrigin {
                stops = [routeOrigin, try place(try text(args, "to"))]
            } else {
                stops = try points(args, "stop_ids", count: 2...25)
            }
            guard Set(stops.map(\.coordinate)).count >= 2 else {
                throw AssistantToolError("A route needs at least two different places.")
            }
            return .route(stops: stops, mode: try mode(args),
                          speedPercent: try integer(args, "speed_percent", range: MovementSettings.speedPercentRange))
        case "wander":
            let travel = try mode(args)
            guard travel != .drive else { throw AssistantToolError("Wander supports walking and biking.") }
            switch args["style"] as? String ?? "town" {
            case "town":
                let center = try place(try text(args, args["center"] == nil ? "place_id" : "center")).coordinate
                let radius = try integer(args, "radius_meters", range: 50...10_000) ?? 500
                let start = try optionalPlace(args, args["start_place"] == nil ? "start_id" : "start_place")?.coordinate
                if let start, MovementGeodesy.distance(from: center, to: start) > Double(radius) + 805 {
                    throw AssistantToolError("Choose a start point closer to the Wander area.")
                }
                return .wander(WanderArea(center: center, radiusMeters: Double(radius), mode: travel, startPoint: start))
            case "park":
                guard let ids = args["path_ids"] as? [[String]], (1...8).contains(ids.count),
                      ids.allSatisfy({ (2...64).contains($0.count) }) else {
                    throw AssistantToolError("Provide verified paths or use a saved Park Wander.")
                }
                let paths = try ids.map { try $0.map { try place($0).coordinate } }
                guard let area = WanderArea(parkPaths: paths, mode: travel) else {
                    throw AssistantToolError("That Park Wander needs a usable path.")
                }
                return .wander(area)
            default: throw AssistantToolError("Choose Town or Park Wander.")
            }
        case "house":
            let corners = try points(args, "corner_ids", count: 3...64).map(\.coordinate)
            guard Set(corners).count == corners.count,
                  !corners.enumerated().contains(where: { index, point in
                      corners.dropFirst(index + 1).contains { MovementGeodesy.distance(from: point, to: $0) > 200 }
                  }) else { throw AssistantToolError("Use distinct House corners within 200 m of each other.") }
            let bedroom = try optionalPlace(args, "bedroom_id")?.coordinate
            let plane = AmbientPlane(origin: corners[0])
            let polygon = AmbientPolygon(corners.map(plane.local))
            guard polygon.area > 0 else { throw AssistantToolError("The House outline must enclose an area.") }
            if let bedroom, !polygon.contains(plane.local(bedroom)) {
                throw AssistantToolError("The bedroom must be inside the House outline.")
            }
            let activity = try integer(args, "activity", range: HouseArea.activityRange) ?? 3
            return .house(HouseArea(outline: corners, bedroom: bedroom, activityLevel: activity))
        default:
            throw AssistantToolError("Choose Teleport, Route, Wander or House.")
        }
    }

    private func mode(_ args: [String: Any]) throws -> TravelMode {
        guard let mode = TravelMode(rawValue: args["mode"] as? String ?? "walk") else {
            throw AssistantToolError("Choose walk, bike or drive.")
        }
        return mode
    }

    private func integer(_ args: [String: Any], _ key: String, range: ClosedRange<Int>) throws -> Int? {
        guard let raw = args[key] else { return nil }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let value = Int(exactly: number.doubleValue), range.contains(value) else {
            throw AssistantToolError("Provide a whole number in range for \(key).")
        }
        return value
    }

    private func text(_ args: [String: Any], _ key: String) throws -> String {
        guard let value = (args[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value.count <= 300 else { throw AssistantToolError("Provide a valid \(key).") }
        return value
    }

    private func points(_ args: [String: Any], _ key: String, count: ClosedRange<Int>) throws -> [AssistantPlace] {
        guard let ids = args[key] as? [String], count.contains(ids.count) else {
            throw AssistantToolError("Provide \(count.lowerBound)–\(count.upperBound) verified place IDs for \(key).")
        }
        return try ids.map(place)
    }

    private func place(_ id: String) throws -> AssistantPlace {
        guard let result = places[id] else {
            throw AssistantToolError("Use a place ID returned by a search, geocode or saved-item lookup in this request.")
        }
        return result
    }

    private func optionalPlace(_ args: [String: Any], _ key: String) throws -> AssistantPlace? {
        guard args[key] != nil else { return nil }
        return try place(try text(args, key))
    }

    private func register(_ results: [AssistantPlace], distanceFrom user: Coordinate? = nil,
                          searchResult: Bool = false) -> [[String: Any]] {
        results.filter { $0.coordinate.isValid }.map { result in
            let id = UUID().uuidString
            places[id] = result
            var data: [String: Any] = [
                "id": id, "name": result.name, "latitude": result.coordinate.latitude, "longitude": result.coordinate.longitude
            ]
            data["address"] = result.address
            data["opening_hours"] = result.openingHours
            if searchResult {
                data["locality"] = result.locality as Any? ?? NSNull()
                data["country"] = result.country as Any? ?? NSNull()
                data["distance_meters"] = user.map {
                    MovementGeodesy.distance(from: $0, to: result.coordinate).rounded()
                } as Any? ?? NSNull()
            }
            return data
        }
    }

    private func saved(_ args: [String: Any]) throws -> AssistantSavedItem {
        let id = try text(args, "id")
        guard let item = listedSaves[id], app.savedItems().contains(item) else {
            throw AssistantToolError("List saved items to get a current saved ID.")
        }
        return item
    }

    private func summary(_ item: AssistantSavedItem) -> [String: String] {
        ["id": item.id, "name": item.name, "kind": item.kind.rawValue]
    }

    private func labeled(_ points: [Coordinate], name: String, kind: String) -> [AssistantPlace] {
        points.enumerated().map { AssistantPlace(name: "\(name) \(kind) \($0.offset + 1)", coordinate: $0.element) }
    }

    private func points(in setup: AssistantSetup, named name: String) -> [AssistantPlace] {
        switch setup {
        case let .teleport(place): return [place]
        case let .route(stops, _, _): return stops
        case let .travel(place, _), let .stay(place): return [place]
        case let .wander(area):
            var points = [AssistantPlace(name: "\(name) center", coordinate: area.center)]
            if let start = area.startPoint { points.append(AssistantPlace(name: "\(name) start", coordinate: start)) }
            if case let .park(paths) = area.style {
                for (index, path) in paths.enumerated() {
                    points += labeled(path, name: name, kind: "path \(index + 1) point")
                }
            }
            points += area.favorites.map { AssistantPlace(name: $0.name ?? "Favorite", coordinate: $0.coordinate) }
            return points
        case let .house(area):
            var points = labeled(area.outline, name: name, kind: "corner")
            if let bedroom = area.bedroom { points.append(AssistantPlace(name: "\(name) bedroom", coordinate: bedroom)) }
            return points
        }
    }
}
