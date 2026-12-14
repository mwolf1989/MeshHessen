import Foundation
import Testing

@testable import MeshHessen

/// Plan 040: one filter/sort model for the node table, tiles and sidebar.
@Suite("Node List Model")
struct NodeListModelTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func node(_ id: UInt32, _ name: String, short: String = "") -> NodeInfo {
        NodeInfo(id: id, nodeId: String(format: "!%08x", id), shortName: short, longName: name)
    }

    // MARK: - Step 1

    @Test("An empty filter keeps every node in the menu's name order")
    func emptyFilterEqualsNameOrder() {
        let own = node(4, "Mine")
        own.isOwnNode = true
        let favorite = node(3, "favorite")
        favorite.isFavorite = true
        let nodes = [node(1, "zulu"), node(2, "Alpha"), favorite, own, node(5, "bravo")]

        let applied = NodeListModel.apply(nodes, filter: NodeListFilter(), defaultOrder: .name, now: Self.now)
        #expect(applied.map(\.id) == NodeSortOrder.name.sorted(nodes).map(\.id))
        #expect(applied.count == nodes.count)
    }

    @Test("Filter options combine; the default filter is inactive")
    func filterOptionsCombine() {
        let favorite = node(1, "Fav")
        favorite.isFavorite = true
        favorite.lastHeard = Int32(Self.now.timeIntervalSince1970 - 60)
        let staleFavorite = node(2, "Old fav")
        staleFavorite.isFavorite = true
        staleFavorite.lastHeard = Int32(Self.now.timeIntervalSince1970 - 7_200)
        let other = node(3, "Other")
        other.lastHeard = Int32(Self.now.timeIntervalSince1970 - 60)

        var filter = NodeListFilter()
        #expect(!filter.isActive)
        filter.favoritesOnly = true
        filter.age = .oneHour
        #expect(filter.isActive)

        let applied = NodeListModel.apply([favorite, staleFavorite, other], filter: filter, defaultOrder: .name, now: Self.now)
        #expect(applied.map(\.id) == [1])
    }
}
