import MapKit
import SwiftUI

/// How a node is drawn in the observatory.
enum ObservatoryNodeMark: Int, CaseIterable, Sendable {
    case own, radio, mqtt, notHeard, critical, openCritical, loadBearing
    case failed, cutOff, outOfReach

    static let topology: [Self] = [.own, .radio, .mqtt, .notHeard, .critical, .openCritical, .loadBearing]
    static let failure: [Self] = [.failed, .cutOff, .outOfReach]

    var color: NSColor {
        switch self {
        case .own: return .systemBlue
        case .radio: return .systemGreen
        case .mqtt: return .systemPurple
        case .notHeard: return .systemGray
        case .critical, .cutOff: return .systemRed
        case .openCritical: return .systemOrange
        case .loadBearing: return .systemTeal
        case .failed: return .black
        case .outOfReach: return .systemYellow
        }
    }

    var title: String {
        switch self {
        case .own: return String(localized: "Your node")
        case .radio: return String(localized: "Heard over the radio")
        case .mqtt: return String(localized: "Only MQTT")
        case .notHeard: return String(localized: "Not heard")
        case .critical: return String(localized: "Critical, confirmed")
        case .openCritical: return String(localized: "Critical, open")
        case .loadBearing: return String(localized: "Load-bearing")
        case .failed: return String(localized: "Failed")
        case .cutOff: return String(localized: "Cut off")
        case .outOfReach: return String(localized: "Beyond the hop limit")
        }
    }

    /// Nodes that matter are drawn larger and above the others.
    var diameter: CGFloat {
        switch self {
        case .radio, .mqtt, .notHeard, .outOfReach: return 11
        case .own, .critical, .openCritical, .loadBearing, .failed, .cutOff: return 15
        }
    }
}

struct ObservatoryMapNode: Equatable, Identifiable {
    let id: UInt32
    let name: String
    let latitude: Double
    let longitude: Double
    let mark: ObservatoryNodeMark
    let isSelected: Bool
}

/// Lines of one look are drawn together, so a large mesh stays a handful of overlays.
struct ObservatoryLineStyle: Hashable {
    /// Reserve above the decoding limit; `noData` for a link without an SNR.
    let reserve: TelemetryHealthState
    let isDimmed: Bool

    var color: NSColor {
        switch reserve {
        case .good: return .systemGreen
        case .warning: return .systemYellow
        case .alert: return .systemRed
        case .noData: return .systemGray
        }
    }
}

struct ObservatoryMapLine: Equatable {
    let fromLatitude: Double
    let fromLongitude: Double
    let toLatitude: Double
    let toLongitude: Double
    let style: ObservatoryLineStyle
}

/// Map of the observed mesh on the raster tiles chosen for the main map.
struct ObservatoryMapView: NSViewRepresentable {
    let nodes: [ObservatoryMapNode]
    let lines: [ObservatoryMapLine]
    let configuration: MapRuntimeConfiguration
    let packageDirectories: [URL]
    let liveCacheDirectory: URL?
    /// A new value brings all nodes into view.
    let fitRequest: Int
    /// The clicked node, and whether it extends the selection (⌘-click).
    let onSelect: (UInt32, Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsCompass = true
        map.showsScale = true
        return map
    }

