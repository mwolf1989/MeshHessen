import Foundation
import Testing

@testable import MeshHessen

/// Windows reference: MeshhessenClient.Tests/Fw284FollowupTests.cs (bootloader version, design#172).
@Suite("Bootloader status")
struct BootloaderStatusTests {
    private func version(_ major: Int, _ minor: Int, _ patch: Int) -> FirmwareVersion {
        FirmwareVersion(major: major, minor: minor, patch: patch)
    }

    @Test("The packed value decodes; zero means not reported")
    func decode() {
        #expect(BootloaderStatus.decode(0) == nil)
        #expect(BootloaderStatus.decode(0x020600) == version(2, 6, 0))
        #expect(BootloaderStatus.decode(0x000902) == version(0, 9, 2))
        #expect(BootloaderStatus.decode(0xFFFFFF) == version(255, 255, 255))
        #expect(BootloaderStatus.decode(0x0100_0000) == nil)          // a major past one byte is no version
        #expect(BootloaderStatus.from(packed: 0, latestTag: "2.6.3") == nil) // no row for ESP32 or older firmware
    }

    @Test("The latest release must be a plain version")
    func parsePlain() {
        #expect(BootloaderStatus.parsePlain("2.6.3") == version(2, 6, 3))
        #expect(BootloaderStatus.parsePlain(" 2.6.3 ") == version(2, 6, 3))
        #expect(BootloaderStatus.parsePlain("0.9.2-OTAFIX2.5") == nil)
        #expect(BootloaderStatus.parsePlain("v2.6.3") == nil)
        #expect(BootloaderStatus.parsePlain("2.6") == nil)
        #expect(BootloaderStatus.parsePlain("2.6.3.1") == nil)
        #expect(BootloaderStatus.parsePlain("2..3") == nil)
        #expect(BootloaderStatus.parsePlain("+2.6.3") == nil)
        #expect(BootloaderStatus.parsePlain("123456.0.0") == nil)
        #expect(BootloaderStatus.parsePlain("") == nil)
        #expect(BootloaderStatus.parsePlain(nil) == nil)
    }

    @Test("An upgrade is offered only for an older bootloader")
    func upgradeOffer() throws {
        let current = try #require(BootloaderStatus.from(packed: 0x020603, latestTag: "2.6.3"))
        #expect(current.isCurrent)
        #expect(!current.upgradeOffered)
        #expect(!current.mayPredateFirstNumbered)

        let newer = try #require(BootloaderStatus.from(packed: 0x020700, latestTag: "2.6.3")) // ahead of the release
        #expect(newer.isCurrent)
        #expect(!newer.upgradeOffered)

        let older = try #require(BootloaderStatus.from(packed: 0x020600, latestTag: "2.6.3"))
        #expect(!older.isCurrent)
        #expect(older.upgradeOffered)
        #expect(!older.mayPredateFirstNumbered)                        // 2.6.0 can take a Bluetooth update

        let shared = try #require(BootloaderStatus.from(packed: 0x000902, latestTag: "2.6.3")) // Adafruit / OTAFIX
        #expect(shared.olderThanFirstNumbered)
        #expect(shared.installedText == nil)
        #expect(shared.upgradeOffered)
        #expect(shared.mayPredateFirstNumbered)

        let vendor = try #require(BootloaderStatus.from(packed: 0x000601, latestTag: "2.6.3")) // another pre-2.6.0
        #expect(vendor.installedText == "0.6.1")
        #expect(vendor.upgradeOffered)
        #expect(vendor.mayPredateFirstNumbered)

        let noLatest = try #require(BootloaderStatus.from(packed: 0x020600, latestTag: "0.9.2-OTAFIX2.5"))
        #expect(noLatest.latest == nil)
        #expect(!noLatest.isCurrent)
        #expect(!noLatest.upgradeOffered)                              // nothing to compare against
    }

    @Test("The row text never names a version for the shared reading")
    func describe() throws {
        let older = try #require(BootloaderStatus.from(packed: 0x020600, latestTag: "2.6.3")).describe()
        #expect(older.hasPrefix("2.6.0"))
        #expect(older.contains("2.6.3"))

        let shared = try #require(BootloaderStatus.from(packed: 0x000902, latestTag: "2.6.3")).describe()
        #expect(!shared.contains("0.9.2"))
        #expect(shared.contains("2.6.0"))                              // "older than 2.6.0"
        #expect(shared.contains("2.6.3"))

        let current = try #require(BootloaderStatus.from(packed: 0x020603, latestTag: "2.6.3")).describe()
        #expect(current != older.replacingOccurrences(of: "2.6.0", with: "2.6.3"))

        #expect(BootloaderStatus.from(packed: 0x020600, latestTag: "not-a-version")?.describe() == "2.6.0")
        let sharedNoLatest = try #require(BootloaderStatus.from(packed: 0x000902, latestTag: nil)).describe()
        #expect(!sharedNoLatest.contains("0.9.2"))
        #expect(sharedNoLatest.contains("2.6.0"))
    }

    @Test("The release tag is read from the maintenance manifest")
    func otafixReleaseTag() {
        let manifest = """
            {"manifestVersion":1,"otafixReleaseTag":"2.6.3",
             "otafixBase":"https://github.com/meshtastic/nRF52_Bootloader/releases/download/2.6.3","erase":{}}
            """
        #expect(BootloaderStatus.parseOtafixReleaseTag(Data(manifest.utf8)) == "2.6.3")
        #expect(BootloaderStatus.parseOtafixReleaseTag(Data(#"{"manifestVersion":1}"#.utf8)) == nil)
        #expect(BootloaderStatus.parseOtafixReleaseTag(Data(#"{"otafixReleaseTag":263}"#.utf8)) == nil)
        #expect(BootloaderStatus.parseOtafixReleaseTag(Data("<html>gateway timeout</html>".utf8)) == nil)
        #expect(BootloaderStatus.parseOtafixReleaseTag(Data("[]".utf8)) == nil)
        #expect(BootloaderStatus.parseOtafixReleaseTag(Data()) == nil)
        #expect(BootloaderStatus.parseOtafixReleaseTag(nil) == nil)
    }
}
