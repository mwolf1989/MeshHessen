import Foundation

/// Information packets that can be requested from a remote Meshtastic node.
enum NodeInfoRequestType: String, CaseIterable, Identifiable, Codable, Sendable {
    case userInfo
    case position
    case deviceMetrics
    case environmentMetrics
    case airQualityMetrics
    case powerMetrics
    case localStats
    case hostMetrics
    case paxCounter
    case neighborInfo

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .userInfo:          return String(localized: "User information")
        case .position:          return String(localized: "Position")
        case .deviceMetrics:     return String(localized: "Device metrics")
        case .environmentMetrics:return String(localized: "Environment metrics")
        case .airQualityMetrics: return String(localized: "Air-quality metrics")
        case .powerMetrics:      return String(localized: "Power metrics")
        case .localStats:        return String(localized: "Local statistics")
        case .hostMetrics:       return String(localized: "Host metrics")
        case .paxCounter:        return String(localized: "Pax counter")
        case .neighborInfo:      return String(localized: "Neighbor info (direct neighbours)")
        }
    }

    /// Tooltip for request types whose answer needs explaining.
    var helpText: String? {
        switch self {
        case .neighborInfo:
            return String(localized: "Asks the node for its neighbour table (who it hears directly over the radio, with SNR). It only answers if the neighbor-info module runs there, and at most every 3 minutes. The reply feeds the node's RF links and the map.")
        default:
            return nil
        }
    }

    /// Request types that make sense for the connected node itself (Windows allows only this one).
    static let ownNodeCases: [NodeInfoRequestType] = [.neighborInfo]

    var systemImage: String {
        switch self {
        case .userInfo:           return "person.text.rectangle"
        case .position:           return "location"
        case .deviceMetrics:      return "gauge.with.dots.needle.50percent"
        case .environmentMetrics: return "thermometer.medium"
        case .airQualityMetrics:  return "aqi.medium"
        case .powerMetrics:       return "bolt"
        case .localStats:         return "chart.bar"
        case .hostMetrics:        return "desktopcomputer"
        case .paxCounter:         return "person.2"
        case .neighborInfo:       return "point.3.connected.trianglepath.dotted"
        }
    }
}
