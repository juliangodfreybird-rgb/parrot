import MapKit
import SwiftUI

struct MapScreen: View {
    @Bindable var model: PhoneModel
    let search: PlaceSearching

    @State private var camera: MapCameraPosition = .automatic
    @State private var pin: PlaceResult?
    @State private var query = ""
    @State private var results: [PlaceResult] = []
    @State private var showSettings = false
    @State private var showSetup = false
    @State private var showHomeDialog = false

    var body: some View {
        ZStack {
            MapReader { proxy in
                Map(position: $camera) {
                    if let pin { Marker(pin.name, coordinate: pin.coordinate.cl).tint(Color.accentColor) }
                    if model.isFaking, let c = model.current {
                        Annotation("", coordinate: c.cl) {
                            Circle().fill(Color.accentColor).frame(width: 18, height: 18)
                                .overlay(Circle().stroke(.white, lineWidth: 3)).shadow(radius: 3)
                        }
                    }
                }
                .onMapCameraChange(frequency: .onEnd) { model.mapCenter = Coordinate($0.region.center) }
                .onTapGesture(coordinateSpace: .local) { pt in
                    if let c = proxy.convert(pt, from: .local) {
                        pin = PlaceResult(name: "Dropped pin", subtitle: "", coordinate: Coordinate(c))
                        results = []
                    }
                }
            }
            .ignoresSafeArea()

            VStack(spacing: 10) {
                topBar
                if !results.isEmpty { resultsList }
                Spacer()
                HStack { Spacer(); sideButtons }
                if let pin { pinCard(pin) }
                JoystickPanel(model: model)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .sheet(isPresented: $showSettings) { SettingsView(model: model, settings: model.settings, openSetup: { showSettings = false; showSetup = true }) }
        .sheet(isPresented: $showSetup) { SetupView() }
        .task {
            #if DEBUG
            // Screenshot/demo hook: PARROT_DEMO = faking | dialog | settings
            guard let demo = ProcessInfo.processInfo.environment["PARROT_DEMO"] else { return }
            let c = Coordinate(latitude: 37.7749, longitude: -122.4194)
            camera = .camera(MapCamera(centerCoordinate: c.cl, distance: 4000))
            if demo == "settings" { showSettings = true; return }
            await model.teleport(to: Coordinate(latitude: 37.8199, longitude: -122.4783), name: "Golden Gate Bridge")
            camera = .camera(MapCamera(centerCoordinate: Coordinate(latitude: 37.8199, longitude: -122.4783).cl, distance: 3000))
            if demo == "dialog" { model.requestGoHome(); showHomeDialog = true }
            #endif
        }
        .onChange(of: model.current) { _, c in
            if model.goHomePhase == .driving || model.magnitude > 0, let c {
                camera = .camera(MapCamera(centerCoordinate: c.cl, distance: 1500))
            }
        }
        .confirmationDialog("Drive home?", isPresented: $showHomeDialog, titleVisibility: .visible) {
            Button("Drive home") { model.confirmGoHome() }
            Button("Restore now", role: .destructive) { Task { await model.restore() } }
            Button("Cancel", role: .cancel) { model.cancelGoHomeDialog() }
        } message: {
            Text("Parrot will drive from where your iPhone is now back to where you were when you started (about \(model.homeETAMinutes) min).")
        }
    }

    // MARK: Pieces

    private var topBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search for a place", text: $query)
                        .submitLabel(.search)
                        .onSubmit { Task { results = (try? await search.search(query)) ?? [] } }
                    if !query.isEmpty {
                        Button { query = ""; results = [] } label: { Image(systemName: "xmark.circle.fill") }
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                Button { showSettings = true } label: {
                    Image(systemName: "gearshape.fill").font(.title3).frame(width: 44, height: 44)
                        .background(.regularMaterial, in: Circle())
                }.accessibilityLabel("Settings")
            }
            statusPill
        }
    }

    private var statusPill: some View {
        let (text, color, icon): (String, Color, String) =
            model.isFaking ? ("Faking: \(model.placeName ?? "Custom spot")", .accentColor, "location.fill")
            : model.isConnected ? ("Real location", .green, "location")
            : ("Not connected — open Setup", .orange, "exclamationmark.triangle.fill")
        return Button { if !model.isConnected { showSetup = true } } label: {
            Label(text, systemImage: icon).font(.subheadline.weight(.semibold))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .foregroundStyle(color)
                .background(.regularMaterial, in: Capsule())
        }.buttonStyle(.plain)
    }

    private var resultsList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(results) { r in
                Button {
                    pin = r; results = []; query = r.name
                    camera = .camera(MapCamera(centerCoordinate: r.coordinate.cl, distance: 2000))
                } label: {
                    VStack(alignment: .leading) {
                        Text(r.name).font(.subheadline.weight(.semibold))
                        if !r.subtitle.isEmpty { Text(r.subtitle).font(.caption).foregroundStyle(.secondary) }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }.buttonStyle(.plain)
                Divider()
            }
        }.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var sideButtons: some View {
        VStack(spacing: 10) {
            if model.canGoHome {
                roundButton("house.fill", label: "Go home") { model.requestGoHome(); showHomeDialog = true }
            }
            if model.isFaking {
                roundButton("arrow.uturn.backward", label: "Restore real location") { Task { await model.restore() } }
            }
        }
    }

    private func roundButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.title3.weight(.semibold)).foregroundStyle(.white)
                .frame(width: 48, height: 48).background(Color.accentColor, in: Circle()).shadow(radius: 3)
        }.accessibilityLabel(label)
    }

    private func pinCard(_ p: PlaceResult) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(p.name).font(.headline)
                Text(String(format: "%.4f, %.4f", p.coordinate.latitude, p.coordinate.longitude))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Teleport here") { Task { await model.teleport(to: p.coordinate, name: p.name) } }
                .buttonStyle(.borderedProminent).controlSize(.large)
        }
        .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}

extension Coordinate {
    init(_ c: CLLocationCoordinate2D) { self.init(latitude: c.latitude, longitude: c.longitude) }
    var cl: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}
