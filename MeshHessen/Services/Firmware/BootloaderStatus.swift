import Foundation

// Windows reference: MeshhessenClient/Services/Firmware/BootloaderStatus.cs

/// The nRF52 bootloader a running device reports in `DeviceMetadata.bootloader_version` (firmware 2.8.4),
/// set against the latest Meshtastic nRF52 Bootloader release. Rules follow meshtastic/design#172: the
/// field is informative only and never gates an update.
struct BootloaderStatus: Equatable, Sendable {
    /// First Meshtastic nRF52 Bootloader release tagged plain x.y.z, hence the first that reports its own version.
    static let firstNumbered = FirmwareVersion(major: 2, minor: 6, patch: 0)

    private static let sharedLegacy = FirmwareVersion(major: 0, minor: 9, patch: 2)

    /// Decoded version; for `olderThanFirstNumbered` it is the shared 0.9.2.
    let installed: FirmwareVersion
    /// The device reports 0.9.2, which stock Adafruit 0.9.2 and every Meshtastic release before 2.6.0 report
    /// alike: all that is known is "older than 2.6.0".
    let olderThanFirstNumbered: Bool
    /// Latest release when its tag is plain x.y.z, else nil (no comparison possible).
    let latest: FirmwareVersion?

    /// True when the installed bootloader is known to be at least the latest release.
    var isCurrent: Bool {
        guard !olderThanFirstNumbered, let latest else { return false }
        return installed >= latest
    }

    /// True when a newer bootloader is known to exist. Without a comparable latest release only the shared
    /// 0.9.2 and other pre-2.6.0 versions count as older.
    var upgradeOffered: Bool {
        if olderThanFirstNumbered { return true }
        if let latest { return installed < latest }
        return installed < Self.firstNumbered
    }

    /// True when this bootloader may predate 2.6.0. Such bootloaders often cannot take an update over
    /// Bluetooth, so the catalog's generic warning still applies.
    var mayPredateFirstNumbered: Bool {
        olderThanFirstNumbered || installed < Self.firstNumbered
    }

    /// "2.6.1", or nil for the shared 0.9.2 where no version may be named.
    var installedText: String? {
        olderThanFirstNumbered ? nil : Self.text(installed)
    }

    /// The value of the "Bootloader" row. Never names a version for the shared 0.9.2.
    func describe() -> String {
        let installed = installedText ?? String(localized: "older than \(Self.text(Self.firstNumbered))")
        if let latest {
            let latestText = Self.text(latest)
            return isCurrent
                ? String(localized: "\(installed) · up to date, latest release \(latestText)")
                : String(localized: "\(installed) · latest release \(latestText)")
        }
        return upgradeOffered ? String(localized: "\(installed) · a newer release exists") : installed
    }

    // MARK: - Parsing (pure)

    /// Decodes `major << 16 | minor << 8 | patch`. 0 or a major past one byte = not reported.
    static func decode(_ packed: UInt32) -> FirmwareVersion? {
        let major = packed >> 16
        guard packed != 0, major <= 0xFF else { return nil }
        return FirmwareVersion(major: Int(major), minor: Int((packed >> 8) & 0xFF), patch: Int(packed & 0xFF))
    }

    /// Parses a release tag that is exactly x.y.z (1–5 digits each); anything else has no order to compare
    /// against.
    static func parsePlain(_ tag: String?) -> FirmwareVersion? {
        guard let trimmed = tag?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard (1...5).contains(part.count),
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(part) else { return nil }
            numbers.append(value)
        }
        return FirmwareVersion(major: numbers[0], minor: numbers[1], patch: numbers[2])
    }

    /// nil when the device reports no bootloader version: the assistant then looks as it did before the
    /// field existed.
    static func from(packed: UInt32, latestTag: String?) -> BootloaderStatus? {
        guard let installed = decode(packed) else { return nil }
        return BootloaderStatus(
            installed: installed,
            olderThanFirstNumbered: installed == sharedLegacy,
            latest: parsePlain(latestTag)
        )
    }

    /// Reads `otafixReleaseTag` from the API's maintenance-UF2 manifest; nil when absent or malformed.
    static func parseOtafixReleaseTag(_ data: Data?) -> String? {
        guard let data, !data.isEmpty,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return root["otafixReleaseTag"] as? String
    }

    static func text(_ version: FirmwareVersion) -> String {
        "\(version.major).\(version.minor).\(version.patch)"
    }
}
