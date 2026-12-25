import Foundation

/// The texts of the mesh observatory. What was only observed is worded as an observation, and what
/// is confirmed says by what. Numbers are formatted first, so the texts themselves only hold strings.
enum ObservatoryText {
    typealias NodeName = (UInt32) -> String

    // MARK: - Findings

    static func title(of finding: ObservatoryFinding, nameOf: NodeName) -> String {
        switch finding.kind {
        case .station(let issue):
            return MeshHealthText.text(for: issue)
        case .stationHint(let hint):
            return MeshHealthText.text(for: hint)
        case .ownPositionMissing:
            return String(localized: "Your own node has no position")
        case .onlyNeighbour(let id, _):
            let name = nameOf(id)
            return String(localized: "\(name) is the only known radio neighbor of your node")
        case .critical(let node):
            let name = nameOf(node.id)
            let count = whole(node.cutOff.count)
            return String(localized: "\(name): \(count) nodes depend on this node")
        case .openCritical(let node, _):
            let name = nameOf(node.id)
            let count = whole(node.cutOff.count)
            return String(localized: "\(name): \(count) nodes observed only through this node")
        case .loadBearing(let load, _):
            let name = nameOf(load.id)
            let share = percent(load.share)
            return String(localized: "\(name) carries \(share) of the connections in the mesh")
        case .islands(let groups, let nodes):
            let nodeCount = whole(nodes)
            if groups == 1 {
                return String(localized: "One group of \(nodeCount) nodes without a known radio path to you")
            }
            let groupCount = whole(groups)
            return String(localized: "\(groupCount) groups with \(nodeCount) nodes in total without a known radio path to you")
        case .beyondHopLimit(let nodes, let hopLimit):
            let limit = whole(hopLimit)
            if nodes == 1 { return String(localized: "One node lies beyond the hop limit of \(limit)") }
            let count = whole(nodes)
            return String(localized: "\(count) nodes lie beyond the hop limit of \(limit)")
        case .lowCoverage(let known, let heard):
            let knownCount = whole(known)
            let heardCount = whole(heard)
            return String(localized: "Only \(knownCount) of \(heardCount) nodes heard have a known radio link")
        case .onlyViaMqtt(let nodes):
            if nodes == 1 { return String(localized: "One node arrived only over MQTT") }
            let count = whole(nodes)
            return String(localized: "\(count) nodes arrived only over MQTT")
        }
    }

    static func detail(of finding: ObservatoryFinding, nameOf: NodeName) -> String {
        switch finding.kind {
        case .station, .stationHint:
            return String(localized: "From the mesh health of your own station.")
        case .ownPositionMissing(let links):
            let count = whole(links)
            return String(localized: "It is therefore not on the map, and its radio links (\(count)) are missing there. You can set a position in the settings.")
        case .onlyNeighbour:
            return String(localized: "Everything your node reaches over the radio runs through this one node. If it fails, your node is cut off from the mesh.")
        case .critical(let node):
            let observed = whole(node.observedCutOff)
            let count = whole(node.cutOff.count)
            return String(localized: "Confirmed: \(observed) of \(count) of these nodes report their neighbors themselves and name no other path. A second radio path or a safe power supply pays off here.")
        case .openCritical(_, let target):
            let name = nameOf(target)
            return String(localized: "Not confirmed: who else hears these nodes was never reported. A traceroute to \(name) shows whether there is a second path.")
        case .loadBearing(_, let hopLimit):
            let limit = whole(hopLimit)
            return String(localized: "If the node fails, so many pairs of nodes no longer reach each other with a hop limit of \(limit). Hardly anyone is cut off then, but the paths become too long.")
        case .islands:
            return String(localized: "They hear each other. A path to your node was not observed.")
        case .beyondHopLimit:
            return String(localized: "Over the known links more relays would be needed than your node allows. Shorter paths may exist but were not observed.")
        case .lowCoverage:
            return String(localized: "The structure figures only speak about this part. Traceroutes to single nodes fill the gaps.")
        case .onlyViaMqtt:
            return String(localized: "No radio path to you is confirmed for them.")
        }
    }

    static func text(for attempt: TracerouteAttempt) -> String {
        let time = attempt.requestedAt.formatted(date: .abbreviated, time: .shortened)
        switch attempt.outcome {
        case .pending:
            return String(localized: "Traceroute of \(time): running. The answer can take up to three minutes.")
        case .answered:
            return String(localized: "Traceroute of \(time): answered. The measured links are included.")
        case .unanswered:
            return String(localized: "Traceroute of \(time): no answer.")
        }
    }

    // MARK: - Failure simulation

