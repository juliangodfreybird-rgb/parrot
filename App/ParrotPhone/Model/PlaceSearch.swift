import Foundation
import ParrotCore
import MapKit

struct PlaceResult: Identifiable, Hashable, Sendable {
    let id = UUID()
    var name: String
    var subtitle: String
    var coordinate: Coordinate
    var isCurrentLocation = false
}

protocol PlaceSearching: Sendable {
    func search(_ query: String) async throws -> [PlaceResult]
}

struct MapKitPlaceSearch: PlaceSearching {
    func search(_ query: String) async throws -> [PlaceResult] {
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = query
        let resp = try await MKLocalSearch(request: req).start()
        return resp.mapItems.prefix(6).map {
            let c = $0.placemark.coordinate
            return PlaceResult(name: $0.name ?? "Place",
                               subtitle: $0.placemark.title ?? "",
                               coordinate: Coordinate(latitude: c.latitude, longitude: c.longitude))
        }
    }
}

struct MockPlaceSearch: PlaceSearching {
    var results: [PlaceResult] = []
    func search(_ query: String) async throws -> [PlaceResult] { results }
}
