import CoreData
import Foundation
import Testing

import SwiftProtobuf

@testable import MeshHessen

/// Port of Windows `DeliveryStateTests`: Android's ACK/NAK rules with the
/// "forwarded" state and the relay's transport.
@Suite("Delivery state – applyDelivery")
struct DeliveryStateTests {
    static let me: UInt32 = 0x11
    static let peer: UInt32 = 0x42
    static let relayer: UInt32 = 0x99

    static func dm(state: MessageDeliveryState = .pending) -> MessageItem {
        MessageItem(
            packetId: 7, time: "12:00", from: "Me", fromId: me, toId: peer,
            message: "Hi", channelIndex: 0, channelName: "", deliveryState: state
        )
    }

    static func broadcast() -> MessageItem {
        MessageItem(
            packetId: 8, time: "12:00", from: "Me", fromId: me, toId: 0xFFFF_FFFF,
            message: "Hi all", channelIndex: 0, channelName: "Primary", deliveryState: .pending
        )
    }

    static func ack(from: UInt32, relay: UInt32 = 0, bearer: RelayBearer = .unknown) -> DeliveryEvent {
        DeliveryEvent(fromId: from, error: .none, relayNode: relay, bearer: bearer)
    }

    static func nak(_ error: RoutingError, from: UInt32 = me) -> DeliveryEvent {
        DeliveryEvent(fromId: from, error: error)
    }

    @Test("Relay ACK forwards, the receipt delivers, nothing flips a receipt back")
    func relayThenReceipt() {
        var message = Self.dm()
        let applied1 = message.applyDelivery(Self.ack(from: Self.me, relay: 0x5a), myNodeId: Self.me)
        #expect(applied1)
        #expect(message.deliveryState == .forwarded)
        #expect(message.relayNode == 0x5a)

        let applied2 = message.applyDelivery(Self.ack(from: Self.peer), myNodeId: Self.me)
        #expect(applied2)
        #expect(message.deliveryState == .acknowledged)

        let applied3 = message.applyDelivery(Self.nak(.maxRetransmit), myNodeId: Self.me)
        #expect(!applied3)
        let applied4 = message.applyDelivery(Self.nak(.noRoute), myNodeId: Self.me)
        #expect(!applied4)
        let applied5 = message.applyDelivery(Self.ack(from: Self.me, relay: 0x11), myNodeId: Self.me)
        #expect(!applied5)
        #expect(message.deliveryState == .acknowledged)
        #expect(message.relayNode == 0x5a)
    }

    @Test("A NAK other than MAX_RETRANSMIT after a relay ACK fails the message")
    func otherNakAfterRelayFails() {
        var message = Self.dm()
        message.applyDelivery(Self.ack(from: Self.me, relay: 0x5a), myNodeId: Self.me)
        let applied6 = message.applyDelivery(Self.nak(.pkiUnknownPubkey, from: Self.peer), myNodeId: Self.me)
        #expect(applied6)
        #expect(message.deliveryState == .failed(RoutingError.pkiUnknownPubkey.describe))
    }

    @Test("MAX_RETRANSMIT after forwarded is ignored")
    func maxRetransmitAfterForwardedIgnored() {
        var message = Self.dm()
        message.applyDelivery(Self.ack(from: Self.me, relay: 0x5a, bearer: .mqtt), myNodeId: Self.me)
        let applied7 = message.applyDelivery(Self.nak(.maxRetransmit), myNodeId: Self.me)
        #expect(!applied7)
        #expect(message.deliveryState == .forwarded)
    }

    @Test("MAX_RETRANSMIT without any ACK fails")
    func maxRetransmitWithoutAckFails() {
        var message = Self.dm()
        let applied8 = message.applyDelivery(Self.nak(.maxRetransmit), myNodeId: Self.me)
        #expect(applied8)
        #expect(message.deliveryState == .failed(RoutingError.maxRetransmit.describe))
        if case .failed(let reason) = message.deliveryState {
            #expect(reason.contains("[MAX_RETRANSMIT]"))
        }
    }

    @Test("A broadcast is delivered by any ACK")
    func broadcastDeliveredByAnyAck() {
        var message = Self.broadcast()
        let applied9 = message.applyDelivery(Self.ack(from: Self.me, relay: 0x5a), myNodeId: Self.me)
        #expect(applied9)
        #expect(message.deliveryState == .acknowledged)

        var other = Self.broadcast()
        other.applyDelivery(Self.ack(from: Self.relayer), myNodeId: Self.me)
        #expect(other.deliveryState == .acknowledged)
    }

