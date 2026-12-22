import Foundation

/// A node whose failure would cut others off, as far as the observations go.
struct MeshCriticalNode: Equatable, Sendable {
    let id: UInt32
    /// Nodes that would lose their known connection to the main part.
    let cutOff: [UInt32]
    /// How many of them report their own neighbourhood.
    let observedCutOff: Int

    /// At least half of the cut-off nodes report their neighbourhood, so the missing alternative
    /// means something. Otherwise the dependency is only what was observed so far.
    var isConfirmed: Bool { observedCutOff * 2 >= cutOff.count }
}

/// What the failure of nodes would do to the reach of the others.
struct MeshFailureResult: Equatable, Sendable {
    /// The nodes the reach was looked at from, one for each group a failed node belongs to.
    var roots: [UInt32] = []
    /// Nodes without any known path afterwards.
    var lost: [UInt32] = []
    /// Nodes that keep a known path, but only one with more relays than the hop limit allows:
    /// before the failure they were within it.
    var outOfReach: [UInt32] = []
}

/// What a node carries. A mesh with many links has few nodes whose failure cuts others off, and
/// still some nodes do most of the work: the ones on the hills, through which the short paths run.
/// Their failure leaves a path, but one with more relays than the hop limit allows.
struct MeshNodeLoad: Equatable, Sendable {
    let id: UInt32
    /// Ordered pairs of other nodes that reach each other within the hop limit and no longer do
    /// when this node fails.
    let pairsLost: Int
    /// All pairs of the group that reach each other within the hop limit, without the pairs the
    /// node is part of itself.
    let pairsTotal: Int

    var share: Double { pairsTotal > 0 ? Double(pairsLost) / Double(pairsTotal) : 0 }
    var isLoadBearing: Bool { share >= MeshGraphAnalysis.loadBearingShare }
    var isHeavy: Bool { share >= MeshGraphAnalysis.heavyLoadShare }
}

struct MeshGraphSummary: Equatable, Sendable {
    /// Nodes this client heard itself, without our own.
    var nodesHeard = 0
    var nodesHeardOverRf = 0
    var nodesOnlyViaMqtt = 0
    /// Heard nodes that take part in at least one known link.
    var heardNodesWithLink = 0
    var edges = 0
    var bidirectionalEdges = 0
    /// Groups of nodes that are connected among themselves, largest first.
    var components: [[UInt32]] = []
    /// Radio links between us and each node we can reach over known links (1 = direct neighbour).
    var linksFromOwn: [UInt32: Int] = [:]
    var hopLimit = MeshGraphAnalysis.defaultHopLimit
    /// Reachable over known links, but only with more relays than the hop limit allows.
    var beyondHopLimit: [UInt32] = []
    /// Most cut-off nodes first.
    var critical: [MeshCriticalNode] = []

    /// Share of the heard nodes with a known link: how much of the mesh the structure figures can
    /// speak about at all.
    var topologyCoverage: Double { nodesHeard > 0 ? Double(heardNodesWithLink) / Double(nodesHeard) : 0 }
}

/// Structure of the observed mesh, ported from the Windows client's `GraphAnalysis`.
///
/// Meshtastic floods: every node that rebroadcasts passes a packet on, up to the hop limit. So
/// reach is a chain of relaying nodes, and a Client Mute can end such a chain but is never a link
/// in it. Links count in both directions, also where only one was observed: most radio links work
/// both ways, and one-way evidence is mostly a missing report.
enum MeshGraphAnalysis {
    /// A node counts as critical when at least this many others would be cut off. One leaf behind
    /// a node is the normal edge of a mesh.
    static let minCutOff = 2
    /// Default of the firmware. What a node carries depends on the hop limit of every sender in
    /// the mesh, which the client does not know; our own setting says nothing about the others.
    static let defaultHopLimit = 3
    static let hopLimitChoices = 3...7
    /// From this share of the connections on a node counts as load-bearing. Starting values the
    /// Windows client chose on the Hessian mesh of December 2026.
    static let loadBearingShare = 0.03
    /// From this share on the failure of the node is felt in the whole mesh.
    static let heavyLoadShare = 0.10
    /// In a handful of nodes every one carries a large share; the ones that matter there are found
    /// as critical anyway.
    static let minLoadGroup = 12
    /// Per group the best connected relaying nodes are examined.
    static let maxLoadCandidates = 150

    // MARK: - Reach

