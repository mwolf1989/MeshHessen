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

    // MARK: - DeviceMetadata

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
    }
}
