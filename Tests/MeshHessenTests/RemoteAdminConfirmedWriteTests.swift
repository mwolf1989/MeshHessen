import Foundation
import Testing

import SwiftProtobuf

@testable import MeshHessen

// MARK: - Routing errors in plain language

@Suite("Routing errors – plain language")
struct RoutingErrorTextTests {
    @Test("Every error except .none has an explanation and a bracketed wire name")
    func explanations() {
        for error in RoutingError.allCases where error != .none {
            #expect(!error.explanation.isEmpty, "missing explanation for \(error)")
            #expect(error.describe.hasSuffix("]"), "describe of \(error) does not end in ]")
            #expect(error.describe.contains("[\(error.wireName)]"))
        }
        #expect(RoutingError.none.explanation.isEmpty)
        #expect(RoutingError.none.describe.isEmpty)
        #expect(RoutingError.maxRetransmit.wireName == "MAX_RETRANSMIT")
        #expect(RoutingError.pkiSendFailPublicKey.wireName == "PKI_SEND_FAIL_PUBLIC_KEY")
        #expect(RoutingError.unknown.wireName == "UNKNOWN")
    }

    @Test("Wire codes map to cases; unknown codes never read as delivered")
    func fromCode() {
        #expect(RoutingError.from(code: 0) == .none)
        #expect(RoutingError.from(code: 5) == .maxRetransmit)
        #expect(RoutingError.from(code: 38) == .rateLimitExceeded)
        #expect(RoutingError.from(code: 39) == .pkiSendFailPublicKey)
        #expect(RoutingError.from(code: 99) == .unknown)
        #expect(RoutingError.from(code: -1) == .unknown)
    }

    @Test("routingFailed names the reason in plain language")
    func routingFailedText() {
        let text = MeshtasticProtocolService.DeviceConfigError.routingFailed(.tooLarge).errorDescription ?? ""
        #expect(text.contains(RoutingError.tooLarge.describe))
    }
}

@MainActor
@Suite("Routing errors – protocol wiring")
struct RoutingErrorWiringTests {
    @Test("An unknown routing error code does not mark a pending message delivered")
    func unknownCodeIsNotDelivered() throws {
        let harness = RemoteAdminHarness.make(withConnection: false)
        defer { harness.cleanUp() }
        harness.state.appendMessage(MessageItem(
            packetId: 77,
            time: "12:00",
            from: "Me",
            fromId: 0,
            toId: 0xFFFF_FFFF,
            message: "Hello",
            channelIndex: 0,
            channelName: "Primary",
            deliveryState: .pending
        ))

        var routing = Meshtastic_Routing()
        routing.errorReason = .UNRECOGNIZED(99)
        try harness.inject(routingFrom: 0, requestID: 77, routing: routing)

        let state = harness.state.channelMessages[0]?.first?.deliveryState
        #expect(state != .acknowledged)
        if case .failed = state {} else {
            Issue.record("expected a failed delivery, got \(String(describing: state))")
        }
    }
}

// MARK: - Tracked admin writes

@Suite("Remote admin – write outcome tracker")
struct AdminWriteOutcomeTrackerTests {
    private let me: UInt32 = 0x11
    private let target: UInt32 = 0x42

    @Test("A relay's ACK is not the target's answer; the target's ACK is")
    func relayThenTargetAck() {
        var tracker = MeshtasticProtocolService.AdminRoutingFailureTracker()
        tracker.register(requestID: 7, destination: target)
        tracker.record(requestID: 7, sourceNodeID: me, error: .none)
        #expect(tracker.outcome(for: 7) == nil)
        tracker.record(requestID: 7, sourceNodeID: target, error: .none)
        #expect(tracker.outcome(for: 7) == .acknowledged)
    }

    @Test("MAX_RETRANSMIT after a relay ACK is ignored; the write stays pending")
    func relayThenMaxRetransmit() {
        var tracker = MeshtasticProtocolService.AdminRoutingFailureTracker()
        tracker.register(requestID: 7, destination: target)
        tracker.record(requestID: 7, sourceNodeID: me, error: .none)
        tracker.record(requestID: 7, sourceNodeID: me, error: .maxRetransmit)
        #expect(tracker.outcome(for: 7) == nil)
        // A later refusal by the target still counts.
        tracker.record(requestID: 7, sourceNodeID: target, error: .adminBadSessionKey)
        #expect(tracker.outcome(for: 7) == .rejected(.adminBadSessionKey))
    }

