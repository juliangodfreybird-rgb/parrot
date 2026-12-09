import Foundation
import MapKit
import ParrotCore

@Observable @MainActor
final class PlaceSearch {
    struct Suggestion {
        let pin: MapPin
        let subtitle: String
    }

    private var activeSearch: MKLocalSearch?
    private var searchTask: Task<Void, Never>?
    private var searchedText = ""
    private var onFirstResult: ((MapPin) -> Void)?

    private(set) var suggestions: [Suggestion] = []
    private(set) var isSearching = false
    private(set) var message: String?

    func update(_ query: String) {
        cancel()
        message = nil
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty, !looksLikeCoordinates(text) { search(text, delay: .milliseconds(250)) }
    }

    func cancel() {
        searchTask?.cancel()
        searchTask = nil
        activeSearch?.cancel()
        activeSearch = nil
        onFirstResult = nil
        searchedText = ""
        isSearching = false
        suggestions = []
    }

    func submit(_ query: String, onChoose: @escaping (MapPin) -> Void) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if looksLikeCoordinates(text) {
            cancel()
            let parts = text.split(separator: ",", omittingEmptySubsequences: false)
            if parts.count == 2,
               let latitude = Double(parts[0].trimmingCharacters(in: .whitespaces)),
               let longitude = Double(parts[1].trimmingCharacters(in: .whitespaces)) {
                let point = Coordinate(latitude: latitude, longitude: longitude)
                if point.isValid {
                    message = nil
                    onChoose(MapPin(coordinate: point, name: "Dropped pin"))
                    return
                }
            }
            message = "Enter a latitude from −90 to 90 and a longitude from −180 to 180."
            return
        }
        if searchedText == text, let first = suggestions.first {
            onChoose(first.pin)
            return
        }
        if searchedText != text || searchTask == nil {
            cancel()
            message = nil
            search(text, delay: .zero)
        }
        onFirstResult = onChoose
    }

    private func looksLikeCoordinates(_ text: String) -> Bool {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        return parts.count > 1 && Double(parts[0].trimmingCharacters(in: .whitespaces)) != nil
    }

    private func search(_ text: String, delay: Duration) {
        // Resolve coordinates while searching so selecting a result can place
        // the pin synchronously, including when a result is added to a route.
        searchedText = text
        searchTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) }
            catch {
                ParrotLog.failure(.network, "MapKit search debounce", error)
                return
            }
            guard let self, !Task.isCancelled else { return }
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = text
            request.resultTypes = [.address, .pointOfInterest]
            let search = MKLocalSearch(request: request)
            activeSearch = search
            isSearching = true
            let operation = "MapKit address/POI search queryLength=\(text.count)"
            let clock = ContinuousClock.now
            ParrotLog.write(.network, "\(operation) started")
            let response: MKLocalSearch.Response? = await ParrotLog.optionalAsync(.network, operation) {
                try await search.start()
            }
            ParrotLog.write(.network, "\(operation) results=\(response?.mapItems.count ?? 0) duration=\(clock.duration(to: .now))")
            guard !Task.isCancelled, activeSearch === search else { return }
            suggestions = Array((response?.mapItems ?? []).lazy.compactMap { item -> Suggestion? in
                let coordinate: CLLocationCoordinate2D
                let address: String?
                if #available(macOS 26.0, *) {
                    coordinate = item.location.coordinate
                    address = item.address?.fullAddress
                } else {
                    coordinate = item.placemark.coordinate
                    address = item.placemark.title
                }
                let point = Coordinate(latitude: coordinate.latitude, longitude: coordinate.longitude)
                guard point.isValid else { return nil }
                let name = item.name ?? text
                return Suggestion(pin: MapPin(coordinate: point, name: name),
                                  subtitle: address == name ? "" : address ?? "")
            }.prefix(5))
            activeSearch = nil
            searchTask = nil
            isSearching = false
            if let choose = onFirstResult {
                onFirstResult = nil
                if let first = suggestions.first {
                    choose(first.pin)
                } else {
                    message = "Parrot couldn’t find that place. Try another name or click the map."
                }
            }
        }
    }
}
