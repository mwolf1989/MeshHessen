import Foundation

/// Persistent ordering choices of the node lists' "Sort" menu (table, tiles, sidebar).
enum NodeSortOrder: String, CaseIterable, Identifiable, Codable, Sendable {
    case name
    case snr
    case rssi
    case role
    case distance
    case battery
    case lastHeard

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .name:      return String(localized: "Name")
        case .snr:       return String(localized: "Signal")
        case .rssi:      return String(localized: "RSSI")
        case .role:      return String(localized: "Role")
        case .distance:  return String(localized: "Distance")
        case .battery:   return String(localized: "Battery")
        case .lastHeard: return String(localized: "Last Heard")
        }
    }

    /// The column order this menu entry stands for: best first for signal,
    /// battery and last heard, nearest first for distance.
    var listSort: NodeListSort {
        switch self {
        case .name:      return NodeListSort(column: .name, ascending: true)
        case .snr:       return NodeListSort(column: .snr, ascending: false)
        case .rssi:      return NodeListSort(column: .rssi, ascending: false)
        case .role:      return NodeListSort(column: .role, ascending: true)
        case .distance:  return NodeListSort(column: .distance, ascending: true)
        case .battery:   return NodeListSort(column: .battery, ascending: false)
        case .lastHeard: return NodeListSort(column: .lastHeard, ascending: false)
        }
    }

    /// Own node first, then pinned nodes; favourites lead only the default
    /// (name) order, in every other order they take part in the sort.
    func sorted(_ nodes: [NodeInfo]) -> [NodeInfo] {
        NodeListModel.order(nodes, by: listSort, favoritesOnTop: self == .name)
    }
}

/// Time ranges exposed by the Windows client's advanced node filter.
enum NodeAgeFilter: Int, CaseIterable, Identifiable, Codable, Sendable {
    case fiveMinutes = 300
    case fifteenMinutes = 900
    case thirtyMinutes = 1_800
    case oneHour = 3_600
    case sixHours = 21_600
    case twelveHours = 43_200
    case oneDay = 86_400
    case sevenDays = 604_800
    case thirtyDays = 2_592_000
    case sixtyDays = 5_184_000
    case all = 0

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .fiveMinutes:    return String(localized: "5 minutes")
        case .fifteenMinutes: return String(localized: "15 minutes")
        case .thirtyMinutes:  return String(localized: "30 minutes")
        case .oneHour:        return String(localized: "1 hour")
        case .sixHours:       return String(localized: "6 hours")
        case .twelveHours:    return String(localized: "12 hours")
        case .oneDay:         return String(localized: "1 day")
        case .sevenDays:      return String(localized: "7 days")
        case .thirtyDays:     return String(localized: "30 days")
        case .sixtyDays:      return String(localized: "60 days")
        case .all:            return String(localized: "All")
        }
    }

    func includes(lastHeard: Int32, now: Date = Date()) -> Bool {
        guard self != .all else { return true }
        guard lastHeard > 0 else { return false }
        return now.timeIntervalSince1970 - TimeInterval(lastHeard) <= TimeInterval(rawValue)
    }
}

/// Admin actions on an entry of the local radio's NodeDB.
enum NodeManagementAction: Equatable, Sendable {
    /// `remove_by_nodenum`: delete the node; it reappears when heard again.
    case remove
    /// `set_ignored_node`: the radio drops every packet from the node.
    case ignore
    /// `remove_ignored_node`.
    case unignore
}

/// Node-management entries of the map context menus.
enum NodeManagementMenuAction: Equatable, Sendable {
    case remove
    case toggleIgnore
    case verifyKey
}

