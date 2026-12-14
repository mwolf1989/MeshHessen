import Foundation
import Testing

import SwiftProtobuf

@testable import MeshHessen

/// Port of Windows `Fw284FollowupTests` (Store & Forward replays and text dedup).
@MainActor
@Suite("Store & Forward replays")
struct StoreForwardReplayTests {
    private let sender = PacketTestHarness.sender
    private let router: UInt32 = 0x0000_00C3
    private let me = PacketTestHarness.me

    /// A history entry as a router replays it: STORE_FORWARD_APP from the original
    /// sender, addressed to us under a fresh header id.
    private func replay(
        from: UInt32,
        headerId: UInt32,
        originalId: UInt32,
        _ text: String,
        broadcast: Bool = true
    ) throws -> Meshtastic_MeshPacket {
        var storeForward = Meshtastic_StoreAndForward()
        storeForward.rr = broadcast ? .routerTextBroadcast : .routerTextDirect
        storeForward.text = Data(text.utf8)
        storeForward.originalID = originalId
        var data = Meshtastic_Data()
        data.portnum = .storeForwardApp
        data.payload = try storeForward.serializedData()
        var packet = Meshtastic_MeshPacket()
        packet.from = from
        packet.to = me
        packet.id = headerId
        packet.decoded = data
        return packet
    }

    private func replayed(_ packet: Meshtastic_MeshPacket) throws -> Meshtastic_MeshPacket? {
        let storeForward = try Meshtastic_StoreAndForward(serializedBytes: packet.decoded.payload)
        return MeshtasticProtocolService.replayedText(packet: packet, data: packet.decoded, storeForward: storeForward)
    }

    @Test("A replayed history entry becomes the text packet it was")
    func replayBecomesTextPacket() throws {
        let broadcast = try replay(from: sender, headerId: 900, originalId: 501, "hello mesh")
        let text = try #require(try replayed(broadcast))
        #expect(text.decoded.portnum == .textMessageApp)
        #expect(String(decoding: text.decoded.payload, as: UTF8.self) == "hello mesh")
        #expect(text.to == 0xFFFF_FFFF)   // the router addressed the replay to us
        #expect(text.id == 501)
        #expect(text.from == sender)
        #expect(broadcast.id == 900)      // the original packet is left alone

        let direct = try replay(from: sender, headerId: 901, originalId: 0, "just for you", broadcast: false)
        let dm = try #require(try replayed(direct))
        #expect(dm.to == me)
        #expect(dm.id == 901)             // older router: no original_id

        var heartbeat = Meshtastic_StoreAndForward()
        heartbeat.rr = .routerHeartbeat
        heartbeat.heartbeat.period = 900
        #expect(MeshtasticProtocolService.replayedText(packet: direct, data: direct.decoded, storeForward: heartbeat) == nil)

        var textWithWrongKind = Meshtastic_StoreAndForward()
        textWithWrongKind.rr = .routerHistory
        textWithWrongKind.text = Data("x".utf8)
        #expect(MeshtasticProtocolService.replayedText(packet: direct, data: direct.decoded, storeForward: textWithWrongKind) == nil)
    }

    @Test("A replay of a message heard live is not shown twice")
    func replayOfLiveMessageShowsOnce() throws {
        let harness = try PacketTestHarness.make(knownSenders: [sender, router])
        defer { harness.cleanUp() }

        try harness.injectText("heard live", id: 501)
        try harness.inject(replay(from: sender, headerId: 900, originalId: 501, "heard live"))
        #expect(harness.channelMessages(id: 501).count == 1)
        #expect(harness.state.allMessages.count == 1)

        try harness.inject(replay(from: sender, headerId: 901, originalId: 502, "missed while away"))
        try harness.inject(replay(from: sender, headerId: 902, originalId: 502, "missed while away"))   // asked twice
        #expect(harness.state.allMessages.count == 2)
        let missed = try #require(harness.channelMessages(id: 502).first)
        #expect(missed.message == "missed while away")
        #expect(missed.toId == 0xFFFF_FFFF)
        #expect(missed.fromId == sender)
        #expect(harness.channelMessages(id: 901).isEmpty)

        // The same id from another sender is another message.
        try harness.injectText("same id, other node", id: 501, from: router)
        #expect(harness.state.allMessages.count == 3)

        // A router heartbeat is no message.
        var heartbeat = Meshtastic_StoreAndForward()
        heartbeat.rr = .routerHeartbeat
        var data = Meshtastic_Data()
        data.portnum = .storeForwardApp
        data.payload = try heartbeat.serializedData()
        var packet = Meshtastic_MeshPacket()
        packet.from = router
        packet.to = 0xFFFF_FFFF
        packet.id = 950
        packet.decoded = data
        try harness.inject(packet)
        #expect(harness.state.allMessages.count == 3)
    }

    @Test("A direct replay lands in the DM conversation")
    func directReplayLandsInDM() throws {
        let harness = try PacketTestHarness.make()
        defer { harness.cleanUp() }

        try harness.inject(replay(from: sender, headerId: 910, originalId: 610, "for you", broadcast: false))
        let messages = harness.state.dmConversations[sender]?.messages ?? []
        #expect(messages.map(\.packetId) == [610])
        #expect(harness.state.allMessages.isEmpty)
    }

    @Test("A replay already in the message history is not appended again")
    func replayAlreadyStoredIsDropped() throws {
        let harness = try PacketTestHarness.make()
        defer { harness.cleanUp() }
        let store = MeshCoreDataStore(persistenceController: PersistenceController(
            managedObjectModel: TestModelFactory.makeModel(),
            inMemory: true
        ))
        harness.service.coreDataStore = store

        // Stored in an earlier session (this service has never seen the packet).
        store.upsertMessage(
            MessageItem(packetId: 701, time: "", from: "Node", fromId: sender, toId: 0xFFFF_FFFF,
                        message: "from yesterday", channelIndex: 0, channelName: ""),
            isDirect: false,
            partnerNodeId: nil
        )
        #expect(store.messageExists(packetId: 701, senderId: sender, context: .channel(0)))

        try harness.inject(replay(from: sender, headerId: 920, originalId: 701, "from yesterday"))
        #expect(harness.state.allMessages.isEmpty)

        // A replay the history does not know yet is shown.
        try harness.inject(replay(from: sender, headerId: 921, originalId: 702, "new to us"))
        #expect(harness.channelMessages(id: 702).count == 1)
    }

    @Test("The seen-text set ignores id 0 and forgets the oldest beyond its capacity")
    func seenTextKeysCapacity() {
        var seen = SeenTextKeys(capacity: 2)
        let steps: [(from: UInt32, id: UInt32)] = [
            (1, 0), (1, 0),   // "no id" is never a duplicate
            (1, 10), (1, 10),
            (2, 10),          // same id, other sender
            (3, 10),          // evicts (1, 10)
            (1, 10),
        ]
        var results: [Bool] = []
        for step in steps {
            results.append(seen.noteFirstSeen(from: step.from, id: step.id))
        }
        #expect(results == [true, true, true, false, true, true, true])
        #expect(seen.count == 2)
        #expect(SeenTextKeys().capacity == 2048)
    }
}
