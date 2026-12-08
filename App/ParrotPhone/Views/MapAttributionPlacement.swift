import MapKit
import SwiftUI

enum MapAttributionLayout {
    static func cameraCoverage(_ height: CGFloat, collapsed: CGFloat, medium: CGFloat) -> CGFloat {
        // Keep the original camera padding steps and the medium cap.
        let step: CGFloat = 8
        if height >= medium - step / 2 && height > collapsed { return medium }
        let steps = (max(0, height - collapsed) / step).rounded()
        return min(collapsed + steps * step, medium)
    }

    static func translation(mapBottom: CGFloat, sheetCoverage: CGFloat, attributionBottom: CGFloat) -> CGFloat {
        mapBottom - sheetCoverage - 8 - attributionBottom
    }
}

/// SwiftUI MapKit has no attribution placement control. Move the existing UIKit
/// views together so the legal link keeps its original content and interaction.
/// If MapKit changes its hierarchy, use the map's native safe-area placement.
struct MapAttributionPlacement: UIViewRepresentable {
    let coverage: CGFloat?
    @Binding var isAvailable: Bool

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ view: Probe, context: Context) {
        view.coverage = coverage
        view.reportAvailability = { available in
            if isAvailable != available { isAvailable = available }
        }
        view.schedulePlacement()
    }

    final class Probe: UIView {
        var coverage: CGFloat?
        var reportAvailability: ((Bool) -> Void)?
        private weak var map: MKMapView?
        private weak var logo: UIView?
        private weak var legal: UIView?
        private var placementScheduled = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                logo?.transform = .identity
                legal?.transform = .identity
                map = nil
                logo = nil
                legal = nil
            } else {
                schedulePlacement()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            schedulePlacement()
        }

        func schedulePlacement() {
            guard window != nil, !placementScheduled else { return }
            placementScheduled = true
            // Run after MapKit has laid out its native attribution views.
            Task { @MainActor [weak self] in
                guard let self else { return }
                placementScheduled = false
                placeAttribution()
            }
        }

        private func placeAttribution() {
            guard let window else { return }
            if map?.window !== window {
                // Find the neighboring map without walking into another presentation.
                var ancestor = superview
                while let container = ancestor, container !== window {
                    if let match = Self.find(in: container, matching: { $0 is MKMapView }) as? MKMapView {
                        map = match
                        break
                    }
                    ancestor = container.superview
                }
            }

            if let map, logo?.isDescendant(of: map) != true || legal?.isDescendant(of: map) != true {
                logo = Self.find(in: map) {
                    let name = String(describing: type(of: $0))
                    return name == "MKAppleLogo" || name == "MKAppleLogoImageView"
                }
                legal = Self.find(in: map) { String(describing: type(of: $0)) == "MKAttributionLabel" }
            }

            let available = map != nil && logo != nil && legal != nil
            reportAvailability?(available)
            guard available, let map, let logo, let legal, let coverage else {
                logo?.transform = .identity
                legal?.transform = .identity
                return
            }
            let attributionBottom = max(untranslatedBottom(of: logo, in: map), untranslatedBottom(of: legal, in: map))
            let offset = MapAttributionLayout.translation(
                mapBottom: map.bounds.maxY, sheetCoverage: coverage, attributionBottom: attributionBottom
            )
            let transform = CGAffineTransform(translationX: 0, y: offset)
            UIView.performWithoutAnimation {
                if logo.transform != transform { logo.transform = transform }
                if legal.transform != transform { legal.transform = transform }
            }
        }

        private func untranslatedBottom(of view: UIView, in map: MKMapView) -> CGFloat {
            view.convert(view.bounds, to: map).maxY - view.transform.ty
        }

        private static func find(in view: UIView, matching predicate: (UIView) -> Bool) -> UIView? {
            if predicate(view) { return view }
            for child in view.subviews {
                if let result = find(in: child, matching: predicate) { return result }
            }
            return nil
        }
    }
}
