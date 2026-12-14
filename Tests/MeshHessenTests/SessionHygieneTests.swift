import Foundation
import SwiftProtobuf
import Testing
@testable import MeshHessen

// MARK: - Fakes

/// Records every write; optionally suspends each write without honouring cancellation,
/// like the continuation-based transport writes do.
private final class SessionRecordingConnection: ConnectionService {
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
        let connection = SessionRecordingConnection(type: .serial)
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
        let connection = SessionRecordingConnection(type: .bluetooth)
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
        let connection = SessionRecordingConnection(type: .serial)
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
        let connection = SessionRecordingConnection(type: .tcp)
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
        let connection = SessionRecordingConnection(type: .bluetooth, writeDelay: .seconds(10))
        service.connectionService = connection

        let clock = ContinuousClock()
        let started = clock.now
        await service.closeSession()
        // Bound is 1.5 s; the margin absorbs main-actor contention when the whole suite runs in parallel.
        #expect(clock.now - started < .seconds(5))
    }

    @Test("makeDisconnect sets only the disconnect variant")
    func makeDisconnect() {
        let toRadio = MeshtasticProtocolService.makeDisconnect()
        #expect(toRadio.disconnect == true)
        #expect(toRadio.payloadVariant == .disconnect(true))
    }
}

// MARK: - Config-only reconnect and backoff

@Suite("Reconnect backoff (Windows pacing)")
struct ReconnectBackoffTests {
    @Test(
        "The initial delay grows with recent drops and caps at 60 s",
        arguments: [(0, 5), (1, 5), (2, 5), (3, 15), (4, 25), (7, 55), (8, 60), (50, 60)]
    )
    func initialDelay(recentDrops: Int, expectedSeconds: Int) {
        #expect(ReconnectBackoff.initialDelay(recentDrops: recentDrops) == expectedSeconds)
    }

    @Test(
        "The retry delay is quick first, then doubles and caps",
        arguments: [(1, 3), (5, 3), (6, 6), (7, 12), (8, 24), (9, 48), (10, 60), (15, 60), (100, 60)]
    )
    func retryDelay(failedAttempt: Int, expectedSeconds: Int) {
        #expect(ReconnectBackoff.retryDelay(failedAttempt: failedAttempt) == expectedSeconds)
    }

    @Test("The whole loop spans minutes, not seconds")
    func wholeLoop() {
        var total = 0
        for attempt in 1..<ReconnectBackoff.maxAttempts {
            total += ReconnectBackoff.retryDelay(failedAttempt: attempt)
        }
        #expect((6 * 60)...(8 * 60) ~= total)  // 5×3 + 6+12+24+48 + 5×60 = 405 s
    }

    @Test("Attempt 1 waits the initial delay, later attempts the retry delay of the previous one")
    func delayPerAttempt() {
        #expect(ReconnectBackoff.delay(forAttempt: 1, recentDrops: 0) == 5)
        #expect(ReconnectBackoff.delay(forAttempt: 1, recentDrops: 4) == 25)
        #expect(ReconnectBackoff.delay(forAttempt: 2, recentDrops: 4) == 3)
        #expect(ReconnectBackoff.delay(forAttempt: 7, recentDrops: 0) == 6)
        #expect(ReconnectBackoff.maxAttempts == 15)
    }
}

@MainActor
@Suite("Config-only reconnect")
struct ConfigOnlyReconnectTests {
    @Test("Config-only want_config uses nonce 69420, the full request a random one")
    func wantConfigNonce() async throws {
        let (service, directory) = makeProtocolService()
        defer { try? FileManager.default.removeItem(at: directory) }
        let connection = SessionRecordingConnection(type: .serial)
        service.connectionService = connection

        await service.sendWantConfig(configOnly: true)
        let configOnly = try parseFramed(try #require(connection.written.first))
        #expect(configOnly.wantConfigID == 69420)
        #expect(MeshtasticProtocolService.wantConfigOnlyNonce == 69420)

        await service.sendWantConfig()
        let full = try parseFramed(try #require(connection.written.last))
        #expect(connection.written.count == 2)
        #expect(full.wantConfigID != 69420)
        #expect(full.wantConfigID != 69421)
        #expect(full.wantConfigID != 0)
    }

    @Test("Same node keeps the list, a different node gets the full download")
    func verdict() {
        #expect(MeshtasticProtocolService.configOnlyVerdict(expected: 0x1234_5678, answered: 0x1234_5678) == .keep)
        #expect(MeshtasticProtocolService.configOnlyVerdict(expected: 0x1234_5678, answered: 0x8765_4321) == .fullDownload)
    }

    @Test("Random nonces never hit the special config-only / nodes-only values")
    func randomNonceAvoidsSpecialValues() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<10_000 {
            let nonce = MeshtasticProtocolService.randomWantConfigNonce(using: &generator)
            #expect(nonce != 69420 && nonce != 69421 && nonce != 0)
        }
    }
}


// MARK: - Log header

@Suite("Log header build description")
struct LogHeaderTests {
    @Test("The build line names app version, build, macOS version and architecture")
    func describeBuild() {
        let line = AppLogger.describeBuild(
            version: "1.2.1",
            build: "42",
            osVersion: OperatingSystemVersion(majorVersion: 15, minorVersion: 2, patchVersion: 0),
            osVersionString: "Version 15.2 (Build 24C101)",
            architecture: "arm64"
        )
        #expect(line == "v1.2.1 (42) | macOS 15.2 (Build 24C101) | arm64")
    }

    @Test("Missing values degrade gracefully")
    func describeBuildMissingValues() {
        let line = AppLogger.describeBuild(
            version: nil,
            build: nil,
            osVersion: OperatingSystemVersion(majorVersion: 14, minorVersion: 7, patchVersion: 1),
            osVersionString: "",
            architecture: "x86_64"
        )
        #expect(line == "v? | macOS 14.7.1 | x86_64")
    }

    @Test("The live description contains a version and macOS")
    func describeBuildLive() {
        let line = AppLogger.describeBuild()
        #expect(line.hasPrefix("v"))
        #expect(line.contains("macOS"))
    }
}