    @Test("MAX_RETRANSMIT without a relay ACK is a rejection")
    func maxRetransmitWithoutRelay() {
        var tracker = MeshtasticProtocolService.AdminRoutingFailureTracker()
        tracker.register(requestID: 7, destination: target)
        tracker.record(requestID: 7, sourceNodeID: me, error: .maxRetransmit)
        #expect(tracker.outcome(for: 7) == .rejected(.maxRetransmit))
    }

    @Test("The target's refusal is reported with its reason")
    func targetRefusal() {
        var tracker = MeshtasticProtocolService.AdminRoutingFailureTracker()
        tracker.register(requestID: 7, destination: target)
        tracker.record(requestID: 7, sourceNodeID: target, error: .adminBadSessionKey)
        #expect(tracker.outcome(for: 7) == .rejected(.adminBadSessionKey))
    }

    @Test("An answer for another packet changes nothing; finish forgets the request")
    func otherPacketIgnored() {
        var tracker = MeshtasticProtocolService.AdminRoutingFailureTracker()
        tracker.register(requestID: 7, destination: target)
        let matchedOther = tracker.record(requestID: 9999, sourceNodeID: target, error: .none)
        #expect(!matchedOther)
        #expect(tracker.outcome(for: 7) == nil)
        tracker.record(requestID: 7, sourceNodeID: target, error: .none)
        tracker.finish(7)
        #expect(tracker.outcome(for: 7) == nil)
    }

    @Test("Remote write timeouts: at least 20 s, begin-edit at most 15 s")
    func timeouts() {
        #expect(MeshtasticProtocolService.remoteWriteAckTimeout(for: .seconds(10)) == .seconds(20))
        #expect(MeshtasticProtocolService.remoteWriteAckTimeout(for: .seconds(45)) == .seconds(45))
        #expect(MeshtasticProtocolService.beginEditAckTimeout(for: .seconds(45)) == .seconds(15))
        #expect(MeshtasticProtocolService.beginEditAckTimeout(for: .milliseconds(300)) == .milliseconds(300))
    }
}

// MARK: - Confirmed remote writes

@MainActor
@Suite("Remote admin – confirmed writes")
struct RemoteAdminConfirmedWriteTests {
    private let target = RemoteAdminHarness.target
    private let me = RemoteAdminHarness.me
    private let sessionKey = Data(repeating: 0xAB, count: 8)

    private enum Reply {
        case ack
        case relayAck
        case nak(RoutingError)
        case silence
    }

    /// Answers every session-key request with a key from the target and every
    /// other admin write through `answer`.
    private func installResponder(
        on harness: RemoteAdminHarness,
        answer: @escaping @MainActor (Meshtastic_AdminMessage) -> [Reply]
    ) {
        let target = self.target
        let me = self.me
        let key = sessionKey
        harness.connection.responder = { packet in
            guard let admin = RemoteAdminHarness.admin(in: packet) else { return }
            if case .getConfigRequest(.sessionkeyConfig)? = admin.payloadVariant {
                try? harness.inject(sessionKey: key, from: target, requestID: packet.id)
                return
            }
            for reply in answer(admin) {
                switch reply {
                case .ack: try? harness.inject(routingFrom: target, requestID: packet.id, error: .none)
                case .relayAck: try? harness.inject(routingFrom: me, requestID: packet.id, error: .none)
                case .nak(let error): try? harness.inject(routingFrom: target, requestID: packet.id, error: error)
                case .silence: break
                }
            }
        }
    }

    private func changedSnapshots() -> (updated: MeshConfigurationSnapshot, original: MeshConfigurationSnapshot) {
        var original = MeshConfigurationSnapshot()
        original.loadedConfigCategories = [.device, .lora]
        var updated = original
        updated.device.nodeInfoBroadcastSecs = 900
        updated.lora.hopLimit = 5
        return (updated, original)
    }

