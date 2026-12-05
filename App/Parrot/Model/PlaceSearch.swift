import Foundation
import MapKit
import ParrotCore

@Observable @MainActor
final class PlaceSearch: NSObject, @preconcurrency MKLocalSearchCompleterDelegate {
    private let completer = MKLocalSearchCompleter()
    private var activeSearch: MKLocalSearch?

    private(set) var suggestions: [MKLocalSearchCompletion] = []
    private(set) var isSearching = false
    var message: String?

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func update(_ query: String) {
        cancel()
        message = nil
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty, !looksLikeCoordinates(text) { completer.queryFragment = text }
    }

    func cancel() {
        activeSearch?.cancel()
        activeSearch = nil
        isSearching = false
        completer.cancel()
        completer.queryFragment = ""
        suggestions = []
    }

    func resolve(_ query: String) async -> MapPin? {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if looksLikeCoordinates(text) {
            cancel()
            let parts = text.split(separator: ",", omittingEmptySubsequences: false)
            if parts.count == 2,
               let latitude = Double(parts[0].trimmingCharacters(in: .whitespaces)),
               let longitude = Double(parts[1].trimmingCharacters(in: .whitespaces)) {
                let point = Coordinate(latitude: latitude, longitude: longitude)
                if point.isValid {
                    message = nil
                    return MapPin(coordinate: point, name: "Dropped pin")
                }
            }
            message = "Enter a latitude from −90 to 90 and a longitude from −180 to 180."
            return nil
        }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        return await resolve(request, fallback: text)
    }

    func resolve(_ completion: MKLocalSearchCompletion) async -> MapPin? {
        await resolve(MKLocalSearch.Request(completion: completion), fallback: completion.title)
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        guard !completer.queryFragment.isEmpty else { return }
        suggestions = Array(completer.results.prefix(5))
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: any Error) {
        suggestions = []
    }

    private func looksLikeCoordinates(_ text: String) -> Bool {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        return parts.count > 1 && Double(parts[0].trimmingCharacters(in: .whitespaces)) != nil
    }

    private func resolve(_ request: MKLocalSearch.Request, fallback: String) async -> MapPin? {
        cancel()
        message = nil
        let search = MKLocalSearch(request: request)
        activeSearch = search
        isSearching = true
        defer {
            if activeSearch === search {
                activeSearch = nil
                isSearching = false
            }
        }
        do {
            let response = try await search.start()
            guard activeSearch === search else { return nil }
            if let item = response.mapItems.first {
                let coordinate: CLLocationCoordinate2D
                if #available(macOS 26.0, *) {
                    coordinate = item.location.coordinate
                } else {
                    coordinate = item.placemark.coordinate
                }
                let point = Coordinate(latitude: coordinate.latitude, longitude: coordinate.longitude)
                if point.isValid {
                    return MapPin(coordinate: point, name: item.name ?? fallback)
                }
            }
        } catch {
            guard activeSearch === search else { return nil }
        }
        message = "Parrot couldn’t find that place. Try another name or click the map."
        return nil
    }
}
