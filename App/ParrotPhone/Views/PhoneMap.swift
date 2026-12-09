import CoreLocation
import MapKit
import ParrotCore
import SwiftUI

struct PhoneMap: View {
    @Binding var camera: MapCameraPosition
    let appearance: MapAppearance
    let pin: PlaceResult?
    let route: PlannedRoute?
    let wander: WanderArea?
    let parkCoordinates: [[Coordinate]]
    let house: HouseArea?
    let favorites: [Place]
    let current: Coordinate?
    let confirmed: Bool
    let session: PhoneSession
    let isPlacingWanderPoint: Bool
    let showsWanderStartZone: Bool
    let onDrop: (Coordinate) -> Void
    let onFavorite: (Place) -> Void
    let onLaunchLocation: (CLLocation) -> Void
    let onRealLocation: (CLLocation, Date?) -> Void
    let isAwaitingRestoreLocation: Bool
    let restoreFallback: (restoredAt: Date, coordinate: Coordinate?)?
    /// Bottom padding used by MapKit to center the camera.
    let coveredBottom: CGFloat

    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(TutorialPolicy.seenKey) private var hasSeenTutorial = false
    @State private var realLocation: (location: CLLocation, restoredAt: Date?)?
    @State private var locationAuthorization = CLLocationManager()
    @State private var routeLines: [RouteMapGeometry.Line] = []
    @State private var parkPaths: [ParkMapPath] = []

