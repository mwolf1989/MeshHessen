import Foundation
import Testing

@testable import MeshHessen

/// Fields and enum values added between protobufs v2.8.2 (`ffd5ad4`) and the
/// 2.8.4 nightly (`baf8ce9`) that later plans build on.
@Suite("Protobuf 2.8.4 fields")
@MainActor
struct Protobuf284Tests {
    private let myNodeID: UInt32 = 0x1234_ABCD

    private func makeHarness() -> (service: MeshtasticProtocolService, state: AppState, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-Protobuf284Tests-\(UUID().uuidString)", isDirectory: true)
        let database = TelemetryDatabaseService(
            databaseURL: directory.appendingPathComponent("telemetry.sqlite"),
            retentionDays: 0
        )
        let service = MeshtasticProtocolService(telemetryDatabase: database)
        let state = AppState()
        service.appState = state
        return (service, state, directory)
    }

    /// Feeds a FromRadio as if it came from the physical device (serial/TCP framing).
    private func receiveFromDevice(_ fromRadio: Meshtastic_FromRadio, on service: MeshtasticProtocolService) throws {
        let payload = try fromRadio.serializedData()
        var frame = Data([0x94, 0xC3, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        frame.append(payload)
        service.onDataReceived(frame)
    }

    private func myInfoFrame() -> Meshtastic_FromRadio {
        var info = Meshtastic_MyNodeInfo()
        info.myNodeNum = myNodeID
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.myInfo = info
        return fromRadio
    }

    private func metadataFrame(hwModel: Meshtastic_HardwareModel) -> Meshtastic_FromRadio {
        var meta = Meshtastic_DeviceMetadata()
        meta.firmwareVersion = "2.8.4.baf8ce9"
        meta.hwModel = hwModel
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.metadata = meta
        return fromRadio
    }

    private func dutyCycleNotification() -> Meshtastic_ClientNotification {
        var note = Meshtastic_ClientNotification()
        note.level = .warning
        note.type = .dutyCycleLimitExceeded
        note.message = "Duty cycle limit exceeded"
        return note
    }

    // MARK: - ClientNotification

    @Test("ClientNotification keeps its type and level through serialization")
    func clientNotificationRoundTrip() throws {
        let note = dutyCycleNotification()
        let decoded = try Meshtastic_ClientNotification(serializedBytes: try note.serializedData())
        #expect(decoded.type == .dutyCycleLimitExceeded)
        #expect(decoded.level == .warning)
        #expect(decoded.message == "Duty cycle limit exceeded")
    }

    @Test("A typed ClientNotification frame still reaches onClientNotification")
    func clientNotificationReachesCallback() throws {
        let harness = makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.directory) }
        var received: [Meshtastic_ClientNotification] = []
        harness.service.onClientNotification = { received.append($0) }

        var fromRadio = Meshtastic_FromRadio()
        fromRadio.clientNotification = dutyCycleNotification()
        try receiveFromDevice(fromRadio, on: harness.service)

        #expect(received.count == 1)
        #expect(received.first?.type == .dutyCycleLimitExceeded)
        #expect(received.first?.level == .warning)
    }

    // MARK: - DeviceMetadata

    @Test("DeviceMetadata keeps the bootloader version and BLE address through serialization")
    func deviceMetadataRoundTrip() throws {
        var meta = Meshtastic_DeviceMetadata()
        meta.firmwareVersion = "2.8.4.baf8ce9"
        meta.bootloaderVersion = 0x020601
        meta.bleAddress = "E1:22:33:44:55:66"
        let decoded = try Meshtastic_DeviceMetadata(serializedBytes: try meta.serializedData())
        #expect(decoded.bootloaderVersion == 0x020601)
        #expect(decoded.bleAddress == "E1:22:33:44:55:66")
        #expect(decoded.firmwareVersion == "2.8.4.baf8ce9")
    }

    @Test(
        "New hardware models show their generated name, not HW(n)",
        arguments: [
            (Meshtastic_HardwareModel.meshnologyW15, "meshnologyW15"),
            (Meshtastic_HardwareModel.m5StackSolarNode, "m5StackSolarNode"),
        ]
    )
    func newHardwareModelNames(model: Meshtastic_HardwareModel, expected: String) throws {
        let harness = makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.directory) }

        try receiveFromDevice(myInfoFrame(), on: harness.service)
        try receiveFromDevice(metadataFrame(hwModel: model), on: harness.service)

        let info = try #require(harness.state.myNodeInfo)
        #expect(info.hardwareModel == expected)
        #expect(info.hardwareModel != "HW(\(model.rawValue))")
    }

    // MARK: - Enum values

    @Test("New enum values have the upstream wire numbers")
    func newEnumValues() {
        #expect(Meshtastic_TelemetrySensorType.sgp40.rawValue == 61)
        #expect(Meshtastic_TelemetrySensorType.ina228.rawValue == 58)
        #expect(Meshtastic_TelemetrySensorType.max31865.rawValue == 59)
        #expect(Meshtastic_HardwareModel(rawValue: 254) == .virtualNode)
        #expect(Meshtastic_HardwareModel.meshnologyW15.rawValue == 153)
        #expect(Meshtastic_HardwareModel.m5StackSolarNode.rawValue == 154)
    }
}
