import MapKit
import SwiftUI
import ParrotCore

/// What the Wander and House tabs draw on the map.
struct AmbientMapContent {
    struct Wander {
        struct Circle: Equatable {
            let center: Coordinate
            let radius: Double
        }

        let circle: Circle?
        let mode: TravelMode
        let favorites: [FavoriteSpot]
    }

    var wander: Wander?
    var parkPaths: [[Coordinate]] = []
    var houseOutline: [Coordinate] = []
    var bedroom: Coordinate?
    var wanderStartPoint: Coordinate?
    var showsWanderStartZone = false
    var selectedFavoriteID: FavoriteSpot.ID?
    var onSelectFavorite: ((FavoriteSpot.ID) -> Void)?
    var canDragCenter = false
    var onDragCenter: (Coordinate) -> Void = { _ in }
}

struct LocationMap: View {
    let pin: MapPin?
    let model: AppModel
    let waypoints: [RouteWaypoint]
    let route: PlannedRoute?
    let isPlanning: Bool
    let canDragWaypoints: Bool
    let onDragWaypoint: (RouteWaypoint.ID, Coordinate) -> Void
    let usesCellTowerData: Bool
    let travelMode: TravelMode
    var ambient: AmbientMapContent? = nil
    let destination: MapDestination?
    let onMapClick: (Coordinate) -> Void

    @State private var camera: MapCameraPosition = .automatic
    @State private var appearance: MapAppearance = .standard
    @State private var projection = MapProjection()
    @State private var routeGeometry: RouteMapGeometry?
    @State private var parkGeometry: [ParkMapPath] = []
    @State private var wanderCircle: MKCircle?
    @State private var housePolygon: MKPolygon?
    @State private var houseLine: MKPolyline?