    private var routeStroke: StrokeStyle { StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round) }
    private var pathStroke: StrokeStyle { StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round) }

    private struct RealLocationTracking: Equatable {
        let restoredAt: Date?
        let hiddenReason: String?
    }

    private var realLocationTracking: RealLocationTracking {
        let hiddenReason: String?
        if session.isFaking {
            hiddenReason = "faking is active"
        } else if !session.showsRealLocation {
            hiddenReason = "location is uncertain or an override or restore is in progress"
        } else if scenePhase != .active {
            hiddenReason = "scene is \(scenePhase)"
        } else if TutorialPolicy.shouldAutoShow(hasSeen: hasSeenTutorial, environment: ProcessInfo.processInfo.environment) {
            // Don't prompt for location (or start live updates) behind the first-launch tutorial.
            hiddenReason = "waiting for the tutorial to finish"
        } else {
            hiddenReason = nil
        }
        return RealLocationTracking(restoredAt: session.realLocationRestoredAt, hiddenReason: hiddenReason)
    }

    private var visibleRealLocation: CLLocation? {
        let tracking = realLocationTracking
        let live = realLocation.flatMap { $0.restoredAt == tracking.restoredAt ? $0.location : nil }
        let candidate: (location: CLLocation, restoredAt: Date?)?
        if let restoreFallback, restoreFallback.restoredAt == tracking.restoredAt,
           live.map({ $0.timestamp >= restoreFallback.restoredAt }) != true {
            candidate = restoreFallback.coordinate.map {
                (CLLocation(coordinate: $0.mapCoordinate, altitude: 0, horizontalAccuracy: -1,
                            verticalAccuracy: -1, timestamp: restoreFallback.restoredAt), restoreFallback.restoredAt)
            }
        } else {
            candidate = realLocation
        }
        guard let candidate, RestoreMapCenter.showsMarker(
            trackingAllowed: tracking.hiddenReason == nil, awaitingRestore: isAwaitingRestoreLocation,
            locationRestoredAt: candidate.restoredAt, restoredAt: tracking.restoredAt
        ) else { return nil }
        return candidate.location
    }

    private static var allowsDemoLocation: Bool {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.environment["PARROT_DEMO"] == "1"
        #else
        false
        #endif
    }

    var body: some View {
        MapReader { proxy in
            Map(position: $camera) {
                if let route {
                    ForEach(routeLines) { line in
                        MapPolyline(line.polyline)
                            .stroke(line.signal?.mapColor(for: route.mode) ?? route.mode.color,
                                    style: routeStroke)
                    }
                }
                parkContent
                if let wander { wanderContent(wander) }
                if let house { houseContent(house) }
                ForEach(favorites) { place in
                    Annotation(place.name, coordinate: place.coordinate.mapCoordinate, anchor: .center) {
                        Group {
                            if isPlacingWanderPoint {
                                symbolMarker("star.fill", color: ParrotPalette.favorite, size: 26)
                            } else {
                                Button { onFavorite(place) } label: {
                                    symbolMarker("star.fill", color: ParrotPalette.favorite, size: 26)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .accessibilityLabel(place.name)
                    }
                    .annotationTitles(.hidden)
                }
                if let home = session.settings.home {
                    Annotation("Home", coordinate: home.coordinate.mapCoordinate, anchor: .center) {
                        symbolMarker("house.fill", color: ParrotPalette.parrotOrange, size: 24)
                            .accessibilityLabel("Home, \(home.name)")
                    }
                    .annotationTitles(.hidden)
                }
                if let pin {
                    Marker(pin.name, systemImage: "mappin", coordinate: pin.coordinate.mapCoordinate)
                        .tint(ParrotPalette.accent)
                }
                if let location = visibleRealLocation {
                    if location.horizontalAccuracy > 0 {
                        MapCircle(center: location.coordinate, radius: location.horizontalAccuracy)
                            .foregroundStyle(ParrotPalette.parrotOrange.opacity(0.13))
                    }
                    Annotation("Your real location", coordinate: location.coordinate, anchor: .center) {
                        RealLocationDot(fadesIn: session.realLocationRestoredAt != nil)
                    }
                    .annotationTitles(.hidden)
                }
                if let current {
                    let title = confirmed ? "Current iPhone location" : "Last confirmed iPhone location"
                    Annotation(title, coordinate: current.mapCoordinate, anchor: .center) {
                        symbolMarker(confirmed ? "iphone.gen3" : "clock", color: confirmed ? ParrotPalette.phoneConfirmed : ParrotPalette.phoneUncertain, size: 28)
                            .accessibilityLabel(title)
                    }
                    .annotationTitles(.hidden)
                }
            }
            .mapStyle(appearance.style)
            .mapControls {}
            .safeAreaPadding(.bottom, coveredBottom)
            .simultaneousGesture(SpatialTapGesture().onEnded { tap in
                if isPlacingWanderPoint {
                    drop(at: tap.location, proxy: proxy)
                    return
                }
                for place in favorites {
                    guard let point = proxy.convert(place.coordinate.mapCoordinate, to: .local),
                          hypot(point.x - tap.location.x, point.y - tap.location.y) <= 16 else { continue }
                    onFavorite(place)
                    return
                }
                drop(at: tap.location, proxy: proxy)
            })
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.35, maximumDistance: 12)
                .sequenced(before: DragGesture(minimumDistance: 0))
                .onEnded { value in
                    if case .second(true, let drag?) = value { drop(at: drag.location, proxy: proxy) }
                })
        }
        .task(id: realLocationTracking) { @MainActor [tracking = realLocationTracking] in
            guard !Task.isCancelled, tracking == realLocationTracking else { return }
            realLocation = nil
            if let reason = tracking.hiddenReason {
                logRealLocationHidden(reason)
                return
            }

            let authorization = locationAuthorization.authorizationStatus
            switch authorization {
            case .notDetermined:
                logRealLocationHidden("waiting for location authorization")
                locationAuthorization.requestWhenInUseAuthorization()
            case .denied, .restricted:
                logRealLocationHidden("location authorization denied or restricted")
            default:
                logRealLocationHidden("waiting for a location fix")
            }

            do {
                for try await update in CLLocationUpdate.liveUpdates() {
                    guard !Task.isCancelled, tracking == realLocationTracking else { return }
                    guard let location = update.location, location.horizontalAccuracy >= 0 else { continue }
                    #if !targetEnvironment(simulator)
                    // A system override can outlive the in-memory session.
                    if location.sourceInformation?.isSimulatedBySoftware == true {
                        onLaunchLocation(location)
                    }
                    #endif
                    guard RealLocationFixPolicy.accepts(
                        timestamp: location.timestamp,
                        isSimulated: location.sourceInformation?.isSimulatedBySoftware,
                        coordinate: Coordinate(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude),
                        restoredAt: tracking.restoredAt, receivedAt: Date(),
                        lastSimulated: session.lastSimulatedLocationBeforeRestore,
                        allowsDemoLocation: Self.allowsDemoLocation
                    ) else { continue }
                    #if DEBUG
                    if realLocation == nil {
                        ParrotLog.write(.location, "Real-location marker received its first fix")
                    }
                    #endif
                    if let realLocation, realLocation.location.timestamp > location.timestamp { continue }
                    realLocation = (location, tracking.restoredAt)
                    onLaunchLocation(location)
                    if location.sourceInformation?.isSimulatedBySoftware != true {
                        onRealLocation(location, tracking.restoredAt)
                    }
                }
                if !Task.isCancelled, tracking == realLocationTracking, realLocation == nil {
                    logRealLocationHidden("location updates ended before a fix")
                }
            } catch {
                guard !Task.isCancelled, tracking == realLocationTracking else { return }
                realLocation = nil
                logRealLocationHidden("location updates failed (\(ParrotLog.errorCode(error)))")
            }
        }
        .task(id: route) {
            guard let route else { routeLines = []; return }
            let prepared = await RouteMapGeometry.prepare(route)
            guard !Task.isCancelled else { return }
            routeLines = prepared.lines.enumerated().map { index, line in
                RouteMapGeometry.Line(id: index, signal: line.signal, polyline: DisplayPath.polyline(line.coordinates))
            }
        }
        .onChange(of: parkCoordinates, initial: true) { _, paths in parkPaths = ParkMapPath.prepare(paths) }
    }

    private func logRealLocationHidden(_ reason: String) {
        #if DEBUG
        ParrotLog.write(.location, "Real-location marker hidden (\(reason))")
        #endif
    }

    private struct RealLocationDot: View {
        let fadesIn: Bool
        @State private var appeared = false

        var body: some View {
            let orange = ParrotPalette.parrotOrange
            Circle()
                .fill(orange)
                .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                .frame(width: 16, height: 16)
                .background {
                    Circle()
                        .fill(RadialGradient(colors: [orange.opacity(0.28), .clear],
                                             center: .center, startRadius: 8, endRadius: 21))
                        .frame(width: 42, height: 42)
                }
                .accessibilityLabel("Your real location")
                .opacity(fadesIn && !appeared ? 0 : 1)
                .onAppear {
                    withAnimation(.easeInOut(duration: 0.3)) { appeared = true }
                }
        }
    }

    private func drop(at point: CGPoint, proxy: MapProxy) {
        guard let location = proxy.convert(point, from: .local) else { return }
        let coordinate = Coordinate(latitude: location.latitude, longitude: location.longitude)
        if coordinate.isValid { onDrop(coordinate) }
    }

    @MapContentBuilder
    private var parkContent: some MapContent {
        ForEach(parkPaths) { path in
            if let line = path.polyline {
                MapPolyline(line).stroke(ParrotPalette.parkPath, style: pathStroke)
            } else if let start = path.start {
                Annotation("Path start", coordinate: start.mapCoordinate, anchor: .center) {
                    Circle().fill(ParrotPalette.parkPath)
                        .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                        .frame(width: 12, height: 12)
                }
                .annotationTitles(.hidden)
            }
        }
    }

    @MapContentBuilder
    private func wanderContent(_ area: WanderArea) -> some MapContent {
        if case .town = area.style {
            let color = area.mode.color
            MapCircle(center: area.center.mapCoordinate, radius: area.radiusMeters)
                .foregroundStyle(color.opacity(0.16))
                .stroke(color, lineWidth: 2.5)
            if showsWanderStartZone {
                MapCircle(center: area.center.mapCoordinate,
                          radius: area.radiusMeters + AmbientModel.wanderStartAllowanceMeters)
                      .foregroundStyle(.clear)
                    .stroke(ParrotPalette.accent.opacity(0.45), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
            }
            Annotation("Middle of the area", coordinate: area.center.mapCoordinate, anchor: .center) {
                symbolMarker("scope", color: color, size: 26)
            }
            .annotationTitles(.hidden)
            if let startPoint = area.startPoint {
                Annotation("Start point", coordinate: startPoint.mapCoordinate, anchor: .center) {
                    symbolMarker("figure.walk", color: ParrotPalette.accent, size: 22)
                        .allowsHitTesting(false)
                }
                .annotationTitles(.hidden)
            }
        }
        ForEach(area.favorites) { spot in
            Annotation(spot.name ?? "Favourite spot", coordinate: spot.coordinate.mapCoordinate, anchor: .center) {
                symbolMarker("star.fill", color: ParrotPalette.favorite, size: 26)
            }
            .annotationTitles(.hidden)
        }
    }

    @MapContentBuilder
    private func houseContent(_ area: HouseArea) -> some MapContent {
        if area.outline.count >= 3 {
            MapPolygon(coordinates: area.outline.map(\.mapCoordinate))
                .foregroundStyle(ParrotPalette.houseFill)
                .stroke(ParrotPalette.houseOutline, lineWidth: 2.5)
        } else if area.outline.count == 2 {
            MapPolyline(coordinates: area.outline.map(\.mapCoordinate))
                .stroke(ParrotPalette.houseOutline, lineWidth: 2.5)
        }
        ForEach(Array(area.outline.enumerated()), id: \.offset) { index, corner in
            Annotation("Corner \(index + 1)", coordinate: corner.mapCoordinate, anchor: .center) {
                Circle().fill(.white)
                    .overlay { Circle().strokeBorder(ParrotPalette.houseOutline, lineWidth: 3) }
                    .frame(width: 12, height: 12)
                    .shadow(radius: 1.5, y: 1)
            }
            .annotationTitles(.hidden)
        }
        if let bedroom = area.bedroom {
            Annotation("Bedroom", coordinate: bedroom.mapCoordinate, anchor: .center) {
                symbolMarker("bed.double.fill", color: ParrotPalette.bedroom, size: 28)
            }
            .annotationTitles(.hidden)
        }
    }

    private func symbolMarker(_ icon: String, color: Color, size: CGFloat) -> some View {
        Image(systemName: icon)
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: Circle())
            .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
            .shadow(radius: 2, y: 1)
    }
}

enum RealLocationFixPolicy {
    static func accepts(timestamp: Date, isSimulated: Bool?, coordinate: Coordinate,
                        restoredAt: Date?, receivedAt: Date, lastSimulated: Coordinate?,
                        allowsDemoLocation: Bool) -> Bool {
        if isSimulated == true { return allowsDemoLocation }
        guard let restoredAt else { return true }
        guard coordinate != lastSimulated else { return false }
        if isSimulated == false { return true }
        if let lastSimulated, coordinate.distance(to: lastSimulated) <= 30 { return false }
        if timestamp >= restoredAt { return true }
        // A stationary phone may only supply a cached fix. Give Core Location time to settle.
        return receivedAt.timeIntervalSince(restoredAt) >= 2 && lastSimulated != nil
    }
}

extension Coordinate {
    var mapCoordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }

    var displayText: String {
        "\(latitude.formatted(.number.precision(.fractionLength(4)))), \(longitude.formatted(.number.precision(.fractionLength(4))))"
    }
}

extension TravelMode {
    var routeName: String {
        switch self {
        case .walk: "Walking route"
        case .bike: "Biking route"
        case .drive: "Driving route"
        }
    }
}
