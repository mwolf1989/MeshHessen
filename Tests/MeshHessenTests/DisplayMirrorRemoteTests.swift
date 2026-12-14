import Foundation
import SwiftUI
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

// MARK: - Input mapping

@Suite("Display mirror remote – input mapping")
struct DisplayMirrorInputMappingTests {
    @Test("Keys map to the firmware's input events")
    func keys() {
        #expect(DisplayMirrorInput.navigationEvent(for: .upArrow) == 17)
        #expect(DisplayMirrorInput.navigationEvent(for: .downArrow) == 18)
        #expect(DisplayMirrorInput.navigationEvent(for: .leftArrow) == 19)
        #expect(DisplayMirrorInput.navigationEvent(for: .rightArrow) == 20)
        #expect(DisplayMirrorInput.navigationEvent(for: .return) == 10)    // SELECT
        #expect(DisplayMirrorInput.navigationEvent(for: .escape) == 27)    // BACK
        #expect(DisplayMirrorInput.navigationEvent(for: KeyEquivalent("a")) == nil)
        #expect(DisplayMirrorInput.controlChar(for: .delete) == 8)
        #expect(DisplayMirrorInput.controlChar(for: .tab) == 9)
        #expect(DisplayMirrorInput.controlChar(for: .return) == nil)
    }

    @Test("Typed text becomes code points without control or function-key characters")
    func codePoints() {
        #expect(DisplayMirrorInput.codePoints("Aä\r\u{8}😀") == [0x41, 0xE4, 0x1F600])
        #expect(DisplayMirrorInput.codePoints("@€") == [0x40, 0x20AC])
        #expect(DisplayMirrorInput.codePoints("\u{F700}").isEmpty)        // AppKit up-arrow character
        #expect(DisplayMirrorInput.codePoints("\u{7F}\t").isEmpty)
    }

    @Test("A key press becomes events; ⌘ and ⌃ chords stay with the Mac")
    func keyPresses() {
        typealias Event = DisplayMirrorInput.Event
        let anyKey = DisplayMirrorInput.anyKey
        #expect(DisplayMirrorInput.events(for: .upArrow, characters: "\u{F700}", modifiers: [.numericPad, .function])
            == [Event(eventCode: 17)])
        #expect(DisplayMirrorInput.events(for: .delete, characters: "\u{7F}", modifiers: [])
            == [Event(eventCode: anyKey, kbChar: 8)])
        #expect(DisplayMirrorInput.events(for: KeyEquivalent("\u{7F}"), characters: "\u{7F}", modifiers: [])
            == [Event(eventCode: anyKey, kbChar: 8)])
        #expect(DisplayMirrorInput.events(for: KeyEquivalent("\t"), characters: "\t", modifiers: [.shift])
            == [Event(eventCode: anyKey, kbChar: 9)])
        #expect(DisplayMirrorInput.events(for: KeyEquivalent("x"), characters: "x", modifiers: [])
            == [Event(eventCode: anyKey, kbChar: 0x78)])
        // German layout: ⌥L types @, ⌥E types € — they must reach the device.
        #expect(DisplayMirrorInput.events(for: KeyEquivalent("l"), characters: "@", modifiers: [.option])
            == [Event(eventCode: anyKey, kbChar: 0x40)])
        #expect(DisplayMirrorInput.events(for: KeyEquivalent("A"), characters: "A", modifiers: [.shift])
            == [Event(eventCode: anyKey, kbChar: 0x41)])
        #expect(DisplayMirrorInput.events(for: KeyEquivalent("w"), characters: "w", modifiers: [.command]) == nil)
        #expect(DisplayMirrorInput.events(for: KeyEquivalent("c"), characters: "\u{3}", modifiers: [.control]) == nil)
        #expect(DisplayMirrorInput.events(for: .upArrow, characters: "\u{F700}", modifiers: [.option]) == nil)
        #expect(DisplayMirrorInput.events(for: KeyEquivalent("\u{F704}"), characters: "\u{F704}", modifiers: []) == nil)
    }

    @Test("A click on the scaled image becomes panel coordinates")
    func clicks() {
        let centre = DisplayMirrorInput.toPanel(x: 320, y: 160, renderWidth: 640, renderHeight: 320, panelWidth: 128, panelHeight: 64)
        #expect(centre?.x == 64 && centre?.y == 32)
        let corner = DisplayMirrorInput.toPanel(x: 640, y: 320, renderWidth: 640, renderHeight: 320, panelWidth: 128, panelHeight: 64)
        #expect(corner?.x == 127 && corner?.y == 63)                     // clamped to the panel
        let outside = DisplayMirrorInput.toPanel(x: -5, y: -5, renderWidth: 640, renderHeight: 320, panelWidth: 128, panelHeight: 64)
        #expect(outside?.x == 0 && outside?.y == 0)
        #expect(DisplayMirrorInput.toPanel(x: 10, y: 10, renderWidth: 0, renderHeight: 0, panelWidth: 128, panelHeight: 64) == nil)
    }
}

