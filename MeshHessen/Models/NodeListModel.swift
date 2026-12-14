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
        // Plan 038 hook: once `NodeInfo.isIgnored` exists, add
        // `node.passesIgnoredFilter(showIgnored: showIgnored)` here and the
        // "Show ignored nodes" toggle in both filter menus.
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
    /// Filters `nodes` and orders them. A table header sort (`sort.column != nil`)
    /// wins over the menu order `defaultOrder`.
    static func apply(
        _ nodes: [NodeInfo],
        filter: NodeListFilter,
        sort: NodeListSort = .none,
        defaultOrder: NodeSortOrder,
        now: Date = Date()
    ) -> [NodeInfo] {
        let filtered = nodes.filter { filter.includes($0, now: now) }
        guard sort.column != nil else { return defaultOrder.sorted(filtered) }
        return order(filtered, by: sort, favoritesOnTop: false)
    }

    /// Own node always first, pinned nodes next ("pin to top"). Favourites are
    /// grouped on top only when `favoritesOnTop` (the default order): in a column
    /// sort they take part in it (Windows, #83).
    static func order(_ nodes: [NodeInfo], by sort: NodeListSort, favoritesOnTop: Bool) -> [NodeInfo] {
        let column = sort.column ?? .name
        return nodes.sorted { lhs, rhs in
            let lhsPriority = priority(lhs, favoritesOnTop: favoritesOnTop)
            let rhsPriority = priority(rhs, favoritesOnTop: favoritesOnTop)
            if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
            switch compare(lhs, rhs, column: column, ascending: sort.ascending) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return tieBreak(lhs, rhs)
            }
        }
    }

    private static func priority(_ node: NodeInfo, favoritesOnTop: Bool) -> Int {
        if node.isOwnNode { return 0 }
        if favoritesOnTop {
            if node.isFavorite { return 1 }
            return node.isPinned ? 2 : 3
        }
        return node.isPinned ? 1 : 2
    }

    /// Short name, then name, then id: a deterministic order for equal keys.
    private static func tieBreak(_ lhs: NodeInfo, _ rhs: NodeInfo) -> Bool {
        let short = lhs.shortName.localizedCaseInsensitiveCompare(rhs.shortName)
        if short != .orderedSame { return short == .orderedAscending }
        let name = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        if name != .orderedSame { return name == .orderedAscending }
        return lhs.id < rhs.id
    }

    /// Compares two nodes by `column`. Rows are grouped like the column shows them
    /// (known values first); only the value inside a group follows `ascending`, so
    /// the groups stay together in both directions.
    static func compare(_ lhs: NodeInfo, _ rhs: NodeInfo, column: NodeListColumn, ascending: Bool) -> ComparisonResult {
        func directed(_ result: ComparisonResult) -> ComparisonResult {
            guard !ascending else { return result }
            switch result {
            case .orderedAscending: return .orderedDescending
            case .orderedDescending: return .orderedAscending
            case .orderedSame: return .orderedSame
            }
        }
        func numeric(_ group: (NodeInfo) -> Int, _ key: (NodeInfo) -> Double) -> ComparisonResult {
            let lhsGroup = group(lhs), rhsGroup = group(rhs)
            if lhsGroup != rhsGroup { return lhsGroup < rhsGroup ? .orderedAscending : .orderedDescending }
            let lhsKey = key(lhs), rhsKey = key(rhs)
            if lhsKey == rhsKey { return .orderedSame }
            return directed(lhsKey < rhsKey ? .orderedAscending : .orderedDescending)
        }

        switch column {
        case .name:
            return directed(lhs.name.localizedCaseInsensitiveCompare(rhs.name))
        case .nodeId:
            return directed(lhs.nodeId.localizedCaseInsensitiveCompare(rhs.nodeId))
        case .role:
            let lhsLabel = lhs.roleLabel, rhsLabel = rhs.roleLabel
            if lhsLabel.isEmpty != rhsLabel.isEmpty { return lhsLabel.isEmpty ? .orderedDescending : .orderedAscending }
            return directed(lhsLabel.localizedCaseInsensitiveCompare(rhsLabel))
        case .snr:
            return numeric(snrGroup, snrKey)
        case .rssi:
            return numeric(rssiGroup, rssiKey)
        case .battery:
            return numeric(batteryGroup, batteryKey)
        case .distance:
            return numeric(distanceGroup, distanceKey)
        case .lastHeard:
            return numeric({ $0.lastHeard > 0 ? 0 : 1 }, { Double($0.lastHeard) })
        }
    }

    // MARK: - Sort keys (Windows `NodeSortKeys`)

    /// Group shared by the SNR and RSSI columns, in display order: 0 direct link
    /// with a value, 1 relayed ("N hops"), 2 MQTT with an earlier direct SNR
    /// ("x.x / MQTT"), 3 MQTT only, 4 nothing known (no value, or "? hops").
    private static func linkGroup(_ node: NodeInfo, value: Double) -> Int {
        if node.viaMqtt { return node.directSnr != nil ? 2 : 3 }
        guard let hops = node.hopsAway else { return 4 }
        if hops > 0 { return 1 }
        return abs(value) >= 0.01 ? 0 : 4
    }

    /// Value inside the group: the measurement, or for relayed nodes −hops (fewer
    /// hops is better), so a descending sort puts the best link first in every group.
    private static func linkKey(_ node: NodeInfo, value: Double) -> Double {
        if node.viaMqtt { return Double(node.directSnr ?? 0) }
        guard let hops = node.hopsAway else { return 0 }
        if hops > 0 { return -Double(hops) }
        return value
    }

    static func snrGroup(_ node: NodeInfo) -> Int { linkGroup(node, value: Double(node.snrFloat)) }
    static func snrKey(_ node: NodeInfo) -> Double { linkKey(node, value: Double(node.snrFloat)) }
    static func rssiGroup(_ node: NodeInfo) -> Int { linkGroup(node, value: Double(node.rssiInt)) }
    static func rssiKey(_ node: NodeInfo) -> Double { linkKey(node, value: Double(node.rssiInt)) }

    /// Battery sorts by the level; external power (level 101, shown as 🔌) ranks above 100 %.
    static func batteryGroup(_ node: NodeInfo) -> Int { node.batteryLevel > 0 ? 0 : 1 }
    static func batteryKey(_ node: NodeInfo) -> Double { Double(node.batteryLevel) }

    static func distanceGroup(_ node: NodeInfo) -> Int { node.distanceMeters > 0 ? 0 : 1 }
    static func distanceKey(_ node: NodeInfo) -> Double { node.distanceMeters }
}

/// Table header comparator: only carries the column and direction. `Table` writes
/// it into its `sortOrder` binding; `NodeListModel.apply` does the ordering.
struct NodeColumnComparator: SortComparator, Hashable {
    var column: NodeListColumn
    var order: SortOrder = .forward

    func compare(_ lhs: NodeInfo, _ rhs: NodeInfo) -> ComparisonResult {
        NodeListModel.compare(lhs, rhs, column: column, ascending: order == .forward)
    }

    var listSort: NodeListSort {
        NodeListSort(column: column, ascending: order == .forward)
    }
}