/// Represents a node in the Meshtastic mesh network
@Observable
final class NodeInfo: Identifiable {
    let id: UInt32          // numeric node ID (= num)
    var nodeId: String      // "!xxxxxxxx" hex string
    var shortName: String
    var longName: String
    var name: String {      // display name (longName, shortName, or node ID fallback)
        didSet {
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                name = Self.resolvedName(id: id, shortName: shortName, longName: longName)
            }
        }
    }

    // Telemetry (string for display)
    var distance: String = "-"
    var snr: String = "-"
    var rssi: String = "-"
    var lastSeen: String = "-"

    // GPS
    var latitude: Double?
    var longitude: Double?
    var altitude: Int?
    var groundSpeed: UInt32 = 0
    var groundTrack: UInt32 = 0

    // User customization
    var colorHex: String = ""   // "#RRGGBB" or empty
    var note: String = ""
    var isPinned: Bool = false
    var isFavorite: Bool = false
    var isOwnNode: Bool = false
    /// Device NodeDB flag (admin `set_ignored_node`): the radio drops every packet from this node.
    var isIgnored: Bool = false
    /// Device NodeDB flag: the key was confirmed with the firmware's manual key verification.
    /// The device drops it together with the key it belonged to.
    var isKeyManuallyVerified: Bool = false
    var lastTracerouteHopCount: Int = 0

    /// Free-text node status (port 36, firmware 2.7.20+). Empty = no status.
    var status: String = ""

    // Device metadata
    var hardwareModel: String = ""
    var firmwareVersion: String = ""
    var role: String = ""
    var isInfrastructure: Bool = false

    /// Shown permanently on the Funk-Echo situation map: router, router-client, repeater or
    /// router-late (unlike `isInfrastructure`, not client-base). Derived from `role`, so it
    /// follows every path that sets or carries the role (renumbering included).
    var isScopeRouter: Bool {
        Meshtastic_Config.DeviceConfig.Role(storedName: role).map(Self.isScopeRouterRole) ?? false
    }

    nonisolated static func isScopeRouterRole(_ role: Meshtastic_Config.DeviceConfig.Role) -> Bool {
        switch role {
        case .router, .routerClient, .repeater, .routerLate:
            return true
        default:
            return false
        }
    }

    /// Readable role ("Router Late" for the stored `routerLate`); the raw value when unknown.
    var roleLabel: String {
        Meshtastic_Config.DeviceConfig.Role(storedName: role)?.displayLabel ?? role
    }

    // Raw values for calculations
    var lastHeard: Int32 = 0
    var snrFloat: Float = 0
    var rssiInt: Int32 = 0
    var batteryLevel: UInt32 = 0
    var voltage: Float = 0
    var channelUtilization: Float = 0
    var airUtilTx: Float = 0
    var distanceMeters: Double = 0

    var viaMqtt: Bool = false
    var publicKey: Data = Data()
    /// Firmware 2.8 NodeDB flag: heard directly by our radio on the current
    /// LoRa slot. `nil` = unknown (older firmware or not from a device snapshot).
    var heardOnCurrentLora: Bool?
    /// 🔏 The node signs its packets (XEdDSA): from the NodeDB flag or a verified
    /// signed packet. In memory only; once set it stays set for the session.
    var signsPackets: Bool = false

    // Direct RF metadata. Relay and MQTT packets must not overwrite these values.
    var hopsAway: Int?
    /// Last packet WE heard with 0 hops, not via MQTT and with a real RSSI (the direct contact).
    var lastDirectHeard: Int32 = 0
    var directSnr: Float?
    var directRssi: Int32?

    // Link memory (see `NodeLinkClass`). Only moves forward; restored from telemetry.db on connect.
    /// Last packet heard over our own radio, any hop count (not MQTT, real RSSI).
    var lastRfAt: Date?
    /// Hop count of that packet (`nil` = unknown).
    var lastRfHops: Int?
    /// Last packet that reached us via MQTT.
    var lastMqttAt: Date?
    /// The node reported hearing US directly (its NeighborInfo list or a traceroute leg).
    var heardUsDirectAt: Date?
    /// Its SNR of us from that report.
    var heardUsSnr: Float?

    // Latest environment / air-quality / host telemetry values.
    var temperature: Float?
    var relativeHumidity: Float?
    var barometricPressure: Float?
    var airQualityIndex: UInt32?
    var pm25: UInt32?
    var pm10: UInt32?
    var powerMetrics: [PowerChannelMetric] = []
    var localStats: NodeLocalStats?
    var hostMetrics: NodeHostMetrics?
    var healthMetrics: NodeHealthMetrics?
    var trafficStats: NodeTrafficStats?
    var paxMetrics: NodePaxMetrics?

    var paxCount: UInt32? {
        guard let paxMetrics else { return nil }
        return paxMetrics.wifi + paxMetrics.ble
    }

    init(id: UInt32, nodeId: String, shortName: String, longName: String) {
        self.id = id
        self.nodeId = nodeId
        self.shortName = shortName
        self.longName = longName
        self.name = Self.resolvedName(id: id, shortName: shortName, longName: longName)
    }

    /// Resolves the stable display name used when a node does not advertise a name.
    static func resolvedName(id: UInt32, shortName: String, longName: String) -> String {
        let trimmedLongName = longName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLongName.isEmpty { return trimmedLongName }

        let trimmedShortName = shortName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedShortName.isEmpty { return trimmedShortName }

        return placeholderName(for: id)
    }

    /// Meshtastic-style name for a node without a user record: "Meshtastic abcd",
    /// abcd = low 16 bits of the node number (Windows `NodeInfo.DefaultName`).
    static func placeholderName(for id: UInt32) -> String {
        String(format: "Meshtastic %04x", id & 0xFFFF)
    }

    /// Whether `name` is a fallback used before the node's NodeInfo was known:
    /// the current placeholder, the former `!xxxxxxxx` fallback or an empty name.
    static func isPlaceholderName(_ name: String, for id: UInt32) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
            || trimmed == placeholderName(for: id)
            || trimmed == String(format: "!%08x", id)
            || trimmed == "Node \(id)"
    }

    /// NSColor / Color from colorHex, or nil if not set
    var color: String? {
        colorHex.isEmpty ? nil : colorHex
    }

    var hasPublicKey: Bool { !publicKey.isEmpty }

    /// Help text of the "ignored" marker in the node lists.
    static var ignoredHelpText: String {
        String(localized: "Ignored – the device drops every packet from this node (like \"Ignore\" in the Android app)")
    }

    /// Node list filter: ignored nodes are hidden unless `showIgnored`; the own node never is.
    func passesIgnoredFilter(showIgnored: Bool) -> Bool {
        showIgnored || !isIgnored || isOwnNode
    }

    /// Battery text, always derived from `batteryLevel` so list, tile and sheet
    /// agree: "-" when unknown, "🔌" for external power (firmware level 101), else "87%".
    var battery: String {
        switch batteryLevel {
        case 0:      return "-"
        case 101...: return "🔌"
        default:     return "\(batteryLevel)%"
        }
    }

    /// Firmware reports a level above 100 when the node runs on external power.
    var isExternallyPowered: Bool { batteryLevel > 100 }

    var batterySystemImage: String {
        switch batteryLevel {
        case 101...: return "battery.100.bolt"
        case 76...:  return "battery.100"
        case 51...:  return "battery.75"
        case 26...:  return "battery.25"
        default:     return "battery.0"
        }
    }

    var lastHeardAt: Date? {
        lastHeard > 0 ? Date(timeIntervalSince1970: TimeInterval(lastHeard)) : nil
    }

    var lastDirectHeardAt: Date? {
        lastDirectHeard > 0 ? Date(timeIntervalSince1970: TimeInterval(lastDirectHeard)) : nil
    }

    /// How the node reaches us now, from our own 48 h link memory.
    var linkClass: NodeLinkClass {
        NodeLinkClass.classify(self, now: Date())
    }

    /// Direct RF neighbour by our own link memory (filters, colours, map lines).
    var isDirectRF: Bool {
        linkClass == .direct
    }

    var directSignalText: String? {
        guard isDirectRF else { return nil }
        if let directSnr { return String(format: "%.1f dB", directSnr) }
        if let directRssi { return "\(directRssi) dBm" }
        return nil
    }
}

