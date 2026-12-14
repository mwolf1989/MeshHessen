import Foundation

/// How a node reaches us, from OUR OWN evidence (Windows `LinkClass` / `NodeInfo.Link`).
///
/// Filters, the tile signal colour, the status indicator and the map's neighbour
/// lines follow this memory, not the last packet: one copy that arrived via MQTT or
/// a relay no longer demotes a neighbour, and a node that was only in reach for a
/// while rotates out after `memory`.
enum NodeLinkClass: Equatable, Sendable {
    /// Nothing heard over our radio and no MQTT copy either (e.g. a NodeDB row with unknown hops).
    case unknown
    /// Only ever arrived via MQTT within the memory window.
    case mqttOnly
    /// Heard over our own radio, relayed (or the device reports a relayed RF contact).
    case rf
    /// Direct RF neighbour: we heard it with 0 hops, or it reports hearing us directly.
    case direct

    /// How long an RF contact keeps counting (Windows `NodeInfo.RfMemory`).
    static let memory: TimeInterval = 48 * 3600

    /// Exact port of Windows `NodeInfo.Link`. The device NodeDB's last-packet view
    /// (`hopsAway`, `viaMqtt`, `lastHeard`) only fills in while it is recent, so the
    /// first start after an upgrade is not blind. An unknown hop count is never direct;
    /// the firmware 2.8 `heardOnCurrentLora` flag is RF evidence, not a hop criterion.
    /// Our own node is not a link and stays `.unknown`.
    static func classify(_ node: NodeInfo, now: Date, memory: TimeInterval = memory) -> NodeLinkClass {
        guard !node.isOwnNode else { return .unknown }
        func fresh(_ date: Date?) -> Bool {
            guard let date else { return false }
            return now.timeIntervalSince(date) <= memory
        }

        let deviceRecent = !node.viaMqtt && fresh(node.lastHeardAt)
        if fresh(node.lastDirectHeardAt) || fresh(node.heardUsDirectAt) || (deviceRecent && node.hopsAway == 0) {
            return .direct
        }
        if fresh(node.lastRfAt) || (deviceRecent && ((node.hopsAway ?? 0) > 0 || node.heardOnCurrentLora == true)) {
            return .rf
        }
        if node.viaMqtt || fresh(node.lastMqttAt) {
            return .mqttOnly
        }
        return .unknown
    }
}

/// What telemetry.db remembers about how one node reached us (Windows
/// `TelemetryDatabaseService.LinkEvidence`), restored on connect.
struct NodeLinkEvidence: Equatable, Sendable {
    var lastRfAt: Date?
    var lastRfHops: Int?
    var lastDirectAt: Date?
    var directSnr: Float?
    var directRssi: Int32?
    var lastMqttAt: Date?
    var heardUsAt: Date?
    var heardUsSnr: Float?

    /// Map neighbour lines for "it hears us": one contact per node whose report of
    /// hearing us is newer than our own direct contact (Windows `NeighborLineEvidence`),
    /// with its SNR of us (or our direct SNR when the report carried none).
    static func heardUsContacts(_ nodes: [NodeInfo]) -> [DirectNeighborContact] {
        nodes.compactMap { node in
            guard let heardUs = node.heardUsDirectAt,
                  node.lastDirectHeardAt.map({ heardUs > $0 }) ?? true
            else { return nil }
            return DirectNeighborContact(
                nodeId: node.id,
                timestamp: heardUs,
                snr: node.heardUsSnr ?? node.directSnr,
                rssi: nil,
                latitude: nil,
                longitude: nil
            )
        }
    }

    /// Merges the evidence into `node`, only forward: live packets since the load
    /// win (Windows `ApplyLinkEvidence`). A "hears us" report only counts for a node
    /// that classifies as RF or direct after the other evidence is applied — a
    /// NeighborInfo listing us may itself have arrived via MQTT.
    func apply(to node: NodeInfo, now: Date) {
        if let lastDirectAt {
            let stamp = Int32(clamping: Int(lastDirectAt.timeIntervalSince1970))
            if stamp > node.lastDirectHeard {
                node.lastDirectHeard = stamp
                if let directSnr {
                    node.directSnr = directSnr
                    if node.snrFloat == 0 {
                        node.snrFloat = directSnr
                        node.snr = String(format: "%.1f dB", directSnr)
                    }
                }
                if let directRssi {
                    node.directRssi = directRssi
                    if node.rssiInt == 0 {
                        node.rssiInt = directRssi
                        node.rssi = "\(directRssi) dBm"
                    }
                }
            }
        }
        if let lastRfAt, node.lastRfAt.map({ lastRfAt > $0 }) ?? true {
            node.lastRfAt = lastRfAt
            node.lastRfHops = lastRfHops
        }
        if let lastMqttAt, node.lastMqttAt.map({ lastMqttAt > $0 }) ?? true {
            node.lastMqttAt = lastMqttAt
        }
        if let heardUsAt,
           node.heardUsDirectAt.map({ heardUsAt > $0 }) ?? true,
           [.rf, .direct].contains(NodeLinkClass.classify(node, now: now)) {
            node.heardUsDirectAt = heardUsAt
            if let heardUsSnr { node.heardUsSnr = heardUsSnr }
        }
    }
}
