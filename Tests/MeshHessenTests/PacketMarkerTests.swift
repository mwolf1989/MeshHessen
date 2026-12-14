import Foundation
import Testing

import SwiftProtobuf

@testable import MeshHessen

/// A protocol service fed like a radio, with chat logs and keys in a scratch directory.
/// Shared by the packet-marker, Store & Forward and local-echo tests.
@MainActor
struct PacketTestHarness {
    nonisolated static let me: UInt32 = 0x0000_0011
    nonisolated static let sender: UInt32 = 0x0000_00A1

    let base: RemoteAdminHarness
    let scratch: URL

    var service: MeshtasticProtocolService { base.service }
    var state: AppState { base.state }
    var connection: RecordingConnection { base.connection }

    static func make(knownSenders: [UInt32] = [PacketTestHarness.sender]) throws -> PacketTestHarness {
        let base = RemoteAdminHarness.make()
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-Packets-\(UUID().uuidString)", isDirectory: true)
        // Keep test chat lines and keys out of the user's real files.
        base.service.messageLogger = MessageLogger(logsDir: scratch.appendingPathComponent("logs"))
        base.service.nodeKeyService = NodeKeyService(
            csvURL: scratch.appendingPathComponent("node_keys.csv"),
            policyProvider: { .warn }
        )
        try base.setMyNode()
        for nodeId in knownSenders {
            base.state.upsertNode(NodeInfo(
                id: nodeId,
                nodeId: String(format: "!%08x", nodeId),
                shortName: "N\(nodeId & 0xFF)",
                longName: "Node \(nodeId)"
            ))
        }
        return PacketTestHarness(base: base, scratch: scratch)
    }

    func cleanUp() {
        base.cleanUp()
        try? FileManager.default.removeItem(at: scratch)
    }

    func inject(_ packet: Meshtastic_MeshPacket) throws {
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.packet = packet
        service.onVirtualFromRadioPayload(try fromRadio.serializedData())
    }

    static func textPacket(
        _ text: String,
        id: UInt32,
        from: UInt32 = PacketTestHarness.sender,
        to: UInt32 = 0xFFFF_FFFF,
        signed: Bool = false,
        bitfield: UInt32? = nil
    ) -> Meshtastic_MeshPacket {
        var data = Meshtastic_Data()
        data.portnum = .textMessageApp
        data.payload = Data(text.utf8)
        if let bitfield { data.bitfield = bitfield }
        var packet = Meshtastic_MeshPacket()
        packet.from = from
        packet.to = to
        packet.id = id
        packet.xeddsaSigned = signed
        packet.decoded = data
        return packet
    }

    func injectText(
        _ text: String,
        id: UInt32,
        from: UInt32 = PacketTestHarness.sender,
        to: UInt32 = 0xFFFF_FFFF,
        signed: Bool = false,
        bitfield: UInt32? = nil
    ) throws {
        try inject(Self.textPacket(text, id: id, from: from, to: to, signed: signed, bitfield: bitfield))
    }

    /// A NodeDB row as the radio sends it during or after the handshake, without a
    /// public key (a keyed row would write the shared key store).
    func injectNodeRow(_ nodeId: UInt32, signs: Bool) throws {
        var info = Meshtastic_NodeInfo()
        info.num = nodeId
        info.user.id = String(format: "!%08x", nodeId)
        info.user.longName = "Node \(nodeId)"
        info.user.shortName = "N\(nodeId & 0xFF)"
        info.hasXeddsaSigned_p = signs
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.nodeInfo = info
        service.onVirtualFromRadioPayload(try fromRadio.serializedData())
    }

    func channelMessages(id: UInt32) -> [MessageItem] {
        state.allMessages.filter { $0.packetId == id }
    }
}

/// Port of Windows `Fw283FeatureTests` (signed) and `Fw284FollowupTests` (automation bit).
@MainActor
@Suite("Packet markers 🔏 🤖")
struct PacketMarkerTests {
    private let sender = PacketTestHarness.sender

    @Test("A verified signature marks the message and the node")
    func verifiedSignatureMarksMessageAndNode() throws {
        let harness = try PacketTestHarness.make()
        defer { harness.cleanUp() }

        try harness.injectText("plain", id: 0x501)
        #expect(harness.state.node(forId: sender)?.signsPackets == false)
        try harness.injectText("signed", id: 0x502, signed: true)

        let plain = try #require(harness.channelMessages(id: 0x501).first)
        let signed = try #require(harness.channelMessages(id: 0x502).first)
        #expect(plain.isSigned == false)
        #expect(signed.isSigned == true)
        #expect(harness.state.node(forId: sender)?.signsPackets == true)

        // Sticky: a later unsigned packet does not unmark the node.
        try harness.injectText("plain again", id: 0x503)
        #expect(harness.state.node(forId: sender)?.signsPackets == true)
    }