// MARK: - Model outcome

@MainActor
@Suite("Display mirror remote – outcome in the model")
struct DisplayMirrorModelOutcomeTests {
    private static func monoFrame() -> Meshtastic_DisplayFrame {
        var chunk = Meshtastic_DisplayFrame()
        chunk.format = .monoVlsb
        chunk.width = 8
        chunk.height = 8
        chunk.frameID = 1
        chunk.totalSize = 8
        chunk.data = Data(count: 8)
        return chunk
    }

    private static let busy = String(localized: "All mirror slots of the device are taken – another app is mirroring already.")
    private static let noAnswer = String(localized: "No answer to the mirror request. The device needs firmware 2.8.3 or newer and a local connection (USB, Bluetooth or TCP); a locked device does not answer at all.")

    @Test("Every slot taken shows the busy text and disarms the stream")
    func busySlots() {
        let model = DisplayMirrorModel()
        model.mirrorStarted = true
        model.applyMirrorStart(.rejected(.noResponse))
        #expect(model.problem == String(localized: "The device refused mirroring: \(Self.busy)"))
        #expect(model.mirrorStarted == false)
    }

    @Test("Another refusal names the routing error in plain language")
    func otherRefusal() {
        let model = DisplayMirrorModel()
        model.apply(.rejected(.notAuthorized), quietOnTimeout: true)
        let text = String(localized: "The device refused mirroring: \(RoutingError.notAuthorized.describe)")
        #expect(model.problem == text)
        #expect(model.problem?.contains("NOT_AUTHORIZED") == true)
    }

    @Test("Silence shows the no-answer text only before the first frame and when not quiet")
    func timeout() {
        let quiet = DisplayMirrorModel()
        quiet.apply(.unanswered, quietOnTimeout: true)
        #expect(quiet.problem == nil)

        let model = DisplayMirrorModel()
        model.mirrorStarted = true
        model.applyMirrorStart(.unanswered)
        #expect(model.problem == Self.noAnswer)
        #expect(model.mirrorStarted)                 // old firmware may still stream

        let streaming = DisplayMirrorModel()
        streaming.ingest(frame: Self.monoFrame())
        streaming.apply(.unanswered, quietOnTimeout: false)
        #expect(streaming.problem == nil)
    }

    @Test("An ACK changes nothing; not sent is its own text, not the firmware hint")
    func ackAndNotSent() {
        let model = DisplayMirrorModel()
        model.apply(.acknowledged, quietOnTimeout: false)
        #expect(model.problem == nil)
        model.apply(nil, quietOnTimeout: true)
        #expect(model.problem == String(localized: "The mirror request could not be sent to the device."))
        #expect(model.problem != Self.noAnswer)
    }

    @Test("The first frame arms the stream and clears the problem; the format flag follows")
    func frameArms() {
        let model = DisplayMirrorModel()
        model.applyMirrorStart(.rejected(.badRequest))
        #expect(model.mirrorStarted == false)
        #expect(model.problem != nil)

        model.ingest(frame: Self.monoFrame())
        #expect(model.mirrorStarted)
        #expect(model.problem == nil)
        #expect(model.lastFrameWasRGB565 == false)
        #expect(model.pixelWidth == 8)

        model.reset()
        #expect(model.image == nil)
        #expect(model.mirrorStarted == false)
    }
}
