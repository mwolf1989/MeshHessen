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

    // MARK: - Step 4

    @Test("Direct filter follows our own link memory, not the last packet")
    func directFilterFollowsMemory() {
        func direct(_ configure: (NodeInfo) -> Void) -> Bool {
            let n = node(9, "N")
            n.lastHeard = Int32(Self.now.timeIntervalSince1970)
            configure(n)
            return !NodeListModel.apply([n], filter: NodeListFilter(directOnly: true), defaultOrder: .name, now: Self.now).isEmpty
        }
        let hourAgo = Int32(Self.now.timeIntervalSince1970 - 3_600)
        let threeDaysAgo = Int32(Self.now.timeIntervalSince1970 - 3 * 86_400)
        #expect(direct { $0.hopsAway = 0 })                                   // device: last packet direct, recent
        #expect(!direct { $0.hopsAway = nil })                                // unknown hops is not direct
        #expect(!direct { $0.hopsAway = 0; $0.viaMqtt = true })
        #expect(!direct { $0.hopsAway = 1 })
        #expect(!direct { $0.hopsAway = 4; $0.heardOnCurrentLora = true })   // RF evidence, not "0 hops"
        // A relayed copy no longer demotes a neighbour heard directly an hour ago — but the memory expires.
        #expect(direct { $0.hopsAway = 2; $0.lastDirectHeard = hourAgo })
        #expect(!direct { $0.hopsAway = 2; $0.lastDirectHeard = threeDaysAgo })
    }

    @Test("Hide MQTT hides only MQTT-only nodes")
    func hideMqttKeepsRadioContacts() {
        let mqttOnly = node(1, "Cloud")
        mqttOnly.viaMqtt = true
        let neighbour = node(2, "Neighbour")
        neighbour.viaMqtt = true
        neighbour.lastDirectHeard = Int32(Self.now.timeIntervalSince1970 - 600)
        let applied = NodeListModel.apply([mqttOnly, neighbour], filter: NodeListFilter(hideMqtt: true),
                                          defaultOrder: .name, now: Self.now)
        #expect(applied.map(\.id) == [2])
    }

    @Test("A heard-us report newer than our direct contact adds a map neighbour line")
    func heardUsContacts() {
        let heardUs = node(1, "Hears us")
        heardUs.lastDirectHeard = Int32(Self.now.timeIntervalSince1970 - 3_600)
        heardUs.directSnr = 2
        heardUs.heardUsDirectAt = Self.now.addingTimeInterval(-600)
        heardUs.heardUsSnr = 4.5
        let older = node(2, "Older report")
        older.lastDirectHeard = Int32(Self.now.timeIntervalSince1970 - 60)
        older.heardUsDirectAt = Self.now.addingTimeInterval(-600)
        let none = node(3, "Nothing")

        let contacts = NodeLinkEvidence.heardUsContacts([heardUs, older, none])
        #expect(contacts.map(\.nodeId) == [1])
        #expect(contacts.first?.timestamp == Self.now.addingTimeInterval(-600))
        #expect(contacts.first?.snr == 4.5)
    }
}
