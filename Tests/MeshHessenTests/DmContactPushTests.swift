import Foundation
import Testing

import SwiftProtobuf

@testable import MeshHessen

/// Port of Windows `DmContactPushTests`: before a DM our own node gets the recipient's
/// contact (firmware 2.7.12+) or a favourite (older firmware).
@MainActor
@Suite("DM contact push")
struct DmContactPushTests {
    private static let dest: UInt32 = 0x0000_abcd
    private static let key = Data((0..<32).map { UInt8($0 + 1) })

    @MainActor
    private struct Harness {
        let base: RemoteAdminHarness
        let keyFile: URL

        var service: MeshtasticProtocolService { base.service }
        var connection: RecordingConnection { base.connection }

        func cleanUp() {
            base.cleanUp()
            try? FileManager.default.removeItem(at: keyFile.deletingLastPathComponent())
        }

        /// Packets written since `baseline` (Windows `SentSince`).
        func packets(since baseline: Int) -> [Meshtastic_MeshPacket] {
            connection.written.dropFirst(baseline).compactMap { toRadio in
                if case .packet(let packet)? = toRadio.payloadVariant { return packet }
                return nil
            }
        }
    }

    private func makeHarness(firmware: String?, storeKey: Bool) throws -> Harness {
        let base = RemoteAdminHarness.make()
        let keyFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-DmContact-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("node_keys.csv")
        let keys = NodeKeyService(csvURL: keyFile, policyProvider: { .warn })
        if storeKey {
            keys.checkAndUpdate(nodeId: Self.dest, shortName: "BOB", longName: "Bob im Taunus", publicKey: Self.key)
        }
        base.service.nodeKeyService = keys
        try base.setMyNode()
        if let firmware {
            var metadata = Meshtastic_DeviceMetadata()
            metadata.firmwareVersion = firmware
            var fromRadio = Meshtastic_FromRadio()
            fromRadio.metadata = metadata
            base.service.onVirtualFromRadioPayload(try fromRadio.serializedData())
        }
        return Harness(base: base, keyFile: keyFile)
    }

    private static func isText(_ packet: Meshtastic_MeshPacket) -> Bool {
        guard case .decoded(let data)? = packet.payloadVariant else { return false }
        return data.portnum == .textMessageApp
    }

    @Test("Firmware 2.7.14 with a known key pushes add_contact to our node first, once")
    func currentFirmwarePushesContact() async throws {
        let harness = try makeHarness(firmware: "2.7.14.abcdef", storeKey: true)
        defer { harness.cleanUp() }

        let baseline = harness.connection.written.count
        await harness.service.sendTextMessage("Hallo", toNodeId: Self.dest)
        let sent = harness.packets(since: baseline)

        #expect(sent.count == 2)
        let first = try #require(sent.first)
        #expect(first.to == RemoteAdminHarness.me)
        let admin = try #require(RemoteAdminHarness.admin(in: first))
        guard case .addContact(let contact)? = admin.payloadVariant else {
            Issue.record("expected add_contact, got \(String(describing: admin.payloadVariant))")
            return
        }
        #expect(contact.nodeNum == Self.dest)
        #expect(contact.user.publicKey == Self.key)
        #expect(contact.user.publicKey.count == 32)
        #expect(contact.user.longName == "Bob im Taunus")
        #expect(contact.user.shortName == "BOB")
        #expect(contact.user.id == "!0000abcd")
        #expect(sent.count > 1 && Self.isText(sent[1]) && sent[1].to == Self.dest)

        let secondBaseline = harness.connection.written.count
        await harness.service.sendTextMessage("Nochmal", toNodeId: Self.dest)
        let second = harness.packets(since: secondBaseline)
        #expect(second.count == 1)
        #expect(second.first.map(Self.isText) == true)
    }

    @Test("Without a known key only the text goes out")
    func noKeySendsOnlyText() async throws {
        let harness = try makeHarness(firmware: "2.7.14", storeKey: false)
        defer { harness.cleanUp() }

        let baseline = harness.connection.written.count
        await harness.service.sendTextMessage("Hallo", toNodeId: Self.dest)
        let sent = harness.packets(since: baseline)

        #expect(sent.count == 1)
        #expect(sent.first.map(Self.isText) == true)
    }

