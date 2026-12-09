import ParrotCore
import MapKit
import QuartzCore
import SafariServices
import SwiftUI

enum MapAttributionLayout {
    static func cameraCoverage(_ height: CGFloat, collapsed: CGFloat, medium: CGFloat) -> CGFloat {
        let step: CGFloat = 8
        if height >= medium - step / 2 && height > collapsed { return medium }
        let steps = (max(0, height - collapsed) / step).rounded()
        return min(collapsed + steps * step, medium)
    }

    static let defaultGap: CGFloat = 3

    static let leadingInset: CGFloat = 10
    static let hostWidth: CGFloat = 220
    static let hostHeight: CGFloat = 28
    private static let labelSpacing: CGFloat = 10
    // MapKit's logo artwork ends above the bottom of its view.
    private static let logoBottomPadding: CGFloat = 13

    static func labelFrames(logo: CGSize, legal: CGSize, in bounds: CGRect) -> (logo: CGRect, legal: CGRect) {
        let logoFrame = CGRect(x: bounds.minX, y: bounds.maxY + logoBottomPadding - logo.height,
                               width: logo.width, height: logo.height)
        let legalFrame = CGRect(x: logoFrame.maxX + labelSpacing, y: bounds.maxY - legal.height,
                                width: legal.width, height: legal.height)
        return (logoFrame, legalFrame)
    }
}

/// Holds MapKit's own attribution views. SwiftUI positions the entire host at the
/// panel edge. The labels retain their native sizes and recognizers.
struct MapAttributionPlacement: UIViewRepresentable {
    #if DEBUG
    let probe: PanelAttributionProbe
    let sampleCoverage: CGFloat
    let dragging: Bool
    #endif

    func makeUIView(context: Context) -> Host {
        let host = Host()
        #if DEBUG
        PanelAttachmentLog.write("host make \(ObjectIdentifier(host))")
        #endif
        return host
    }

    func updateUIView(_ view: Host, context: Context) {
        #if DEBUG
        if probe.enabled {
            view.probe = probe
            probe.queueSample(host: view, coverage: sampleCoverage, dragging: dragging)
        }
        #endif
    }

    static func dismantleUIView(_ view: Host, coordinator: ()) {
        #if DEBUG
        PanelAttachmentLog.write("host dismantle \(ObjectIdentifier(view))")
        #endif
        view.stop()
    }

