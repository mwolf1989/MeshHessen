import Foundation
import Testing

@testable import MeshHessen

/// Pure parts of the Bluetooth loader search; nothing here creates a `CBCentralManager`.
/// Windows reference: MeshhessenClient.Tests/Fw284FollowupTests.cs (`BleAddress`).
@Suite("Bluetooth address")
struct BleAddressTests {
    @Test("The reported address parses like the firmware formats it")
    func parse() throws {
        let address = try #require(BleAddress.parse("AA:BB:CC:DD:EE:FF"))
        #expect(address == 0xAABB_CCDD_EEFF)
        #expect(BleAddress.format(address) == "AA:BB:CC:DD:EE:FF")
        #expect(BleAddress.parse("aa-bb-cc-dd-ee-0f") == 0xAABB_CCDD_EE0F)
        #expect(BleAddress.parse("aabbccddee0f") == 0xAABB_CCDD_EE0F)
        #expect(BleAddress.parse(" E1:22:33:44:55:66 ") == 0xE122_3344_5566)
        #expect(BleAddress.format(0x0000_0000_0A01) == "00:00:00:00:0A:01")

        let bad: [String?] = [
            "", "   ", nil, "AA:BB:CC:DD:EE", "AA:BB:CC:DD:EE:FF:00", "ZZ:BB:CC:DD:EE:FF",
            "00:00:00:00:00:00", "FF:FF:FF:FF:FF:FF", "+A:BB:CC:DD:EE:FF", "AA:BB:CC:DD:EE:F",
        ]
        for text in bad {
            #expect(BleAddress.parse(text) == nil, "\(text ?? "nil")")
        }
    }

    @Test("Expected loader names are the suffixes of BLE − 2, − 1 and the address itself")
    func expectedLoaderNames() {
        #expect(BleAddress.expectedLoaderNames(bleAddress: "AA:BB:CC:DD:EE:12") == [
            "Meshtastic_EE10", "Meshtastic_EE11", "Meshtastic_EE12",
        ])
        // Borrow across the byte and the 16-bit boundary.
        #expect(BleAddress.expectedLoaderNames(bleAddress: "AA:BB:CC:DD:01:00") == [
            "Meshtastic_00FE", "Meshtastic_00FF", "Meshtastic_0100",
        ])
        #expect(BleAddress.expectedLoaderNames(bleAddress: "AA:BB:CC:DD:00:01") == [
            "Meshtastic_FFFF", "Meshtastic_0000", "Meshtastic_0001",
        ])
        // The smallest valid address must not trap.
        #expect(BleAddress.expectedLoaderNames(bleAddress: "00:00:00:00:00:01") == [
            "Meshtastic_FFFF", "Meshtastic_0000", "Meshtastic_0001",
        ])
        #expect(BleAddress.expectedLoaderNames(bleAddress: nil) == nil)
        #expect(BleAddress.expectedLoaderNames(bleAddress: "not an address") == nil)
    }
}
