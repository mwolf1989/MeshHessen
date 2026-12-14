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

// MARK: - Display

/// One line of the link tooltip: which evidence puts a node in its link class
/// (Windows `NodeInfo.LinkTooltip`).
enum NodeLinkTooltipLine: Equatable, Sendable {
    case directHeard(at: Date, snr: Float?)
    case directDevice(at: Date?)
    case heardUs(at: Date, snr: Float?)
    case rf(at: Date?, hops: Int?)
    case mqttOnlyLastRf(at: Date)
    case mqttOnly
    case unknown
    case lastViaMqtt
    case hopsUnknown
    case memory(hours: Int)

    func text(now: Date) -> String {
        switch self {
        case .directHeard(let at, let snr):
            return String(localized: "Heard directly \(Self.age(at, now: now)) (SNR \(Self.snrText(snr)))")
        case .directDevice(let at):
            return String(localized: "Heard directly \(Self.age(at, now: now)) (per the device's NodeDB)")
        case .heardUs(let at, let snr):
            return String(localized: "Hears us directly \(Self.age(at, now: now)) (SNR \(Self.snrText(snr)), from neighbor info/traceroute)")
        case .rf(let at, let hops):
            return String(localized: "Heard over the radio \(Self.age(at, now: now)) (\(hops.map(String.init) ?? "?") hops)")
        case .mqttOnlyLastRf(let at):
            return String(localized: "MQTT only – last radio contact \(Self.age(at, now: now))")
        case .mqttOnly:
            return String(localized: "MQTT only – no radio contact of our own")
        case .unknown:
            return String(localized: "No radio contact of our own known")
        case .lastViaMqtt:
            return String(localized: "Last packet came via MQTT")
        case .hopsUnknown:
            return String(localized: "Hop count of the last packet unknown (does not count as direct)")
        case .memory(let hours):
            return String(localized: "Radio contacts count for \(hours) hours")
        }
    }

    private static func snrText(_ snr: Float?) -> String {
        snr.map { String(format: "%.1f", $0) } ?? "–"
    }

    private static func age(_ date: Date?, now: Date) -> String {
        guard let date else { return "–" }
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return String(localized: "just now") }
        if seconds < 3600 { return String(localized: "\(Int(seconds / 60)) min ago") }
        if seconds < 48 * 3600 { return String(localized: "\(Int(seconds / 3600)) h ago") }
        return String(localized: "\(Int(seconds / 86_400)) days ago")
    }
}

extension NodeInfo {
    /// Evidence behind `NodeLinkClass.classify` for the SNR column and tile tooltip.
    func linkTooltipLines(now: Date, memory: TimeInterval = NodeLinkClass.memory) -> [NodeLinkTooltipLine] {
        func fresh(_ date: Date?) -> Bool {
            guard let date else { return false }
            return now.timeIntervalSince(date) <= memory
        }
        let linkClass = NodeLinkClass.classify(self, now: now, memory: memory)
        var lines: [NodeLinkTooltipLine] = []
        switch linkClass {
        case .direct:
            if let direct = lastDirectHeardAt, fresh(direct) {
                lines.append(.directHeard(at: direct, snr: directSnr))
            } else if !viaMqtt && hopsAway == 0 {
                lines.append(.directDevice(at: lastHeardAt))
            }
            if let heardUs = heardUsDirectAt, fresh(heardUs) {
                lines.append(.heardUs(at: heardUs, snr: heardUsSnr))
            }
        case .rf:
            let own = fresh(lastRfAt)
            lines.append(.rf(at: own ? lastRfAt : lastHeardAt, hops: own ? lastRfHops : hopsAway))
        case .mqttOnly:
            let lastRf = [lastDirectHeardAt, lastRfAt].compactMap { $0 }.max()
            lines.append(lastRf.map { .mqttOnlyLastRf(at: $0) } ?? .mqttOnly)
        case .unknown:
            lines.append(.unknown)
        }
        if viaMqtt && linkClass != .mqttOnly {
            lines.append(.lastViaMqtt)
        } else if hopsAway == nil && !viaMqtt {
            lines.append(.hopsUnknown)
        }
        lines.append(.memory(hours: Int(memory / 3600)))
        return lines
    }

    /// Tooltip of the SNR column and the tile's path row.
    var linkTooltip: String {
        let now = Date()
        return linkTooltipLines(now: now).map { $0.text(now: now) }.joined(separator: "\n")
    }

    /// SNR column (Windows `SnrDisplay`): always the LAST packet's path — the SNR of a
    /// direct packet, "N hops" for a relayed one (its SNR is the last hop's), "? hops"
    /// when the hop count is unknown, "MQTT" (or "x.x / MQTT" with an earlier direct SNR).
    var snrDisplay: String {
        if isOwnNode { return "-" }
        if viaMqtt {
            return directSnr.map { String(format: "%.1f / MQTT", $0) } ?? "MQTT"
        }
        if let hopsAway, hopsAway > 0 { return localizedHopCount(hopsAway) }
        if hopsAway == nil { return lastHeard > 0 ? String(localized: "? hops") : "-" }
        return snrFloat != 0 ? String(format: "%.1f dB", snrFloat) : "-"
    }

    /// RSSI column (Windows `RssiDisplay`): only when the last packet was our own
    /// direct reception (0 hops, not MQTT), otherwise empty.
    var rssiDisplay: String {
        guard !isOwnNode, hopsAway == 0, !viaMqtt, rssiInt != 0 else { return "" }
        return "\(rssiInt) dBm"
    }
}
