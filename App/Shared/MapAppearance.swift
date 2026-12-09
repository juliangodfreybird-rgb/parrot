import MapKit
import SwiftUI

enum MapAppearance: String, CaseIterable {
    case standard = "Standard"
    case satellite = "Satellite"
    case hybrid = "Hybrid"

    var symbol: String {
        switch self {
        case .standard: "map"
        case .satellite: "globe"
        case .hybrid: "square.2.layers.3d"
        }
    }

    var style: MapStyle {
        switch self {
        case .standard: .standard
        case .satellite: .imagery
        case .hybrid: .hybrid
        }
    }
}
