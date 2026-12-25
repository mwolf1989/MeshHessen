import Foundation

/// Everything the observatory window shows, evaluated at one moment.
struct MeshObservatorySnapshot: Sendable {
    struct Request: Equatable, Sendable {
        var days = 7
        /// Hop limit of our own node, for what we reach ourselves.
        var ownHopLimit = MeshGraphAnalysis.defaultHopLimit
        /// Hop limit the load of the nodes and the failure simulation are computed with.
        var hopLimit = MeshGraphAnalysis.defaultHopLimit
    }

    let request: Request
    let evaluatedAt: Date
    let graph: MeshGraph
    let summary: MeshGraphSummary
    let loads: [UInt32: MeshNodeLoad]
    let critical: [UInt32: MeshCriticalNode]
    let health: MeshHealthReport
    let findings: [ObservatoryFinding]

    /// Reads the recordings and evaluates them; nil when the task was cancelled. `known` is what
    /// the app knows about nodes beyond the recordings, and it outranks them.
    static func evaluate(
        _ request: Request,
        ownNodeId: UInt32,
        known: [MeshGraphNodeInput],
        database: TelemetryDatabaseService,
        now: Date = Date()
    ) -> MeshObservatorySnapshot? {
        let inputs = database.getObservatoryInputs(days: request.days, now: now)
        let graph = MeshGraph(ownNodeId: ownNodeId, nodes: known + inputs.nodes, links: inputs.links)
        let summary = MeshGraphAnalysis.summary(graph, hopLimit: request.ownHopLimit)
        let loads = MeshGraphAnalysis.loads(graph, hopLimit: request.hopLimit)
        // Both stop early when cancelled, so what they returned is not complete.
        guard !Task.isCancelled else { return nil }
        let health = database.getMeshHealth(days: request.days, now: now)
        let findings = ObservatoryFindings.build(
            graph: graph,
            summary: summary,
            health: health,
            loads: loads,
            loadHopLimit: request.hopLimit,
            traceroutes: database.getRecentTraceroutes(
                since: now.addingTimeInterval(-ObservatoryFindings.tracerouteFresh), now: now
            ),
            now: now
        )
        return MeshObservatorySnapshot(
            request: request,
            evaluatedAt: now,
            graph: graph,
            summary: summary,
            loads: Dictionary(uniqueKeysWithValues: loads.map { ($0.id, $0) }),
            critical: Dictionary(uniqueKeysWithValues: summary.critical.map { ($0.id, $0) }),
            health: health,
            findings: findings
        )
    }

    /// The nodes with a known link, those that matter most first.
    var rankedNodes: [MeshGraphNode] {
        graph.nodes.values
            .filter { graph.partnerCount(of: $0.id) > 0 }
            .sorted { first, second in
                let cutOff = (critical[first.id]?.cutOff.count ?? 0, critical[second.id]?.cutOff.count ?? 0)
                if cutOff.0 != cutOff.1 { return cutOff.0 > cutOff.1 }
                let share = (loads[first.id]?.share ?? 0, loads[second.id]?.share ?? 0)
                if share.0 != share.1 { return share.0 > share.1 }
                let partners = (graph.partnerCount(of: first.id), graph.partnerCount(of: second.id))
                return partners.0 != partners.1 ? partners.0 > partners.1 : first.id < second.id
            }
    }
}
