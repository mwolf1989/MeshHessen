import Foundation
import Testing

import SwiftProtobuf

@testable import MeshHessen

// MARK: - Input events

@Suite("Display mirror remote – input events")
struct DisplayMirrorInputEventTests {
    private let passkey = Data([1, 2, 3, 4])

    @Test("A touch becomes send_input_event with panel coordinates")
    func touchEvent() throws {
        let admin = try #require(MeshtasticProtocolService.makeInputEventAdmin(
            eventCode: DisplayMirrorInput.userPress, touchX: 35, touchY: 105, sessionPasskey: passkey
        ))
        let decoded = try Meshtastic_AdminMessage(serializedBytes: admin.serializedData())
        #expect(decoded.sendInputEvent.eventCode == 28)
        #expect(decoded.sendInputEvent.kbChar == 0)
        #expect(decoded.sendInputEvent.touchX == 35)
        #expect(decoded.sendInputEvent.touchY == 105)
        #expect(decoded.sessionPasskey == passkey)
    }

    @Test("A typed character travels as ANYKEY + kb_char")
    func typedCharacter() throws {
        let admin = try #require(MeshtasticProtocolService.makeInputEventAdmin(
            eventCode: DisplayMirrorInput.anyKey, kbChar: UInt32(Character("x").asciiValue!), sessionPasskey: passkey
        ))
        #expect(admin.sendInputEvent.eventCode == 0xFF)
        #expect(admin.sendInputEvent.kbChar == 0x78)
    }

    @Test("No input event without a session key")
    func needsPasskey() {
        #expect(MeshtasticProtocolService.makeInputEventAdmin(eventCode: DisplayMirrorInput.up, sessionPasskey: Data()) == nil)
    }
}

// MARK: - Confirmed mirror requests

@MainActor
@Suite("Display mirror remote – confirmed requests")
struct DisplayMirrorConfirmedRequestTests {
    private static let sessionKey = Data([9, 8, 7, 6])

    private func connectedHarness() throws -> RemoteAdminHarness {
        let harness = RemoteAdminHarness.make()
        try harness.setMyNode()
        try harness.inject(sessionKey: Self.sessionKey, from: RemoteAdminHarness.me, requestID: 1)
        return harness
    }

    private static func isMirrorRequest(_ packet: Meshtastic_MeshPacket) -> Bool {
        guard let admin = RemoteAdminHarness.admin(in: packet) else { return false }
        if case .setDisplayMirror? = admin.payloadVariant { return true }
        if case .getDisplayFrameRequest? = admin.payloadVariant { return true }
        return false
    }

    @Test("The mirror request goes to the own node with want_ack and reports every slot taken")
    func refusalBusy() async throws {
        let harness = try connectedHarness()
        defer { harness.cleanUp() }
        harness.connection.responder = { packet in
            guard Self.isMirrorRequest(packet) else { return }
            try? harness.inject(routingFrom: RemoteAdminHarness.me, requestID: packet.id, error: .noResponse)
        }

        let outcome = await harness.service.setDisplayMirror(true, ackTimeout: .seconds(5))

        #expect(outcome == .rejected(.noResponse))
        let sent = try #require(harness.connection.writtenPackets.last { Self.isMirrorRequest($0) })
        #expect(sent.wantAck)
        #expect(sent.id != 0)
        #expect(sent.to == RemoteAdminHarness.me)
        let admin = try #require(RemoteAdminHarness.admin(in: sent))
        #expect(admin.setDisplayMirror)
        #expect(admin.sessionPasskey == Self.sessionKey)
    }

    @Test("Silence times out; an ACK from the own node or from source 0 confirms")
    func timeoutAndAck() async throws {
        let harness = try connectedHarness()
        defer { harness.cleanUp() }

        let silent = await harness.service.requestDisplayFrame(ackTimeout: .milliseconds(80))
        #expect(silent == .unanswered)

        harness.connection.responder = { packet in
            guard Self.isMirrorRequest(packet) else { return }
            try? harness.inject(routingFrom: RemoteAdminHarness.me, requestID: packet.id, error: .none)
        }
        #expect(await harness.service.setDisplayMirror(false, ackTimeout: .seconds(5)) == .acknowledged)

        harness.connection.responder = { packet in
            guard Self.isMirrorRequest(packet) else { return }
            try? harness.inject(routingFrom: 0, requestID: packet.id, error: .none)
        }
        #expect(await harness.service.requestDisplayFrame(ackTimeout: .seconds(5)) == .acknowledged)
    }

    @Test("Both requests can be on the wire before the first answer is awaited")
    func sendThenAwait() async throws {
        let harness = try connectedHarness()
        defer { harness.cleanUp() }

        let mirrorID = await harness.service.sendSetDisplayMirror(true)
        let frameID = await harness.service.sendDisplayFrameRequest()
        let mirrorRequest = try #require(mirrorID)
        #expect(frameID != nil)
        #expect(harness.connection.writtenPackets.filter { Self.isMirrorRequest($0) }.count == 2)

        try harness.inject(routingFrom: RemoteAdminHarness.me, requestID: mirrorRequest, error: .notAuthorized)
        let outcome = await harness.service.awaitLocalAdminOutcome(mirrorRequest, timeout: .seconds(5))
        #expect(outcome == .rejected(.notAuthorized))
        #expect(await harness.service.awaitLocalAdminOutcome(frameID, timeout: .milliseconds(50)) == .unanswered)
    }

    @Test("Without a link nothing is sent and the outcome is nil, not a timeout")
    func notSent() async throws {
        let harness = RemoteAdminHarness.make(withConnection: false)
        defer { harness.cleanUp() }
        #expect(await harness.service.setDisplayMirror(true, ackTimeout: .milliseconds(50)) == nil)
        #expect(await harness.service.awaitLocalAdminOutcome(nil, timeout: .seconds(1)) == nil)
    }

    @Test("A remote input event goes to the own node without waiting")
    func inputEventIsSent() async throws {
        let harness = try connectedHarness()
        defer { harness.cleanUp() }

        await harness.service.sendInputEvent(eventCode: DisplayMirrorInput.userPress, touchX: 35, touchY: 105)

        let sent = try #require(harness.connection.writtenPackets.last)
        #expect(sent.to == RemoteAdminHarness.me)
        let admin = try #require(RemoteAdminHarness.admin(in: sent))
        #expect(admin.sendInputEvent.eventCode == 28)
        #expect(admin.sendInputEvent.touchX == 35)
        #expect(admin.sendInputEvent.touchY == 105)
        #expect(admin.sessionPasskey == Self.sessionKey)
    }
}
