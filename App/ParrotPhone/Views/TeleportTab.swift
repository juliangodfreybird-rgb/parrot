import ParrotCore
import SwiftUI

struct TeleportTab: View {
    let session: PhoneSession
    let places: PlacesStore
    let search: any PlaceSearching
    let pin: PlaceResult?
    let showsDetails: Bool
    let onChoose: (PlaceResult) -> Void
    let onSearchFocus: () -> Void

    @State private var query = ""
    @State private var results: [PlaceResult] = []
    @State private var searchMessage: String?
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var editing: FavoriteEdit?
    @State private var name = ""
    @State private var placeError: ParrotError?
    @FocusState private var searchFocused: Bool

    private enum FavoriteEdit {
        case add(Coordinate)
        case rename(UUID)
    }

    var body: some View {
        VStack(spacing: 4) {
            searchField
                .padding(.horizontal, 18)
            List {
                if !results.isEmpty {
                    Section("Search results") {
                        ForEach(results) { result in
                            Button { choose(result) } label: {
                                placeLabel(result.name, subtitle: result.subtitle)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if let searchMessage { Text(searchMessage).font(.footnote).foregroundStyle(.secondary) }
                if let pin { pinSection(pin) }
                favoritesSection
                Section {
                    if places.recents.isEmpty {
                        Text("Places you teleport to will appear here.").foregroundStyle(.secondary)
                    }
                    ForEach(places.recents) { placeRow($0) }
                } header: {
                    Label("Recents", systemImage: "clock")
                }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(13)
            .contentMargins(.top, 10, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .opacity(showsDetails ? 1 : 0)
            .allowsHitTesting(showsDetails)
            .accessibilityHidden(!showsDetails)
        }
        .onChange(of: searchFocused) { _, focused in
            if focused { onSearchFocus() }
        }
        .onChange(of: query) { _, _ in
            searchTask?.cancel()
            isSearching = false
            results = []
            searchMessage = nil
        }
        .onDisappear { searchTask?.cancel() }
        .alert(editorTitle, isPresented: Binding(get: { editing != nil }, set: {
            if !$0 { editing = nil }
        }), presenting: editing) { edit in
            TextField("Name", text: $name)
            Button("Save") { saveFavorite(edit) }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Saved places", isPresented: Binding(get: { placeError != nil }, set: {
            if !$0 { placeError = nil }
        })) {
            Button("OK") { placeError = nil }
        } message: {
            Text(placeError?.message ?? "")
        }
    }

    private var favoritesSection: some View {
        Section {
            if places.favorites.isEmpty {
                Text("Tap the star next to a pin to save it.").foregroundStyle(.secondary)
            }
            ForEach(places.favorites) { favoriteRow($0) }
        } header: {
            Label("Favorites", systemImage: "star")
        }
    }

    private func favoriteRow(_ place: Place) -> some View {
        placeRow(place)
            .swipeActions(edge: .trailing) {
                Button("Delete", systemImage: "trash", role: .destructive) { delete(place) }
                Button("Rename", systemImage: "pencil") { rename(place) }.tint(ParrotPalette.accent)
            }
            .accessibilityAction(named: "Rename") { rename(place) }
            .accessibilityAction(named: "Delete") { delete(place) }
    }

    private func rename(_ place: Place) {
        name = place.name
        editing = .rename(place.id)
    }

    private func delete(_ place: Place) {
        save { try places.deleteFavorite(place.id) }
    }

    private var editorTitle: String {
        if case .rename? = editing { return "Rename favorite" }
        return "Save favorite"
    }

    private var searchField: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search places or enter coordinates", text: $query,
                      prompt: Text("Search places or enter coordinates").foregroundStyle(.secondary))
                .focused($searchFocused)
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

    private func pinSection(_ pin: PlaceResult) -> some View {
        Section {
            VStack(spacing: 9) {
                HStack {
                    placeLabel(pin.name, subtitle: pin.coordinate.displayText)
                    Spacer()
                    Button("Save pin as a favorite", systemImage: "star") {
                        name = pin.name
                        editing = .add(pin.coordinate)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .frame(minWidth: 44, minHeight: 44)
                }
                Button {
                    Task {
                        if await session.teleport(to: pin.coordinate, name: pin.name) {
                            save { try places.recordTeleport(name: pin.name, coordinate: pin.coordinate) }
                        }
                    }
                } label: {
                    Label("Teleport here", systemImage: "location.fill")
                        .frame(maxWidth: .infinity, minHeight: 25)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!session.isConnected || session.isRestoring || session.teleportDestination != nil)
            }
            .padding(.vertical, 5)
        }
    }

    private func placeRow(_ place: Place) -> some View {
        Button {
            choose(PlaceResult(name: place.name, subtitle: "", coordinate: place.coordinate))
        } label: {
            placeLabel(place.name, subtitle: place.coordinate.displayText)
        }
        .buttonStyle(.plain)
    }

    private func placeLabel(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.subheadline.weight(.semibold))
            if !subtitle.isEmpty {
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func choose(_ place: PlaceResult) {
        searchFocused = false
        query = ""
        results = []
        searchMessage = nil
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
                searchMessage = "Enter a valid latitude and longitude."
            }
            return
        }
        searchFocused = false
        isSearching = true
        searchTask = Task {
            defer { if !Task.isCancelled { isSearching = false } }
            do {
                let matches = try await search.search(text)
                guard !Task.isCancelled else { return }
                results = matches
                searchMessage = matches.isEmpty ? "No places found." : nil
            } catch {
                if !Task.isCancelled { searchMessage = "Couldn’t search for places. Try again." }
            }
        }
    }

    private func saveFavorite(_ edit: FavoriteEdit) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        switch edit {
        case let .add(coordinate): save { try places.addFavorite(name: title, coordinate: coordinate) }
        case let .rename(id): save { try places.renameFavorite(id, to: title) }
        }
    }

    private func save(_ update: () throws -> Void) {
        do { try update() } catch {
            placeError = (error as? ParrotError) ?? ParrotError(code: "places_write", message: error.localizedDescription)
        }
    }
}
