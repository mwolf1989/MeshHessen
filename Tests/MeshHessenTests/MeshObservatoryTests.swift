import Foundation
import Testing

@testable import MeshHessen

// The observed mesh as a graph, ported from the Windows client's ObservatoryGraphTests and
// ObservatoryStoreTests. The rule these tests guard: a link that was not seen is not a link that
// does not exist, so every structure result says whether it is confirmed.

private let me: UInt32 = 0x10
private let r1: UInt32 = 0x21
private let r2: UInt32 = 0x22
private let x: UInt32 = 0x31
private let y: UInt32 = 0x32
private let now = Date(timeIntervalSince1970: 1_781_096_400)

private func link(
    _ observer: UInt32, _ neighbor: UInt32, _ sources: MeshLinkSources = .traceroute,
    snr: Double? = -3, hoursAgo: Double = 1
) -> MeshGraphLinkInput {
    MeshGraphLinkInput(
        observer: observer, neighbor: neighbor, snr: snr, sources: sources,
        lastSeen: now.addingTimeInterval(-hoursAgo * 3_600)
    )
}

private func heard(_ id: UInt32, role: String = "", name: String = "") -> MeshGraphNodeInput {
    MeshGraphNodeInput(id: id, name: name, role: role, lastHeard: now, heardOverRf: true)
}

private func graph(
    own: UInt32 = me, _ nodes: [MeshGraphNodeInput] = [], _ links: [MeshGraphLinkInput]
) -> MeshGraph {
    MeshGraph(ownNodeId: own, nodes: nodes, links: links)
}

@Suite("Mesh graph")
struct MeshGraphTests {
    @Test("The first input that states a value wins, later ones fill the gaps")
    func mergesInputs() {
        let g = graph(
            [
                MeshGraphNodeInput(id: r1, name: "Mine", latitude: 0, longitude: 0),
                MeshGraphNodeInput(id: r1, name: "Stored", role: "router", latitude: 50.2, longitude: 8.5),
                heard(r1),
            ],
            []
        )
        let node = g.nodes[r1]
        #expect(node?.name == "Mine")
        #expect(node?.role == "router")
        #expect(node?.latitude == 50.2)
        #expect(node?.isHeard == true)
        #expect(g.nodes[me]?.isOwn == true)
    }

    @Test("A node that was neither heard nor linked is not part of the picture")
    func leavesOutUnseenNodes() {
        let g = graph([MeshGraphNodeInput(id: x, name: "Never seen"), heard(y)], [link(r1, r2)])
        #expect(g.ids == [me, r1, r2, y])
        #expect(g.nodes[r1]?.isHeard == false)
        #expect(g.nodes[r1]?.displayName == "!00000021")
    }

    @Test("The same link from several sources is one link with all of them")
    func mergesLinks() {
        let g = graph([], [
            link(r1, r2, .traceroute, snr: 4, hoursAgo: 1),
            link(r1, r2, .neighborInfo, snr: -6, hoursAgo: 5),
            link(r2, r1, .traceroute, snr: nil, hoursAgo: 2),
        ])
        #expect(g.links.count == 2)
        #expect(g.edges.count == 1)
        #expect(g.edges[0].aHearsB?.snr == 4)
        #expect(g.edges[0].isBidirectional)
        #expect(g.edges[0].weakestSnr == 4)
        #expect(g.edges[0].sources == [.traceroute, .neighborInfo])
        #expect(g.edges[0].lastSeen == now.addingTimeInterval(-3_600))
    }

    @Test("Unknown hops, broadcasts and links to oneself form no link")
    func rejectsUnusableLinks() {
        let g = graph([], [link(r1, .max), link(0, r1), link(r1, r1)])
        #expect(g.edges.isEmpty)
    }

    @Test("Only Client Mute does not relay", arguments: [
        ("clientMute", false), ("client", true), ("routerLate", true), ("", true),
    ])
    func relaying(role: String, relays: Bool) {
        #expect(MeshGraphNode(id: 1, role: role).relays == relays)
    }
}

@Suite("Mesh graph analysis")
struct MeshGraphAnalysisTests {
    /// Two groups of five behind A and B. The short way between them runs over the hub H (A, H, B),
    /// a long way round over four nodes (A, D1…D4, B). Nobody hangs on H alone.
    private static let a: UInt32 = 0x100
    private static let b: UInt32 = 0x200
    private static let hub: UInt32 = 0x300

