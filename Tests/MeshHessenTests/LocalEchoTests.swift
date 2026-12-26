import Foundation
import Network
import Testing

import SwiftProtobuf

@testable import MeshHessen

/// Port of Windows `LocalEchoTests` (#100): a phone on the Virtual Node never saw what was
/// typed on the Mac, because the firmware only echoes a client's own packet when it is
/// addressed to the node itself. The protocol service now raises a stamped copy of every
/// sent text and reaction, which the Virtual Node replays to its clients.
@MainActor
@Suite("Local echo to Virtual Node clients")
struct LocalEchoTests {
    private let me = PacketTestHarness.me
    private let peer: UInt32 = 0x0000_0042

    @Test("The echo is a stamped copy and leaves the original alone")
    func echoIsStampedCopy() {
        var data = Meshtastic_Data()
        data.portnum = .textMessageApp
        data.payload = Data("hi".utf8)
        var sent = Meshtastic_MeshPacket()
        sent.to = peer
        sent.id = 77
        sent.hopLimit = 7
        sent.decoded = data
        let now = Date(timeIntervalSince1970: 1_796_637_600)

        let echo = MeshtasticProtocolService.localEcho(of: sent, myNodeId: 0x11, pki: true, now: now)

        #expect(echo.from == 0x11)
        #expect(echo.pkiEncrypted)                 // Android files it in the end-to-end conversation
        #expect(echo.rxTime == 1_796_637_600)
        #expect(echo.id == 77)                     // same id: the phone can match the routing ACKs
        #expect(String(decoding: echo.decoded.payload, as: UTF8.self) == "hi")

        #expect(sent.from == 0)
        #expect(!sent.pkiEncrypted)
        #expect(sent.rxTime == 0)
    }

    @Test("Sending a text raises the echo after the frame went to the radio, exactly once")
    func textEchoFollowsTheRadioWrite() async throws {
        let harness = try PacketTestHarness.make()
        defer { harness.cleanUp() }
        let baseline = harness.connection.written.count
        var echoes: [Meshtastic_MeshPacket] = []
        var writtenAtEcho = -1
        harness.service.onLocalPacketSent = { packet in
            echoes.append(packet)
            writtenAtEcho = harness.connection.written.count
        }

        #expect(await harness.service.sendTextMessage("hallo", channelIndex: 1))

        let written = harness.connection.writtenPackets
        #expect(harness.connection.written.count == baseline + 1)   // the echo never reaches the radio
        let sent = try #require(written.last)
        let echo = try #require(echoes.first)
        #expect(echoes.count == 1)
        #expect(writtenAtEcho == baseline + 1)                     // the ToRadio was out before the echo
        #expect(echo.id == sent.id)
        #expect(echo.channel == 1)
        #expect(echo.from == me)
        #expect(String(decoding: echo.decoded.payload, as: UTF8.self) == "hallo")
        #expect(!echo.pkiEncrypted)                                // broadcast: channel key
        #expect(echo.rxTime != 0)
    }

    @Test("A DM to a peer with a known key is echoed as PKI")
    func dmEchoCarriesPki() async throws {
        let harness = try PacketTestHarness.make(knownSenders: [])
        defer { harness.cleanUp() }
        harness.service.nodeKeyService.checkAndUpdate(
            nodeId: peer, shortName: "BOB", longName: "Bob", publicKey: Data(repeating: 7, count: 32)
        )
        // Firmware with add_contact, so the contact push does not wait for a session key.
        var metadata = Meshtastic_DeviceMetadata()
        metadata.firmwareVersion = "2.7.14"
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.metadata = metadata
        harness.service.onVirtualFromRadioPayload(try fromRadio.serializedData())
        var echoes: [Meshtastic_MeshPacket] = []
        harness.service.onLocalPacketSent = { echoes.append($0) }

        await harness.service.sendTextMessage("geheim", toNodeId: peer)

        let echo = try #require(echoes.first)
        #expect(echoes.count == 1)
        #expect(echo.to == peer)
        #expect(echo.pkiEncrypted)
    }

    @Test("Reactions are echoed too")
    func reactionsAreEchoed() async throws {
        let harness = try PacketTestHarness.make()
        defer { harness.cleanUp() }
        var echoes: [Meshtastic_MeshPacket] = []
        harness.service.onLocalPacketSent = { echoes.append($0) }

        await harness.service.sendEmojiReaction("👍", toPacketId: 123)

        let echo = try #require(echoes.first)
        #expect(echoes.count == 1)
        #expect(echo.decoded.emoji == 1)
        #expect(echo.decoded.replyID == 123)
        #expect(String(decoding: echo.decoded.payload, as: UTF8.self) == "👍")
        #expect(!echo.pkiEncrypted)
    }

