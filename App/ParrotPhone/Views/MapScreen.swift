import MapKit
import ParrotCore
import SwiftUI

struct MapScreen: View {
    @Bindable var model: PhoneModel
    let search: PlaceSearching
    @Environment(\.scenePhase) private var scenePhase

    @State private var camera: MapCameraPosition = .automatic
    @State private var pin: PlaceResult?
    @State private var query = ""
    @State private var results: [PlaceResult] = []
    @State private var showSettings = false
    @State private var showSetup = false
    @State private var pinHaptic = 0
    private var showHomeDialog: Binding<Bool> {
        Binding(get: { model.goHomePhase == .planning || model.goHomePhase == .confirming },
                set: { if !$0 { model.cancelGoHomeDialog() } })
    }

    var body: some View {
        ZStack {
            MapReader { proxy in
                Map(position: $camera) {
                    if let pin {
                        Annotation("", coordinate: pin.coordinate.cl, anchor: .bottom) {
                            VStack(spacing: 4) {
                                Button("Teleport here") { Task { await model.teleport(to: pin.coordinate, name: pin.name) } }
                                    .buttonStyle(.borderedProminent).controlSize(.small)
                                Image(systemName: "mappin.circle.fill").font(.title).foregroundStyle(.red)
                                    .background(Circle().fill(.white))
                            }
                        }
                    }
                    if model.isFaking, let c = model.current {
                        Annotation("", coordinate: c.cl) {
                            Circle().fill(Color.accentColor).frame(width: 18, height: 18)
                                .overlay(Circle().stroke(.white, lineWidth: 3)).shadow(radius: 3)
                        }
                    }
                }
                .onMapCameraChange(frequency: .onEnd) { model.mapCenter = Coordinate($0.region.center) }
                .onTapGesture(coordinateSpace: .local) { pt in drop(at: pt, proxy: proxy, haptic: false) }
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.5)
                        .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .local))
                        .onEnded { value in
                            if case .second(true, let drag?) = value { drop(at: drag.location, proxy: proxy, haptic: true) }
                        })
                .sensoryFeedback(.impact, trigger: pinHaptic)
            }
            .ignoresSafeArea()

            VStack(spacing: 10) {
                topBar
                if !results.isEmpty { resultsList }
                Spacer()
                HStack { Spacer(); sideButtons }
                JoystickPanel(model: model)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .sheet(isPresented: showHomeDialog) {
            GoHomeConfirmation(model: model)
                .presentationDetents([.medium, .large])
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            model.setJoystickActive(phase != .background)
            model.setBackgrounded(phase == .background)
        }
        .sheet(isPresented: $showSettings) { SettingsView(model: model, settings: model.settings) }
        .sheet(isPresented: $showSetup) {
            NavigationStack { SetupView(model: model, showsDone: true) }
        }
        .onOpenURL { url in
            guard url.isFileURL else { return }
            PairingStore.shared.importFile(at: url)
            if !showSettings {
                model.cancelGoHomeDialog()
                showSetup = true
            }
        }
        .task {
            #if DEBUG
            // Screenshot/demo hook: PARROT_DEMO = faking | dialog | settings | setup
            guard let demo = ProcessInfo.processInfo.environment["PARROT_DEMO"] else { return }
            let c = Coordinate(latitude: 37.7749, longitude: -122.4194)
            camera = .camera(MapCamera(centerCoordinate: c.cl, distance: 4000))
            if demo == "settings" { showSettings = true; return }
            if demo == "setup" { showSetup = true; return }
            await model.teleport(to: Coordinate(latitude: 37.8199, longitude: -122.4783), name: "Golden Gate Bridge")
            camera = .camera(MapCamera(centerCoordinate: Coordinate(latitude: 37.8199, longitude: -122.4783).cl, distance: 3000))
            if demo == "dialog" { model.requestGoHome() }
            #endif
        }
        .onChange(of: model.current) { _, c in
            if model.goHomePhase == .driving || model.magnitude > 0, let c {
                camera = .camera(MapCamera(centerCoordinate: c.cl, distance: 1500))
            }
        }
    }

    private func drop(at pt: CGPoint, proxy: MapProxy, haptic: Bool) {
        guard let c = proxy.convert(pt, from: .local) else { return }
        pin = PlaceResult(name: "Dropped pin", subtitle: "", coordinate: Coordinate(c))
        results = []
        if haptic { pinHaptic += 1 }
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
            if let message = model.message {
                Text(message)
                    .font(.subheadline)
                    .padding(10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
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
            if model.canGoHome && model.goHomePhase == .idle {
                roundButton("house.fill", label: "Go home") { model.requestGoHome() }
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
}

private struct GoHomeConfirmation: View {
    let model: PhoneModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Drive home?")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                if model.goHomePhase == .planning {
                    ProgressView("Planning the drive…")
                } else if model.pendingRoute != nil {
                    Text("Parrot will drive back to where you started, \(model.homeDistanceText) away. Estimated time \(model.homeETAText).")
                    if let note = model.homePlanNote {
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                    }
                }

                VStack(spacing: 8) {
                    Button { model.confirmGoHome() } label: {
                        Text("Drive home").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.goHomePhase != .confirming)

                    Button(role: .destructive) { Task { await model.restore() } } label: {
                        Text("Restore now").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button { model.cancelGoHomeDialog() } label: {
                        Text("Cancel").frame(maxWidth: .infinity)
                    }
                }
                .controlSize(.large)
            }
            .padding(24)
        }
    }
}

extension Coordinate {
    init(_ c: CLLocationCoordinate2D) { self.init(latitude: c.latitude, longitude: c.longitude) }
    var cl: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}
