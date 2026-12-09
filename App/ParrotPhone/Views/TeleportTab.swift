import ParrotCore
import SwiftUI

struct TeleportTab: View {
    let session: PhoneSession
    let places: PlacesStore
    let pin: PlaceResult?
    let showsDetails: Bool
    let onChoose: (PlaceResult) -> Void

    @State private var editing: FavoriteEdit?
    @State private var name = ""
    @State private var placeError: ParrotError?

    private enum FavoriteEdit {
        case add(Coordinate)
        case rename(UUID)
    }

    var body: some View {
        VStack(spacing: 4) {
            List {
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
                .listRowBackground(Color.phoneSheetCard)
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(13)
            .contentMargins(.top, 0, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .opacity(showsDetails ? 1 : 0)
            .allowsHitTesting(showsDetails)
            .accessibilityHidden(!showsDetails)
            .phoneTabBarScrollClearance()
        }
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
        .listRowBackground(Color.phoneSheetCard)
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
                .buttonStyle(ParrotPrimaryButtonStyle())
                .disabled(!session.isConnected || session.isRestoring || session.teleportDestination != nil)
            }
            .padding(.vertical, 5)
        }
        .listRowBackground(Color.phoneSheetCard)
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

    private func choose(_ place: PlaceResult) { onChoose(place) }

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
            ParrotLog.failure(.ui, "TeleportTab.save", error)
            placeError = (error as? ParrotError) ?? ParrotError(code: "places_write", message: error.localizedDescription)
        }
    }
}