    /// Breadth-first search that keeps its buffers between runs.
    private struct Flood {
        let partners: [[Int]]
        let relays: [Bool]
        /// Nodes taken out of service.
        var isDown: [Bool]
        /// Radio links on the shortest way from the start, -1 = not reached.
        private(set) var distance: [Int]
        /// The reached nodes, nearest first, starting with the start itself.
        private(set) var order: [Int] = []

        init(_ graph: MeshGraph) {
            partners = graph.partners
            relays = graph.relays
            isDown = Array(repeating: false, count: graph.ids.count)
            distance = Array(repeating: -1, count: graph.ids.count)
        }

        mutating func run(from start: Int, maxLinks: Int = .max) {
            for node in order { distance[node] = -1 }
            order.removeAll(keepingCapacity: true)
            guard !isDown[start] else { return }
            distance[start] = 0
            order.append(start)
            var head = 0
            while head < order.count {
                let node = order[head]
                head += 1
                // A node that does not relay heard the packet and ends the chain.
                guard distance[node] < maxLinks, node == start || relays[node] else { continue }
                for partner in partners[node] where distance[partner] < 0 && !isDown[partner] {
                    distance[partner] = distance[node] + 1
                    order.append(partner)
                }
            }
        }
    }

    /// Nodes reachable from `start` over known links, with the number of radio links on the
    /// shortest way.
    static func reach(_ graph: MeshGraph, from start: UInt32) -> [UInt32: Int] {
        guard let start = graph.index[start] else { return [:] }
        var flood = Flood(graph)
        flood.run(from: start)
        return Dictionary(uniqueKeysWithValues: flood.order.map { (graph.ids[$0], flood.distance[$0]) })
    }

    /// Connected groups by known links alone, whatever the roles, as positions in `graph.ids`.
    private static func connectedGroups(_ graph: MeshGraph) -> [[Int]] {
        var isSeen = Array(repeating: false, count: graph.ids.count)
        var result: [[Int]] = []
        for start in graph.ids.indices where !isSeen[start] && !graph.partners[start].isEmpty {
            isSeen[start] = true
            var group = [start]
            var head = 0
            while head < group.count {
                for partner in graph.partners[group[head]] where !isSeen[partner] {
                    isSeen[partner] = true
                    group.append(partner)
                }
                head += 1
            }
            result.append(group.sorted())
        }
        return result.sorted { $0.count != $1.count ? $0.count > $1.count : $0[0] < $1[0] }
    }

    /// The node a group is looked at from: our own if it belongs to the group and is in service,
    /// otherwise the best connected relaying node.
    private static func rootNode(of group: [Int], in graph: MeshGraph, without down: Set<Int> = []) -> Int? {
        let inService = group.filter { !down.contains($0) }
        if let own = graph.index[graph.ownNodeId], inService.contains(own) { return own }
        return inService.min { first, second in
            if graph.relays[first] != graph.relays[second] { return graph.relays[first] }
            let counts = (graph.partners[first].count, graph.partners[second].count)
            return counts.0 != counts.1 ? counts.0 > counts.1 : first < second
        }
    }

    // MARK: - Failure

    /// What the failure of these nodes at once would do to every group one of them belongs to.
    static func simulateFailure(of failed: Set<UInt32>, in graph: MeshGraph, hopLimit: Int) -> MeshFailureResult {
        let down = Set(failed.compactMap { graph.index[$0] })
        var before = Flood(graph)
        var after = Flood(graph)
        for node in down { after.isDown[node] = true }
        var result = MeshFailureResult()
        for group in connectedGroups(graph) where group.contains(where: down.contains) {
            guard let root = rootNode(of: group, in: graph, without: down) else { continue }
            result.roots.append(graph.ids[root])
            before.run(from: root)
            after.run(from: root)
            for node in before.order where !down.contains(node) {
                if after.distance[node] < 0 {
                    result.lost.append(graph.ids[node])
                } else if before.distance[node] <= hopLimit + 1, after.distance[node] > hopLimit + 1 {
                    // The hop limit counts relays, so a packet crosses at most one link more.
                    result.outOfReach.append(graph.ids[node])
                }
            }
        }
        result.lost.sort()
        result.outOfReach.sort()
        return result
    }

    // MARK: - Summary

