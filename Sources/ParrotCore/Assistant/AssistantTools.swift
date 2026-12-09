import Foundation
import CoreFoundation

public struct AssistantPlace: Sendable, Equatable {
    public let name: String
    public let coordinate: Coordinate
    public let address: String?
    public let openingHours: String?

    public init(name: String, coordinate: Coordinate, address: String? = nil, openingHours: String? = nil) {
        self.name = name
        self.coordinate = coordinate
        self.address = address
        self.openingHours = openingHours
    }
}

public enum AssistantSetup: Sendable, Equatable {
    case teleport(AssistantPlace)
    case route(stops: [AssistantPlace], mode: TravelMode, speedPercent: Int?)
    case wander(WanderArea)
    case house(HouseArea)

    public var title: String {
        switch self {
        case let .teleport(place): "Teleport to \(place.name)"
        case let .route(stops, mode, _):
            "\(mode.rawValue.capitalized) to \(stops.last?.name ?? "destination")"
        case let .wander(area):
            switch area.style {
            case .town: "Town Wander"
            case .park: "Park Wander"
            }
        case .house: "House"
        }
    }
}

public struct AssistantStep: Sendable, Equatable {
    public let setup: AssistantSetup
    public let minutes: Int

    public init(setup: AssistantSetup, minutes: Int) {
        self.setup = setup
        self.minutes = minutes
    }

    static let countRange = 2...8
    static let minuteRange = 1...720
    static let maximumTotalMinutes = 960

    public static func validate(_ steps: [Self]) throws(AssistantToolError) {
        guard countRange.contains(steps.count) else {
            throw AssistantToolError("A plan needs 2–8 steps.")
        }
        guard steps.allSatisfy({ minuteRange.contains($0.minutes) }) else {
            throw AssistantToolError("Each step needs a duration from 1 minute to 12 hours.")
        }
        guard steps.reduce(0, { $0 + $1.minutes }) <= maximumTotalMinutes else {
            throw AssistantToolError("Keep the plan to 16 hours or less.")
        }
    }
}

/// The only app-wide settings available to the assistant.
public enum AssistantSetting: String, CaseIterable, Sendable {
    case units, signalBars = "signal_bars"

    public var label: String {
        switch self {
        case .units: "Units"
        case .signalBars: "Signal bars"
        }
    }

    var values: [String] {
        switch self {
        case .units: ["mph", "kmh"]
        case .signalBars: ["auto", "1", "2", "3", "4"]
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
            let query = try text(args, "query")
            let tokens = query.split { $0.isWhitespace || $0 == "," }
            if tokens.count == 2, tokens.allSatisfy({ Double($0) != nil }) {
                throw AssistantToolError("Search for a named place or street address.")
            }
            let near = try optionalPlace(args, "near_id")?.coordinate
            let found = try await app.findPlaces(query, near: near, geocode: name == "geocode")
            try Task.checkCancellation()
            return ["places": register(Array(found.prefix(12)))]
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
            return ["loaded": summary(item)]
        case "set_up":
            try requireEditable()
            let setup = try parseSetup(args)
            try app.prepare(setup)
            prepared = setup
            return ["prepared": setup.title]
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
            guard let entries = args["steps"] as? [[String: Any]], AssistantStep.countRange.contains(entries.count) else {
                throw AssistantToolError("Provide 2–8 steps with durations.")
            }
            let proposed = try entries.map { entry in
                guard let minutes = try integer(entry, "minutes", range: AssistantStep.minuteRange) else {
                    throw AssistantToolError("Each step needs a duration in minutes.")
                }
                return AssistantStep(setup: try parseSetup(entry), minutes: minutes)
            }
            try AssistantStep.validate(proposed)
            steps = proposed
            return ["steps": steps.map { ["setup": $0.setup.title, "minutes": $0.minutes] }]
        default:
            throw AssistantToolError("Unknown tool. Only setup tools are available.")
        }
    }

    private func requireEditable() throws {
        try Task.checkCancellation()
        guard app.canMakeChanges else { throw AssistantToolError("Wait until playback or location changes finish.") }
    }

    private func parseSetup(_ args: [String: Any]) throws -> AssistantSetup {
        if let savedID = args["saved_id"] as? String {
            return try saved(["id": savedID]).setup
        }
        switch try text(args, "kind") {
        case "teleport": return .teleport(try place(try text(args, "place_id")))
        case "route":
            let stops = try points(args, "stop_ids", count: 2...25)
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
                let center = try place(try text(args, "place_id")).coordinate
                let radius = try integer(args, "radius_meters", range: 50...10_000) ?? 500
                let start = try optionalPlace(args, "start_id")?.coordinate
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

    private func register(_ results: [AssistantPlace]) -> [[String: Any]] {
        results.filter { $0.coordinate.isValid }.map { result in
            let id = UUID().uuidString
            places[id] = result
            var data: [String: Any] = [
                "id": id, "name": result.name, "latitude": result.coordinate.latitude, "longitude": result.coordinate.longitude
            ]
            data["address"] = result.address
            data["opening_hours"] = result.openingHours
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
