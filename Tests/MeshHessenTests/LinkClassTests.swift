import Foundation
import SwiftProtobuf
import Testing

@testable import MeshHessen

/// Plan 040 (port of Windows `LinkClassTests`): "direct" follows our own 48 h link
/// memory, not the last packet. An MQTT or relayed copy does not demote a neighbour,
/// MQTT-only nodes rotate out after the window, unknown hops are never direct and the
/// device NodeDB's last-packet view only counts while it is recent.
@Suite("Link Class")
@MainActor
struct LinkClassTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func ago(_ hours: Double) -> Date {
        now.addingTimeInterval(-hours * 3600)
    }

    private static func stamp(_ date: Date) -> Int32 {
        Int32(date.timeIntervalSince1970)
    }

    private func node(
        hops: Int? = nil,
        viaMqtt: Bool = false,
        lastHeard: Date? = nil,
        lastDirect: Date? = nil,
        directSnr: Float? = nil,
        lastRf: Date? = nil,
        lastRfHops: Int? = nil,
        lastMqtt: Date? = nil,
        heardUs: Date? = nil,
        heardOnCurrentLora: Bool? = nil
    ) -> NodeInfo {
        let node = NodeInfo(id: 0xA1, nodeId: "!000000a1", shortName: "A", longName: "Alpha")
        node.hopsAway = hops
        node.viaMqtt = viaMqtt
        node.lastHeard = lastHeard.map(Self.stamp) ?? 0
        node.lastDirectHeard = lastDirect.map(Self.stamp) ?? 0
        node.directSnr = directSnr
        node.lastRfAt = lastRf
        node.lastRfHops = lastRfHops
        node.lastMqttAt = lastMqtt
        node.heardUsDirectAt = heardUs
        node.heardOnCurrentLora = heardOnCurrentLora
        return node
    }

    private func linkClass(_ node: NodeInfo) -> NodeLinkClass {
        NodeLinkClass.classify(node, now: Self.now)
    }

    // MARK: - Classification

    @Test("Unknown hop count is not direct")
    func unknownHopsNotDirect() {
        #expect(linkClass(node(hops: nil, lastHeard: Self.now)) == .unknown)
    }

    @Test("The device's last-packet view counts only while recent")
    func deviceViewOnlyWhileRecent() {
        #expect(linkClass(node(hops: 0, lastHeard: Self.ago(1))) == .direct)
        #expect(linkClass(node(hops: 0, lastHeard: Self.ago(72))) == .unknown)
        #expect(linkClass(node(hops: 2, lastHeard: Self.ago(1))) == .rf)
        // via_mqtt on the device row: whatever hops_away says, that is not our radio
        #expect(linkClass(node(hops: 0, viaMqtt: true, lastHeard: Self.ago(1))) == .mqttOnly)
    }

    @Test("An MQTT or relayed copy does not demote a neighbour heard directly")
    func copyDoesNotDemote() {
        let viaMqtt = node(hops: 0, viaMqtt: true, lastHeard: Self.now, lastDirect: Self.ago(1), directSnr: 6.5)
        #expect(linkClass(viaMqtt) == .direct)

        let relayed = node(hops: 2, lastHeard: Self.now, lastDirect: Self.ago(1), lastRf: Self.now, lastRfHops: 2)
        #expect(linkClass(relayed) == .direct)
    }

    @Test("Memory expires after 48 h and MQTT-only nodes rotate out")
    func memoryExpires() {
        let stale = node(viaMqtt: true, lastHeard: Self.now, lastDirect: Self.ago(49), lastRf: Self.ago(49))
        #expect(linkClass(stale) == .mqttOnly)

        let mqttHistoryOnly = node(hops: nil, lastHeard: Self.ago(3), lastMqtt: Self.ago(3))
        #expect(linkClass(mqttHistoryOnly) == .mqttOnly)

        #expect(linkClass(node()) == .unknown)
    }

    @Test("A relayed RF contact is RF; a heard-us report is direct")
    func relayedIsRfHeardUsIsDirect() {
        #expect(linkClass(node(lastRf: Self.ago(2), lastRfHops: 2)) == .rf)
        #expect(linkClass(node(lastRf: Self.ago(2), lastRfHops: 1, heardUs: Self.ago(1))) == .direct)
    }

    @Test("heardOnCurrentLora alone is RF evidence, not a direct link")
    func heardOnCurrentLoraIsRf() {
        let node = node(hops: nil, lastHeard: Self.ago(1), heardOnCurrentLora: true)
        #expect(linkClass(node) == .rf)
        #expect(linkClass(node) != .direct)
    }

    @Test("Our own node is not a link")
    func ownNodeIsUnknown() {
        let own = node(hops: 0, lastHeard: Self.now)
        own.isOwnNode = true
        #expect(linkClass(own) == .unknown)
    }

    // MARK: - Display

    @Test("Unknown hops show '? hops' and no RSSI; the column shows the last packet's path")
    func snrAndRssiDisplay() {
        let unknown = node(hops: nil, lastHeard: Self.now)
        unknown.snrFloat = 7.5
        unknown.rssiInt = -80
        #expect(unknown.snrDisplay == "? hops")
        #expect(unknown.rssiDisplay.isEmpty)

        let viaMqtt = node(hops: 0, viaMqtt: true, lastHeard: Self.now, lastDirect: Self.ago(1), directSnr: 6.5)
        #expect(viaMqtt.snrDisplay == "6.5 / MQTT")
        #expect(viaMqtt.rssiDisplay.isEmpty)
        #expect(node(viaMqtt: true).snrDisplay == "MQTT")

        let relayed = node(hops: 2, lastHeard: Self.now, lastDirect: Self.ago(1))
        #expect(relayed.snrDisplay == "2 hops")

        let direct = node(hops: 0, lastHeard: Self.now)
        direct.snrFloat = 7.5
        direct.rssiInt = -80
        #expect(direct.snrDisplay == "7.5 dB")
        #expect(direct.rssiDisplay == "-80 dBm")

        let own = node(hops: nil, lastHeard: Self.now)
        own.isOwnNode = true
        #expect(own.snrDisplay == "-")
    }

    @Test("The tooltip names the evidence behind the classification")
    func tooltipLines() {
        let n = node(viaMqtt: true, lastDirect: Self.ago(1), directSnr: 7.5, heardUs: Self.ago(2))
        n.heardUsSnr = 3
        let lines = n.linkTooltipLines(now: Self.now)
        #expect(lines == [
            .directHeard(at: Self.ago(1), snr: 7.5),
            .heardUs(at: Self.ago(2), snr: 3),
            .lastViaMqtt,
            .memory(hours: 48),
        ])
        #expect(lines.map { $0.text(now: Self.now) }.allSatisfy { !$0.isEmpty })

        #expect(node(hops: nil).linkTooltipLines(now: Self.now).contains(.hopsUnknown))
        #expect(node(viaMqtt: true, lastRf: Self.ago(70)).linkTooltipLines(now: Self.now)
            .contains(.mqttOnlyLastRf(at: Self.ago(70))))
        #expect(node(lastRf: Self.ago(2), lastRfHops: 2).linkTooltipLines(now: Self.now)
            .contains(.rf(at: Self.ago(2), hops: 2)))
    }

    @Test("Role labels resolve the stored role name")
    func roleLabels() {
        let n = node()
        n.role = String(describing: Meshtastic_Config.DeviceConfig.Role.routerLate)
        #expect(n.roleLabel == "Router Late")
        n.role = String(describing: Meshtastic_Config.DeviceConfig.Role.clientMute)
        #expect(n.roleLabel == "Client Mute")
        n.role = String(describing: Meshtastic_Config.DeviceConfig.Role.lostAndFound)
        #expect(n.roleLabel == "Lost & Found")
        n.role = "somethingNew"
        #expect(n.roleLabel == "somethingNew")
        n.role = ""
        #expect(n.roleLabel.isEmpty)
    }

    @Test("The text filter matches the role label")
    func textFilterMatchesRole() {
        let state = AppState()
        let router = NodeInfo(id: 1, nodeId: "!00000001", shortName: "R", longName: "Hill")
        router.role = String(describing: Meshtastic_Config.DeviceConfig.Role.routerLate)
        state.upsertNode(router)
        state.upsertNode(NodeInfo(id: 2, nodeId: "!00000002", shortName: "C", longName: "Car"))
        state.nodeFilter = "router late"
        #expect(state.filteredNodes.map(\.id) == [1])
    }

    // MARK: - Live evidence

    private struct Harness {
        let service: MeshtasticProtocolService
        let state: AppState
        let directory: URL
    }

    private static let me: UInt32 = 0x11
    private static let peer: UInt32 = 0xB2

    private func makeHarness() throws -> Harness {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-LinkClassTests-\(UUID().uuidString)", isDirectory: true)
        let database = TelemetryDatabaseService(
            databaseURL: directory.appendingPathComponent("telemetry.sqlite"),
            retentionDays: 0
        )
        let service = MeshtasticProtocolService(telemetryDatabase: database)
        let state = AppState()
        service.appState = state
        var info = Meshtastic_MyNodeInfo()
        info.myNodeNum = Self.me
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.myInfo = info
        service.onVirtualFromRadioPayload(try fromRadio.serializedData())
        state.upsertNode(NodeInfo(id: Self.peer, nodeId: "!000000b2", shortName: "B", longName: "Bravo"))
        return Harness(service: service, state: state, directory: directory)
    }

    private func ingest(
        _ data: Meshtastic_Data,
        from sender: UInt32 = peer,
        id: UInt32,
        hopStart: UInt32 = 3,
        hopLimit: UInt32 = 3,
        viaMqtt: Bool = false,
        snr: Float = 6.5,
        rssi: Int32 = -90,
        rxTime: UInt32 = 0,
        through service: MeshtasticProtocolService
    ) throws {
        var packet = Meshtastic_MeshPacket()
        packet.from = sender
        packet.to = UInt32.max
        packet.id = id
        packet.hopStart = hopStart
        packet.hopLimit = hopLimit
        packet.viaMqtt = viaMqtt
        packet.rxSnr = snr
        packet.rxRssi = rssi
        packet.rxTime = rxTime
        packet.decoded = data
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.packet = packet
        service.onVirtualFromRadioPayload(try fromRadio.serializedData())
    }

    private func neighborInfo(from reporter: UInt32, listing neighbor: UInt32, snr: Float) throws -> Meshtastic_Data {
        var info = Meshtastic_NeighborInfo()
        info.nodeID = reporter
        var entry = Meshtastic_Neighbor()
        entry.nodeID = neighbor
        entry.snr = snr
        info.neighbors = [entry]
        var data = Meshtastic_Data()
        data.portnum = .neighborinfoApp
        data.payload = try info.serializedData()
        return data
    }

    private func statusData() -> Meshtastic_Data {
        var data = Meshtastic_Data()
        data.portnum = .textMessageApp
        data.payload = Data("hi".utf8)
        return data
    }

    @Test("A packet without RSSI or via MQTT is no radio contact; a relayed one is RF")
    func liveEvidenceKinds() throws {
        let harness = try makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.directory) }
        let node = try #require(harness.state.node(forId: Self.peer))

        // Replayed from the radio's store: 0 hops but no RSSI.
        try ingest(statusData(), id: 1, rssi: 0, through: harness.service)
        #expect(node.lastDirectHeard == 0)
        #expect(node.lastRfAt == nil)
        #expect(harness.service.directNeighborContacts.isEmpty)

        try ingest(statusData(), id: 2, viaMqtt: true, rssi: 0, through: harness.service)
        #expect(node.lastMqttAt != nil)
        #expect(node.linkClass == .mqttOnly)

        try ingest(statusData(), id: 3, hopStart: 3, hopLimit: 1, through: harness.service)
        #expect(node.lastRfHops == 2)
        #expect(node.lastDirectHeard == 0)
        #expect(node.linkClass == .rf)

        try ingest(statusData(), id: 4, through: harness.service)
        #expect(node.lastDirectHeard > 0)
        #expect(node.linkClass == .direct)

        // An MQTT copy afterwards does not demote the neighbour.
        try ingest(statusData(), id: 5, viaMqtt: true, rssi: 0, through: harness.service)
        #expect(node.viaMqtt)
        #expect(node.linkClass == .direct)
    }

    @Test("A NeighborInfo listing us counts only for a node we hear over RF")
    func heardUsNeedsRf() throws {
        let harness = try makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.directory) }
        let node = try #require(harness.state.node(forId: Self.peer))

        // Only via MQTT so far: the claim is ignored.
        try ingest(try neighborInfo(from: Self.peer, listing: Self.me, snr: 4.25),
                   id: 1, viaMqtt: true, rssi: 0, through: harness.service)
        #expect(node.heardUsDirectAt == nil)

        // Relayed over RF: the report now makes it a direct neighbour.
        try ingest(try neighborInfo(from: Self.peer, listing: Self.me, snr: 4.25),
                   id: 2, hopStart: 3, hopLimit: 2, through: harness.service)
        #expect(node.heardUsDirectAt != nil)
        #expect(node.heardUsSnr == 4.25)
        #expect(node.linkClass == .direct)
    }

    @Test("A traceroute leg out of us records that the receiver hears us")
    func tracerouteLegOutOfUs() throws {
        let harness = try makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.directory) }
        let node = try #require(harness.state.node(forId: Self.peer))
        try ingest(statusData(), id: 1, hopStart: 3, hopLimit: 1, through: harness.service)
        #expect(node.linkClass == .rf)

        // Reply from the peer: forward path me → peer measured by the peer at 5 dB.
        var route = Meshtastic_RouteDiscovery()
        route.snrTowards = [20]
        var data = Meshtastic_Data()
        data.portnum = .tracerouteApp
        data.payload = try route.serializedData()
        data.requestID = 77
        var packet = Meshtastic_MeshPacket()
        packet.from = Self.peer
        packet.to = Self.me
        packet.id = 2
        packet.hopStart = 3
        packet.hopLimit = 1
        packet.rxRssi = -100
        packet.decoded = data
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.packet = packet
        harness.service.onVirtualFromRadioPayload(try fromRadio.serializedData())

        #expect(node.heardUsDirectAt != nil)
        #expect(node.heardUsSnr == 5)
        #expect(node.linkClass == .direct)
    }
}
