import CoreData
import Foundation
import SwiftProtobuf
import Testing

@testable import MeshHessen

/// Plan 031: unknown hop counts are not direct contacts, names are never blanked,
/// battery has one source of truth and storage is stamped with the packet's rx_time.
@Suite("Node Data Correctness")
@MainActor
struct NodeDataCorrectnessTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Harness

    private struct Harness {
        let service: MeshtasticProtocolService
        let state: AppState
        let database: TelemetryDatabaseService
        let directory: URL
    }

    private func makeHarness(myNodeId: UInt32 = 0) -> Harness {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-NodeDataTests-\(UUID().uuidString)", isDirectory: true)
        let database = TelemetryDatabaseService(
            databaseURL: directory.appendingPathComponent("telemetry.sqlite"),
            retentionDays: 0
        )
        let service = MeshtasticProtocolService(telemetryDatabase: database)
        let state = AppState()
        service.appState = state
        return Harness(service: service, state: state, database: database, directory: directory)
    }

    private func makeTelemetryDatabase() -> (TelemetryDatabaseService, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-NodeDataDB-\(UUID().uuidString)", isDirectory: true)
        let database = TelemetryDatabaseService(
            databaseURL: directory.appendingPathComponent("telemetry.sqlite"),
            retentionDays: 0,
            clock: { Self.now }
        )
        return (database, directory)
    }

    private func ingest(
        _ data: Meshtastic_Data,
        from senderID: UInt32,
        packetID: UInt32,
        hopStart: UInt32,
        hopLimit: UInt32,
        rxTime: UInt32 = 0,
        snr: Float = 6.5,
        through service: MeshtasticProtocolService
    ) throws {
        var packet = Meshtastic_MeshPacket()
        packet.from = senderID
        packet.to = UInt32.max
        packet.id = packetID
        packet.hopStart = hopStart
        packet.hopLimit = hopLimit
        packet.rxTime = rxTime
        packet.rxSnr = snr
        packet.decoded = data

        var fromRadio = Meshtastic_FromRadio()
        fromRadio.packet = packet
        service.onVirtualFromRadioPayload(try fromRadio.serializedData())
    }

    private func positionData() throws -> Meshtastic_Data {
        var position = Meshtastic_Position()
        position.latitudeI = 501_000_000
        position.longitudeI = 87_000_000
        var data = Meshtastic_Data()
        data.portnum = .positionApp
        data.payload = try position.serializedData()
        return data
    }

    // MARK: - Step 1: unknown hop count

    @Test("Signal samples are not recorded for an unknown hop count")
    func signalSamplesUnknownHops() {
        #expect(TelemetryDatabaseService.signalSamples(snr: 5.5, rssi: -90, hopCount: nil, viaMqtt: false).isEmpty)
        #expect(!TelemetryDatabaseService.signalSamples(snr: 5.5, rssi: -90, hopCount: 0, viaMqtt: false).isEmpty)
    }

    @Test("A packet without hop_start is not a direct contact")
    func packetWithoutHopStartIsNotDirect() throws {
        let harness = makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.directory) }
        let senderID: UInt32 = 0x0000_1234
        harness.state.upsertNode(NodeInfo(id: senderID, nodeId: "!00001234", shortName: "AL", longName: "Alice"))

        try ingest(positionData(), from: senderID, packetID: 1, hopStart: 0, hopLimit: 3, through: harness.service)

        let node = try #require(harness.state.node(forId: senderID))
        #expect(node.hopsAway == nil)
        #expect(node.lastDirectHeard == 0)
        #expect(node.directSnr == nil)
        #expect(!node.isDirectRF)
        #expect(harness.service.directNeighborContacts.isEmpty)

        try ingest(positionData(), from: senderID, packetID: 2, hopStart: 3, hopLimit: 3, through: harness.service)
        #expect(node.hopsAway == 0)
        #expect(node.lastDirectHeard > 0)
        #expect(node.directSnr == 6.5)
    }

    @Test("A packet_rx row with unknown hops is not a direct RSSI sample")
    func unknownHopsAreNotDirectRssi() async {
        let (database, directory) = makeTelemetryDatabase()
        defer { try? FileManager.default.removeItem(at: directory) }

        database.insertPacketRx(
            nodeId: 7, packetId: 1, timestamp: Self.now, snr: 4, rssi: -90, hopCount: nil, wantAck: false
        )
        database.insertPacketRx(
            nodeId: 7, packetId: 2, timestamp: Self.now, snr: 4, rssi: -80, hopCount: 0, wantAck: false
        )
        let samples = await database.directRssiSamples(nodeId: 7, since: Self.now.addingTimeInterval(-60))
        #expect(samples == [-80])
    }

    @Test("A NodeDB snapshot without hop information keeps the live hop count")
    func snapshotWithoutHopsKeepsLiveCount() {
        let state = AppState()
        let live = NodeInfo(id: 9, nodeId: "!00000009", shortName: "N", longName: "Nine")
        live.hopsAway = 2
        state.upsertNode(live)

        let snapshot = NodeInfo(id: 9, nodeId: "!00000009", shortName: "N", longName: "Nine")
        state.upsertNode(snapshot, refreshNodeDatabaseFlags: true)
        #expect(state.node(forId: 9)?.hopsAway == 2)

        let withHops = NodeInfo(id: 9, nodeId: "!00000009", shortName: "N", longName: "Nine")
        withHops.hopsAway = 1
        state.upsertNode(withHops, refreshNodeDatabaseFlags: true)
        #expect(state.node(forId: 9)?.hopsAway == 1)
    }
}
