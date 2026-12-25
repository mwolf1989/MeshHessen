import Foundation

/// The latest traceroute this client asked for towards a node.
struct TracerouteAttempt: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        /// Not answered yet, and still within the time an answer may take.
        case pending
        case answered
        case unanswered
    }

    var requestedAt: Date
    var outcome: Outcome
}

/// One line of "needs attention".
struct ObservatoryFinding: Equatable, Sendable {
    enum Severity: Int, Comparable, Sendable {
        case info, warning, alert

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    enum Kind: Equatable, Sendable {
        /// What the mesh health of the connected station already names.
        case station(MeshHealthIssue)
        case stationHint(MeshHealthHint)
        case ownPositionMissing(links: Int)
        /// Everything we reach over the radio runs through this node.
        case onlyNeighbour(UInt32, behind: Int)
        case critical(MeshCriticalNode)
        /// Nobody knows who else hears the nodes behind it.
        case openCritical(MeshCriticalNode, tracerouteTo: UInt32)
        case loadBearing(MeshNodeLoad, hopLimit: Int)
        case islands(groups: Int, nodes: Int)
        case beyondHopLimit(nodes: Int, hopLimit: Int)
        case lowCoverage(known: Int, heard: Int)
        case onlyViaMqtt(nodes: Int)
    }

    var severity: Severity
    var kind: Kind
    /// The nodes it is about.
    var nodes: [UInt32] = []
    /// The traceroute an open finding suggests, when it was asked for lately.
    var attempt: TracerouteAttempt?
}

/// The list "needs attention" of the observatory, ported from the Windows client. Rule-based: every
/// entry names what was observed. Structure findings say whether a dependency is confirmed or only
/// what was observed so far. Nothing here sends anything by itself.
enum ObservatoryFindings {
    /// From this many cut-off nodes on a confirmed critical node is an alert.
    static let criticalAlertNodes = 10
    static let maxListed = 5
    static let lowCoverage = 0.5
    /// A suggested traceroute counts as made when one was asked for within this time.
    static let tracerouteFresh: TimeInterval = 86_400

    /// Worst first; within one severity in the order of the rules.
    static func build(
        graph: MeshGraph,
        summary: MeshGraphSummary,
        health: MeshHealthReport? = nil,
        loads: [MeshNodeLoad] = [],
        loadHopLimit: Int = MeshGraphAnalysis.defaultHopLimit,
        traceroutes: [UInt32: TracerouteAttempt] = [:],
        now: Date
    ) -> [ObservatoryFinding] {
        var list = station(health)
        list += ownNode(graph, summary)
        list += critical(graph, summary, traceroutes: traceroutes, now: now)
        list += loads.filter(\.isLoadBearing).prefix(maxListed).map {
            ObservatoryFinding(
                severity: $0.isHeavy ? .warning : .info,
                kind: .loadBearing($0, hopLimit: loadHopLimit), nodes: [$0.id]
            )
        }
        list += reach(graph, summary)
        // `sorted` is not documented as stable, so the position decides between equals.
        return list.enumerated()
            .sorted { ($1.element.severity, $0.offset) < ($0.element.severity, $1.offset) }
            .map(\.element)
    }

    private static func station(_ health: MeshHealthReport?) -> [ObservatoryFinding] {
        guard let health else { return [] }
        return health.issues.map {
            ObservatoryFinding(severity: $0.severity == .alert ? .alert : .warning, kind: .station($0))
        } + health.hints.map { ObservatoryFinding(severity: .info, kind: .stationHint($0)) }
    }

    /// Our only neighbour, when everything beyond it is reached through it. Who we hear ourselves
    /// is known completely, so this is no guess.
    private static func onlyNeighbour(_ graph: MeshGraph, _ summary: MeshGraphSummary) -> UInt32? {
        guard let own = graph.index[graph.ownNodeId], graph.partners[own].count == 1,
              summary.linksFromOwn.count > 1 else { return nil }
        return graph.ids[graph.partners[own][0]]
    }