    private static func twoGroupsAndAHub(hubRole: String = "router", own: UInt32 = 0) -> MeshGraph {
        var nodes = [heard(a), heard(b), heard(hub, role: hubRole, name: "Hub")]
        var links = [
            link(a, hub), link(hub, b), link(a, 0x401), link(0x401, 0x402),
            link(0x402, 0x403), link(0x403, 0x404), link(0x404, b),
        ]
        nodes += (1...4).map { heard(0x400 + $0) }
        for offset in UInt32(1)...5 {
            nodes += [heard(0x110 + offset), heard(0x210 + offset)]
            links += [link(0x110 + offset, a), link(0x210 + offset, b)]
        }
        return graph(own: own, nodes, links)
    }

    @Test("A muted client hears but does not pass on")
    func mutedClient() {
        let g = graph([heard(r1, role: "clientMute"), heard(x)], [link(me, r1), link(r1, x)])
        #expect(MeshGraphAnalysis.reach(g, from: me) == [me: 0, r1: 1])
        // The muted node itself can still send.
        #expect(MeshGraphAnalysis.reach(g, from: r1).count == 3)
    }

    @Test("The hop limit counts relays, not links")
    func hopLimit() {
        let chain: [UInt32] = [me, 1, 2, 3, 4, 5, 6]
        let summary = MeshGraphAnalysis.summary(
            graph([], zip(chain, chain.dropFirst()).map { link($0, $1) }), hopLimit: 3
        )
        #expect(summary.linksFromOwn.count == 6)
        #expect(summary.linksFromOwn[4] == 4)
        #expect(summary.beyondHopLimit == [5, 6])
    }

    @Test("A relay with nodes behind it is critical, and its failure cuts them off")
    func criticalRelay() {
        let far: UInt32 = 0x41
        let g = graph([], [link(me, r1), link(r1, r2), link(r2, x), link(r2, y), link(me, far)])
        let critical = MeshGraphAnalysis.summary(g).critical
        #expect(critical.map(\.id) == [r1, r2])
        #expect(critical.map(\.cutOff) == [[r2, x, y], [x, y]])

        let failure = MeshGraphAnalysis.simulateFailure(of: [r2], in: g, hopLimit: 3)
        #expect(failure == MeshFailureResult(roots: [me], lost: [x, y]))
    }

    @Test("A second path takes the criticality away, and so does a single leaf")
    func notCritical() {
        let twoPaths = graph([], [link(me, r1), link(me, r2), link(r1, x), link(r2, x), link(r1, y), link(r2, y)])
        #expect(MeshGraphAnalysis.summary(twoPaths).critical.isEmpty)

        let leaf = graph([], [link(me, r1), link(me, r2), link(r1, x)])
        #expect(MeshGraphAnalysis.summary(leaf).critical.isEmpty)
        #expect(MeshGraphAnalysis.simulateFailure(of: [r1], in: leaf, hopLimit: 3).lost == [x])
    }

    @Test("A dependency is confirmed when the nodes behind it report their neighbors")
    func confirmation() {
        let seenInTraceroutes = graph([], [link(me, r1, .ownReception), link(r1, x), link(r1, y)])
        let open = MeshGraphAnalysis.summary(seenInTraceroutes).critical
        #expect(open.map(\.isConfirmed) == [false])

        let reported = graph([], [link(me, r1, .ownReception), link(x, r1, .neighborInfo), link(r1, y)])
        let confirmed = MeshGraphAnalysis.summary(reported).critical
        #expect(confirmed.map(\.isConfirmed) == [true])
        #expect(confirmed.map(\.observedCutOff) == [1])
    }

    @Test("Two nodes failing together cut off what either alone would not")
    func jointFailure() {
        let g = graph([], [link(me, r1), link(me, r2), link(r1, x), link(r2, x), link(r2, y)])
        #expect(MeshGraphAnalysis.simulateFailure(of: [r1], in: g, hopLimit: 3).lost.isEmpty)
        #expect(MeshGraphAnalysis.simulateFailure(of: [r2], in: g, hopLimit: 3).lost == [y])
        #expect(MeshGraphAnalysis.simulateFailure(of: [r1, r2], in: g, hopLimit: 3).lost == [x, y])
    }

    @Test("A group without our node is looked at from its best connected node")
    func island() {
        let center: UInt32 = 0x51
        let bridge: UInt32 = 0x53
        let g = graph([], [
            link(me, r1), link(center, 0x52), link(center, 0x56), link(center, bridge),
            link(bridge, 0x54), link(bridge, 0x55),
        ])
        let summary = MeshGraphAnalysis.summary(g)
        #expect(summary.components.map(\.count) == [6, 2])
        #expect(summary.critical.map(\.id) == [bridge])
        let failure = MeshGraphAnalysis.simulateFailure(of: [bridge], in: g, hopLimit: 3)
        #expect(failure == MeshFailureResult(roots: [center], lost: [0x54, 0x55]))
        // A failure in both groups is looked at in both.
        #expect(MeshGraphAnalysis.simulateFailure(of: [bridge, r1], in: g, hopLimit: 3).roots == [center, me])
    }