    private func writtenAdmins(_ harness: RemoteAdminHarness) -> [Meshtastic_AdminMessage] {
        harness.connection.writtenPackets.compactMap(RemoteAdminHarness.admin(in:))
    }

    private static func isSessionKeyRequest(_ admin: Meshtastic_AdminMessage) -> Bool {
        if case .getConfigRequest(.sessionkeyConfig)? = admin.payloadVariant { return true }
        return false
    }

    @Test("A refused begin-edit ends the save before anything else is sent")
    func beginRefused() async throws {
        let harness = RemoteAdminHarness.make()
        defer { harness.cleanUp() }
        try harness.setMyNode()
        installResponder(on: harness) { admin in
            admin.beginEditSettings ? [.nak(.adminPublicKeyUnauthorized)] : [.ack]
        }
        let (updated, original) = changedSnapshots()

        do {
            try await harness.service.saveCompleteConfiguration(
                updated, replacing: original, to: .remote(target),
                timeout: .seconds(2), ackTimeout: .milliseconds(500)
            )
            Issue.record("expected writeRefused")
        } catch let error as MeshtasticProtocolService.DeviceConfigError {
            guard case .writeRefused(_, let reason) = error else {
                Issue.record("unexpected error \(error)")
                return
            }
            #expect(reason == .adminPublicKeyUnauthorized)
            #expect(error.errorDescription?.contains("ADMIN_PUBLIC_KEY_UNAUTHORIZED") == true)
        }

        let admins = writtenAdmins(harness)
        #expect(admins.count == 2)
        #expect(Self.isSessionKeyRequest(admins[0]))
        #expect(admins[1].beginEditSettings)
        #expect(admins[1].sessionPasskey == sessionKey)
    }

    @Test("An expired session key is renewed once and the begin-edit repeated")
    func badSessionKeyRenewedOnce() async throws {
        let harness = RemoteAdminHarness.make()
        defer { harness.cleanUp() }
        try harness.setMyNode()
        var begins = 0
        installResponder(on: harness) { admin in
            guard admin.beginEditSettings else { return [.ack] }
            begins += 1
            return begins == 1 ? [.nak(.adminBadSessionKey)] : [.nak(.adminPublicKeyUnauthorized)]
        }
        let (updated, original) = changedSnapshots()

        await #expect(throws: MeshtasticProtocolService.DeviceConfigError.self) {
            try await harness.service.saveCompleteConfiguration(
                updated, replacing: original, to: .remote(target),
                timeout: .seconds(2), ackTimeout: .milliseconds(500)
            )
        }