    @Test("A DM's receipt records no bearer; a broadcast's ACK does")
    func receiptRecordsNoBearer() {
        var message = Self.dm()
        message.applyDelivery(Self.ack(from: Self.peer, relay: 0x5a, bearer: .lora), myNodeId: Self.me)
        #expect(message.deliveryState == .acknowledged)
        #expect(message.relayBearer == .unknown)
        #expect(message.relayNode == 0)

        var broadcast = Self.broadcast()
        broadcast.applyDelivery(Self.ack(from: Self.me, bearer: .mqtt), myNodeId: Self.me)
        #expect(broadcast.relayBearer == .mqtt)
    }

    @Test("LoRa wins over MQTT; an unknown bearer changes nothing")
    func loraWins() {
        var message = Self.dm()
        message.applyDelivery(Self.ack(from: Self.me, bearer: .mqtt), myNodeId: Self.me)
        #expect(message.relayBearer == .mqtt)
        message.applyDelivery(Self.ack(from: Self.me, bearer: .unknown), myNodeId: Self.me)
        #expect(message.relayBearer == .mqtt)
        message.applyDelivery(Self.ack(from: Self.me, bearer: .lora), myNodeId: Self.me)
        #expect(message.relayBearer == .lora)
        message.applyDelivery(Self.ack(from: Self.me, bearer: .udp), myNodeId: Self.me)
        #expect(message.relayBearer == .lora)
        #expect(message.deliveryState == .forwarded)
    }

    @Test("Transport mechanism maps to the relay bearer")
    func transportMapping() {
        #expect(RelayBearer(.transportLora) == .lora)
        #expect(RelayBearer(.transportLoraAlt1) == .lora)
        #expect(RelayBearer(.transportLoraAlt2) == .lora)
        #expect(RelayBearer(.transportLoraAlt3) == .lora)
        #expect(RelayBearer(.transportMqtt) == .mqtt)
        #expect(RelayBearer(.transportMulticastUdp) == .udp)
        #expect(RelayBearer(.transportUnicastUdp) == .udp)
        #expect(RelayBearer(.transportInternal) == .unknown)
        #expect(RelayBearer(.transportApi) == .unknown)
    }

    @Test("Incoming messages ignore delivery updates")
    func incomingIgnored() {
        var incoming = MessageItem(
            packetId: 7, time: "12:00", from: "Peer", fromId: Self.peer, toId: Self.me,
            message: "Hi", channelIndex: 0, channelName: ""
        )
        let applied10 = incoming.applyDelivery(Self.ack(from: Self.me), myNodeId: Self.me)
        #expect(!applied10)
        let applied11 = incoming.applyDelivery(Self.nak(.noRoute), myNodeId: Self.me)
        #expect(!applied11)
        #expect(incoming.deliveryState == .none)
    }

    @Test("A late receipt recovers a failed message")
    func lateReceiptRecovers() {
        var message = Self.dm(state: .failed("Not connected"))
        let applied12 = message.applyDelivery(Self.ack(from: Self.peer), myNodeId: Self.me)
        #expect(applied12)
        #expect(message.deliveryState == .acknowledged)
    }

    @Test("merging: forwarded gives way only to acknowledged or failed")
    func mergingForwarded() {
        #expect(MessageDeliveryState.forwarded.merging(.pending) == .forwarded)
        #expect(MessageDeliveryState.forwarded.merging(.none) == .forwarded)
        #expect(MessageDeliveryState.forwarded.merging(.acknowledged) == .acknowledged)
        #expect(MessageDeliveryState.forwarded.merging(.failed("x")) == .failed("x"))
        #expect(MessageDeliveryState.pending.merging(.forwarded) == .forwarded)
        #expect(MessageDeliveryState.acknowledged.merging(.forwarded) == .acknowledged)
        #expect(MessageDeliveryState.failed("x").merging(.forwarded) == .failed("x"))
    }

    @Test("Forwarded tooltip names the relay byte and the bearer")
    func forwardedHelp() {
        let plain = DeliveryStateLabel.forwardedHelp(relayNode: 0, bearer: .unknown)
        #expect(!plain.contains("(…"))
        #expect(!plain.contains(" · "))
        let full = DeliveryStateLabel.forwardedHelp(relayNode: 0x5a, bearer: .mqtt)
        #expect(full.hasPrefix(plain))
        #expect(full.contains("(…5a)"))
        #expect(full.contains(" · "))
    }
}

// MARK: - Protocol and persistence wiring

@MainActor
@Suite("Delivery state – protocol wiring")
struct DeliveryStateWiringTests {
    private static let me = RemoteAdminHarness.me
    private static let peer: UInt32 = 0x0000_0042