    var body: some View {
        MapReader { proxy in
            Map(position: $camera) {
                if let routeGeometry {
                    ForEach(routeGeometry.lines) { line in
                        let mode = routeGeometry.mode
                        let color = line.signal?.mapColor(for: mode) ?? mode.color
                        MapPolyline(line.polyline)
                            .stroke(color.opacity(isPlanning ? 0.45 : 1), style: routeStroke)
                    }
                }
                ForEach(Array(waypoints.enumerated()), id: \.element.id) { index, waypoint in
                    Annotation("Point \(index + 1), \(waypoint.pin.name)",
                               coordinate: waypoint.pin.coordinate.mapCoordinate, anchor: .center) {
                        waypointBadge(index + 1, waypoint: waypoint, proxy: proxy)
                    }
                }
                if let ambient { ambientContent(ambient, proxy: proxy) }
                if let pin {
                    Marker(pin.name, systemImage: "mappin", coordinate: pin.coordinate.mapCoordinate)
                        .tint(ParrotPalette.accent)
                }
            }
            .mapStyle(appearance.style)
            .mapControls {
                MapCompass()
                MapPitchToggle()
                MapZoomStepper()
            }
            // Recognize a click alongside MapKit's zoom and pan gestures.
            .simultaneousGesture(SpatialTapGesture(coordinateSpace: .local).onEnded { click in
                if selectFavorite(at: click.location, proxy: proxy) { return }
                guard let location = proxy.convert(click.location, from: .local) else { return }
                let coordinate = Coordinate(latitude: location.latitude, longitude: location.longitude)
                guard coordinate.isValid else { return }
                onMapClick(coordinate)
            })
            .onMapCameraChange(frequency: .continuous) {
                projection.revision &+= 1
            }
            .overlay {
                LiveMapMarkers(model: model, proxy: proxy, projection: projection)
            }
            .coordinateSpace(.named(MapSpace.coordinates))
            .overlay(alignment: .topLeading) {
                Picker("Map style", selection: $appearance) {
                    ForEach(MapAppearance.allCases, id: \.self) { style in
                        Label(style.rawValue, systemImage: style.symbol).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .padding(6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
                .padding(12)
            }
            .overlay(alignment: .bottomLeading) {
                if route?.source == .roads || ambient?.wander?.circle != nil {
                    Text("© OpenStreetMap contributors")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.regularMaterial, in: Capsule())
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topLeading) {
                if !isPlanning, let routeGeometry, routeGeometry.showsSignal {
                    signalLegend(mode: routeGeometry.mode)
                        .padding(.leading, 12)
                        .padding(.top, 55)
                        .allowsHitTesting(false)
                }
            }
        }
        .task(id: route) {
            guard let route else {
                routeGeometry = nil
                return
            }
            let prepared = await RouteMapGeometry.prepare(route)
            guard !Task.isCancelled else { return }
            let lines = prepared.lines.enumerated().map { index, line in
                RouteMapGeometry.Line(id: index, signal: line.signal, polyline: DisplayPath.polyline(line.coordinates))
            }
            routeGeometry = RouteMapGeometry(mode: route.mode, showsSignal: prepared.showsSignal, lines: lines)
        }
        .onChange(of: ambient?.parkPaths ?? [], initial: true) { _, paths in
            parkGeometry = ParkMapPath.prepare(paths)
        }
        .onChange(of: ambient?.wander?.circle, initial: true) { _, circle in
            wanderCircle = circle.map { MKCircle(center: $0.center.mapCoordinate, radius: $0.radius) }
        }
        .onChange(of: ambient?.houseOutline ?? [], initial: true) { _, outline in
            housePolygon = outline.count >= 3 ? MKPolygon(coordinates: outline.map(\.mapCoordinate), count: outline.count) : nil
            houseLine = outline.count == 2 ? DisplayPath.polyline(outline) : nil
        }
        .onChange(of: destination, initial: true) { _, target in
            if let target { center(on: target.pin, meters: target.meters) }
        }
    }

    private static let favoriteMarkerSize: CGFloat = 26

    private func selectFavorite(at point: CGPoint, proxy: MapProxy) -> Bool {
        guard let ambient, let select = ambient.onSelectFavorite, let area = ambient.wander else { return false }
        // A simultaneous tap can also arrive from an annotation's button.
        // Route it to the same selection so it never becomes a new map point.
        for spot in area.favorites.reversed() {
            guard let center = proxy.convert(spot.coordinate.mapCoordinate, to: .local),
                  hypot(point.x - center.x, point.y - center.y) <= Self.favoriteMarkerSize / 2 else { continue }
            select(spot.id)
            return true
        }
        return false
    }

    @MapContentBuilder
    private func ambientContent(_ ambient: AmbientMapContent, proxy: MapProxy) -> some MapContent {
        if let area = ambient.wander {
            let color = area.mode.color
            if let wanderCircle {
                MapCircle(wanderCircle)
                    .foregroundStyle(color.opacity(0.16))
                    .stroke(color, lineWidth: 2.5)
            }
            ForEach(parkGeometry) { path in
                if let polyline = path.polyline {
                    MapPolyline(polyline)
                        .stroke(ParrotPalette.parkPath, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                } else if let point = path.start {
                    Annotation("Path start", coordinate: point.mapCoordinate, anchor: .center) {
                        Circle().fill(ParrotPalette.parkPath)
                            .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                            .frame(width: 12, height: 12)
                            .allowsHitTesting(false)
                    }
                }
            }
            if let circle = area.circle {
                if ambient.showsWanderStartZone {
                    MapCircle(center: circle.center.mapCoordinate,
                              radius: circle.radius + AmbientModel.wanderStartAllowanceMeters)
                          .foregroundStyle(.clear)
                        .stroke(ParrotPalette.accent.opacity(0.45), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                }
                Annotation("Middle of the area", coordinate: circle.center.mapCoordinate, anchor: .center) {
                    centerHandle(color: color, ambient: ambient, proxy: proxy)
                }
            }
            if let startPoint = ambient.wanderStartPoint {
                Annotation("Start point", coordinate: startPoint.mapCoordinate, anchor: .center) {
                    Image(systemName: "figure.walk")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(ParrotPalette.accent, in: Circle())
                        .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                        .shadow(radius: 2, y: 1)
                        .allowsHitTesting(false)
                }
            }
            ForEach(area.favorites) { spot in
                Annotation(spot.name ?? "Favourite spot", coordinate: spot.coordinate.mapCoordinate, anchor: .center) {
                    favoriteMarker(spot, ambient: ambient)
                }
            }
        }
        if let housePolygon {
            MapPolygon(housePolygon)
                .foregroundStyle(ParrotPalette.houseFill)
                .stroke(ParrotPalette.houseOutline, lineWidth: 2.5)
        } else if let houseLine {
            MapPolyline(houseLine)
                .stroke(ParrotPalette.houseOutline, lineWidth: 2.5)
        }
        ForEach(Array(ambient.houseOutline.enumerated()), id: \.offset) { index, corner in
            Annotation("Corner \(index + 1)", coordinate: corner.mapCoordinate, anchor: .center) {
                Circle().fill(.white)
                    .overlay { Circle().strokeBorder(ParrotPalette.houseOutline, lineWidth: 3) }
                    .frame(width: 12, height: 12)
                    .shadow(radius: 1.5, y: 1)
            }
        }
        if let bedroom = ambient.bedroom {
            Annotation("Bedroom", coordinate: bedroom.mapCoordinate, anchor: .center) {
                Image(systemName: "bed.double.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(ParrotPalette.bedroom.gradient, in: Circle())
                    .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                    .shadow(radius: 2, y: 1)
            }
        }
    }

    @ViewBuilder
    private func favoriteMarker(_ spot: FavoriteSpot, ambient: AmbientMapContent) -> some View {
        let selected = ambient.selectedFavoriteID == spot.id
        let label = spot.name ?? "Favourite spot"
        let marker = Image(systemName: "star.fill")
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: Self.favoriteMarkerSize, height: Self.favoriteMarkerSize)
            .background(selected ? Color.accentColor.gradient : ParrotPalette.favorite.gradient, in: Circle())
            .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
            .shadow(radius: 2, y: 1)
            .contentShape(Circle())
        if let select = ambient.onSelectFavorite {
            Button { select(spot.id) } label: { marker }
                .buttonStyle(.plain)
                .accessibilityLabel(label)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help("Edit favourite spot")
        } else {
            marker.accessibilityLabel(label)
        }
    }

    @ViewBuilder
    private func centerHandle(color: Color, ambient: AmbientMapContent, proxy: MapProxy) -> some View {
        let handle = Image(systemName: "scope")
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .background(color, in: Circle())
            .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
            .shadow(radius: 2, y: 1)
            .contentShape(Circle())
        if ambient.canDragCenter {
            handle.highPriorityGesture(DragGesture(minimumDistance: 4, coordinateSpace: .named(MapSpace.coordinates))
                .onChanged { value in
                    guard let location = proxy.convert(value.location, from: .named(MapSpace.coordinates)) else { return }
                    ambient.onDragCenter(Coordinate(latitude: location.latitude, longitude: location.longitude))
                })
        } else {
            handle
        }
    }

    @ViewBuilder
    private func waypointBadge(_ number: Int, waypoint: RouteWaypoint, proxy: MapProxy) -> some View {
        let badge = WaypointBadge(number: number, color: travelMode.color)
            .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
            .shadow(radius: 2, y: 1)
            .contentShape(Circle())
        if canDragWaypoints {
            badge.highPriorityGesture(DragGesture(minimumDistance: 4, coordinateSpace: .named(MapSpace.coordinates))
                .onChanged { value in
                    guard let location = proxy.convert(value.location, from: .named(MapSpace.coordinates)) else { return }
                    onDragWaypoint(waypoint.id, Coordinate(latitude: location.latitude, longitude: location.longitude))
                })
        } else {
            badge
        }
    }

    private var routeStroke: StrokeStyle {
        StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round, dash: isPlanning ? [7, 7] : [])
    }

    private func signalLegend(mode: TravelMode) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 9) {
                ForEach(SignalLevel.allCases.reversed()) { level in
                    Label {
                        Text(level.label)
                    } icon: {
                        Capsule().fill(level.mapColor(for: mode)).frame(width: 11, height: 4)
                    }
                }
            }
            if usesCellTowerData { Text("Cell data © OpenCelliD").foregroundStyle(.secondary) }
        }
        .font(.caption2)
        .padding(7)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
    }

    private func center(on pin: MapPin, meters: Double) {
        withAnimation {
            camera = .region(MKCoordinateRegion(center: pin.coordinate.mapCoordinate,
                                                 latitudinalMeters: meters,
                                                 longitudinalMeters: meters))
        }
    }
}

extension Coordinate {
    var mapCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

private enum MapSpace { case coordinates }

@Observable @MainActor
private final class MapProjection {
    var revision = 0

