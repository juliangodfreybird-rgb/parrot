import ParrotCore
import SwiftUI

/// The search bar shared by every tab. Search places or type "lat, lon".
/// While results (or a message) are showing, `isShowingResults` is true and the root hides the tab's content.
struct PlaceSearchPanel: View {
    let search: any PlaceSearching
    let prompt: String
    let onChoose: (PlaceResult) -> Void
    var currentLocation: CurrentLocationSource?
    var home: HomeRowSource?
    let onFocus: () -> Void
    let isCompact: Bool
    let showsSheetDetails: Bool
    @Binding var isShowingResults: Bool

    @State private var query = ""
    @State private var results: [PlaceResult] = []
    @State private var message: String?
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var realFix: Coordinate?
    @State private var realFixFailed = false
    @State private var realFixTask: Task<Void, Never>?
    @FocusState private var focused: Bool

    private var showsCurrentLocation: Bool {
        (currentLocation != nil || home != nil) && focused && query.isEmpty && results.isEmpty && message == nil
    }

    private var currentCoordinate: Coordinate? {
        guard let currentLocation else { return nil }
        return CurrentLocationChoice.resolve(isFaking: currentLocation.isFaking,
                                             simulated: currentLocation.simulated,
                                             real: currentLocation.canReadReal ? realFix : nil,
                                             isUpdating: currentLocation.isUpdating,
                                             isUncertain: currentLocation.isUncertain)
    }

    var body: some View {
        VStack(spacing: 4) {
            field.padding(.horizontal, 18)
            if showsCurrentLocation || !results.isEmpty || message != nil {
                List {
                    if showsCurrentLocation {
                        Section {
                            currentLocationRow
                            if let home { homeRow(home) }
                        }
                    }
                    if !results.isEmpty {
                        Section("Search results") {
                            ForEach(results) { result in
                                Button { choose(result) } label: { resultLabel(result) }
                                    .buttonStyle(.plain)
                            }
                        }
                    }
                    if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                }
                .listStyle(.insetGrouped)
                .contentMargins(.top, 6, for: .scrollContent)
                .scrollContentBackground(.hidden)
                .scrollDismissesKeyboard(.interactively)
                .phoneTabBarScrollClearance()
            }
        }
        .onChange(of: focused) { _, isFocused in
            if isFocused {
                onFocus()
                refreshRealFix()
            } else {
                cancelRealFix()
            }
        }
        .onChange(of: currentLocation?.canReadReal) { _, _ in
            if focused { refreshRealFix() }
        }
        .onChange(of: isCompact) { _, compact in if compact { focused = false } }
        .onChange(of: showsSheetDetails) { _, visible in if !visible { focused = false } }
        .onChange(of: query) { _, _ in clearResults() }
        .onChange(of: showsCurrentLocation || !results.isEmpty || message != nil, initial: true) { _, showingResults in
            if isShowingResults != showingResults { isShowingResults = showingResults }
        }
        .onDisappear {
            searchTask?.cancel()
            cancelRealFix()
            if isShowingResults { isShowingResults = false }
        }
    }

    private var field: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(prompt, text: $query, prompt: Text(prompt).foregroundStyle(.secondary))
                .focused($focused)
                .submitLabel(.search)
                .onSubmit(performSearch)
            if isSearching {
                ProgressView().controlSize(.small).accessibilityLabel("Searching for place")
            } else if !query.isEmpty {
                Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(.quaternary.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
    }

    private var currentLocationRow: some View {
        let coordinate = currentCoordinate
        let subtitle: String
        if let coordinate {
            subtitle = String(format: "%.4f, %.4f", coordinate.latitude, coordinate.longitude)
        } else if currentLocation?.isUpdating == true {
            subtitle = "Updating…"
        } else if currentLocation?.canReadReal == true && !realFixFailed {
            subtitle = "Locating…"
        } else {
            subtitle = "Location unavailable"
        }
        return Button { chooseCurrentLocation() } label: {
            HStack(spacing: 12) {
                Image(systemName: "location.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(coordinate == nil ? Color.secondary : ParrotPalette.accent, in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Current Location")
                    Text(subtitle).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(coordinate == nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Current Location")
        .accessibilityValue(subtitle)
        .accessibilityHint("Adds a stop at where your iPhone is now")
    }

    private func homeRow(_ source: HomeRowSource) -> some View {
        let subtitle = source.saved?.name ?? "Add a home"
        return Button {
            if let saved = source.saved {
                choose(PlaceResult(name: "Home", subtitle: saved.name, coordinate: saved.coordinate))
            } else {
                source.onAdd()
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "house.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(ParrotPalette.parrotOrange, in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Home")
                    Text(subtitle).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Home")
        .accessibilityValue(subtitle)
        .accessibilityHint(source.saved == nil ? "Opens setup to save your home" : "Adds a stop at your saved home")
    }

    /// Refreshes while focused whenever real location becomes available.
    private func refreshRealFix() {
        cancelRealFix()
        guard let currentLocation, currentLocation.canReadReal else { return }
        realFixTask = Task {
            let fix = await currentLocation.readReal()
            guard !Task.isCancelled else { return }
            realFixTask = nil
            realFix = fix
            realFixFailed = fix == nil
        }
    }

    private func cancelRealFix() {
        realFixTask?.cancel()
        realFixTask = nil
        realFix = nil
        realFixFailed = false
    }

    private func chooseCurrentLocation() {
        guard let coordinate = currentCoordinate else { return }
        choose(PlaceResult(name: "Current Location", subtitle: "", coordinate: coordinate))
    }

    private func resultLabel(_ result: PlaceResult) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(result.name)
            if !result.subtitle.isEmpty {
                Text(result.subtitle).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func clearResults() {
        searchTask?.cancel()
        isSearching = false
        results = []
        message = nil
    }

    private func choose(_ place: PlaceResult) {
        focused = false
        query = ""
        clearResults()
        onChoose(place)
    }

    private func performSearch() {
        searchTask?.cancel()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count == 2, let latitude = Double(parts[0]), let longitude = Double(parts[1]) {
            let coordinate = Coordinate(latitude: latitude, longitude: longitude)
            if coordinate.isValid {
                choose(PlaceResult(name: "Dropped pin", subtitle: "", coordinate: coordinate))
            } else {
                message = "Enter a valid latitude and longitude."
            }
            return
        }
        focused = false
        isSearching = true
        searchTask = Task {
            defer { if !Task.isCancelled { isSearching = false } }
            do {
                let matches = try await search.search(text)
                guard !Task.isCancelled else { return }
                results = matches
                message = matches.isEmpty ? "No places found." : nil
            } catch {
                if !Task.isCancelled { message = "Couldn’t search for places. Try again." }
            }
        }
    }
}