    private static func ownNode(_ graph: MeshGraph, _ summary: MeshGraphSummary) -> [ObservatoryFinding] {
        var list: [ObservatoryFinding] = []
        let links = graph.partnerCount(of: graph.ownNodeId)
        if links > 0, graph.nodes[graph.ownNodeId]?.latitude == nil {
            list.append(ObservatoryFinding(severity: .warning, kind: .ownPositionMissing(links: links)))
        }
        if let neighbour = onlyNeighbour(graph, summary) {
            list.append(ObservatoryFinding(
                severity: .warning,
                kind: .onlyNeighbour(neighbour, behind: summary.linksFromOwn.count - 1), nodes: [neighbour]
            ))
        }
        return list
    }

    private static func critical(
        _ graph: MeshGraph, _ summary: MeshGraphSummary,
        traceroutes: [UInt32: TracerouteAttempt], now: Date
    ) -> [ObservatoryFinding] {
        // Our only neighbour is named once, in `ownNode`.
        let own = onlyNeighbour(graph, summary)
        let nodes = summary.critical.filter { $0.id != own }
        let confirmed = nodes.filter(\.isConfirmed).prefix(maxListed).map {
            ObservatoryFinding(
                severity: $0.cutOff.count >= criticalAlertNodes ? .alert : .warning,
                kind: .critical($0), nodes: [$0.id] + $0.cutOff
            )
        }
        let open = nodes.filter { !$0.isConfirmed }.prefix(maxListed).compactMap { node -> ObservatoryFinding? in
            guard let target = tracerouteTarget(behind: node, in: graph) else { return nil }
            return ObservatoryFinding(
                severity: .info,
                kind: .openCritical(node, tracerouteTo: target),
                nodes: [node.id] + node.cutOff,
                attempt: traceroutes[target].flatMap {
                    now.timeIntervalSince($0.requestedAt) <= tracerouteFresh ? $0 : nil
                }
            )
        }
        return confirmed + open
    }

    /// The traceroute that says most: to a node behind it that we hear over the radio and that
    /// relays.
    private static func tracerouteTarget(behind critical: MeshCriticalNode, in graph: MeshGraph) -> UInt32? {
        critical.cutOff.compactMap { graph.nodes[$0] }.min { first, second in
            if first.heardOverRf != second.heardOverRf { return first.heardOverRf }
            if first.relays != second.relays { return first.relays }
            let counts = (graph.partnerCount(of: first.id), graph.partnerCount(of: second.id))
            return counts.0 != counts.1 ? counts.0 > counts.1 : first.id < second.id
        }?.id
    }

    private static func reach(_ graph: MeshGraph, _ summary: MeshGraphSummary) -> [ObservatoryFinding] {
        var list: [ObservatoryFinding] = []
        if graph.partnerCount(of: graph.ownNodeId) > 0 {
            let islands = summary.components.filter { $0.count >= 3 && !$0.contains(graph.ownNodeId) }
            if !islands.isEmpty {
                let nodes = islands.flatMap { $0 }
                list.append(ObservatoryFinding(
                    severity: .info, kind: .islands(groups: islands.count, nodes: nodes.count), nodes: nodes
                ))
            }
        }
        if !summary.beyondHopLimit.isEmpty {
            list.append(ObservatoryFinding(
                severity: .info,
                kind: .beyondHopLimit(nodes: summary.beyondHopLimit.count, hopLimit: summary.hopLimit),
                nodes: summary.beyondHopLimit
            ))
        }
        if summary.nodesHeard >= 5, summary.topologyCoverage < lowCoverage {
            list.append(ObservatoryFinding(
                severity: .info,
                kind: .lowCoverage(known: summary.heardNodesWithLink, heard: summary.nodesHeard)
            ))
        }
        if summary.nodesOnlyViaMqtt > 0 {
            list.append(ObservatoryFinding(
                severity: .info, kind: .onlyViaMqtt(nodes: summary.nodesOnlyViaMqtt),
                nodes: graph.nodes.values.filter { $0.isOnlyViaMqtt && !$0.isOwn }.map(\.id).sorted()
            ))
        }
        return list
    }
}
