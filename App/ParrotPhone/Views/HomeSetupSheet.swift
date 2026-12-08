import MapKit
import ParrotCore
import SwiftUI

/// A small, non-interactive map showing the saved Home as an orange house pin.
struct HomeMapPreview: View {
    let coordinate: Coordinate

    var body: some View {
        Map(initialPosition: .region(MKCoordinateRegion(center: coordinate.mapCoordinate,
                                                        latitudinalMeters: 700, longitudinalMeters: 700)),
            interactionModes: []) {
            Annotation("Home", coordinate: coordinate.mapCoordinate, anchor: .center) {
                Image(systemName: "house.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(ParrotPalette.parrotOrange.gradient, in: Circle())
                    .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                    .shadow(radius: 2, y: 1)
            }
            .annotationTitles(.hidden)
        }
        .mapControls {}
        .allowsHitTesting(false)
        .id(coordinate)
        .accessibilityHidden(true)
    }
}

/// Search (or use Current Location), see the pick on a map, then Save as Home.
struct HomeSetupSheet: View {
    let session: PhoneSession
    let settings: AppSettings
    let search: any PlaceSearching
    var onSaved: (SavedHome) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var candidate: SavedHome?
    @State private var showingResults = false

    private var currentLocation: CurrentLocationSource {
        let hasSeen = UserDefaults.standard.bool(forKey: TutorialPolicy.seenKey)
        let tutorialShowing = TutorialPolicy.shouldAutoShow(hasSeen: hasSeen, environment: ProcessInfo.processInfo.environment)
        let session = session
        return CurrentLocationSource(isFaking: session.isFaking, simulated: session.current,
                                     isUpdating: session.isRestoring || session.isSubmittingLocation
                                         || session.teleportDestination != nil,
                                     isUncertain: session.isLocationUncertain,
                                     canReadReal: session.showsRealLocation && !tutorialShowing && scenePhase == .active,
                                     readReal: { await session.startSpots.freshLocation() })
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                PlaceSearchPanel(search: search, prompt: "Search for your home address", onChoose: pick,
                                 currentLocation: currentLocation, onFocus: {}, isCompact: false,
                                 showsSheetDetails: true, isShowingResults: $showingResults)
                    .padding(.top, 8)
                if !showingResults {
                    confirmation
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(settings.home == nil ? "Add a home" : "Change home")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).disabled(candidate == nil) }
            }
        }
        .onAppear { candidate = candidate ?? settings.home }
    }

    @ViewBuilder private var confirmation: some View {
        if let candidate {
            List {
                Section("Home") {
                    Text(candidate.name)
                    HomeMapPreview(coordinate: candidate.coordinate)
                        .frame(height: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                    Button(action: save) {
                        Text("Save").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(ParrotPrimaryButtonStyle())
                    .listRowBackground(Color.clear)
                }
            }
            .listStyle(.insetGrouped)
        } else {
            ContentUnavailableView("Search for an address",
                                   systemImage: "house.fill",
                                   description: Text("Or choose Current Location."))
                .frame(maxHeight: .infinity)
        }
    }

    private func pick(_ place: PlaceResult) {
        let name = place.subtitle.isEmpty ? place.name : place.subtitle
        candidate = SavedHome(coordinate: place.coordinate, name: name)
    }

    private func save() {
        guard let candidate else { return }
        settings.home = candidate
        onSaved(candidate)
        dismiss()
    }
}