    @Test("A node the short paths run over carries the mesh, though its failure cuts nobody off")
    func load() throws {
        let g = Self.twoGroupsAndAHub(own: 0x111)
        #expect(!MeshGraphAnalysis.summary(g).critical.contains { $0.id == Self.hub })

        // Without the hub these no longer meet within four links: every L with every R (50 ordered
        // pairs), A with every R and B with every L (20), A with B (2), D1 with every R and D4 with
        // every L (20).
        let load = try #require(MeshGraphAnalysis.loads(g, hopLimit: 3).first { $0.id == Self.hub })
        #expect(load.pairsLost == 92)
        #expect(load.isHeavy)

        let failure = MeshGraphAnalysis.simulateFailure(of: [Self.hub], in: g, hopLimit: 3)
        #expect(failure.lost.isEmpty)
        #expect(failure.outOfReach == [0x200, 0x211, 0x212, 0x213, 0x214, 0x215, 0x404])

        // With a hop limit that covers the long way round the hub carries nothing.
        #expect(!MeshGraphAnalysis.loads(g, hopLimit: 7).contains { $0.id == Self.hub })
        let muted = Self.twoGroupsAndAHub(hubRole: "clientMute")
        #expect(!MeshGraphAnalysis.loads(muted, hopLimit: 3).contains { $0.id == Self.hub })
    }

    @Test("The failure of our own node is seen from the best connected node that stays")
    func ownFailure() {
        let g = Self.twoGroupsAndAHub(own: Self.a)
        let failure = MeshGraphAnalysis.simulateFailure(of: [Self.a], in: g, hopLimit: 3)
        #expect(failure == MeshFailureResult(roots: [Self.b], lost: [0x111, 0x112, 0x113, 0x114, 0x115]))
    }

    @Test("The summary counts what was heard and how much of it has a link")
    func summary() {
        let g = graph(
            [heard(r1), heard(r2), MeshGraphNodeInput(id: x, heardViaMqtt: true), heard(y), heard(me)],
            [link(me, r1, .ownReception), link(r1, me, .neighborInfo), link(r1, r2)]
        )
        let summary = MeshGraphAnalysis.summary(g)
        #expect(summary.nodesHeard == 4)
        #expect(summary.nodesHeardOverRf == 3)
        #expect(summary.nodesOnlyViaMqtt == 1)
        #expect(summary.heardNodesWithLink == 2)
        #expect(summary.topologyCoverage == 0.5)
        #expect(summary.edges == 2)
        #expect(summary.bidirectionalEdges == 1)
    }

    // MARK: - Findings

    private static func findings(
        _ g: MeshGraph, health: MeshHealthReport? = nil, traceroutes: [UInt32: TracerouteAttempt] = [:]
    ) -> [ObservatoryFinding] {
        ObservatoryFindings.build(
            graph: g, summary: MeshGraphAnalysis.summary(g), health: health,
            loads: MeshGraphAnalysis.loads(g), traceroutes: traceroutes, now: now
        )
    }

    @Test("An open dependency suggests the traceroute that would settle it, until it was made")
    func openDependency() throws {
        let g = graph([heard(r1), heard(x)], [
            link(me, r1, .ownReception), link(me, r2, .ownReception), link(r1, x), link(r1, y),
        ])
        func open(_ attempt: TracerouteAttempt?) throws -> ObservatoryFinding {
            let list = Self.findings(g, traceroutes: attempt.map { [x: $0] } ?? [:])
            return try #require(list.first { if case .openCritical = $0.kind { return true } else { return false } })
        }
        let finding = try open(nil)
        #expect(finding.severity == .info)
        #expect(finding.nodes == [r1, x, y])
        guard case .openCritical(_, let target) = finding.kind else { return }
        // The one we hear over the radio.
        #expect(target == x)

        let recent = TracerouteAttempt(requestedAt: now.addingTimeInterval(-7_200), outcome: .unanswered)
        #expect(try open(recent).attempt == recent)
        let old = TracerouteAttempt(requestedAt: now.addingTimeInterval(-30 * 3_600), outcome: .answered)
        #expect(try open(old).attempt == nil)
    }