        let admins = writtenAdmins(harness)
        #expect(admins.count == 4)
        #expect(Self.isSessionKeyRequest(admins[0]))
        #expect(admins[1].beginEditSettings)
        #expect(Self.isSessionKeyRequest(admins[2]))
        #expect(admins[3].beginEditSettings)
    }

    @Test("Only the refused section is named; the rest is reported")
    func partlyRefused() async throws {
        let harness = RemoteAdminHarness.make()
        defer { harness.cleanUp() }
        try harness.setMyNode()
        installResponder(on: harness) { admin in
            if case .setConfig(let config)? = admin.payloadVariant, case .lora? = config.payloadVariant {
                return [.relayAck, .nak(.notAuthorized)]
            }
            return [.ack]
        }
        let (updated, original) = changedSnapshots()

        do {
            try await harness.service.saveCompleteConfiguration(
                updated, replacing: original, to: .remote(target),
                timeout: .seconds(2), ackTimeout: .milliseconds(500)
            )
            Issue.record("expected writesRefused")
        } catch let error as MeshtasticProtocolService.DeviceConfigError {
            guard case .writesRefused(let refused) = error else {
                Issue.record("unexpected error \(error)")
                return
            }
            #expect(refused.map(\.section) == [MeshConfigCategory.lora.title])
            #expect(refused.first?.error == .notAuthorized)
        }

        let report = try #require(harness.service.lastRemoteWriteReport)
        #expect(report.acknowledged.contains(MeshConfigCategory.device.title))
        #expect(report.rejected.count == 1)
        #expect(report.unanswered.isEmpty)
        // begin, device, lora, commit after the session-key request
        let admins = writtenAdmins(harness)
        #expect(admins.count == 5)
        #expect(admins.last?.commitEditSettings == true)
    }

    @Test("Unanswered sections do not fail the save but are reported")
    func unansweredSectionsReported() async throws {
        let harness = RemoteAdminHarness.make()
        defer { harness.cleanUp() }
        try harness.setMyNode()
        installResponder(on: harness) { admin in
            if case .setConfig(let config)? = admin.payloadVariant, case .device? = config.payloadVariant {
                return [.relayAck, .nak(.maxRetransmit)]
            }
            return [.ack]
        }
        let (updated, original) = changedSnapshots()

        let diff = try await harness.service.saveCompleteConfiguration(
            updated, replacing: original, to: .remote(target),
            timeout: .seconds(2), ackTimeout: .milliseconds(400)
        )
        #expect(!diff.isEmpty)
        let report = try #require(harness.service.lastRemoteWriteReport)
        #expect(report.unanswered == [MeshConfigCategory.device.title])
        #expect(report.rejected.isEmpty)
    }

    @Test("A remote action reports the target's acknowledgement, silence, or refusal")
    func remoteActionOutcomes() async throws {
        let harness = RemoteAdminHarness.make()
        defer { harness.cleanUp() }
        try harness.setMyNode()
        var reply: [Reply] = [.relayAck, .ack]
        installResponder(on: harness) { _ in reply }
        // Another node's restart does not concern our own link.
        var announcedRestarts = 0
        harness.service.onLocalRestartExpected = { _ in announcedRestarts += 1 }

        let acknowledged = try await harness.service.performAdminAction(
            .reboot(afterSeconds: 3), on: .remote(target),
            timeout: .seconds(2), ackTimeout: .milliseconds(400)
        )
        #expect(acknowledged == .acknowledged)
        #expect(announcedRestarts == 0)

        reply = [.relayAck]
        let unanswered = try await harness.service.performAdminAction(
            .reboot(afterSeconds: 3), on: .remote(target),
            timeout: .seconds(2), ackTimeout: .milliseconds(300)
        )
        #expect(unanswered == .unanswered)

        reply = [.nak(.adminPublicKeyUnauthorized)]
        await #expect(throws: MeshtasticProtocolService.DeviceConfigError.self) {
            try await harness.service.performAdminAction(
                .reboot(afterSeconds: 3), on: .remote(target),
                timeout: .seconds(2), ackTimeout: .milliseconds(400)
            )
        }
    }

    @Test("A remote favourite waits for the target's answer")
    func remoteFavorite() async throws {
        let harness = RemoteAdminHarness.make()
        defer { harness.cleanUp() }
        try harness.setMyNode()
        installResponder(on: harness) { admin in
            if case .setFavoriteNode? = admin.payloadVariant { return [.ack] }
            return [.silence]
        }
        let outcome = try await harness.service.setFavorite(
            true, nodeId: 0x77, on: .remote(target),
            timeout: .seconds(2), ackTimeout: .milliseconds(400)
        )
        #expect(outcome == .acknowledged)
    }
}

// MARK: - Refused own requests

@MainActor
@Suite("Expected restart of our own node")
struct ExpectedRestartTests {
    private func admin(_ variant: Meshtastic_AdminMessage.OneOf_PayloadVariant) -> Meshtastic_AdminMessage {
        var message = Meshtastic_AdminMessage()
        message.payloadVariant = variant
        return message
    }

    @Test("Which admin messages restart the node, and when")
    func delays() {
        let delay = MeshtasticProtocolService.restartDelaySeconds
        #expect(delay(admin(.commitEditSettings(true))) == 7)
        #expect(delay(admin(.nodedbReset(true))) == 7)
        #expect(delay(admin(.nodedbReset(false))) == 7)
        #expect(delay(admin(.factoryResetDevice(2))) == 7)
        #expect(delay(admin(.factoryResetConfig(2))) == 7)
        #expect(delay(admin(.rebootSeconds(5))) == 5)
        #expect(delay(admin(.rebootSeconds(-1))) == nil)
        #expect(delay(admin(.shutdownSeconds(5))) == nil)
        #expect(delay(admin(.beginEditSettings(true))) == nil)
        #expect(delay(Meshtastic_AdminMessage()) == nil)
    }