    func point(for coordinate: Coordinate, proxy: MapProxy) -> CGPoint? {
        _ = revision
        return proxy.convert(coordinate.mapCoordinate, to: .local)
    }
}

/// Live fixes and camera projection updates invalidate only this overlay view.
private struct LiveMapMarkers: View {
    let model: AppModel
    let proxy: MapProxy
    let projection: MapProjection

    var body: some View {
        let phoneLocation = model.phoneLocationMarker
        let phonePoint = phoneLocation.flatMap { projection.point(for: $0.pin.coordinate, proxy: proxy) }
        let previewPosition = model.route.previewPosition
        let previewPoint = previewPosition.flatMap { projection.point(for: $0, proxy: proxy) }
        GeometryReader { geometry in
            let bounds = CGRect(origin: .zero, size: geometry.size).insetBy(dx: -14, dy: -14)
            if let phoneLocation, let point = phonePoint, bounds.contains(point) {
                phoneMarker(phoneLocation)
                    .position(point)
            }
            if let point = previewPoint, bounds.contains(point) {
                Circle()
                    .fill(.white)
                    .overlay { Circle().strokeBorder(ParrotPalette.preview, lineWidth: 3) }
                    .frame(width: 18, height: 18)
                    .shadow(color: ParrotPalette.preview.opacity(0.65), radius: 4)
                    .accessibilityLabel("Preview position")
                    .position(point)
            }
        }
        .clipped()
        .allowsHitTesting(false)
    }

    private func phoneMarker(_ phoneLocation: PhoneLocationMarker) -> some View {
        let title = phoneLocation.isConfirmed ? "Current iPhone location" : "Last confirmed iPhone location"
        return Image(systemName: phoneLocation.isConfirmed ? "iphone.gen3" : "clock")
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(phoneLocation.isConfirmed ? ParrotPalette.markerRing : ParrotPalette.phoneUncertain)
            .frame(width: 28, height: 28)
            .background(phoneLocation.isConfirmed ? AnyShapeStyle(ParrotPalette.phoneConfirmed) : AnyShapeStyle(.regularMaterial),
                        in: Circle())
            .overlay {
                Circle().strokeBorder(phoneLocation.isConfirmed ? ParrotPalette.markerRing : ParrotPalette.phoneUncertain, lineWidth: 2)
            }
            .overlay(alignment: .bottom) {
                if !phoneLocation.isConfirmed {
                    Text(title)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.regularMaterial, in: Capsule())
                        .fixedSize()
                        .alignmentGuide(.bottom) { $0[.top] - 4 }
                }
            }
            .shadow(radius: 2, y: 1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title) at \(phoneLocation.pin.name)")
    }
}
