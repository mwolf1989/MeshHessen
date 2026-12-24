import Foundation

/// Several nodes on exactly the same spot of the map. That is common: a node publishes its position
/// with reduced precision, and the firmware puts it into the middle of the grid cell, so all nodes
/// of a cell report the same coordinates. The maps draw one pin for the spot with the number of the
/// others in its label, and a click lists them all (Windows `NodeStacks`).
enum NodeStacks {
    /// A spot on the map, to about a metre. Nodes that merely stand close to each other differ.
    struct Place: Hashable, Sendable {
        let latitude: Int
        let longitude: Int

        /// Nil for a coordinate that is not on the map.
        init?(latitude: Double, longitude: Double) {
            guard abs(latitude) <= 90, abs(longitude) <= 180 else { return nil }
            self.latitude = Int((latitude * 1e5).rounded())
            self.longitude = Int((longitude * 1e5).rounded())
        }

        init?(_ node: NodeInfo) {
            guard let latitude = node.latitude, let longitude = node.longitude else { return nil }
            self.init(latitude: latitude, longitude: longitude)
        }

        /// The place as text, for the vector map.
        var key: String { "\(latitude),\(longitude)" }
    }

    /// How many nodes a value box spells out; the others become one line.
    static let maxBoxSections = 3

    /// Items by place, in the order in which each place first came. Items without a place are left out.
    static func group<Item>(_ items: [Item], by place: (Item) -> Place?) -> [(place: Place, items: [Item])] {
        var order: [Place] = []
        var byPlace: [Place: [Item]] = [:]
        for item in items {
            guard let place = place(item) else { continue }
            if byPlace[place] == nil { order.append(place) }
            byPlace[place, default: []].append(item)
        }
        return order.map { ($0, byPlace[$0] ?? []) }
    }

    /// All nodes with a position by place. The node heard last comes first and gives the pin its
    /// name and colour; the node number keeps the order fixed otherwise.
    static func stacks(of nodes: [NodeInfo]) -> [(place: Place, nodes: [NodeInfo])] {
        group(nodes, by: { Place($0) }).map { stack in
            (stack.place, stack.items.sorted { ($1.lastHeard, $0.id) < ($0.lastHeard, $1.id) })
        }
    }

    /// What a pin says: the node on top and how many more share its spot.
    static func label(_ top: String, count: Int) -> String {
        count > 1 ? "\(top) +\(count - 1)" : top
    }

    static func title(count: Int) -> String {
        String(localized: "\(String(count)) nodes at this location")
    }
}