    final class Host: UIView {
        private weak var map: MKMapView?
        private var logo: HostedLabel?
        private var legal: HostedLabel?
        private var discovery: Task<Void, Never>?
        private var mapObservation: NSKeyValueObservation?
        private var labelObservations: [NSKeyValueObservation] = []
        private var discoveryQueued = false
        private var ownershipCheck: CFRunLoopObserver?
        #if DEBUG
        weak var probe: PanelAttributionProbe?
        var legalView: UIView? { legal?.view }
        var logoView: UIView? { logo?.view }
        #endif

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else {
                stop()
                return
            }
            guard discovery == nil else { return }
            // UIKit can reclaim the same views without a reliable KVO notification.
            // Repair ownership and layer state just before Core Animation commits.
            let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue,
                                                              true, 1_999_000) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.repairIfNeeded() }
            }
            ownershipCheck = observer
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)

            // Keep discovering labels when MapKit creates or replaces them.
            discovery = Task { @MainActor [weak self] in
                while !Task.isCancelled, self?.window != nil {
                    let attached = self?.discoverLabels() ?? false
                    do { try await Task.sleep(for: attached ? .seconds(1) : .milliseconds(100)) }
                    catch {
                        ParrotLog.failure(.ui, "MapAttributionPlacement.didMoveToWindow", error)
                        return
                    }
                }
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard !bounds.isEmpty, let logo, let legal else { return }
            let frames = MapAttributionLayout.labelFrames(logo: logo.size, legal: legal.size, in: bounds)
            guard logo.needsPlacement(in: self, at: frames.logo) ||
                    legal.needsPlacement(in: self, at: frames.legal) else { return }
            if logo.view.superview === self { logo.place(at: frames.logo, in: self) }
            if legal.view.superview === self { legal.place(at: frames.legal, in: self) }
            #if DEBUG
            probe?.queueSample(host: self)
            #endif
        }

        private func repairIfNeeded() {
            guard discovery != nil else { return }
            if discoveryQueued || map?.window !== window ||
                logo?.needsPlacement(in: self) != false || legal?.needsPlacement(in: self) != false {
                discoverLabels()
                #if DEBUG
                if legal != nil { probe?.queueSample(host: self) }
                #endif
            }
        }

        func stop() {
            if let ownershipCheck {
                CFRunLoopObserverInvalidate(ownershipCheck)
                self.ownershipCheck = nil
            }
            discovery?.cancel()
            discovery = nil
            stopHostingLabels()
            map = nil
        }

        private func stopHostingLabels() {
            mapObservation = nil
            logo?.restore(from: self, in: map)
            legal?.restore(from: self, in: map)
            labelObservations = []
            logo = nil
            legal = nil
        }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard isUserInteractionEnabled, !isHidden, alpha > 0.01,
                  let legal = legal?.view, legal.superview === self else { return nil }
            // MapKit's label ignores touches (its map handled the tap), so the host owns it.
            // Pad the small link to a comfortable 44-pt target.
            let target = legal.frame.insetBy(dx: -max(0, (44 - legal.frame.width) / 2),
                                             dy: -max(0, (44 - legal.frame.height) / 2))
            return target.contains(point) ? self : nil
        }

        private lazy var legalTap: UITapGestureRecognizer = {
            let tap = UITapGestureRecognizer(target: self, action: #selector(openLegalNotices))
            addGestureRecognizer(tap)
            return tap
        }()

        private var hostedLegalView: UIView? {
            guard let legal = legal?.view, legal.superview === self else { return nil }
            return legal
        }

        override var isAccessibilityElement: Bool {
            get { hostedLegalView != nil }
            set { super.isAccessibilityElement = newValue }
        }

        override var accessibilityTraits: UIAccessibilityTraits {
            get { hostedLegalView == nil ? [] : .link }
            set { super.accessibilityTraits = newValue }
        }

        override var accessibilityFrame: CGRect {
            get {
                guard let legal = hostedLegalView else { return super.accessibilityFrame }
                return UIAccessibility.convertToScreenCoordinates(legal.frame, in: self)
            }
            set { super.accessibilityFrame = newValue }
        }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            hitTest(point, with: event) != nil
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            _ = legalTap
            accessibilityLabel = "Legal"
        }

        override func accessibilityActivate() -> Bool {
            guard hostedLegalView != nil else { return false }
            openLegalNotices()
            return true
        }

        @objc private func openLegalNotices() {
            guard let url = URL(string: "https://gspe21-ssl.ls.apple.com/html/attribution.html"),
                  var presenter = window?.rootViewController else { return }
            while let next = presenter.presentedViewController { presenter = next }
            presenter.present(SFSafariViewController(url: url), animated: true)
        }

        private func queueDiscovery() {
            guard !discoveryQueued else { return }
            discoveryQueued = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.discoveryQueued = false
                guard self.discovery != nil else { return }
                self.discoverLabels()
            }
        }

        @discardableResult
        private func discoverLabels() -> Bool {
            guard let window else { return false }
            if map?.window !== window {
                stopHostingLabels()
                map = nil
                var ancestor = superview
                while let container = ancestor, container !== window {
                    if let found = Self.find(in: container, matching: { $0 is MKMapView }) as? MKMapView {
                        map = found
                        // MapKit normally installs its attribution directly on the map.
                        mapObservation = found.layer.observe(\.sublayers) { [weak self] _, _ in
                            Task { @MainActor [weak self] in self?.queueDiscovery() }
                        }
                        break
                    }
                    ancestor = container.superview
                }
            }
            guard let map, map.window === window else { return false }
            let style = map.traitCollection.userInterfaceStyle
            if overrideUserInterfaceStyle != style { overrideUserInterfaceStyle = style }
            let contrast = map.traitCollection.accessibilityContrast
            if traitCollection.accessibilityContrast != contrast {
                traitOverrides.accessibilityContrast = contrast
            }
            if tintColor != map.tintColor { tintColor = map.tintColor }
            let replacements = (
                Self.find(in: map) { String(describing: type(of: $0)) == "MKAppleLogoLabel" },
                Self.find(in: map) { String(describing: type(of: $0)) == "MKAttributionLabel" }
            )
            let newLogo = replacements.0.flatMap { $0 === logo?.view ? logo : HostedLabel($0, in: map) } ?? logo
            let newLegal = replacements.1.flatMap { $0 === legal?.view ? legal : HostedLabel($0, in: map) } ?? legal
            guard let newLogo, let newLegal else { return false }
            guard newLogo !== logo || newLegal !== legal ||
                    newLogo.needsPlacement(in: self) || newLegal.needsPlacement(in: self) else { return true }

            let replacedLabels = newLogo !== logo || newLegal !== legal
            UIView.performWithoutAnimation {
                if let old = logo, old !== newLogo { old.remove(from: self) }
                if let old = legal, old !== newLegal { old.remove(from: self) }
                if replacedLabels {
                    labelObservations = [newLogo, newLegal].map { label in
                        label.view.observe(\.superview, options: [.initial, .new]) { [weak self, weak label] _, _ in
                            MainActor.assumeIsolated {
                                #if DEBUG
                                label?.logParent()
                                #endif
                                self?.queueDiscovery()
                            }
                        }
                    }
                }
                logo = newLogo
                legal = newLegal
                let frames = MapAttributionLayout.labelFrames(logo: newLogo.size, legal: newLegal.size, in: bounds)
                newLogo.place(at: frames.logo, in: self)
                newLegal.place(at: frames.legal, in: self)
            }
            #if DEBUG
            probe?.queueSample(host: self)
            #endif
            return true
        }

        private static func find(in view: UIView, matching predicate: (UIView) -> Bool) -> UIView? {
            if predicate(view) { return view }
            for child in view.subviews {
                if let result = find(in: child, matching: predicate) { return result }
            }
            return nil
        }
    }

    @MainActor
    private final class HostedLabel {
        let view: UIView
        let size: CGSize
        private weak var parent: UIView?
        private let hidden: Bool
        private let alpha: CGFloat
        private let opacity: Float
        private let layerHidden: Bool
        private let compositingFilter: Any?
        private let tintColor: UIColor?
        private let style: UIUserInterfaceStyle
        private let textAppearances: [TextAppearance]
        private var usesLegalColorFallback = false
        // A zero captured during discovery is a hidden state. Keep it for teardown.
        private var hostedAlpha: CGFloat { usesLegalColorFallback ? 0.66 : (alpha > 0 ? alpha : 1) }
        private var hostedOpacity: Float { usesLegalColorFallback ? 0.66 : (opacity > 0 ? opacity : 1) }

        @MainActor
        private struct TextAppearance {
            weak var label: UILabel?
            let textColor: UIColor?
            let attributedText: NSAttributedString?

            init(_ label: UILabel) {
                self.label = label
                textColor = label.textColor
                attributedText = label.attributedText.map { NSAttributedString(attributedString: $0) }
            }

            static func capture(in view: UIView) -> [Self] {
                var appearances = view.subviews.flatMap { capture(in: $0) }
                if let label = view as? UILabel {
                    appearances.append(Self(label))
                }
                // UIButton renders its title through a UILabel.
                if let titleLabel = (view as? UIButton)?.titleLabel,
                   !appearances.contains(where: { $0.label === titleLabel }) {
                    appearances.append(Self(titleLabel))
                }
                return appearances
            }

            func apply() {
                guard let label else { return }
                if label.textColor != textColor { label.textColor = textColor }
                if let attributedText, label.attributedText != attributedText {
                    label.attributedText = attributedText
                }
            }

            var foregroundColors: [UIColor] {
                guard let attributedText, attributedText.length > 0 else {
                    return [textColor].compactMap { $0 }
                }
                var colors: [UIColor] = []
                attributedText.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: attributedText.length)) { value, _, _ in
                    if let color = (value as? UIColor) ?? textColor { colors.append(color) }
                }
                return colors
            }
        }
        private let originalTransform: CGAffineTransform
        private let originalCenter: CGPoint
        private let originalBounds: CGRect
        private let autoresizing: UIView.AutoresizingMask
        private let translatesAutoresizing: Bool
        private let constraints: [NSLayoutConstraint]

        init?(_ view: UIView, in map: MKMapView) {
            guard let parent = view.superview, !view.bounds.isEmpty else { return nil }
            self.view = view
            self.parent = parent
            size = view.bounds.size
            hidden = view.isHidden
            alpha = view.alpha
            opacity = view.layer.opacity
            layerHidden = view.layer.isHidden
            compositingFilter = view.layer.compositingFilter
            tintColor = view.tintColor
            style = view.overrideUserInterfaceStyle
            textAppearances = TextAppearance.capture(in: view)
            originalTransform = view.transform
            originalCenter = view.center
            originalBounds = view.bounds
            autoresizing = view.autoresizingMask
            translatesAutoresizing = view.translatesAutoresizingMaskIntoConstraints
            var constraints: [NSLayoutConstraint] = []
            var ancestor: UIView? = parent
            while let container = ancestor {
                constraints += container.constraints.filter {
                    $0.isActive && ($0.firstItem === view || $0.secondItem === view)
                }
                if container === map { break }
                ancestor = container.superview
            }
            self.constraints = constraints
        }

        private var hostedFrame: CGRect?
        private var isPlacing = false
        // Tokens also invalidate when the hosted label is deallocated.
        private var stateObservations: [NSKeyValueObservation] = []

        private static let placementTolerance: CGFloat = 0.01

        private static func matches(_ point: CGPoint, _ expected: CGPoint) -> Bool {
            abs(point.x - expected.x) <= placementTolerance &&
                abs(point.y - expected.y) <= placementTolerance
        }

        private static func matches(_ rect: CGRect, _ expected: CGRect) -> Bool {
            matches(rect.origin, expected.origin) &&
                abs(rect.width - expected.width) <= placementTolerance &&
                abs(rect.height - expected.height) <= placementTolerance
        }

        func needsPlacement(in host: UIView, at frame: CGRect? = nil) -> Bool {
            view.superview !== host || view.isHidden || view.layer.isHidden ||
                view.alpha == 0 || view.layer.opacity == 0 || view.transform != .identity ||
                !Self.matches(view.bounds.origin, originalBounds.origin) ||
                ((frame ?? hostedFrame).map { !Self.matches(view.frame, $0) } ?? false) ||
                Self.hasAnimations(in: view.layer)
        }

        private func applyAppearance() {
            if view.overrideUserInterfaceStyle != style { view.overrideUserInterfaceStyle = style }
            if view.tintColor != tintColor { view.tintColor = tintColor }
            view.layer.compositingFilter = compositingFilter
            textAppearances.forEach { $0.apply() }
        }

        private func needsLegalColorFallback() -> Bool {
            guard String(describing: type(of: view)) == "MKAttributionLabel",
                  hostedAlpha == 1, hostedOpacity == 1, view.layer.compositingFilter == nil else {
                return false
            }
            return textAppearances.allSatisfy { appearance in
                guard let label = appearance.label else { return true }
                // An already dimmed foreground needs no additional opacity reduction.
                return appearance.foregroundColors.allSatisfy { color in
                    var red: CGFloat = 0
                    var green: CGFloat = 0
                    var blue: CGFloat = 0
                    var alpha: CGFloat = 0
                    let resolved = color.resolvedColor(with: label.traitCollection)
                    return resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
                        && alpha == 1 && red > 174.0 / 255 && green > 182.0 / 255 && blue > 193.0 / 255
                }
            }
        }

        private static func hasAnimations(in layer: CALayer) -> Bool {
            layer.animationKeys()?.isEmpty == false ||
                layer.sublayers?.contains(where: { hasAnimations(in: $0) }) == true
        }

        private static func removeAnimations(from layer: CALayer) {
            layer.removeAllAnimations()
            for sublayer in layer.sublayers ?? [] {
                removeAnimations(from: sublayer)
            }
        }

        private func observeState(in host: UIView) {
            guard stateObservations.isEmpty else { return }
            let repair: @Sendable () -> Void = { [weak self, weak host] in
                MainActor.assumeIsolated {
                    guard let self, let host, !self.isPlacing, self.view.superview === host,
                          let frame = self.hostedFrame, self.needsPlacement(in: host) else { return }
                    self.place(at: frame, in: host)
                }
            }
            func observe<Value>(_ keyPath: KeyPath<UIView, Value>) -> NSKeyValueObservation {
                view.observe(keyPath) { _, _ in repair() }
            }
            stateObservations = [
                observe(\.alpha), observe(\.isHidden), observe(\.frame),
                observe(\.center), observe(\.bounds),
                view.layer.observe(\.opacity) { _, _ in repair() }
            ]
        }

        private func stopObservingState() {
            stateObservations.forEach { $0.invalidate() }
            stateObservations.removeAll()
        }

        #if DEBUG
        private var lastParent: ObjectIdentifier?
        private var loggedParent = false

        func logParent() {
            let parent = view.superview
            let identity = parent.map(ObjectIdentifier.init)
            guard !loggedParent || identity != lastParent else { return }
            loggedParent = true
            lastParent = identity
            let description = parent.map { "\(type(of: $0)) \(ObjectIdentifier($0))" } ?? "nil"
            PanelAttachmentLog.write("\(type(of: view)) \(ObjectIdentifier(view)) superview \(description)")
        }

        private func logAppearance() {
            let path = usesLegalColorFallback ? "measured Legal opacity" : "captured appearance"
            let colors = textAppearances.map { appearance in
                let foreground = appearance.foregroundColors.map { String(describing: $0) }
                return "textColor=\(String(describing: appearance.textColor)) foregroundColors=\(foreground)"
            }
            PanelAttachmentLog.write(
                "\(type(of: view)) \(ObjectIdentifier(view)) appearance path=\(path) " +
                "captured alpha=\(alpha) opacity=\(opacity) compositingFilter=\(String(describing: compositingFilter)) " +
                "tintColor=\(String(describing: tintColor)) style=\(style.rawValue) text=\(colors) " +
                "hosted alpha=\(hostedAlpha) opacity=\(hostedOpacity)"
            )
        }

        private func logReverts(at frame: CGRect) {
            let label = "\(type(of: view)) \(ObjectIdentifier(view))"
            if view.alpha == 0 {
                PanelAttachmentLog.revert(label, property: "alpha", value: "\(view.alpha) expected=\(hostedAlpha)")
            }
            if view.layer.opacity == 0 {
                PanelAttachmentLog.revert(label, property: "opacity", value: "\(view.layer.opacity) expected=\(hostedOpacity)")
            }
            if view.isHidden || view.layer.isHidden {
                PanelAttachmentLog.revert(label, property: "hidden",
                                          value: "view=\(view.isHidden) layer=\(view.layer.isHidden)")
            }
            if view.frame != frame || view.bounds.origin != originalBounds.origin {
                PanelAttachmentLog.revert(label, property: "frame",
                                          value: "\(view.frame) expected=\(frame) bounds=\(view.bounds)")
            }
            if view.transform != .identity {
                PanelAttachmentLog.revert(label, property: "transform", value: "\(view.transform)")
            }
            let keys = Self.animationKeys(in: view.layer)
            if !keys.isEmpty {
                PanelAttachmentLog.revert(label, property: "animationKeys", value: keys.joined(separator: ","))
            }
        }

        private static func animationKeys(in layer: CALayer) -> [String] {
            (layer.animationKeys() ?? []) + (layer.sublayers ?? []).flatMap { animationKeys(in: $0) }
        }
        #endif

        func remove(from host: UIView) {
            stopObservingState()
            if view.superview === host { view.removeFromSuperview() }
            #if DEBUG
            logParent()
            #endif
        }

        func place(at frame: CGRect, in host: UIView) {
            guard !isPlacing else { return }
            isPlacing = true
            defer { isPlacing = false }
            #if DEBUG
            logParent()
            if let hostedFrame { logReverts(at: hostedFrame) }
            #endif
            hostedFrame = frame
            UIView.performWithoutAnimation {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                defer { CATransaction.commit() }
                let isAttaching = view.superview !== host
                if isAttaching {
                    NSLayoutConstraint.deactivate(constraints)
                    host.addSubview(view)
                    view.translatesAutoresizingMaskIntoConstraints = true
                    view.autoresizingMask = []
                }
                view.transform = .identity
                let wasHidden = view.isHidden || view.layer.isHidden
                view.isHidden = false
                if isAttaching {
                    applyAppearance()
                    usesLegalColorFallback = false
                    usesLegalColorFallback = needsLegalColorFallback()
                    #if DEBUG
                    logAppearance()
                    #endif
                }
                if isAttaching || wasHidden || view.alpha == 0 || view.layer.opacity == 0 {
                    view.alpha = hostedAlpha
                    view.layer.opacity = hostedOpacity
                }
                if view.layer.isHidden { view.layer.isHidden = false }
                view.frame = frame
                if view.bounds.origin != originalBounds.origin {
                    view.bounds.origin = originalBounds.origin
                }
                Self.removeAnimations(from: view.layer)
            }
            observeState(in: host)
            #if DEBUG
            logParent()
            #endif
        }

        func restore(from host: UIView, in map: MKMapView?) {
            stopObservingState()
            guard view.superview === host else { return }
            guard let map, let parent, parent === map || parent.isDescendant(of: map) else {
                remove(from: host)
                return
            }
            parent.addSubview(view)
            view.autoresizingMask = autoresizing
            view.translatesAutoresizingMaskIntoConstraints = translatesAutoresizing
            view.isHidden = hidden
            view.alpha = alpha
            view.layer.opacity = opacity
            view.layer.isHidden = layerHidden
            applyAppearance()
            view.bounds = originalBounds
            view.center = originalCenter
            view.transform = originalTransform
            NSLayoutConstraint.activate(constraints)
            #if DEBUG
            logParent()
            #endif
        }
    }
}

