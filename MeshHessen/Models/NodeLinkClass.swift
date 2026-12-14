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