    @Test("A reboot of our own node is announced")
    func localRebootAnnounced() async throws {
        let harness = RemoteAdminHarness.make()
        defer { harness.cleanUp() }
        try harness.setMyNode()
        var announced: [Int] = []
        harness.service.onLocalRestartExpected = { announced.append($0) }
        harness.connection.responder = { packet in
            guard case .getConfigRequest? = RemoteAdminHarness.admin(in: packet)?.payloadVariant else { return }
            try? harness.inject(sessionKey: Data([1, 2, 3]), from: RemoteAdminHarness.me, requestID: packet.id)
        }

        try await harness.service.performAdminAction(.reboot(afterSeconds: 5), on: .local, timeout: .seconds(2))
        #expect(announced == [5])

        try await harness.service.performAdminAction(.removeFixedPosition, on: .local, timeout: .seconds(2))
        #expect(announced == [5])
    }
}

@MainActor
@Suite("Refused own requests")
struct RefusedRequestTests {
    private let me = RemoteAdminHarness.me
    private let destination: UInt32 = 0x42

    @Test("A NAK for our own traceroute is reported once and ends the pending traceroute")
    func tracerouteRefusedOnce() async throws {
        let harness = RemoteAdminHarness.make()
        defer { harness.cleanUp() }
        try harness.setMyNode()
        var refused: [(UInt32, String, RoutingError)] = []
        harness.service.onRequestRefused = { refused.append(($0, $1, $2)) }

        #expect(await harness.service.sendTraceroute(to: destination))
        let sent = try #require(harness.connection.writtenPackets.last)
        #expect(sent.id != 0)
        #expect(harness.service.pendingTraceroutes[sent.id] != nil)

        try harness.inject(routingFrom: me, requestID: sent.id, error: .rateLimitExceeded)
        try harness.inject(routingFrom: me, requestID: sent.id, error: .rateLimitExceeded)
        try harness.inject(routingFrom: me, requestID: 123_456, error: .rateLimitExceeded)

        #expect(refused.count == 1)
        #expect(refused.first?.0 == destination)
        #expect(refused.first?.1 == "Traceroute")
        #expect(refused.first?.2 == .rateLimitExceeded)
        #expect(harness.service.pendingTraceroutes[sent.id] == nil)
    }

    @Test("A refused info request names its kind; an ACK is not a refusal")
    func infoRequestRefused() async throws {
        let harness = RemoteAdminHarness.make()
        defer { harness.cleanUp() }
        try harness.setMyNode()
        var refused: [(UInt32, String, RoutingError)] = []
        harness.service.onRequestRefused = { refused.append(($0, $1, $2)) }

        #expect(await harness.service.requestNodeInfo(.position, from: destination))
        let sent = try #require(harness.connection.writtenPackets.last)
        try harness.inject(routingFrom: destination, requestID: sent.id, error: .none)
        #expect(refused.isEmpty)
        try harness.inject(routingFrom: me, requestID: sent.id, error: .rateLimitExceeded)

        #expect(refused.count == 1)
        #expect(refused.first?.1 == NodeInfoRequestType.position.displayName)
    }

    @Test("A newer notice is not cleared by an older notice's timer")
    func transientNoticeTimer() async throws {
        let notices = DeviceNoticeCenter()
        notices.show(severity: .warning, title: "old", text: "", duration: .milliseconds(50))
        notices.show(severity: .warning, title: "new", text: "", duration: .seconds(30))
        let newer = try #require(notices.current)
        try await Task.sleep(for: .milliseconds(200))
        #expect(notices.current?.id == newer.id)

        notices.show(severity: .warning, title: "short", text: "", duration: .milliseconds(50))
        // Poll instead of one fixed sleep: under a full parallel run the main actor can be busy.
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while notices.current != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(notices.current == nil)
    }
}

// MARK: - Harness