    static func summary(_ graph: MeshGraph, hopLimit: Int = defaultHopLimit) -> MeshGraphSummary {
        let groups = connectedGroups(graph)
        let heard = graph.nodes.values.filter { $0.isHeard && !$0.isOwn }
        var summary = MeshGraphSummary(
            nodesHeard: heard.count,
            nodesHeardOverRf: heard.filter(\.heardOverRf).count,
            nodesOnlyViaMqtt: heard.filter(\.isOnlyViaMqtt).count,
            heardNodesWithLink: heard.filter { graph.partnerCount(of: $0.id) > 0 }.count,
            edges: graph.edges.count,
            bidirectionalEdges: graph.edges.filter(\.isBidirectional).count,
            components: groups.map { $0.map { graph.ids[$0] } },
            hopLimit: hopLimit
        )
        summary.linksFromOwn = reach(graph, from: graph.ownNodeId)
        summary.linksFromOwn[graph.ownNodeId] = nil
        summary.beyondHopLimit = summary.linksFromOwn.filter { $0.value > hopLimit + 1 }.map(\.key).sorted()
        summary.critical = groups.filter { $0.count >= 3 }
            .flatMap { criticalNodes(in: $0, of: graph) }
            .sorted { $0.cutOff.count != $1.cutOff.count ? $0.cutOff.count > $1.cutOff.count : $0.id < $1.id }
        return summary
    }

    private static func criticalNodes(in group: [Int], of graph: MeshGraph) -> [MeshCriticalNode] {
        guard let root = rootNode(of: group, in: graph) else { return [] }
        var before = Flood(graph)
        var after = Flood(graph)
        before.run(from: root)
        var result: [MeshCriticalNode] = []
        for node in group where node != root && graph.relays[node] && graph.partners[node].count >= 2 {
            if Task.isCancelled { return result }
            after.isDown[node] = true
            after.run(from: root)
            after.isDown[node] = false
            let cutOff = before.order.filter { $0 != node && after.distance[$0] < 0 }.map { graph.ids[$0] }.sorted()
            guard cutOff.count >= minCutOff else { continue }
            result.append(MeshCriticalNode(
                id: graph.ids[node],
                cutOff: cutOff,
                observedCutOff: cutOff.filter { graph.nodes[$0]?.reportsNeighbourhood == true }.count
            ))
        }
        return result
    }

    // MARK: - Load

    /// What each node carries, the heaviest first; nodes that carry nothing are left out. For every
    /// node of a group the nodes it reaches within the hop limit are counted, and again with each
    /// candidate taken out of service.
    static func loads(_ graph: MeshGraph, hopLimit: Int = defaultHopLimit) -> [MeshNodeLoad] {
        let maxLinks = max(1, hopLimit) + 1
        var result: [MeshNodeLoad] = []
        var before = Flood(graph)
        var after = Flood(graph)
        for group in connectedGroups(graph) where group.count >= minLoadGroup {
            let candidates = group.filter { graph.relays[$0] && graph.partners[$0].count >= 2 }
                .sorted {
                    let counts = (graph.partners[$0].count, graph.partners[$1].count)
                    return counts.0 != counts.1 ? counts.0 > counts.1 : $0 < $1
                }
                .prefix(maxLoadCandidates)
            var isCandidate = Array(repeating: false, count: graph.ids.count)
            for node in candidates { isCandidate[node] = true }

            var lost = Array(repeating: 0, count: graph.ids.count)
            // Pairs a node is part of, as the one end or the other.
            var ownPairs = Array(repeating: 0, count: graph.ids.count)
            var total = 0
            for start in group {
                if Task.isCancelled { return [] }
                before.run(from: start, maxLinks: maxLinks)
                let reached = before.order.dropFirst()
                total += reached.count
                ownPairs[start] += reached.count
                for node in reached { ownPairs[node] += 1 }
                // Nothing runs through a node at the far end of the reach.
                for node in reached where isCandidate[node] && before.distance[node] < maxLinks {
                    after.isDown[node] = true
                    after.run(from: start, maxLinks: maxLinks)
                    after.isDown[node] = false
                    for target in reached where target != node && after.distance[target] < 0 { lost[node] += 1 }
                }
            }
            for node in group where lost[node] > 0 {
                result.append(MeshNodeLoad(
                    id: graph.ids[node], pairsLost: lost[node], pairsTotal: max(0, total - ownPairs[node])
                ))
            }
        }
        return result.sorted { $0.share != $1.share ? $0.share > $1.share : $0.id < $1.id }
    }
}
