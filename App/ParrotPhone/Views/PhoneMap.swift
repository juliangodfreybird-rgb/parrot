import MapKit
import ParrotCore
import SwiftUI

struct PhoneMap: View {
    @Binding var camera: MapCameraPosition
    let pin: PlaceResult?
    let route: PlannedRoute?
    let wander: WanderArea?
    let house: HouseArea?
    let favorites: [Place]
    let current: Coordinate?
    let confirmed: Bool
    let onDrop: (Coordinate) -> Void
    let onFavorite: (Place) -> Void

    @State private var routeLines: [RouteMapGeometry.Line] = []
    @State private var parkPaths: [ParkMapPath] = []

    private var routeStroke: StrokeStyle { StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round) }
    private var pathStroke: StrokeStyle { StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round) }
    private var parkCoordinates: [[Coordinate]] {
        if case let .park(paths)? = wander?.style { return paths }
        return []
    }

    var body: some View {
        MapReader { proxy in
            Map(position: $camera) {
                if let route {
                    ForEach(routeLines) { line in
                        MapPolyline(line.polyline)
                            .stroke(line.signal?.phoneMapColor(for: route.mode) ?? route.mode.mapColor,
                                    style: routeStroke)
                    }
                }
                if let wander { wanderContent(wander) }
                if let house { houseContent(house) }
                ForEach(favorites) { place in
                    Annotation(place.name, coordinate: place.coordinate.mapCoordinate, anchor: .center) {
                        Button { onFavorite(place) } label: {
                            symbolMarker("star.fill", color: .yellow, size: 26)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(place.name)
                    }
                    .annotationTitles(.hidden)
                }
                if let pin {
                    Marker(pin.name, systemImage: "mappin", coordinate: pin.coordinate.mapCoordinate)
                        .tint(Color.accentColor)
                }
                if let current {
                    let title = confirmed ? "Current iPhone location" : "Last confirmed iPhone location"
                    Annotation(title, coordinate: current.mapCoordinate, anchor: .center) {
                        symbolMarker(confirmed ? "iphone.gen3" : "clock", color: confirmed ? .indigo : .orange, size: 28)
                            .accessibilityLabel(title)
                    }
                    .annotationTitles(.hidden)
                }
            }
            .mapStyle(.standard(elevation: .flat))
            .mapControls {}
            .simultaneousGesture(SpatialTapGesture().onEnded { tap in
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

    private func drop(at point: CGPoint, proxy: MapProxy) {
        guard let location = proxy.convert(point, from: .local) else { return }
        let coordinate = Coordinate(latitude: location.latitude, longitude: location.longitude)
        if coordinate.isValid { onDrop(coordinate) }
    }

    @MapContentBuilder
    private func wanderContent(_ area: WanderArea) -> some MapContent {
        let color = area.mode.mapColor
        MapCircle(center: area.center.mapCoordinate, radius: area.radiusMeters)
            .foregroundStyle(color.opacity(0.16))
            .stroke(color, lineWidth: 2.5)
        ForEach(parkPaths) { path in
            if let line = path.polyline {
                MapPolyline(line).stroke(.purple, style: pathStroke)
            } else if let start = path.start {
                Annotation("Path start", coordinate: start.mapCoordinate, anchor: .center) {
                    Circle().fill(.purple)
                        .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                        .frame(width: 12, height: 12)
                }
                .annotationTitles(.hidden)
            }
        }
        Annotation("Middle of the area", coordinate: area.center.mapCoordinate, anchor: .center) {
            symbolMarker("scope", color: color, size: 26)
        }
        .annotationTitles(.hidden)
        ForEach(area.favorites) { spot in
            Annotation(spot.name ?? "Favourite spot", coordinate: spot.coordinate.mapCoordinate, anchor: .center) {
                symbolMarker("star.fill", color: .yellow, size: 26)
            }
            .annotationTitles(.hidden)
        }
    }

    @MapContentBuilder
    private func houseContent(_ area: HouseArea) -> some MapContent {
        if area.outline.count >= 3 {
            MapPolygon(coordinates: area.outline.map(\.mapCoordinate))
                .foregroundStyle(Color.orange.opacity(0.22))
                .stroke(.orange, lineWidth: 2.5)
        } else if area.outline.count == 2 {
            MapPolyline(coordinates: area.outline.map(\.mapCoordinate))
                .stroke(.orange, lineWidth: 2.5)
        }
        ForEach(Array(area.outline.enumerated()), id: \.offset) { index, corner in
            Annotation("Corner \(index + 1)", coordinate: corner.mapCoordinate, anchor: .center) {
                Circle().fill(.white)
                    .overlay { Circle().strokeBorder(.orange, lineWidth: 3) }
                    .frame(width: 12, height: 12)
                    .shadow(radius: 1.5, y: 1)
            }
            .annotationTitles(.hidden)
        }
        if let bedroom = area.bedroom {
            Annotation("Bedroom", coordinate: bedroom.mapCoordinate, anchor: .center) {
                symbolMarker("bed.double.fill", color: .purple, size: 28)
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

extension Coordinate {
    var mapCoordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }

    var displayText: String {
        "\(latitude.formatted(.number.precision(.fractionLength(4)))), \(longitude.formatted(.number.precision(.fractionLength(4))))"
    }
}

extension TravelMode {
    var mapColor: Color {
        switch self {
        case .walk: .teal
        case .bike: .indigo
        case .drive: .orange
        }
    }

    var routeName: String {
        switch self {
        case .walk: "Walking route"
        case .bike: "Biking route"
        case .drive: "Driving route"
        }
    }
}

private extension SignalLevel {
    func phoneMapColor(for mode: TravelMode) -> Color {
        switch self {
        case .four: mode.mapColor
        case .three:
            if #available(iOS 18, *) {
                mode.mapColor.mix(with: .white, by: 0.4, in: .device)
            } else {
                mode.mapColor.opacity(0.65)
            }
        case .two: Color(red: 0.92, green: 0.62, blue: 0.16)
        case .one: Color(red: 0.81, green: 0.25, blue: 0.30)
        }
    }
}
