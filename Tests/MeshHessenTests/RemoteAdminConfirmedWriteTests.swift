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
        #expect(!tracker.record(requestID: 9999, sourceNodeID: target, error: .none))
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