    private func injectRouting(
        _ harness: RemoteAdminHarness,
        from source: UInt32,
        requestID: UInt32,
        error: Meshtastic_Routing.Error = .none,
        relayNode: UInt32 = 0,
        transport: Meshtastic_MeshPacket.TransportMechanism = .transportInternal
    ) throws {
        var routing = Meshtastic_Routing()
        routing.errorReason = error
        var data = Meshtastic_Data()
        data.portnum = .routingApp
        data.requestID = requestID
        data.payload = try routing.serializedData()
        var packet = Meshtastic_MeshPacket()
        packet.from = source
        packet.to = Self.me
        packet.id = UInt32.random(in: 1..<UInt32(Int32.max))
        packet.decoded = data
        packet.relayNode = relayNode
        packet.transportMechanism = transport
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.packet = packet
        harness.service.onVirtualFromRadioPayload(try fromRadio.serializedData())
    }

    private func ownDM(packetId: UInt32) -> MessageItem {
        MessageItem(
            packetId: packetId, time: "12:00", from: "Me", fromId: Self.me, toId: Self.peer,
            message: "Hallo", channelIndex: 0, channelName: "", deliveryState: .pending
        )
    }

    @Test("Our node's relay ACK forwards a DM, the addressee's ACK delivers it")
    func relayThenReceipt() throws {
        let harness = RemoteAdminHarness.make(withConnection: false)
        defer { harness.cleanUp() }
        try harness.setMyNode()
        harness.state.addOrUpdateDM(ownDM(packetId: 4711), myNodeId: Self.me)

        try injectRouting(harness, from: Self.me, requestID: 4711, relayNode: 0x5a, transport: .transportLora)
        var bubble = try #require(harness.state.dmConversations[Self.peer]?.messages.first)
        #expect(bubble.deliveryState == .forwarded)
        #expect(bubble.relayNode == 0x5a)
        #expect(bubble.relayBearer == .lora)

        try injectRouting(harness, from: Self.me, requestID: 4711, error: .maxRetransmit)
        bubble = try #require(harness.state.dmConversations[Self.peer]?.messages.first)
        #expect(bubble.deliveryState == .forwarded)

        try injectRouting(harness, from: Self.peer, requestID: 4711)
        bubble = try #require(harness.state.dmConversations[Self.peer]?.messages.first)
        #expect(bubble.deliveryState == .acknowledged)
    }

    @Test("A routing answer for someone else's message with the same id changes nothing")
    func foreignPacketIdIgnored() throws {
        let harness = RemoteAdminHarness.make(withConnection: false)
        defer { harness.cleanUp() }
        try harness.setMyNode()
        let foreign = MessageItem(
            packetId: 4711, time: "12:00", from: "Peer", fromId: Self.peer, toId: Self.me,
            message: "Hi", channelIndex: 0, channelName: ""
        )
        harness.state.addOrUpdateDM(foreign, myNodeId: Self.me)

        try injectRouting(harness, from: Self.me, requestID: 4711, error: .noRoute)
        let bubble = try #require(harness.state.dmConversations[Self.peer]?.messages.first)
        #expect(bubble.deliveryState == .none)
    }

    @Test("\"forwarded\" survives Core Data and a later receipt uses the row's toId")
    func forwardedPersists() async throws {
        let persistence = PersistenceController(managedObjectModel: TestModelFactory.makeModel(), inMemory: true)
        let store = MeshCoreDataStore(persistenceController: persistence)
        store.upsertMessage(ownDM(packetId: 900), isDirect: true, partnerNodeId: Self.peer, partnerName: "Peer")
        try await Task.sleep(for: .milliseconds(200))

        store.updateDeliveryState(
            requestId: 900,
            event: DeliveryEvent(fromId: Self.me, error: .none, relayNode: 0x5a, bearer: .lora),
            myNodeId: Self.me,
            storageContext: .directMessage(partnerNodeId: Self.peer)
        )
        try await Task.sleep(for: .milliseconds(200))
        var page = store.fetchDirectMessagePage(partnerNodeId: Self.peer)
        #expect(page.messages.first?.deliveryState == .forwarded)

        store.updateDeliveryState(
            requestId: 900,
            event: DeliveryEvent(fromId: Self.me, error: .maxRetransmit),
            myNodeId: Self.me
        )
        try await Task.sleep(for: .milliseconds(200))
        page = store.fetchDirectMessagePage(partnerNodeId: Self.peer)
        #expect(page.messages.first?.deliveryState == .forwarded)

        store.updateDeliveryState(
            requestId: 900,
            event: DeliveryEvent(fromId: Self.peer, error: .none),
            myNodeId: Self.me
        )
        try await Task.sleep(for: .milliseconds(200))
        page = store.fetchDirectMessagePage(partnerNodeId: Self.peer)
        #expect(page.messages.first?.deliveryState == .acknowledged)
    }
}