    func updateNSView(_ map: MKMapView, context: Context) {
        let previous = context.coordinator.parent
        context.coordinator.parent = self
        context.coordinator.update(map, previous: previous)
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: ObservatoryMapView
        private var tiles: CachingTileOverlay?
        private var isDrawn = false
        private var handledFit: Int?

        init(_ parent: ObservatoryMapView) { self.parent = parent }

        func update(_ map: MKMapView, previous: ObservatoryMapView) {
            if tiles == nil || previous.configuration != parent.configuration
                || previous.packageDirectories != parent.packageDirectories
                || previous.liveCacheDirectory != parent.liveCacheDirectory {
                applyTiles(to: map)
            }
            if !isDrawn || previous.lines != parent.lines {
                map.removeOverlays(map.overlays.filter { $0 is ObservatoryLines })
                addLines(to: map)
            }
            if !isDrawn || previous.nodes != parent.nodes {
                map.removeAnnotations(map.annotations.filter { $0 is ObservatoryAnnotation })
                map.addAnnotations(parent.nodes.map(ObservatoryAnnotation.init))
            }
            isDrawn = true
            // The first nodes come after the window opened; until then there is nothing to fit.
            if handledFit != parent.fitRequest, !parent.nodes.isEmpty {
                handledFit = parent.fitRequest
                fit(map)
            }
        }

        private func applyTiles(to map: MKMapView) {
            if let tiles { map.removeOverlay(tiles) }
            map.preferredConfiguration = parent.configuration.preferredConfiguration
            let overlay = CachingTileOverlay(configuration: .init(
                descriptor: parent.configuration.descriptor,
                liveCacheDirectory: parent.liveCacheDirectory ?? FileManager.default.temporaryDirectory
                    .appendingPathComponent("MeshHessen-TileCache", isDirectory: true),
                offlinePackageDirectories: parent.packageDirectories,
                offlineOnly: parent.configuration.offlineOnly
            ))
            overlay.canReplaceMapContent = true
            tiles = overlay
            map.insertOverlay(overlay, at: 0, level: .aboveLabels)
        }

        private func addLines(to map: MKMapView) {
            let groups = Dictionary(grouping: parent.lines, by: \.style)
            // Dimmed lines first, so that the links of the selection lie on top.
            for (style, lines) in groups.sorted(by: { $0.key.isDimmed && !$1.key.isDimmed }) {
                let polylines = lines.map { line in
                    let points = [
                        CLLocationCoordinate2D(latitude: line.fromLatitude, longitude: line.fromLongitude),
                        CLLocationCoordinate2D(latitude: line.toLatitude, longitude: line.toLongitude),
                    ]
                    return MKPolyline(coordinates: points, count: points.count)
                }
                let overlay = ObservatoryLines(polylines)
                overlay.style = style
                map.addOverlay(overlay, level: .aboveLabels)
            }
        }

        private func fit(_ map: MKMapView) {
            let rect = parent.nodes.reduce(MKMapRect.null) { rect, node in
                let point = MKMapPoint(.init(latitude: node.latitude, longitude: node.longitude))
                // A little extent, so that a single node does not become an empty rectangle.
                return rect.union(MKMapRect(x: point.x - 5_000, y: point.y - 5_000, width: 10_000, height: 10_000))
            }
            Task { @MainActor in
                map.setVisibleMapRect(
                    rect, edgePadding: NSEdgeInsets(top: 40, left: 40, bottom: 40, right: 40), animated: false
                )
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let tiles = overlay as? MKTileOverlay { return MKTileOverlayRenderer(tileOverlay: tiles) }
            if let lines = overlay as? ObservatoryLines, let style = lines.style {
                let renderer = MKMultiPolylineRenderer(multiPolyline: lines)
                renderer.strokeColor = style.color
                renderer.lineWidth = style.isDimmed ? 1.5 : 2.5
                renderer.alpha = style.isDimmed ? 0.25 : 0.85
                return renderer
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let annotation = annotation as? ObservatoryAnnotation else { return nil }
            let identifier = "ObservatoryNode"
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: identifier)
                ?? MKAnnotationView(annotation: annotation, reuseIdentifier: identifier)
            view.annotation = annotation
            view.canShowCallout = false
            view.image = Self.image(for: annotation.node)
            view.toolTip = annotation.node.name
            view.displayPriority = .required
            view.zPriority = annotation.node.isSelected || annotation.node.mark.diameter > 11 ? .max : .defaultUnselected
            view.setAccessibilityLabel(annotation.node.name)
            return view
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            guard let annotation = view.annotation as? ObservatoryAnnotation else { return }
            // The selection is kept in the window; without this a second click would go unnoticed.
            mapView.deselectAnnotation(annotation, animated: false)
            parent.onSelect(annotation.node.id, NSEvent.modifierFlags.contains(.command))
        }

        private static func image(for node: ObservatoryMapNode) -> NSImage {
            let diameter = node.mark.diameter
            let ring: CGFloat = node.isSelected ? 4 : 1.5
            let side = diameter + 2 * ring
            return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
                (node.isSelected ? NSColor.controlAccentColor : .white).setFill()
                NSBezierPath(ovalIn: rect).fill()
                node.mark.color.setFill()
                NSBezierPath(ovalIn: rect.insetBy(dx: ring, dy: ring)).fill()
                return true
            }
        }
    }
}

private final class ObservatoryLines: MKMultiPolyline {
    var style: ObservatoryLineStyle?
}

private final class ObservatoryAnnotation: NSObject, MKAnnotation {
    let node: ObservatoryMapNode
    let coordinate: CLLocationCoordinate2D
    var title: String? { node.name }

    init(_ node: ObservatoryMapNode) {
        self.node = node
        coordinate = CLLocationCoordinate2D(latitude: node.latitude, longitude: node.longitude)
    }
}
