import Foundation

// Windows reference: MeshhessenClient/Services/Firmware/UnifiedOta.cs

/// ESP32 "Unified OTA" loader protocol (meshtastic/firmware-ota): line-oriented text over BLE or TCP.
/// Host → `OTA <size> <sha256hex>\n`; loader → `ERASING` (0…n) then `OK`, or `ERR …`; then the raw
/// firmware bytes; the loader answers `ACK` per receive-buffer drain (BLE) and a terminal `OK` once the
/// whole image arrived and its hash verified, or `ERR Hash Mismatch`.
enum UnifiedOta {
    /// Which loader transport `ota_request` asks for (`OTAMode.otaWifi` / `.otaBle`).
    enum Mode: Equatable, Sendable {
        case wifi
        case ble

        /// Word the firmware's confirmation ("Rebooting to … OTA") must contain.
        var confirmationKeyword: String {
            switch self {
            case .wifi: "WiFi"
            case .ble: "BLE"
            }
        }
    }

    enum Response: Equatable, Sendable {
        /// `OK`, optionally followed by loader details (`<hw> <fw> <rebootCount> <gitHash>`).
        case ok
        case erasing
        case ack
        case error(String)
        case unknown(String)
    }

    /// `"OTA <size> <sha256 lowercase hex>\n"`.
    static func startCommand(size: Int, sha256: Data) -> String {
        let hex = sha256.map { String(format: "%02x", $0) }.joined()
        return "OTA \(size) \(hex)\n"
    }

    static func parse(line: String) -> Response {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        switch text {
        case "OK":
            return .ok
        case "ERASING":
            return .erasing
        case "ACK":
            return .ack
        case "ERR":
            return .error("")
        default:
            break
        }
        if text.hasPrefix("OK ") { return .ok }
        if text.hasPrefix("ERR ") {
            return .error(text.dropFirst(4).trimmingCharacters(in: .whitespaces))
        }
        return .unknown(text)
    }
}