/// Records every `ToRadio` the service writes and lets a test answer them.
/// BLE type: writes are raw protobuf without the serial frame header.
final class RecordingConnection: ConnectionService, @unchecked Sendable {
    let type: ConnectionType = .bluetooth
    var isConnected = true
    var onDataReceived: ((Data) -> Void)?
    var onConnectionStateChanged: ((Bool) -> Void)?

    private let lock = NSLock()
    private var recorded: [Meshtastic_ToRadio] = []
    /// Called on the main actor for each written packet, after it was recorded.
    var responder: (@MainActor (Meshtastic_MeshPacket) -> Void)?

    var written: [Meshtastic_ToRadio] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    var writtenPackets: [Meshtastic_MeshPacket] {
        written.compactMap { toRadio in
            if case .packet(let packet)? = toRadio.payloadVariant { return packet }
            return nil
        }
    }

    func connect(parameters: ConnectionParameters) async throws {}
    func disconnect() { isConnected = false }

    func write(_ data: Data) async throws {
        let toRadio = try Meshtastic_ToRadio(serializedBytes: data)
        lock.lock()
        recorded.append(toRadio)
        lock.unlock()
        guard case .packet(let packet)? = toRadio.payloadVariant else { return }
        let responder = self.responder
        await MainActor.run { responder?(packet) }
    }
}

@MainActor
struct RemoteAdminHarness {
    static let me: UInt32 = 0x0000_0011
    static let target: UInt32 = 0x0000_0042

    let service: MeshtasticProtocolService
    let state: AppState
    let connection: RecordingConnection
    let directory: URL

    static func make(withConnection: Bool = true) -> RemoteAdminHarness {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-RemoteAdmin-\(UUID().uuidString)", isDirectory: true)
        let database = TelemetryDatabaseService(
            databaseURL: directory.appendingPathComponent("telemetry.sqlite"),
            retentionDays: 0
        )
        let service = MeshtasticProtocolService(telemetryDatabase: database)
        let state = AppState()
        service.appState = state
        let connection = RecordingConnection()
        if withConnection {
            service.connectionService = connection
        }
        return RemoteAdminHarness(service: service, state: state, connection: connection, directory: directory)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }

    func setMyNode(_ nodeID: UInt32 = RemoteAdminHarness.me) throws {
        var info = Meshtastic_MyNodeInfo()
        info.myNodeNum = nodeID
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.myInfo = info
        service.onVirtualFromRadioPayload(try fromRadio.serializedData())
    }

    static func admin(in packet: Meshtastic_MeshPacket) -> Meshtastic_AdminMessage? {
        guard case .decoded(let data)? = packet.payloadVariant, data.portnum == .adminApp else { return nil }
        return try? Meshtastic_AdminMessage(serializedBytes: data.payload)
    }

    func inject(routingFrom source: UInt32, requestID: UInt32, routing: Meshtastic_Routing) throws {
        var data = Meshtastic_Data()
        data.portnum = .routingApp
        data.requestID = requestID
        data.payload = try routing.serializedData()
        try inject(data, from: source)
    }

    func inject(routingFrom source: UInt32, requestID: UInt32, error: RoutingError) throws {
        var routing = Meshtastic_Routing()
        routing.errorReason = Meshtastic_Routing.Error(rawValue: error.rawValue) ?? .none
        try inject(routingFrom: source, requestID: requestID, routing: routing)
    }

    func inject(sessionKey: Data, from source: UInt32, requestID: UInt32) throws {
        var admin = Meshtastic_AdminMessage()
        admin.getConfigResponse = Meshtastic_Config()
        admin.sessionPasskey = sessionKey
        var data = Meshtastic_Data()
        data.portnum = .adminApp
        data.requestID = requestID
        data.payload = try admin.serializedData()
        try inject(data, from: source)
    }

    private func inject(_ data: Meshtastic_Data, from source: UInt32) throws {
        var packet = Meshtastic_MeshPacket()
        packet.from = source
        packet.to = RemoteAdminHarness.me
        packet.id = UInt32.random(in: 1..<UInt32(Int32.max))
        packet.decoded = data
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.packet = packet
        service.onVirtualFromRadioPayload(try fromRadio.serializedData())
    }
}
