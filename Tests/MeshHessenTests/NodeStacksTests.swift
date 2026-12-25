import Foundation
import Testing

@testable import MeshHessen

// Several nodes on exactly the same spot, ported from the Windows client's NodeStacksTests.

@Suite("Nodes at the same location")
struct NodeStacksTests {
    /// The middle of a 13-bit grid cell, as every node of the cell sends it.
    private let cellLatitude = 47.683994
    private let cellLongitude = 9.463398

    private func node(_ id: UInt32, _ name: String, _ latitude: Double?, _ longitude: Double?, heard: Int32 = 0) -> NodeInfo {
        let node = NodeInfo(id: id, nodeId: String(format: "!%08x", id), shortName: name, longName: name)
        node.latitude = latitude
        node.longitude = longitude
        node.lastHeard = heard
        return node
    }

    @Test("Nodes of one grid cell share one pin, the one heard last on top")
    func sharedPin() {
        let stacks = NodeStacks.stacks(of: [
            node(1, "MW03", cellLatitude, cellLongitude, heard: 300),
            node(2, "Floh", cellLatitude, cellLongitude, heard: 200),
            node(5, "Solo", 47.70, 9.50, heard: 900),
            node(4, "StSP", cellLatitude, cellLongitude, heard: 500),
            node(6, "NoGps", nil, nil, heard: 990),
            node(7, "Junk", .nan, 9, heard: 990),
        ])
        #expect(stacks.map { $0.nodes.map(\.shortName) } == [["StSP", "MW03", "Floh"], ["Solo"]])
        #expect(NodeStacks.label("StSP", count: 3) == "StSP +2")
        #expect(NodeStacks.label("Solo", count: 1) == "Solo")
    }

    @Test("Nodes never heard come last, the lower number first")
    func neverHeard() {
        let stacks = NodeStacks.stacks(of: [node(9, "B", 1, 1), node(7, "Heard", 1, 1, heard: 10), node(8, "A", 1, 1)])
        #expect(stacks.map { $0.nodes.map(\.id) } == [[7, 8, 9]])
    }

    @Test("Nodes that merely stand close keep their own pins")
    func closeNodes() {
        #expect(NodeStacks.Place(latitude: 50.1, longitude: 8.6) != NodeStacks.Place(latitude: 50.10027, longitude: 8.6))
        // The same cell, however its middle was computed.
        #expect(NodeStacks.Place(latitude: cellLatitude, longitude: cellLongitude)
            == NodeStacks.Place(latitude: 476_839_940 * 1e-7, longitude: 94_633_980 * 1e-7))
    }

    @Test("Value boxes of one spot become one box with the newest readings")
    func sharedValueBox() throws {
        let now = Date(timeIntervalSince1970: 1_781_096_400)
        let nodes = (1...6).map { (id: UInt32) in
            EnvironmentNodePosition(
                nodeId: id, latitude: id == 6 ? 50 : cellLatitude, longitude: id == 6 ? 8 : cellLongitude, title: "S\(id)"
            )
        }
        let readings = (1...6).map { (id: UInt32) in
            EnvironmentNodeSamples(
                nodeId: id,
                latestTimestamp: now.addingTimeInterval(Double(id)),
                latestValues: ["temperature": 20],
                samples: []
            )
        }
        let boxes = EnvironmentOverlayBuilder.build(revision: 1, nodes: nodes, readings: readings, options: .init(
            metric: EnvironmentMetricInfo.defaultMetric, boxMode: .always, showHeatmap: false,
            excludedNodeIds: [], radiationInSievert: false, now: now
        )).boxes
        #expect(boxes.map { $0.sections.map(\.title) } == [["S5", "S4", "S3"], ["S6"]])
        #expect(boxes.map(\.hiddenCount) == [2, 0])
        let shared = try #require(boxes.first)
        #expect(shared.moreText != nil)
        #expect(boxes.last?.moreText == nil)
    }

    @Test("In the observatory the selected node lies on top, then the one that matters, then the best connected")
    func observatoryOrder() {
        func mapNode(_ id: UInt32, _ mark: ObservatoryNodeMark, links: Int, selected: Bool = false) -> ObservatoryMapNode {
            ObservatoryMapNode(
                id: id, name: "", latitude: 1, longitude: 1, mark: mark, linkCount: links, isSelected: selected
            )
        }
        let nodes = [
            mapNode(1, .radio, links: 2), mapNode(2, .radio, links: 9), mapNode(3, .loadBearing, links: 1),
            mapNode(4, .critical, links: 1), mapNode(5, .mqtt, links: 0, selected: true), mapNode(6, .radio, links: 2),
        ]
        #expect(nodes.sorted { $0.isAbove($1) }.map(\.id) == [5, 4, 3, 2, 1, 6])
    }
}