    @Test("A single neighbor of our own node is named once and as a warning")
    func onlyNeighbour() {
        let position = MeshGraphNodeInput(id: me, latitude: 50.1, longitude: 8.6)
        let g = graph([position], [link(me, r1, .ownReception), link(r1, x), link(r1, y)])
        #expect(Self.findings(g) == [
            ObservatoryFinding(severity: .warning, kind: .onlyNeighbour(r1, behind: 2), nodes: [r1]),
        ])
    }

    @Test("Our own node without a position is named only when it has links")
    func ownPosition() {
        let g = graph([], [link(me, r1, .ownReception), link(me, r2, .ownReception)])
        #expect(Self.findings(g).map(\.kind) == [.ownPositionMissing(links: 2)])
        #expect(Self.findings(graph([heard(r1)], [])).isEmpty)
    }

    @Test("A confirmed dependency of many nodes is an alert and comes first")
    func alert() {
        let behind = (0..<12).map { UInt32(0x100) + $0 }
        let g = graph([], [link(me, r1, .ownReception), link(me, r2, .ownReception)]
            + behind.map { link($0, r1, .neighborInfo) })
        let first = Self.findings(g).first
        #expect(first?.severity == .alert)
        #expect(first?.nodes == [r1] + behind)
    }

    @Test("The heavy hub, the low coverage and what mesh health names are listed")
    func otherFindings() {
        let hub = Self.findings(Self.twoGroupsAndAHub())
        #expect(hub.contains { $0.nodes == [Self.hub] && $0.severity == .warning })

        let sparse = graph((0..<10).map { heard(0x200 + $0) }, [link(me, 0x200, .ownReception)])
        #expect(Self.findings(sparse).contains { $0.kind == .lowCoverage(known: 1, heard: 10) })

        var health = MeshHealthReport()
        health.issues = [.transmitQueueOverflow(dropped: 3, hours: 2.5), .receptionLost(currentPerHour: 0, usualPerHour: 40)]
        health.hints = [.reboots(3)]
        let station = Self.findings(graph([], []), health: health)
        #expect(station.map(\.severity) == [.alert, .warning, .info])
    }
}

@Suite("Mesh observatory recordings")
struct MeshObservatoryStoreTests {
    private static func database() -> (TelemetryDatabaseService, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-Observatory-\(UUID().uuidString)", isDirectory: true)
        let database = TelemetryDatabaseService(
            databaseURL: directory.appendingPathComponent("telemetry.sqlite"), retentionDays: 0, clock: { now }
        )
        database.setAnalysisOwnNode(me)
        return (database, directory)
    }

    @Test("The recordings of the period become a graph with names, positions and findings")
    func evaluatesRecordings() throws {
        let (database, directory) = Self.database()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recent = now.addingTimeInterval(-3_600)
        database.upsertRfLink(observer: me, neighbor: r1, snr: 5, source: .rx, timestamp: recent)
        database.upsertRfLink(observer: r1, neighbor: x, snr: -4, source: .traceroute, timestamp: recent)
        // Without a reading a neighbour may have been heard over MQTT only.
        database.upsertRfLink(observer: r1, neighbor: y, snr: nil, source: .neighborInfo, timestamp: recent)
        // Outside the period.
        database.upsertRfLink(
            observer: r2, neighbor: x, snr: 1, source: .traceroute, timestamp: now.addingTimeInterval(-10 * 86_400)
        )
        database.upsertNodeIdentity(.init(nodeId: r1, shortName: "R1", longName: "Relay", hwModel: "", role: "router"))
        database.insertNodePosition(
            nodeId: r1, latitude: 50.2, longitude: 8.5, altitude: nil, groundSpeed: 0, groundTrack: 0, timestamp: recent
        )
        database.noteTracerouteRequest(requestId: 1, sourceNodeId: me, destNodeId: x, at: recent)
        database.noteTracerouteRequest(
            requestId: 2, sourceNodeId: me, destNodeId: r1, at: now.addingTimeInterval(-20)
        )
        database.waitForPendingWrites()

        let known = [MeshGraphNodeInput(id: x, name: "Renamed in the app")]
        let snapshot = try #require(MeshObservatorySnapshot.evaluate(
            .init(), ownNodeId: me, known: known, database: database, now: now
        ))
        #expect(snapshot.graph.ids == [me, r1, x])
        #expect(snapshot.graph.nodes[r1]?.name == "Relay")
        #expect(snapshot.graph.nodes[r1]?.roleLabel == Meshtastic_Config.DeviceConfig.Role.router.displayLabel)
        #expect(snapshot.graph.nodes[r1]?.latitude == 50.2)
        #expect(snapshot.graph.nodes[x]?.name == "Renamed in the app")
        #expect(snapshot.graph.edges.count == 2)
        #expect(snapshot.rankedNodes.first?.id == r1)
        #expect(snapshot.findings.contains { $0.kind == .onlyNeighbour(r1, behind: 1) })

        let wide = database.getObservatoryInputs(days: 30, now: now)
        #expect(wide.links.count == 3)

        let traceroutes = database.getRecentTraceroutes(since: now.addingTimeInterval(-86_400), now: now)
        #expect(traceroutes[x]?.outcome == .unanswered)
        #expect(traceroutes[r1]?.outcome == .pending)
    }
}