#if DEBUG
@MainActor
private enum PanelAttachmentLog {
    private static let file: FileHandle? = {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        let url = documents.appendingPathComponent("parrot-attach.log")
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let file = ParrotLog.optional(.ui, "MapAttributionPlacement", operation: { try FileHandle(forWritingTo: url) })
        _ = ParrotLog.optional(.ui, "MapAttributionPlacement", operation: { try file?.seekToEnd() })
        return file
    }()

    private static var lastRevert: [String: TimeInterval] = [:]

    static func revert(_ label: String, property: String, value: String) {
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastRevert[property], now - last < 0.1 { return }
        lastRevert[property] = now
        write("\(label) revert \(property) \(value)")
    }

    static func write(_ event: String) {
        ParrotLog.optional(.ui, "MapAttributionPlacement.write", operation: { try file?.write(contentsOf: Data("\(Date().timeIntervalSince1970) \(event)\n".utf8)) })
    }
}

/// Test-only sampling after SwiftUI lays out each interpolated panel size.
@MainActor
final class PanelAttributionProbe {
    let enabled = ProcessInfo.processInfo.environment["PARROT_TEST_ATTRIBUTION"] == "1"
    weak var edge: UIView?
    private var queued = false
    private var requestedCoverage: CGFloat?
    private var dragging = false
    private var wasDragging = false
    private var lastTop: CGFloat?
    private var releaseTop: CGFloat?
    private var dragNumber = 0
    private var dragSamples = 0
    private var snapSamples = 0
    private var worstDragGap: CGFloat = 0
    private var worstSnapGap: CGFloat = 0
    private var settle: Task<Void, Never>?
    private var latestValue = ""