    @Test("A send that fails to reach the radio raises no echo")
    func failedSendRaisesNoEcho() async throws {
        let harness = try PacketTestHarness.make()
        defer { harness.cleanUp() }
        harness.service.connectionService = nil
        var echoes: [Meshtastic_MeshPacket] = []
        harness.service.onLocalPacketSent = { echoes.append($0) }

        #expect(await harness.service.sendTextMessage("niemand hört") == false)
        #expect(await harness.service.sendSOSAlert() == false)
        await harness.service.sendEmojiReaction("👍", toPacketId: 5)

        #expect(echoes.isEmpty)
    }

    @Test("An MQTT message too large for the radio is refused instead of framed")
    func oversizedMqttMessageIsRefused() async throws {
        let harness = try PacketTestHarness.make()
        defer { harness.cleanUp() }
        let baseline = harness.connection.written.count
        var message = Meshtastic_MqttClientProxyMessage()
        message.topic = "msh/EU_868/2/e/LongFast/!00000042"
        message.data = Data(repeating: 1, count: 70_000)

        #expect(await harness.service.sendMqttProxyMessage(message) == false)
        #expect(harness.connection.written.count == baseline)

        message.data = Data(repeating: 1, count: 200)
        #expect(await harness.service.sendMqttProxyMessage(message))
        #expect(harness.connection.written.count == baseline + 1)
    }

    // MARK: - Virtual Node

    @Test("The Virtual Node frames the echo as a FromRadio packet")
    func echoFrameDecodes() throws {
        var packet = Meshtastic_MeshPacket()
        packet.from = me
        packet.id = 99
        let frame = try VirtualNodeService.localEchoFrame(packet)
        let fromRadio = try Meshtastic_FromRadio(serializedBytes: MeshtasticStreamFrameCodec.payload(from: frame))
        #expect(fromRadio.packet == packet)
    }

    @Test("A connected app receives the echo; the replay cache and local handler are untouched")
    func connectedClientReceivesEcho() async throws {
        let service = VirtualNodeService()
        let localPackets = LockedCounter()
        await service.setLocalPacketHandler { _ in localPackets.increment() }

        var started = false
        var port: UInt16 = 0
        for _ in 0..<5 where !started {
            port = UInt16.random(in: 40_000...60_000)
            do {
                try await service.start(configuration: .init(port: port, pacingMilliseconds: 0))
                started = true
            } catch {
                continue
            }
        }
        try #require(started)
        defer { Task { await service.stop() } }

        let client = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        client.start(queue: DispatchQueue(label: "LocalEchoTests.client"))
        defer { client.cancel() }
        // Bounded wait: a missed connect fails this test instead of hanging the suite.
        for _ in 0..<300 where await service.connectedClients().isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await service.connectedClients().count == 1)

        let before = await service.cacheSnapshot()
        var packet = Meshtastic_MeshPacket()
        packet.from = me
        packet.id = 4242
        packet.decoded.portnum = .textMessageApp
        packet.decoded.payload = Data("vom Mac".utf8)
        await service.broadcastLocalEcho(packet)

        let received = try await Self.receive(on: client, count: VirtualNodeService.localEchoFrame(packet).count)
        let fromRadio = try Meshtastic_FromRadio(serializedBytes: MeshtasticStreamFrameCodec.payload(from: received))
        #expect(fromRadio.packet.id == 4242)
        #expect(String(decoding: fromRadio.packet.decoded.payload, as: UTF8.self) == "vom Mac")
        #expect(await service.cacheSnapshot() == before)
        #expect(localPackets.value == 0)
    }

    @Test("A stopped Virtual Node ignores the echo")
    func stoppedServiceIgnoresEcho() async {
        let service = VirtualNodeService()
        let before = await service.cacheSnapshot()
        await service.broadcastLocalEcho(Meshtastic_MeshPacket())
        #expect(await service.isRunning == false)
        #expect(await service.cacheSnapshot() == before)
    }

    nonisolated private static func receive(on connection: NWConnection, count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: data ?? Data())
                }
            }
        }
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock(); defer { lock.unlock() }
        count += 1
    }
}
