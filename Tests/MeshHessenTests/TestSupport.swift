import CoreData
import Foundation
import SwiftProtobuf
import Testing

@testable import MeshHessen

// Helpers shared by several suites.

/// Temporary telemetry database without retention and with a fixed clock. The caller removes the folder.
func makeDatabase(
    in directory: URL? = nil,
    now: Date = Date(timeIntervalSince1970: 1_800_000_000)
) -> (TelemetryDatabaseService, URL) {
    let directory = directory ?? FileManager.default.temporaryDirectory
        .appendingPathComponent("MeshHessen-Database-\(UUID().uuidString)", isDirectory: true)
    let database = TelemetryDatabaseService(
        databaseURL: directory.appendingPathComponent("telemetry.sqlite"),
        retentionDays: 0,
        clock: { now }
    )
    return (database, directory)
}

/// An existing, empty folder. The caller removes it.
func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeshHessen-Tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

/// Core Data store in memory.
func makeStore(initialMessageLimit: Int = 10_000) -> (MeshCoreDataStore, PersistenceController) {
    let controller = PersistenceController(managedObjectModel: TestModelFactory.makeModel(), inMemory: true)
    return (MeshCoreDataStore(persistenceController: controller, initialMessageLimit: initialMessageLimit), controller)
}

/// Own UserDefaults suite, so a test never touches the user's settings.
struct IsolatedDefaults {
    let suiteName: String
    let defaults: UserDefaults

    init() throws {
        suiteName = "MeshHessenTests.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suiteName)
    }
}

/// A decoded packet with id 42.
func makePacket(
    from: UInt32,
    to: UInt32,
    port: Meshtastic_PortNum,
    payload: Data = Data(),
    wantResponse: Bool = false,
    requestId: UInt32 = 0,
    hopStart: UInt32 = 3,
    hopLimit: UInt32 = 3,
    viaMqtt: Bool = false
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
    packet.viaMqtt = viaMqtt
    packet.decoded = data
    return packet
}

@MainActor
extension MeshtasticProtocolService {
    /// Feeds a mesh packet as the radio would deliver it.
    func receive(_ packet: Meshtastic_MeshPacket) throws {
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.packet = packet
        onVirtualFromRadioPayload(try fromRadio.serializedData())
    }

    /// Feeds a FromRadio as if it came from the physical device (serial/TCP framing).
    func receiveFromDevice(_ fromRadio: Meshtastic_FromRadio) throws {
        let payload = try fromRadio.serializedData()
        var frame = Data([0x94, 0xC3, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        frame.append(payload)
        onDataReceived(frame)
    }
}
