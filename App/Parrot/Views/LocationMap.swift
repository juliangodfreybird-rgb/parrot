import MapKit
import SwiftUI
import ParrotCore

struct LocationMap: View {
    let pin: MapPin?
    let phoneLocation: PhoneLocationMarker?
    let waypoints: [RouteWaypoint]
    let route: PlannedRoute?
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
                    MapPolyline(coordinates: route.path.map(\.mapCoordinate))
                        .stroke(route.mode.color, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                }
                ForEach(Array(waypoints.enumerated()), id: \.element.id) { index, waypoint in
                    Annotation("Point \(index + 1), \(waypoint.pin.name)",
                               coordinate: waypoint.pin.coordinate.mapCoordinate) {
                        WaypointBadge(number: index + 1, color: travelMode.color)
                            .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                            .shadow(radius: 2, y: 1)
                    }
                }
                if let pin {
                    Marker(pin.name, systemImage: "mappin", coordinate: pin.coordinate.mapCoordinate)
                        .tint(Color(.accent))
                }
                if let phoneLocation {
                    let title = phoneLocation.isConfirmed ? "Current iPhone location" : "Last confirmed iPhone location"
                    Annotation(title, coordinate: phoneLocation.pin.coordinate.mapCoordinate, anchor: .top) {
                        VStack(spacing: 4) {
                            Image(systemName: phoneLocation.isConfirmed ? "iphone.gen3" : "clock")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(phoneLocation.isConfirmed ? Color.white : Color.orange)
                                .padding(7)
                                .background(phoneLocation.isConfirmed ? AnyShapeStyle(.indigo) : AnyShapeStyle(.regularMaterial),
                                            in: Circle())
                                .overlay {
                                    Circle().strokeBorder(phoneLocation.isConfirmed ? Color.white : Color.orange, lineWidth: 2)
                                }
                            if !phoneLocation.isConfirmed {
                                Text(title)
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(.regularMaterial, in: Capsule())
                            }
                        }
                        .shadow(radius: 2, y: 1)
                        .padding(.top, 4)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(title) at \(phoneLocation.pin.name)")
                    }
                }
                if let previewPosition {
                    Annotation("Preview position", coordinate: previewPosition.mapCoordinate) {
                        Circle()
                            .fill(.white)
                            .overlay { Circle().strokeBorder(.blue, lineWidth: 3) }
                            .frame(width: 18, height: 18)
                            .shadow(color: .blue.opacity(0.65), radius: 4)
                    }
                }
            }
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
        }
        .onChange(of: destination, initial: true) { _, target in
            if let target { center(on: target.pin) }
        }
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