    @Test("Firmware 2.6.11 favourites the node before the text instead")
    func oldFirmwareFavourites() async throws {
        let harness = try makeHarness(firmware: "2.6.11", storeKey: true)
        defer { harness.cleanUp() }
        try harness.base.inject(sessionKey: Data([1, 2, 3, 4]), from: RemoteAdminHarness.me, requestID: 1)

        let baseline = harness.connection.written.count
        await harness.service.sendTextMessage("Hallo", toNodeId: Self.dest)
        let sent = harness.packets(since: baseline)

        #expect(sent.count == 2)
        let admin = try #require(sent.first.flatMap(RemoteAdminHarness.admin(in:)))
        #expect(admin.setFavoriteNode == Self.dest)
        #expect(sent.count > 1 && Self.isText(sent[1]))
    }

    @Test("A broadcast pushes nothing")
    func broadcastPushesNothing() async throws {
        let harness = try makeHarness(firmware: "2.7.14", storeKey: true)
        defer { harness.cleanUp() }

        let baseline = harness.connection.written.count
        await harness.service.sendTextMessage("Hallo an alle")
        let sent = harness.packets(since: baseline)

        #expect(sent.count == 1)
        #expect(sent.first.map(Self.isText) == true)
    }

    @Test("The routing ACK for the add_contact packet leaves the DM bubble alone")
    func addContactAckDoesNotTouchBubble() async throws {
        let harness = try makeHarness(firmware: "2.7.14", storeKey: true)
        defer { harness.cleanUp() }

        let baseline = harness.connection.written.count
        await harness.service.sendTextMessage("Hallo", toNodeId: Self.dest)
        let sent = harness.packets(since: baseline)
        let contactPacket = try #require(sent.first)
        #expect(RemoteAdminHarness.admin(in: contactPacket) != nil)

        try harness.base.inject(routingFrom: RemoteAdminHarness.me, requestID: contactPacket.id, error: .none)

        let bubble = harness.base.state.dmConversations[Self.dest]?.messages.first
        #expect(bubble?.deliveryState == .pending)
    }

    // MARK: - sharedContact

    @Test("Contact names: live node, then key store, then placeholder")
    func contactNames() {
        let id: UInt32 = 0x1234_5678
        let live = NodeInfo(id: id, nodeId: "!12345678", shortName: "LIVE", longName: "Live Name")
        let fromLive = MeshtasticProtocolService.sharedContact(
            nodeId: id, node: live, storedNames: ("KEY", "Key Name"), publicKey: Self.key
        )
        #expect(fromLive?.user.longName == "Live Name")
        #expect(fromLive?.user.shortName == "LIVE")

        let unnamed = NodeInfo(id: id, nodeId: "!12345678", shortName: "", longName: "")
        let fromStore = MeshtasticProtocolService.sharedContact(
            nodeId: id, node: unnamed, storedNames: ("KEY", "Key Name"), publicKey: Self.key
        )
        #expect(fromStore?.user.longName == "Key Name")
        #expect(fromStore?.user.shortName == "KEY")

        let placeholder = MeshtasticProtocolService.sharedContact(
            nodeId: id, node: nil, storedNames: nil, publicKey: Self.key
        )
        #expect(placeholder?.user.longName == NodeInfo.placeholderName(for: id))
        #expect(placeholder?.user.shortName == "5678")
        #expect(placeholder?.nodeNum == id)
    }

    @Test("A contact needs exactly a 32-byte key; the live node's key is the fallback")
    func contactKeyRule() {
        let id: UInt32 = 0x42
        #expect(MeshtasticProtocolService.sharedContact(nodeId: id, node: nil, storedNames: nil, publicKey: nil) == nil)
        #expect(MeshtasticProtocolService.sharedContact(
            nodeId: id, node: nil, storedNames: nil, publicKey: Data(repeating: 1, count: 31)
        ) == nil)
        #expect(MeshtasticProtocolService.sharedContact(
            nodeId: id, node: nil, storedNames: nil, publicKey: Data(repeating: 1, count: 33)
        ) == nil)

        let live = NodeInfo(id: id, nodeId: "!00000042", shortName: "N", longName: "Node")
        live.publicKey = Self.key
        let contact = MeshtasticProtocolService.sharedContact(nodeId: id, node: live, storedNames: nil, publicKey: nil)
        #expect(contact?.user.publicKey == Self.key)
    }
}
