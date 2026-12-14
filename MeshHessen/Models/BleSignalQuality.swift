import Foundation

/// Plain-language Bluetooth signal strength (Windows: good ≥ −70 dBm, fair ≥ −85 dBm, else weak).
enum BleSignalQuality: Equatable, Sendable {
    case good
    case fair
    case weak

    init(rssi: Int) {
        if rssi >= -70 {
            self = .good
        } else if rssi >= -85 {
            self = .fair
        } else {
            self = .weak
        }
    }

    var localizedName: String {
        switch self {
        case .good: return String(localized: "good")
        case .fair: return String(localized: "fair")
        case .weak: return String(localized: "weak")
        }
    }
}
