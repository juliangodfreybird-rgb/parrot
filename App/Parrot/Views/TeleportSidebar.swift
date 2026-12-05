import MapKit
import SwiftUI
import ParrotCore

struct TeleportSidebar: View {
    let model: AppModel
    let searchFocusRequest: Int
    let onChoose: (MapPin) -> Void

    @State private var search = PlaceSearch()
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @State private var favoriteEditor: FavoriteEditor?

    var body: some View {
        VStack(spacing: 0) {
            searchPanel
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    placesSection("Favorites", icon: "star", places: model.places.favorites,
                                  empty: "Click the star next to a pin to save it.", editable: true)
                    placesSection("Recents", icon: "clock", places: model.places.recents,
                                  empty: "Places you teleport to will appear here.", editable: false)
                }
                .padding(16)
            }
            Divider()
            actions
        }
        .onChange(of: searchFocusRequest, initial: true) { _, request in
            if request > 0 { searchFocused = true }
        }
        .onDisappear { search.cancel() }
        .sheet(item: $favoriteEditor) { editor in
            FavoriteNameSheet(editor: editor, onSave: saveFavorite)
                .allowsQuitWhilePresented()
        }
    }

    private var searchPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search places or enter coordinates", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit(resolveQuery)
                if search.isSearching {
                    ProgressView().controlSize(.small).accessibilityLabel("Searching for place")
                } else if !query.isEmpty {
                    Button {
                        query = ""
                        searchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(8)
            .background(.background, in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.quaternary) }
            .onChange(of: query) { _, text in search.update(text) }

            if let message = search.message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
            if searchFocused {
                ForEach(Array(search.suggestions.enumerated()), id: \.offset) { _, suggestion in
                    Button {
                        Task {
                            if let pin = await search.resolve(suggestion) { finishSearch(with: pin) }
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(suggestion.title).lineLimit(1)
                            if !suggestion.subtitle.isEmpty {
                                Text(suggestion.subtitle).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
    }

    private func placesSection(_ title: String, icon: String, places: [Place],
                               empty: String, editable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(title, systemImage: icon).font(.headline)
                .accessibilityAddTraits(.isHeader)
            if places.isEmpty {
                Text(empty)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(places) { place in
                HStack(spacing: 4) {
                    Button {
                        choose(MapPin(coordinate: place.coordinate, name: place.name))
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(place.name).lineLimit(1)
                            Text(place.coordinate.displayText).font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if editable {
                        Menu {
                            Button("Rename…") {
                                favoriteEditor = FavoriteEditor(placeID: place.id, coordinate: place.coordinate,
                                                                name: place.name)
                            }
                            Button("Delete", role: .destructive) {
                                do throws(ParrotError) { try model.places.deleteFavorite(place.id) }
                                catch { model.lastError = error }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .accessibilityLabel("Options for \(place.name)")
                    }
                }
            }
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let pin = model.selectedPin {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pin.name).font(.headline).lineLimit(2)
                        Text(pin.coordinate.displayText)
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Button {
                        favoriteEditor = FavoriteEditor(coordinate: pin.coordinate, name: pin.name)
                    } label: {
                        Image(systemName: "star")
                    }
                    .accessibilityLabel("Save pin as a favorite")
                    .help("Save pin as a favorite")
                }
            } else {
                Text("Choose a place").font(.headline)
                Text("Search above or click the map to drop a pin.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Button {
                guard let pin = model.selectedPin else { return }
                Task { await model.teleport(to: pin.coordinate) }
            } label: {
                Label("Teleport here", systemImage: "location.fill")
                    .frame(maxWidth: .infinity, minHeight: 24)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.teleportUnavailable != nil)
            .accessibilityHint(model.teleportUnavailable ?? "Set your iPhone’s location to this pin.")
            .help(model.teleportUnavailable ?? "Set your iPhone’s location to this pin.")

            if model.spoofState.held != nil {
                Button(role: .destructive) {
                    Task { await model.restoreRealLocation() }
                } label: {
                    Label("Restore real location", systemImage: "arrow.uturn.backward")
                        .frame(maxWidth: .infinity, minHeight: 24)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .tint(.red)
                .disabled(model.restoreUnavailable != nil)
                .accessibilityHint(model.restoreUnavailable ?? "Return your iPhone to its real location.")
                .help(model.restoreUnavailable ?? "Return your iPhone to its real location.")
            }
        }
        .padding(14)
    }

    private func resolveQuery() {
        Task {
            if let pin = await search.resolve(query) { finishSearch(with: pin) }
        }
    }

    private func finishSearch(with pin: MapPin) {
        query = ""
        choose(pin)
    }

    private func choose(_ pin: MapPin) {
        searchFocused = false
        onChoose(pin)
    }

    private func saveFavorite(_ editor: FavoriteEditor, name: String) -> Bool {
        do {
            if let id = editor.placeID {
                try model.places.renameFavorite(id, to: name)
            } else {
                try model.places.addFavorite(name: name, coordinate: editor.coordinate)
            }
            return true
        } catch {
            model.lastError = error
            return false
        }
    }
}

private struct FavoriteEditor: Identifiable {
    let id = UUID()
    var placeID: UUID?
    let coordinate: Coordinate
    let name: String
}

private struct FavoriteNameSheet: View {
    let editor: FavoriteEditor
    let onSave: (FavoriteEditor, String) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var failed = false
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(editor.placeID == nil ? "Save favorite" : "Rename favorite").font(.title2.bold())
            TextField("Place name", text: $name).focused($nameFocused)
            if failed {
                Text("Parrot couldn’t save that change. Please try again.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    if onSave(editor, trimmedName) { dismiss() } else { failed = true }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedName.isEmpty)
            }
        }
        .padding(22)
        .frame(width: 340)
        .onAppear {
            name = editor.name
            nameFocused = true
        }
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
}
