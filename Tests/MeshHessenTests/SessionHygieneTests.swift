import Foundation
import SwiftProtobuf
import Testing
@testable import MeshHessen

// MARK: - Fakes

/// Records every write; optionally suspends each write without honouring cancellation,
/// like the continuation-based transport writes do.
private final class RecordingConnection: ConnectionService {
    let type: ConnectionType
    var isConnected = true
    var onDataReceived: ((Data) -> Void)?
    var onConnectionStateChanged: ((Bool) -> Void)?
    private(set) var written: [Data] = []
    private let writeDelay: Duration?

    init(type: ConnectionType, writeDelay: Duration? = nil) {
        self.type = type
        self.writeDelay = writeDelay
    }

    func connect(parameters: ConnectionParameters) async throws {}
    func disconnect() { isConnected = false }
    func write(_ data: Data) async throws {
        if let writeDelay {
            // `try?` swallows cancellation: the write runs to its end like a BLE write-with-response.
            try? await Task.sleep(for: writeDelay)
        }
        written.append(data)
    }
}

@MainActor
private func makeProtocolService() -> (MeshtasticProtocolService, URL) {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeshHessen-SessionHygiene-\(UUID().uuidString)", isDirectory: true)
    let database = TelemetryDatabaseService(
        databaseURL: directory.appendingPathComponent("telemetry.sqlite"),
        retentionDays: 0
    )
    return (MeshtasticProtocolService(telemetryDatabase: database), directory)
}

private func parseFramed(_ frame: Data) throws -> Meshtastic_ToRadio {
    let bytes = [UInt8](frame)
    #expect(bytes.count >= 4)
    #expect(bytes[0] == 0x94)
    #expect(bytes[1] == 0xC3)
    let length = Int(bytes[2]) << 8 | Int(bytes[3])
    #expect(length == bytes.count - 4)
    return try Meshtastic_ToRadio(serializedBytes: Data(bytes[4...]))
}

// MARK: - ToRadio.disconnect

@MainActor
@Suite("Session close (ToRadio.disconnect)")
struct SessionCloseTests {
    @Test("Serial: exactly one framed disconnect, a second close is silent")
    func serialOnce() async throws {
        let (service, directory) = makeProtocolService()
        defer { try? FileManager.default.removeItem(at: directory) }
        let connection = RecordingConnection(type: .serial)
        service.connectionService = connection

        await service.closeSession()
        #expect(connection.written.count == 1)
        let toRadio = try parseFramed(try #require(connection.written.first))
        #expect(toRadio.disconnect == true)

        await service.closeSession()
        #expect(connection.written.count == 1)
    }

    @Test("Bluetooth: the disconnect is the raw protobuf, no stream framing")
    func bluetoothRaw() async throws {
        let (service, directory) = makeProtocolService()
        defer { try? FileManager.default.removeItem(at: directory) }
        let connection = RecordingConnection(type: .bluetooth)
        service.connectionService = connection

        await service.closeSession()
        let raw = try #require(connection.written.first)
        #expect(connection.written.count == 1)
        #expect(raw.first != 0x94)
        let toRadio = try Meshtastic_ToRadio(serializedBytes: raw)
        #expect(toRadio.disconnect == true)
    }

    @Test("Without a live link nothing is sent")
    func noLinkNoWrite() async {
        let (service, directory) = makeProtocolService()
        defer { try? FileManager.default.removeItem(at: directory) }
        let connection = RecordingConnection(type: .serial)
        connection.isConnected = false
        service.connectionService = connection

        await service.closeSession()
        #expect(connection.written.isEmpty)

        let (unattached, directory2) = makeProtocolService()
        defer { try? FileManager.default.removeItem(at: directory2) }
        await unattached.closeSession()
    }

    @Test("Nothing is sent once the protocol is disconnecting")
    func notAfterDisconnect() async {
        let (service, directory) = makeProtocolService()
        defer { try? FileManager.default.removeItem(at: directory) }
        let connection = RecordingConnection(type: .tcp)
        service.connectionService = connection
        service.disconnect()
        connection.isConnected = true

        await service.closeSession()
        #expect(connection.written.isEmpty)
    }

    @Test("A write that hangs and ignores cancellation does not block the close")
    func boundedWait() async {
        let (service, directory) = makeProtocolService()
        defer { try? FileManager.default.removeItem(at: directory) }
        let connection = RecordingConnection(type: .bluetooth, writeDelay: .seconds(10))
        service.connectionService = connection

        let clock = ContinuousClock()
        let started = clock.now
        await service.closeSession()
        #expect(clock.now - started < .seconds(2))
    }

    @Test("makeDisconnect sets only the disconnect variant")
    func makeDisconnect() {
        let toRadio = MeshtasticProtocolService.makeDisconnect()
        #expect(toRadio.disconnect == true)
        #expect(toRadio.payloadVariant == .disconnect(true))
    }
}
