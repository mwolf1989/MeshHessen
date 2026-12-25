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
        isProminent ? 15 : 11
    }

    var isProminent: Bool { weight > 0 }

    /// Which node of one spot matters most; 0 for the ordinary ones.
    var weight: Int {
        switch self {
        case .radio, .mqtt, .notHeard, .outOfReach: return 0
        case .own: return 1
        case .loadBearing: return 2
        case .openCritical: return 3
        case .critical, .cutOff: return 4
        case .failed: return 5
        }
    }
}

struct ObservatoryMapNode: Equatable, Identifiable {
    let id: UInt32
    let name: String
    let latitude: Double
    let longitude: Double
    let mark: ObservatoryNodeMark
    let linkCount: Int
    let isSelected: Bool

    /// Several nodes at one spot: the selected one lies on top, otherwise one that matters, then the
    /// one with the most links.
    func isAbove(_ other: Self) -> Bool {
        if isSelected != other.isSelected { return isSelected }
        if mark.weight != other.mark.weight { return mark.weight > other.mark.weight }
        return (other.linkCount, id) < (linkCount, other.id)
    }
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
                let stacks = NodeStacks.group(parent.nodes) {
                    NodeStacks.Place(latitude: $0.latitude, longitude: $0.longitude)
                }
                map.addAnnotations(stacks.compactMap { ObservatoryAnnotation($0.items) })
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
            view.image = Self.image(for: annotation.node, count: annotation.nodes.count)
            view.toolTip = annotation.title
            view.displayPriority = .required
            view.zPriority = annotation.node.isSelected || annotation.node.mark.isProminent ? .max : .defaultUnselected
            view.setAccessibilityLabel(annotation.title)
            return view
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            guard let annotation = view.annotation as? ObservatoryAnnotation else { return }
            // The selection is kept in the window; without this a second click would go unnoticed.
            mapView.deselectAnnotation(annotation, animated: false)
            let extending = NSEvent.modifierFlags.contains(.command)
            guard annotation.nodes.count > 1 else {
                parent.onSelect(annotation.node.id, extending)
                return
            }
            // Several nodes at this spot: ask which one is meant, once the map has handled the click.
            let point = mapView.convert(annotation.coordinate, toPointTo: mapView)
            Task { @MainActor in
                let menu = nodeStackMenu(annotation.nodes.map { node in
                    let item = NSMenuItem(title: node.name, action: #selector(self.chooseNode(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = StackChoice(id: node.id, extending: extending)
                    item.image = Self.image(for: node, count: 1)
                    item.state = node.isSelected ? .on : .off
                    return item
                })
                menu.popUp(positioning: nil, at: point, in: mapView)
            }
        }

        private struct StackChoice {
            let id: UInt32
            let extending: Bool
        }

        @objc private func chooseNode(_ sender: NSMenuItem) {
            guard let choice = sender.representedObject as? StackChoice else { return }
            parent.onSelect(choice.id, choice.extending)
        }

        /// The dot of a spot with several nodes is larger and says how many there are.
        private static func image(for node: ObservatoryMapNode, count: Int) -> NSImage {
            let text = count > 1 ? NSAttributedString(string: String(count), attributes: [
                .font: NSFont.boldSystemFont(ofSize: 10),
                .foregroundColor: node.mark == .outOfReach ? NSColor.black : .white,
            ]) : nil
            let diameter = max(node.mark.diameter, text.map { max(17, $0.size().width.rounded(.up) + 6) } ?? 0)
            let ring: CGFloat = node.isSelected ? 4 : 1.5
            let side = diameter + 2 * ring
            return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
                (node.isSelected ? NSColor.controlAccentColor : .white).setFill()
                NSBezierPath(ovalIn: rect).fill()
                node.mark.color.setFill()
                NSBezierPath(ovalIn: rect.insetBy(dx: ring, dy: ring)).fill()
                if let text {
                    let size = text.size()
                    text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
                }
                return true
            }
        }
    }
}

private final class ObservatoryLines: MKMultiPolyline {
    var style: ObservatoryLineStyle?
}

private final class ObservatoryAnnotation: NSObject, MKAnnotation {
    /// The nodes at this spot, the one on top first.
    let nodes: [ObservatoryMapNode]
    let node: ObservatoryMapNode
    let coordinate: CLLocationCoordinate2D
    var title: String? { NodeStacks.label(node.name, count: nodes.count) }

    init?(_ nodes: [ObservatoryMapNode]) {
        self.nodes = nodes.sorted { $0.isAbove($1) }
        guard let node = self.nodes.first else { return nil }
        self.node = node
        coordinate = CLLocationCoordinate2D(latitude: node.latitude, longitude: node.longitude)
    }
}
