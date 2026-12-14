import Foundation
import SwiftProtobuf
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

    // MARK: - Step 6 (port of Windows NodeSortKeysTests)

    private func direct(_ id: UInt32, snr: Float, rssi: Int32 = 0, hops: Int? = 0, short: String = "") -> NodeInfo {
        let n = node(id, "N\(id)", short: short)
        n.hopsAway = hops
        n.snrFloat = snr
        n.rssiInt = rssi
        return n
    }

    @Test("SNR groups follow the column display")
    func snrGroupsFollowDisplay() {
        #expect(NodeListModel.snrGroup(direct(1, snr: 12.5)) == 0)               // value shown
        #expect(NodeListModel.snrGroup(direct(1, snr: 12.5, hops: nil)) == 4)    // "? hops"
        #expect(NodeListModel.snrGroup(direct(1, snr: 12.5, hops: 2)) == 1)      // "2 hops"
        let mqttWithDirect = node(2, "M")
        mqttWithDirect.viaMqtt = true
        mqttWithDirect.directSnr = 7.5
        #expect(NodeListModel.snrGroup(mqttWithDirect) == 2)                     // "7.5 / MQTT"
        let mqtt = node(3, "M")
        mqtt.viaMqtt = true
        mqtt.snrFloat = 9
        #expect(NodeListModel.snrGroup(mqtt) == 3)                               // "MQTT" — raw SNR irrelevant
        #expect(NodeListModel.snrGroup(direct(1, snr: 0)) == 4)
    }

    @Test("Descending SNR sort puts the best link first in every group")
    func descendingSnrBestFirst() {
        let weaker = direct(1, snr: 3)
        let strongest = direct(2, snr: 12.5)
        let threeHops = direct(3, snr: 20, hops: 3)
        let oneHop = direct(4, snr: 1, hops: 1)
        let m1 = node(5, "M1", short: "M1")
        m1.viaMqtt = true
        m1.directSnr = 7.5
        let m2 = node(6, "M2", short: "M2")
        m2.viaMqtt = true
        let none = direct(7, snr: 0)
        let nodes = [weaker, strongest, threeHops, oneHop, m1, m2, none]

        let sorted = NodeListModel.order(nodes.shuffled(), by: NodeListSort(column: .snr, ascending: false), favoritesOnTop: false)
        #expect(sorted.map(\.id) == [2, 1, 4, 3, 5, 6, 7])

        // Ascending flips only the value inside each group; the groups stay together.
        let ascending = NodeListModel.order(nodes.shuffled(), by: NodeListSort(column: .snr, ascending: true), favoritesOnTop: false)
        #expect(ascending.map(\.id) == [1, 2, 3, 4, 5, 6, 7])
    }

    @Test("RSSI uses the same groups and orders relayed nodes by hops")
    func rssiGroups() {
        #expect(NodeListModel.rssiGroup(direct(1, snr: 1, rssi: -87)) == 0)
        #expect(NodeListModel.rssiGroup(direct(1, snr: 1, rssi: -87, hops: nil)) == 4)
        #expect(NodeListModel.rssiGroup(direct(1, snr: 1, rssi: -87, hops: 2)) == 1)
        let mqtt = node(2, "M")
        mqtt.viaMqtt = true
        mqtt.rssiInt = -60
        #expect(NodeListModel.rssiGroup(mqtt) == 3)
        #expect(NodeListModel.rssiGroup(direct(1, snr: 1, rssi: 0)) == 4)
        #expect(NodeListModel.rssiKey(direct(1, snr: 1, rssi: -87)) == -87)

        let relayed = [direct(1, snr: 1, rssi: -119, hops: 2), direct(2, snr: 1, rssi: -90, hops: 4),
                       direct(3, snr: 1, rssi: -125, hops: 1)]
        let sorted = NodeListModel.order(relayed, by: NodeListSort(column: .rssi, ascending: false), favoritesOnTop: false)
        #expect(sorted.map(\.hopsAway) == [1, 2, 4])
    }

    @Test("Favourites lead the default order but mix into a column sort")
    func favouritesRule() {
        let own = direct(1, snr: -10, short: "ME")
        own.isOwnNode = true
        let favorite = direct(2, snr: -5, short: "FA")
        favorite.isFavorite = true
        let pinned = direct(3, snr: -8, short: "PI")
        pinned.isPinned = true
        let strong = direct(4, snr: 9, short: "ST")
        let nodes = [strong, pinned, favorite, own]

        let byName = NodeListModel.apply(nodes, filter: NodeListFilter(), defaultOrder: .name, now: Self.now)
        #expect(byName.map(\.id) == [1, 2, 3, 4])

        let bySnrHeader = NodeListModel.apply(nodes, filter: NodeListFilter(),
                                              sort: NodeListSort(column: .snr, ascending: false),
                                              defaultOrder: .name, now: Self.now)
        #expect(bySnrHeader.map(\.id) == [1, 3, 4, 2])

        // Every other menu order behaves like a column sort.
        #expect(NodeSortOrder.snr.sorted(nodes).map(\.id) == [1, 3, 4, 2])
    }

    @Test("A header sort wins over the menu order")
    func headerSortWins() {
        let a = node(1, "Alpha")
        a.batteryLevel = 10
        let b = node(2, "Bravo")
        b.batteryLevel = 90
        let applied = NodeListModel.apply([a, b], filter: NodeListFilter(),
                                          sort: NodeListSort(column: .name, ascending: false),
                                          defaultOrder: .battery, now: Self.now)
        #expect(applied.map(\.id) == [2, 1])
    }

    @Test("Role sort: known roles first by label, ties by short name")
    func roleSort() {
        func withRole(_ id: UInt32, _ role: Meshtastic_Config.DeviceConfig.Role?, short: String) -> NodeInfo {
            let n = node(id, "N\(id)", short: short)
            n.role = role.map { String(describing: $0) } ?? ""
            return n
        }
        let nodes = [
            withRole(1, nil, short: "AA"),
            withRole(2, .routerLate, short: "ZZ"),
            withRole(3, .client, short: "BB"),
            withRole(4, .routerLate, short: "CC"),
        ]
        let ascending = NodeListModel.order(nodes, by: NodeListSort(column: .role, ascending: true), favoritesOnTop: false)
        #expect(ascending.map(\.id) == [3, 4, 2, 1])
        let descending = NodeListModel.order(nodes, by: NodeListSort(column: .role, ascending: false), favoritesOnTop: false)
        #expect(descending.map(\.id) == [4, 2, 3, 1])
        #expect(NodeSortOrder.role.sorted(nodes).map(\.id) == [3, 4, 2, 1])
    }

    @Test("External power (101) sorts above 100 %; unknown battery last")
    func batterySort() {
        let full = node(1, "Full")
        full.batteryLevel = 100
        let plugged = node(2, "Plugged")
        plugged.batteryLevel = 101
        let unknown = node(3, "Unknown")
        let half = node(4, "Half")
        half.batteryLevel = 50
        #expect(NodeSortOrder.battery.sorted([full, plugged, unknown, half]).map(\.id) == [2, 1, 4, 3])
        let ascending = NodeListModel.order([full, plugged, unknown, half],
                                            by: NodeListSort(column: .battery, ascending: true), favoritesOnTop: false)
        #expect(ascending.map(\.id) == [4, 1, 2, 3])
    }

    @Test("The header comparator maps to the model's sort")
    func comparatorMapping() {
        var comparator = NodeColumnComparator(column: .snr, order: .reverse)
        #expect(comparator.listSort == NodeListSort(column: .snr, ascending: false))
        comparator.order = .forward
        #expect(comparator.listSort == NodeListSort(column: .snr, ascending: true))
    }

    // MARK: - Step 7

    @Test("The node-list filter persists across SettingsService instances")
    func filterRoundTrip() throws {
        let suiteName = "MeshHessenTests.NodeListFilter.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsService(defaults: defaults)
        #expect(settings.nodeListFilter == NodeListFilter())
        let stored = NodeListFilter(age: .sixHours, favoritesOnly: true, infrastructureOnly: false,
                                    directOnly: true, hideMqtt: true, showIgnored: true)
        settings.nodeListFilter = stored

        #expect(SettingsService(defaults: defaults).nodeListFilter == stored)

        settings.nodeListFilter = NodeListFilter()
        #expect(SettingsService(defaults: defaults).nodeListFilter == NodeListFilter())
    }

    @Test("A stored filter with missing keys decodes with defaults")
    func filterDecodesPartialJson() throws {
        let filter = try JSONDecoder().decode(NodeListFilter.self, from: Data(#"{"directOnly":true}"#.utf8))
        #expect(filter == NodeListFilter(directOnly: true))
    }
}
