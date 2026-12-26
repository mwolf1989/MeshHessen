import Foundation

import SwiftProtobuf

/// One decoded packet as our node heard it, reduced to what the Funk-Echo situation map
/// ("Lagebild") needs: who sent it to whom, how it travelled and — for traceroutes — the path
/// recorded in the payload. Raised for every decoded packet from another node once the
/// handshake is over (the connect backlog is replayed stale and is skipped).
/// Port of the Windows client's `PacketObservation`.
struct PacketObservation: Equatable, Sendable {
    static let broadcast: UInt32 = 0xFFFF_FFFF

    let fromId: UInt32
    let toId: UInt32
    let portnum: Meshtastic_PortNum
    /// nil = unknown hop count.
    let hops: Int?
    let viaMqtt: Bool
    let timestamp: Date
    let packetId: UInt32
    let wantResponse: Bool
    let requestId: UInt32
    /// Traceroute: relays towards the destination (request: so far; reply: complete).
    let route: [UInt32]?
    /// Traceroute reply: relays on the way back to the requester.
    let routeBack: [UInt32]?

    var isBroadcast: Bool { toId == Self.broadcast || toId == 0 }
    var isTraceroute: Bool { portnum == .tracerouteApp }
    /// Replies to a request carry `request_id`; requests never do.
    var isReply: Bool { requestId != 0 }

    func isAddressed(to myNodeId: UInt32) -> Bool {
        myNodeId != 0 && toId == myNodeId
    }

    /// A request aimed at us that the firmware answers: the scope plays the sonar ping
    /// (sender → us → sender). Admin packets count whether or not they ask for a reply.
    func isRequest(to myNodeId: UInt32) -> Bool {
        isAddressed(to: myNodeId) && !isReply && (wantResponse || portnum == .adminApp)
    }

    /// nil for undecoded packets or ones without a sender.
    nonisolated static func from(_ packet: Meshtastic_MeshPacket, now: Date) -> PacketObservation? {
        guard packet.from != 0, case .decoded(let data) = packet.payloadVariant else { return nil }

        var route: [UInt32]?
        var routeBack: [UInt32]?
        if data.portnum == .tracerouteApp,
           let discovery = try? Meshtastic_RouteDiscovery(serializedBytes: data.payload) {
            if !discovery.route.isEmpty { route = discovery.route }
            if !discovery.routeBack.isEmpty { routeBack = discovery.routeBack }
        }

        return PacketObservation(
            fromId: packet.from,
            toId: packet.to,
            portnum: data.portnum,
            hops: MeshtasticProtocolService.hopCount(hopStart: packet.hopStart, hopLimit: packet.hopLimit),
            viaMqtt: packet.viaMqtt,
            timestamp: now,
            packetId: packet.id,
            wantResponse: data.wantResponse,
            requestId: data.requestID,
            route: route,
            routeBack: routeBack
        )
    }
}