struct PowerChannelMetric: Identifiable, Codable, Equatable, Sendable {
    let channel: Int
    var voltage: Float
    var current: Float

    var id: Int { channel }
}

struct NodeLocalStats: Codable, Equatable, Sendable {
    var uptimeSeconds: UInt32
    var channelUtilization: Float
    var airUtilTx: Float
    var packetsTx: UInt32
    var packetsRx: UInt32
    var packetsRxBad: UInt32
    var onlineNodes: UInt32
    var totalNodes: UInt32
    var duplicatePackets: UInt32
    var relayedPackets: UInt32
    var canceledRelays: UInt32
    var heapTotalBytes: UInt32
    var heapFreeBytes: UInt32
    var droppedTransmissions: UInt32
    var noiseFloor: Int32
}

struct NodeHostMetrics: Codable, Equatable, Sendable {
    var uptimeSeconds: UInt32
    var freeMemoryBytes: UInt64
    var diskFreeBytes: UInt64
    var load1: UInt32
    var load5: UInt32
    var load15: UInt32
    var userString: String
}

struct NodeHealthMetrics: Codable, Equatable, Sendable {
    var heartRateBPM: UInt32
    var oxygenSaturation: UInt32
    var temperature: Float
}

struct NodeTrafficStats: Codable, Equatable, Sendable {
    var packetsInspected: UInt32
    var positionDedupDrops: UInt32
    var nodeInfoCacheHits: UInt32
    var rateLimitDrops: UInt32
    var unknownPacketDrops: UInt32
    var hopExhaustedPackets: UInt32
    var routerHopsPreserved: UInt32
}

struct NodePaxMetrics: Codable, Equatable, Sendable {
    var wifi: UInt32
    var ble: UInt32
    var uptimeSeconds: UInt32
}
