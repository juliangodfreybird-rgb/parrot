import MapKit
import SwiftUI
import ParrotCore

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
            .onTapGesture(coordinateSpace: .local) { point in
                guard let location = proxy.convert(point, from: .local) else { return }
                let coordinate = Coordinate(latitude: location.latitude, longitude: location.longitude)
                guard coordinate.isValid else { return }
                onDropPin(MapPin(coordinate: coordinate, name: "Dropped pin"))
            }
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
            if let target { center(on: target.pin) }
        }
    }

    private enum MapSpace { case coordinates }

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

    private func center(on pin: MapPin) {
        withAnimation {
            camera = .region(MKCoordinateRegion(center: pin.coordinate.mapCoordinate,
                                                 latitudinalMeters: 7_000,
                                                 longitudinalMeters: 7_000))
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
