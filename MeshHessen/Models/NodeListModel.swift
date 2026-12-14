import Foundation

/// Advanced filter of the node lists (table, tiles and sidebar share one instance).
struct NodeListFilter: Codable, Equatable, Sendable {
    var age: NodeAgeFilter = .all
    var favoritesOnly = false
    var infrastructureOnly = false
    var directOnly = false
    var hideMqtt = false
    /// Show nodes the device ignores. Stored now; applied once `NodeInfo.isIgnored` exists (plan 038).
    var showIgnored = false

    init(
        age: NodeAgeFilter = .all,
        favoritesOnly: Bool = false,
        infrastructureOnly: Bool = false,
        directOnly: Bool = false,
        hideMqtt: Bool = false,
        showIgnored: Bool = false
    ) {
        self.age = age
        self.favoritesOnly = favoritesOnly
        self.infrastructureOnly = infrastructureOnly
        self.directOnly = directOnly
        self.hideMqtt = hideMqtt
        self.showIgnored = showIgnored
    }

    /// Missing keys fall back to the defaults, so a filter stored by an older
    /// version (or one that gains a field later) still decodes.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        age = (try? container.decodeIfPresent(NodeAgeFilter.self, forKey: .age)) ?? .all
        favoritesOnly = try container.decodeIfPresent(Bool.self, forKey: .favoritesOnly) ?? false
        infrastructureOnly = try container.decodeIfPresent(Bool.self, forKey: .infrastructureOnly) ?? false
        directOnly = try container.decodeIfPresent(Bool.self, forKey: .directOnly) ?? false
        hideMqtt = try container.decodeIfPresent(Bool.self, forKey: .hideMqtt) ?? false
        showIgnored = try container.decodeIfPresent(Bool.self, forKey: .showIgnored) ?? false
    }

    /// True when any option differs from the default ("Clear Filters" is offered).
    var isActive: Bool { self != NodeListFilter() }

    /// "Direct RF only" and "Hide MQTT nodes" follow our own link memory: a node
    /// with a radio contact in the window stays even if its last packet came via MQTT.
    func includes(_ node: NodeInfo, now: Date) -> Bool {
        guard age.includes(lastHeard: node.lastHeard, now: now),
              !favoritesOnly || node.isFavorite,
              !infrastructureOnly || node.isInfrastructure
        else { return false }
        guard directOnly || hideMqtt else { return true }
        let linkClass = NodeLinkClass.classify(node, now: now)
        return (!directOnly || linkClass == .direct) && (!hideMqtt || linkClass != .mqttOnly)
    }
}

/// Sortable columns of the node table.
enum NodeListColumn: String, CaseIterable, Codable, Sendable {
    case name
    case nodeId
    case role
    case battery
    case snr
    case rssi
    case distance
    case lastHeard
}

/// A table header sort. `column == nil` means "no header sort": the menu order applies.
struct NodeListSort: Equatable, Sendable {
    var column: NodeListColumn?
    var ascending: Bool

    init(column: NodeListColumn? = nil, ascending: Bool = true) {
        self.column = column
        self.ascending = ascending
    }

    static let none = NodeListSort()
}

/// Filter and order of the node lists, shared by `NodesTabView` and `NodeListView`.
enum NodeListModel {
    static func apply(
        _ nodes: [NodeInfo],
        filter: NodeListFilter,
        sort: NodeListSort = .none,
        defaultOrder: NodeSortOrder,
        now: Date = Date()
    ) -> [NodeInfo] {
        let filtered = nodes.filter { filter.includes($0, now: now) }
        return defaultOrder.sorted(filtered)
    }
}
