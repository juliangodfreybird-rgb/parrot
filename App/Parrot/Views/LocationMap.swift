import MapKit
import SwiftUI
import ParrotCore

/// What the Wander and House tabs draw on the map.
struct AmbientMapContent {
    var wander: WanderArea?
    var parkPaths: [[Coordinate]] = []
    var houseOutline: [Coordinate] = []
    var bedroom: Coordinate?
    var selectedFavoriteID: FavoriteSpot.ID?
    var onSelectFavorite: ((FavoriteSpot.ID) -> Void)?
    var canDragCenter = false
    var onDragCenter: (Coordinate) -> Void = { _ in }
}

struct LocationMap: View {
    let pin: MapPin?
    let phoneLocation: PhoneLocationMarker?
    let waypoints: [RouteWaypoint]
    let route: PlannedRoute?
    let isPlanning: Bool
    let canDragWaypoints: Bool
    let onDragWaypoint: (RouteWaypoint.ID, Coordinate) -> Void
    let usesCellTowerData: Bool
    let travelMode: TravelMode
    let previewPosition: Coordinate?
    var ambient: AmbientMapContent? = nil
    let destination: MapDestination?
    let onDropPin: (MapPin) -> Void

    @State private var camera: MapCameraPosition = .automatic
    @State private var appearance: Appearance = .standard

    var body: some View {
        MapReader { proxy in
            Map(position: $camera) {
                if let route, route.path.count >= 2 {
                    if route.segments.isEmpty {
                        MapPolyline(coordinates: route.path.map(\.mapCoordinate))
                            .stroke(route.mode.color.opacity(isPlanning ? 0.45 : 1), style: routeStroke)
                    } else {
                        ForEach(route.segments.indices, id: \.self) { index in
                            let segment = route.segments[index]
                            if route.path.indices.contains(segment.startIndex),
                               route.path.indices.contains(segment.endIndex),
                               segment.startIndex < segment.endIndex {
                                MapPolyline(coordinates: route.path[segment.startIndex...segment.endIndex].map(\.mapCoordinate))
                                    .stroke((segment.signalEstimate ?? .three).mapColor(for: route.mode)
                                        .opacity(isPlanning ? 0.45 : 1), style: routeStroke)
                            }
                        }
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
                        .tint(Color(.accent))
                }
                if let phoneLocation {
                    let title = phoneLocation.isConfirmed ? "Current iPhone location" : "Last confirmed iPhone location"
                    Annotation(title, coordinate: phoneLocation.pin.coordinate.mapCoordinate, anchor: .center) {
                        Image(systemName: phoneLocation.isConfirmed ? "iphone.gen3" : "clock")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(phoneLocation.isConfirmed ? Color.white : Color.orange)
                            .frame(width: 28, height: 28)
                            .background(phoneLocation.isConfirmed ? AnyShapeStyle(.indigo) : AnyShapeStyle(.regularMaterial),
                                        in: Circle())
                            .overlay {
                                Circle().strokeBorder(phoneLocation.isConfirmed ? Color.white : Color.orange, lineWidth: 2)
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
                if let previewPosition {
                    Annotation("Preview position", coordinate: previewPosition.mapCoordinate, anchor: .center) {
                        Circle()
                            .fill(.white)
                            .overlay { Circle().strokeBorder(.blue, lineWidth: 3) }
                            .frame(width: 18, height: 18)
                            .shadow(color: .blue.opacity(0.65), radius: 4)
                    }
                }
            }
            .coordinateSpace(.named(MapSpace.coordinates))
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
                onDropPin(MapPin(coordinate: coordinate, name: "Dropped pin"))
            })
            .overlay(alignment: .topLeading) {
                Picker("Map style", selection: $appearance) {
                    ForEach(Appearance.allCases, id: \.self) { style in
                        Text(style.rawValue).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .padding(6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
                .padding(12)
            }
            .overlay(alignment: .topLeading) {
                if !isPlanning, let route, route.segments.contains(where: { $0.signalEstimate != nil }) {
                    signalLegend(mode: route.mode)
                        .padding(.leading, 12)
                        .padding(.top, 55)
                        .allowsHitTesting(false)
                }
            }
        }
        .onChange(of: destination, initial: true) { _, target in
            if let target { center(on: target.pin, meters: target.meters) }
        }
    }

    private enum MapSpace { case coordinates }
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
            MapCircle(center: area.center.mapCoordinate, radius: area.radiusMeters)
                .foregroundStyle(color.opacity(0.16))
                .stroke(color, lineWidth: 2.5)
            ForEach(ambient.parkPaths.indices, id: \.self) { index in
                let path = ambient.parkPaths[index]
                if path.count >= 2 {
                    MapPolyline(coordinates: path.map(\.mapCoordinate))
                        .stroke(Color.purple, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                } else if let point = path.first {
                    Annotation("Path start", coordinate: point.mapCoordinate, anchor: .center) {
                        Circle().fill(.purple)
                            .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                            .frame(width: 12, height: 12)
                            .allowsHitTesting(false)
                    }
                }
            }
            Annotation("Middle of the area", coordinate: area.center.mapCoordinate, anchor: .center) {
                centerHandle(color: color, ambient: ambient, proxy: proxy)
            }
            ForEach(area.favorites) { spot in
                Annotation(spot.name ?? "Favourite spot", coordinate: spot.coordinate.mapCoordinate, anchor: .center) {
                    favoriteMarker(spot, ambient: ambient)
                }
            }
        }
        if ambient.houseOutline.count >= 3 {
            MapPolygon(coordinates: ambient.houseOutline.map(\.mapCoordinate))
                .foregroundStyle(Color.orange.opacity(0.22))
                .stroke(Color.orange, lineWidth: 2.5)
        } else if ambient.houseOutline.count == 2 {
            MapPolyline(coordinates: ambient.houseOutline.map(\.mapCoordinate))
                .stroke(Color.orange, lineWidth: 2.5)
        }
        ForEach(Array(ambient.houseOutline.enumerated()), id: \.offset) { index, corner in
            Annotation("Corner \(index + 1)", coordinate: corner.mapCoordinate, anchor: .center) {
                Circle().fill(.white)
                    .overlay { Circle().strokeBorder(.orange, lineWidth: 3) }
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
                    .background(.purple.gradient, in: Circle())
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
            .background(selected ? Color.accentColor.gradient : Color.yellow.gradient, in: Circle())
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

    private enum Appearance: String, CaseIterable {
        case standard = "Standard"
        case satellite = "Satellite"
        case hybrid = "Hybrid"

        var style: MapStyle {
            switch self {
            case .standard: .standard
            case .satellite: .imagery
            case .hybrid: .hybrid
            }
        }
    }
}

private extension Coordinate {
    var mapCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}