    static func failureLines(
        _ result: MeshFailureResult, failed: Set<UInt32>, snapshot: MeshObservatorySnapshot, nameOf: NodeName
    ) -> [String] {
        guard !result.roots.isEmpty else {
            return [String(localized: "Nothing can be said about a failure: no link to a remaining node is known.")]
        }
        var lines: [String] = []
        if result.lost.isEmpty {
            lines.append(String(localized: "By the known links nobody is cut off."))
        } else {
            let count = whole(result.lost.count)
            let observed = result.lost.filter { snapshot.graph.nodes[$0]?.reportsNeighbourhood == true }.count
            lines.append(String(localized: "Nodes that lose their known radio path: \(count)"))
            if observed * 2 >= result.lost.count {
                let known = whole(observed)
                lines.append(String(localized: "Confirmed: \(known) of \(count) affected nodes report their neighbors themselves."))
            } else {
                lines.append(String(localized: "Not confirmed: hardly any of the affected nodes reports its neighbors. There may be further paths."))
            }
        }
        let limit = whole(snapshot.request.hopLimit)
        if !result.outOfReach.isEmpty {
            let count = whole(result.outOfReach.count)
            lines.append(String(localized: "Nodes that stay connected, but only over more relays than a hop limit of \(limit) allows: \(count)"))
        }
        if failed.count == 1, let id = failed.first, let load = snapshot.loads[id] {
            let share = percent(load.share, digits: 1)
            lines.append(String(localized: "In the whole mesh the node carries \(share) of the connections, computed with a hop limit of \(limit)."))
        }
        if failed.contains(snapshot.graph.ownNodeId), let root = result.roots.first {
            let name = nameOf(root)
            lines.append(String(localized: "Your own node has failed too, so this is seen from \(name), the best connected node that stays."))
        }
        return lines
    }

    // MARK: - Nodes and links

    /// Why a node stands where it stands in the list.
    static func rank(of node: MeshGraphNode, in snapshot: MeshObservatorySnapshot) -> String {
        var parts: [String] = []
        if !node.role.isEmpty { parts.append(node.roleLabel) }
        if let critical = snapshot.critical[node.id] {
            let count = whole(critical.cutOff.count)
            parts.append(critical.isConfirmed
                ? String(localized: "\(count) nodes depend on it")
                : String(localized: "\(count) nodes observed only through it"))
        }
        if let load = snapshot.loads[node.id], load.share >= 0.001 {
            let share = percent(load.share, digits: 1)
            parts.append(String(localized: "carries \(share)"))
        }
        let links = whole(snapshot.graph.partnerCount(of: node.id))
        parts.append(String(localized: "links: \(links)"))
        return parts.joined(separator: " · ")
    }

    static func facts(about node: MeshGraphNode, in snapshot: MeshObservatorySnapshot) -> [String] {
        var lines: [String] = []
        if node.isOwn {
            lines.append(String(localized: "Your node"))
        } else {
            if node.heardOverRf {
                lines.append(String(localized: "Heard over the radio"))
            } else if node.heardViaMqtt {
                lines.append(String(localized: "Heard only over MQTT"))
            } else {
                lines.append(String(localized: "Not heard in the period"))
            }
            switch snapshot.summary.linksFromOwn[node.id] {
            case nil: lines.append(String(localized: "No known radio path to you"))
            case 1?: lines.append(String(localized: "Direct neighbor of your node"))
            case let links?:
                let relays = whole(links - 1)
                lines.append(String(localized: "Relays to you over known links: \(relays)"))
            }
        }
        if !node.relays { lines.append(String(localized: "Does not relay: role Client Mute")) }
        if node.latitude == nil { lines.append(String(localized: "Position unknown, so the node is not on the map")) }
        return lines
    }

    static func link(_ edge: MeshGraphEdge, seenFrom id: UInt32, snrLimitDb: Double, now: Date) -> String {
        let isHearing = edge.a == id ? edge.aHearsB != nil : edge.bHearsA != nil
        let direction = edge.isBidirectional
            ? String(localized: "both directions")
            : isHearing ? String(localized: "hears it") : String(localized: "is heard by it")
        let reading: String
        if let snr = edge.weakestSnr {
            let reserve = decibel(snr - snrLimitDb)
            reading = String(localized: "\(reserve) reserve")
        } else {
            reading = String(localized: "no SNR")
        }
        var sources: [String] = []
        if edge.sources.contains(.ownReception) { sources.append(String(localized: "own reception")) }
        if edge.sources.contains(.traceroute) { sources.append(String(localized: "Traceroute")) }
        if edge.sources.contains(.neighborInfo) { sources.append(String(localized: "NeighborInfo")) }
        let hours = Int(max(0, now.timeIntervalSince(edge.lastSeen)) / 3_600)
        let age: String
        if hours < 48 {
            let count = whole(hours)
            age = String(localized: "\(count) h ago")
        } else {
            let count = whole(hours / 24)
            age = String(localized: "\(count) days ago")
        }
        return [direction, reading, sources.joined(separator: ", "), age].joined(separator: " · ")
    }

    // MARK: - Numbers

    static func whole(_ value: Int) -> String { value.formatted() }

    /// A share 0…1 in percent.
    static func percent(_ share: Double, digits: Int = 0) -> String {
        (share * 100).formatted(.number.precision(.fractionLength(digits))) + " %"
    }

    private static func decibel(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1))) + " dB"
    }
}