    @Test("The device flag marks a signer and a later row does not unmark it")
    func deviceFlagIsSticky() throws {
        let harness = try PacketTestHarness.make(knownSenders: [])
        defer { harness.cleanUp() }

        try harness.injectNodeRow(sender, signs: true)
        #expect(harness.state.node(forId: sender)?.signsPackets == true)
        try harness.injectNodeRow(sender, signs: false)
        #expect(harness.state.node(forId: sender)?.signsPackets == true)

        try harness.injectNodeRow(0x0000_00B2, signs: false)
        #expect(harness.state.node(forId: 0x0000_00B2)?.signsPackets == false)
    }

    @Test("Automation bit marks the message and survives the database")
    func automationBitMarksMessageAndPersists() async throws {
        let harness = try PacketTestHarness.make()
        defer { harness.cleanUp() }
        let model = TestModelFactory.makeModel()
        let store = MeshCoreDataStore(persistenceController: PersistenceController(managedObjectModel: model, inMemory: true))
        harness.service.coreDataStore = store

        let automation = MeshtasticProtocolService.dataBitfieldAutomation
        try harness.injectText("weather report", id: 101, bitfield: automation | 1)
        try harness.injectText("typed by hand", id: 102, bitfield: 1)   // ok_to_mqtt only
        try harness.injectText("no bitfield at all", id: 103)

        let flags = [UInt32(101), 102, 103].map { harness.channelMessages(id: $0).first?.isAutomated }
        #expect(flags == [true, false, false])

        try await Task.sleep(for: .milliseconds(200))
        let reloaded = AppState()
        _ = store.hydrate(appState: reloaded)
        let rows = [UInt32(101), 102, 103].map { id in reloaded.allMessages.first { $0.packetId == id }?.isAutomated }
        #expect(rows == [true, false, false])
    }

    @Test("Our own text payload never claims automation")
    func ownTextNeverSetsAutomationBit() {
        let plain = MeshtasticProtocolService.makeTextMessageData(text: "hallo")
        let reply = MeshtasticProtocolService.makeTextMessageData(text: "re", replyToPacketId: 42)
        for data in [plain, reply] {
            #expect(data.bitfield & MeshtasticProtocolService.dataBitfieldAutomation == 0)
            #expect(!MeshtasticProtocolService.isAutomated(data))
        }
    }

    @Test("A renumbered signer stays a signer, as a new node or merged into a known one")
    func renumberedSignerStaysSigner() {
        let state = AppState()
        let signer = NodeInfo(id: 0x0A01, nodeId: "!00000a01", shortName: "SIG", longName: "Signer")
        signer.signsPackets = true
        state.upsertNode(signer)
        state.remapNode(from: 0x0A01, to: 0x0B02, name: "Signer", isOwn: false)
        #expect(state.node(forId: 0x0B02)?.signsPackets == true)

        let other = NodeInfo(id: 0x0C03, nodeId: "!00000c03", shortName: "OTH", longName: "Other")
        other.signsPackets = true
        state.upsertNode(other)
        state.upsertNode(NodeInfo(id: 0x0D04, nodeId: "!00000d04", shortName: "NEW", longName: "New"))
        state.remapNode(from: 0x0C03, to: 0x0D04, name: "Other", isOwn: false)
        #expect(state.node(forId: 0x0D04)?.signsPackets == true)
    }

    @Test("An unsigned copy of a signed message keeps the marker")
    func mergeKeepsSignature() throws {
        let state = AppState()
        var signed = MessageItem(
            packetId: 7, time: "", from: "A", fromId: sender, toId: 0xFFFF_FFFF,
            message: "x", channelIndex: 0, channelName: ""
        )
        signed.isSigned = true
        signed.isAutomated = true
        state.appendMessage(signed)
        var copy = signed
        copy.id = UUID()
        copy.isSigned = false
        copy.isAutomated = false
        state.appendMessage(copy)
        let merged = state.allMessages.filter { $0.packetId == 7 }
        #expect(merged.map(\.isSigned) == [true])
        #expect(merged.map(\.isAutomated) == [true])
    }
}
