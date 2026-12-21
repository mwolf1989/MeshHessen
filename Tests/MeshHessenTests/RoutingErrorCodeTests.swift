import Foundation
import SwiftProtobuf
import Testing

@testable import MeshHessen

/// Routing payloads arrive over the mesh, so every byte sequence must be survivable.
@Suite("Routing error code")
struct RoutingErrorCodeTests {
    private func error(_ bytes: [UInt8]) -> RoutingError {
        RoutingError.from(code: MeshtasticProtocolService.routingErrorCode(from: Data(bytes)))
    }

    @Test("An empty payload and an explicit NONE are success")
    func success() {
        #expect(error([]) == .none)
        #expect(error([0x18, 0x00]) == .none)
    }

    @Test("A known reason is read from an encoded Routing message")
    func knownReason() throws {
        var routing = Meshtastic_Routing()
        routing.errorReason = .maxRetransmit
        let payload: Data = try routing.serializedBytes()
        #expect(MeshtasticProtocolService.routingErrorCode(from: payload) == RoutingError.maxRetransmit.rawValue)
    }

    @Test("A code this app does not know is not success")
    func unknownReason() {
        #expect(error([0x18, 0x63]) == .unknown)
    }

    @Test("An oversized varint does not crash and is not success")
    func oversizedReason() {
        let maxVarint: [UInt8] = Array(repeating: 0xFF, count: 9) + [0x01]
        #expect(error([0x18] + maxVarint) == .unknown)
    }

    @Test("An oversized or truncated length does not crash and is not success")
    func oversizedLength() {
        let maxVarint: [UInt8] = Array(repeating: 0xFF, count: 9) + [0x01]
        #expect(error([0x0A] + maxVarint) == .unknown)
        #expect(error([0x0A, 0x7F, 0x01]) == .unknown)
        #expect(error([0x18]) == .unknown)
    }
}
