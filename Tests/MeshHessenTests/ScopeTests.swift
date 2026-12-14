import Foundation
import Testing

@testable import MeshHessen

// Funk-Echo situation map ("Lagebild"): packet observations fed to it, the fixed-scale
// projection, the phosphor mapping and the scope's live decisions (ported from the Windows
// client's ScopeTests).

private let scopeMe: UInt32 = 0x75FB_6BAA
private let scopePeer: UInt32 = 0x9C94_2A1D
private let scopeR1: UInt32 = 0x1111_1111
private let scopeR2: UInt32 = 0x2222_2222

private func scopePacket(
    from: UInt32,
    to: UInt32,
    port: Meshtastic_PortNum,
    payload: Data = Data(),
    wantResponse: Bool = false,
    requestId: UInt32 = 0,
    hopStart: UInt32 = 3,
    hopLimit: UInt32 = 3
) -> Meshtastic_MeshPacket {
    var data = Meshtastic_Data()
    data.portnum = port
    data.payload = payload
    data.wantResponse = wantResponse
    data.requestID = requestId
    var packet = Meshtastic_MeshPacket()
    packet.from = from
    packet.to = to
    packet.id = 42
    packet.hopStart = hopStart
    packet.hopLimit = hopLimit
    packet.decoded = data
    return packet
}

@Suite("Scope packet observation")
struct PacketObservationTests {
    @Test("A text message observation carries hops and addressing")
    func textMessage() throws {
        let obs = try #require(PacketObservation.from(
            scopePacket(from: scopePeer, to: 0xFFFF_FFFF, port: .textMessageApp, hopStart: 3, hopLimit: 1),
            now: Date()
        ))
        #expect(obs.fromId == scopePeer)
        #expect(obs.isBroadcast)
        #expect(obs.hops == 2)
        #expect(!obs.isTraceroute)
        #expect(!obs.isRequest(to: scopeMe))
        #expect(obs.route == nil)
    }

    @Test("A traceroute request lists the relays so far and counts as a request to us")
    func tracerouteRequest() throws {
        var discovery = Meshtastic_RouteDiscovery()
        discovery.route = [scopeR1, scopeR2]
        let obs = try #require(PacketObservation.from(
            scopePacket(
                from: scopePeer, to: scopeMe, port: .tracerouteApp,
                payload: try discovery.serializedData(), wantResponse: true
            ),
            now: Date()
        ))
        #expect(obs.isTraceroute)
        #expect(!obs.isReply)
        #expect(obs.isRequest(to: scopeMe))
        #expect(obs.route == [scopeR1, scopeR2])
        #expect(obs.routeBack == nil)
    }

    @Test("A traceroute reply lists both legs and is no request")
    func tracerouteReply() throws {
        var discovery = Meshtastic_RouteDiscovery()
        discovery.route = [scopeR1]
        discovery.routeBack = [scopeR2]
        discovery.snrTowards = [10, 20]
        discovery.snrBack = [5, 6]
        let obs = try #require(PacketObservation.from(
            scopePacket(
                from: scopePeer, to: scopeMe, port: .tracerouteApp,
                payload: try discovery.serializedData(), requestId: 77
            ),
            now: Date()
        ))
        #expect(obs.isReply)
        #expect(!obs.isRequest(to: scopeMe))
        #expect(obs.route == [scopeR1])
        #expect(obs.routeBack == [scopeR2])
    }

    @Test("An admin packet to us is a request even without want_response")
    func adminRequest() throws {
        let obs = try #require(PacketObservation.from(
            scopePacket(from: scopePeer, to: scopeMe, port: .adminApp),
            now: Date()
        ))
        #expect(obs.isRequest(to: scopeMe))
        #expect(!obs.isRequest(to: 0))
    }

    @Test("Undecoded or senderless packets give no observation")
    func undecodedOrSenderless() {
        var encrypted = Meshtastic_MeshPacket()
        encrypted.from = scopePeer
        encrypted.to = scopeMe
        encrypted.encrypted = Data([1, 2, 3])
        #expect(PacketObservation.from(encrypted, now: Date()) == nil)
        #expect(PacketObservation.from(scopePacket(from: 0, to: scopeMe, port: .textMessageApp), now: Date()) == nil)
    }

    @Test("A malformed traceroute payload still yields an observation without a path")
    func malformedTraceroute() throws {
        let obs = try #require(PacketObservation.from(
            scopePacket(from: scopePeer, to: scopeMe, port: .tracerouteApp, payload: Data([0xFF, 0xFF, 0xFF])),
            now: Date()
        ))
        #expect(obs.route == nil)
    }
}

