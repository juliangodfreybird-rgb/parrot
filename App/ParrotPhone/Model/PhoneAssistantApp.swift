import CoreLocation
import Foundation
import MapKit
import ParrotCore

@MainActor
struct PhoneAssistantApp: AssistantApp {
    let session: PhoneSession
    let places: PlacesStore
    let library: LibraryModel
    let prepareDraft: (AssistantSetup) throws -> Void

    var canMakeChanges: Bool {
        session.settings.assistantEnabled && session.settings.advancedControls && Self.locationIsIdle(session)
    }

    var canUndoSettings: Bool { Self.locationIsIdle(session) }

    static func locationIsIdle(_ session: PhoneSession) -> Bool {
        !AmbientGlue.isBusy(session) && !session.isSubmittingLocation && session.teleportDestination == nil
            && session.goHomePhase == .idle && session.magnitude == 0 && session.actualSpeed == 0
    }

    func currentLocation() async -> Coordinate? { await session.assistantLocation() }

    func findPlaces(_ query: String, near: Coordinate?, geocode: Bool) async throws -> [AssistantPlace] {
        let radius = 5_000.0
        if geocode {
            let region = near.map {
                CLCircularRegion(center: $0.mapCoordinate, radius: radius, identifier: "Gemini geocode")
            }
            let found = try await CLGeocoder().geocodeAddressString(query, in: region)
            return found.compactMap { item in
                guard let name = item.name ?? item.locality, let point = item.location?.coordinate else { return nil }
                return AssistantPlace(name: name, coordinate: Coordinate(latitude: point.latitude, longitude: point.longitude),
                                      locality: item.locality ?? item.administrativeArea, country: item.country)
            }
        }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        let cached: [AssistantPlace]
        if let near {
            request.region = MKCoordinateRegion(center: near.mapCoordinate,
                                                latitudinalMeters: radius * 2, longitudinalMeters: radius * 2)
            cached = await session.townCache.assistantPlaces(matching: query, near: near, radius: radius)
        } else {
            request.region = MKCoordinateRegion(MKMapRect.world)
            cached = []
        }
        try Task.checkCancellation()
        do {
            let response = try await MKLocalSearch(request: request).start()
            let live: [AssistantPlace] = response.mapItems.compactMap { item in
                guard let name = item.name, !name.isEmpty else { return nil }
                let point = item.placemark.coordinate
                return AssistantPlace(name: name, coordinate: Coordinate(latitude: point.latitude, longitude: point.longitude),
                                      address: item.placemark.title,
                                      locality: item.placemark.locality ?? item.placemark.administrativeArea,
                                      country: item.placemark.country)
            }
            return live + cached.filter { local in
                !live.contains { place in
                    local.name.compare(place.name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                        && local.coordinate.distance(to: place.coordinate) < 40
                }
            }
        } catch {
            try Task.checkCancellation()
            if !cached.isEmpty { return cached }
            throw AssistantToolError("Apple Maps couldn’t search for places. Try another place or try again.")
        }
    }

    func houseOutline(at coordinate: Coordinate) async -> [Coordinate] {
        await session.townCache.assistantHouseOutline(at: coordinate)
    }

    func prepare(_ setup: AssistantSetup) throws { try prepareDraft(setup) }

    func setting(_ setting: AssistantSetting) -> String {
        switch setting {
        case .units: session.settings.unit == .mph ? "mph" : "kmh"
        case .signalBars: session.settings.manualBars == 0 ? "auto" : String(session.settings.manualBars)
        case .followRealRoads: session.settings.realRoadsChoice.map { String($0) } ?? "unset"
        }
    }

    func set(_ setting: AssistantSetting, value: String) {
        switch setting {
        case .units: session.settings.unit = value == "mph" ? .mph : .kmh
        case .signalBars: session.settings.manualBars = Int(value) ?? 0
        case .followRealRoads:
            if let choice = Bool(value) {
                session.settings.followRealRoads = choice
            } else if value == "unset" {
                session.settings.resetRealRoadsChoice()
            }
        }
    }

    func savedItems() -> [AssistantSavedItem] {
        var items = places.favorites.map(Self.favorite)
        items += library.items.map(Self.saved)
        if let home = session.settings.home {
            items.append(.init(id: "home", kind: .home, name: home.name,
                               setup: .teleport(.init(name: home.name, coordinate: home.coordinate))))
        }
        return items
    }

    func createSave(name: String, setup: AssistantSetup) throws -> AssistantSavedItem {
        if case let .teleport(place) = setup {
            try places.addFavorite(name: name, coordinate: place.coordinate)
            guard let item = places.favorites.last else { throw AssistantToolError("Couldn’t save the favorite.") }
            return Self.favorite(item)
        }
        // LibraryModel trims the oldest item at capacity. Tool writes must preserve every existing save.
        guard library.items.count < LibraryModel.maxItems else { throw AssistantToolError("The saved library is full.") }
        let content: SavedItem.Content
        switch setup {
        case .teleport: throw AssistantToolError("Save a Teleport destination as a favorite.")
        case let .route(stops, mode, _): content = .route(mode: mode, waypoints: stops.map(\.coordinate))
        case let .wander(area): content = .wander(area)
        case let .house(area): content = .house(area)
        case .travel, .stay: throw AssistantToolError("Save a Route or another tab setup.")
        }
        let item = library.add(name: name, content: content)
        guard library.items.contains(item) else { throw AssistantToolError("Couldn’t save the item.") }
        return Self.saved(item)
    }

    func deleteSave(_ item: AssistantSavedItem) throws {
        switch item.kind {
        case .home: throw AssistantToolError("Home can only be changed in Settings.")
        case .favorite:
            guard let place = places.favorites.first(where: { Self.favorite($0) == item }) else {
                throw AssistantToolError("The favorite changed or was already removed.")
            }
            try places.deleteFavorite(place.id)
        case .route, .wander, .house:
            guard let entry = library.items.first(where: { Self.saved($0) == item }) else {
                throw AssistantToolError("The saved setup changed or was already removed.")
            }
            library.delete(entry.id)
            if library.items.contains(entry) { throw AssistantToolError("Couldn’t delete the item.") }
        }
    }

    private static func favorite(_ item: Place) -> AssistantSavedItem {
        .init(id: "favorite-\(item.id)", kind: .favorite, name: item.name,
              setup: .teleport(.init(name: item.name, coordinate: item.coordinate)))
    }

    private static func saved(_ item: SavedItem) -> AssistantSavedItem {
        let kind: AssistantSavedItem.Kind
        let setup: AssistantSetup
        switch item.content {
        case let .route(mode, waypoints):
            kind = .route
            let stops = waypoints.enumerated().map {
                AssistantPlace(name: "\(item.name) point \($0.offset + 1)", coordinate: $0.element)
            }
            setup = .route(stops: stops, mode: mode, speedPercent: nil)
        case let .wander(area): kind = .wander; setup = .wander(area)
        case let .house(area): kind = .house; setup = .house(area)
        }
        return .init(id: "library-\(item.id)", kind: kind, name: item.name, setup: setup)
    }
}
