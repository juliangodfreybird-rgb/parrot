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
    var isAtSearchHeight = true
    @Binding var isShowingResults: Bool

    var assistant: ((CGFloat) -> GeminiAskBar)?

    @State private var fieldHeight: CGFloat = 0
    @State private var query = ""
    @State private var results: [PlaceResult] = []
    @State private var message: String?
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var locationRead = CurrentLocationRead()
    @FocusState private var focused: Bool

    private var showsSuggestions: Bool {
        showsSheetDetails && (currentLocation != nil || home != nil)
            && query.isEmpty && results.isEmpty && message == nil
    }

    private var canReadReal: Bool {
        showsSheetDetails && currentLocation?.canReadReal == true
    }

    private struct LocationReadID: Equatable {
        let enabled: Bool
        let restoredAt: Date?
    }

    private func currentCoordinate(for state: CurrentLocationRead.State) -> Coordinate? {
        guard let currentLocation else { return nil }
        return CurrentLocationChoice.resolve(isFaking: currentLocation.isFaking,
                                             simulated: currentLocation.simulated,
                                             real: canReadReal ? currentLocation.realCoordinate(after: state.fix) : nil,
                                             isUpdating: currentLocation.isUpdating,
                                             isUncertain: currentLocation.isUncertain)
    }

    var body: some View {
        // Track the read in the panel body so the lazy List rows receive each update.
        let locationState = locationRead.state
        let showingResults = (showsSuggestions && focused) || !results.isEmpty || message != nil

        VStack(spacing: 4) {
            field
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fieldHeight = $0 }
                .padding(.horizontal, 18)
            if let assistant, fieldHeight > 0 {
                // A short divider keeps the place search and Ask Gemini visually separate.
                Capsule()
                    .fill(.secondary.opacity(0.3))
                    .frame(height: 1)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 4)
                    .accessibilityHidden(true)
                assistant(fieldHeight).padding(.horizontal, 18)
            }
            if showingResults {
                List {
                    if showsSuggestions {
                        Section { suggestionRows(locationState) }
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
            } else if showsSuggestions {
                VStack(spacing: 4) { suggestionRows(locationState) }
                    .padding(.horizontal, 18)
            }
        }
        .onChange(of: focused) { _, isFocused in
            if isFocused { onFocus() }
        }
        .task(id: LocationReadID(enabled: canReadReal, restoredAt: currentLocation?.restoredAt)) {
            await locationRead.refresh(cached: currentLocation?.cachedReal,
                                       canReadReal ? currentLocation?.readReal : nil)
        }
        .onChange(of: isAtSearchHeight) { _, atSearchHeight in if !atSearchHeight { focused = false } }
        .onChange(of: isCompact) { _, compact in if compact { focused = false } }
        .onChange(of: showsSheetDetails) { _, visible in if !visible { focused = false } }
        .onChange(of: query) { _, _ in clearResults() }
        .onChange(of: showingResults, initial: true) { _, showingResults in
            if isShowingResults != showingResults { isShowingResults = showingResults }
        }
        .onDisappear {
            searchTask?.cancel()
            locationRead.reset()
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
        .frame(maxWidth: .infinity, minHeight: 44)
        .modifier(PhoneSearchFieldBackground())
    }

    @ViewBuilder private func suggestionRows(_ state: CurrentLocationRead.State) -> some View {
        if currentLocation != nil { currentLocationRow(state) }
        if let home { homeRow(home) }
    }

    private func currentLocationRow(_ state: CurrentLocationRead.State) -> some View {
        let coordinate = currentCoordinate(for: state)
        let subtitle: String
        if let coordinate {
            subtitle = String(format: "%.4f, %.4f", coordinate.latitude, coordinate.longitude)
        } else if currentLocation?.isUpdating == true {
            subtitle = "Updating…"
        } else if canReadReal && state == .locating {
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

    private func chooseCurrentLocation() {
        guard let coordinate = currentCoordinate(for: locationRead.state) else { return }
        choose(PlaceResult(name: "Current Location", subtitle: "", coordinate: coordinate, isCurrentLocation: true))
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
                ParrotLog.failure(.network, "PlaceSearchPanel.performSearch", error)
                if !Task.isCancelled { message = "Couldn’t search for places. Try again." }
            }
        }
    }
}


struct PhoneSearchFieldBackground: ViewModifier {
    func body(content: Content) -> some View {
        content.background(.quaternary.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
    }
}