    func queueSample(host: MapAttributionPlacement.Host, coverage: CGFloat? = nil, dragging: Bool? = nil) {
        if let coverage, let dragging {
            guard requestedCoverage != coverage || self.dragging != dragging else { return }
            requestedCoverage = coverage
            self.dragging = dragging
        }
        guard !queued else { return }
        queued = true
        DispatchQueue.main.async { [weak self, weak host] in
            guard let self else { return }
            self.queued = false
            if let host { self.sample(host: host) }
        }
    }

    private func sample(host: MapAttributionPlacement.Host) {
        guard let edge, let window = host.window, edge.window === window else { return }
        let legal = hostedLabel(host.legalView, in: host)
        let logo = hostedLabel(host.logoView, in: host)
        guard lastTop != nil || (legal != nil && logo != nil) else { return }
        let top: CGFloat
        let legalFrame: CGRect
        let logoFrame: CGRect
        if let windowLayer = window.layer.presentation(), let edgeLayer = edge.layer.presentation(),
           let legalLayer = legal?.layer.presentation(), let logoLayer = logo?.layer.presentation() {
            top = edgeLayer.convert(edgeLayer.bounds, to: windowLayer).minY
            legalFrame = legalLayer.convert(legalLayer.bounds, to: windowLayer)
            logoFrame = logoLayer.convert(logoLayer.bounds, to: windowLayer)
        } else {
            top = edge.convert(edge.bounds, to: window).minY
            legalFrame = legal.map { $0.convert($0.bounds, to: window) } ?? .zero
            logoFrame = logo.map { $0.convert($0.bounds, to: window) } ?? .zero
        }
        let bottom = legalFrame.maxY
        let visible = !legalFrame.isEmpty && !logoFrame.isEmpty &&
            window.bounds.contains(legalFrame) && window.bounds.contains(logoFrame)
        let error = visible ? abs(top - bottom - MapAttributionLayout.defaultGap) : 10_000
        let moved = lastTop.map { abs($0 - top) > 0.05 } ?? false
        if dragging && !wasDragging {
            dragNumber += 1
            dragSamples = 0
            snapSamples = 0
            worstDragGap = 0
            worstSnapGap = 0
            releaseTop = nil
        }
        if dragging {
            if moved { dragSamples += 1 }
            worstDragGap = max(worstDragGap, error)
        }
        if !dragging && wasDragging { releaseTop = lastTop ?? top }
        if !dragging && releaseTop != nil {
            if moved { snapSamples += 1 }
            worstSnapGap = max(worstSnapGap, error)
        }
        let transitioned = dragging != wasDragging
        wasDragging = dragging
        lastTop = top
        let frame = visible ? legalFrame : .zero
        let value = "\(top),\(frame.minX),\(frame.minY),\(frame.width),\(frame.height),\(dragNumber),\(dragSamples),\(worstDragGap),\(worstSnapGap),\(snapSamples),\(top - (releaseTop ?? top))"
        latestValue = value
        if dragging || moved || transitioned {
            settle?.cancel()
            edge.accessibilityValue = value + (dragging ? ",drag" : ",snap")
            settle = nil
            if !dragging {
                settle = Task { @MainActor [weak self, weak edge] in
                    do { try await Task.sleep(for: .milliseconds(250)) }
                    catch {
                        ParrotLog.failure(.ui, "MapAttributionPlacement.sample", error)
                        return
                    }
                    guard let self else { return }
                    self.settle = nil
                    edge?.accessibilityValue = self.latestValue + ",idle"
                }
            }
        } else if settle == nil {
            edge.accessibilityValue = value + ",idle"
        }
    }

    private func hostedLabel(_ label: UIView?, in host: UIView) -> UIView? {
        guard let label, label.superview === host, !label.isHidden, label.alpha > 0.01 else { return nil }
        return label
    }

    struct Marker: UIViewRepresentable {
        let probe: PanelAttributionProbe

        func makeUIView(context: Context) -> UIView {
            let view = UIView()
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = true
            view.accessibilityIdentifier = "attribution-panel-geometry"
            view.accessibilityLabel = "Attribution panel geometry"
            probe.edge = view
            return view
        }

        func updateUIView(_ view: UIView, context: Context) { probe.edge = view }
    }
}
#endif
