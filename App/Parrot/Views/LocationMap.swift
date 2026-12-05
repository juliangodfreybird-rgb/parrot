import MapKit
import SwiftUI
import ParrotCore

struct LocationMap: View {
    let pin: MapPin?
    let held: MapPin?
    let destination: MapDestination?
    let onDropPin: (MapPin) -> Void

    @State private var camera: MapCameraPosition = .automatic
    @State private var appearance: Appearance = .standard

    var body: some View {
        MapReader { proxy in
            Map(position: $camera) {
                if let pin {
                    Marker(pin.name, systemImage: "mappin", coordinate: pin.coordinate.mapCoordinate)
                        .tint(Color(.accent))
                }
                if let held {
                    Annotation("Current iPhone location", coordinate: held.coordinate.mapCoordinate,
                               anchor: .top) {
                        Image(systemName: "iphone.gen3")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(7)
                            .background(.indigo, in: Circle())
                            .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                            .shadow(radius: 2, y: 1)
                            .padding(.top, 4)
                            .accessibilityLabel("Current iPhone location at \(held.name)")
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
