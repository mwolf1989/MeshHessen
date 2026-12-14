import Foundation
import Testing

@testable import MeshHessen

/// Plan 041: traceroute return leg, neighbour-info request, all-RF-links map layer,
/// bearing in the node info and the connected node's position as "here".
@Suite("Traceroute return leg")
struct TraceroutePathTests {
    private func forward(
        _ source: UInt32,
        _ destination: UInt32,
        route: [UInt32] = [],
        snrTowards: [Int32] = []
    ) -> [TracerouteLink] {
        TraceroutePath.forward(source: source, destination: destination, route: route, snrTowards: snrTowards)
    }

    private func back(
        _ source: UInt32,
        _ destination: UInt32,
        routeBack: [UInt32] = [],
        snrBack: [Int32] = []
    ) -> [TracerouteLink] {
        TraceroutePath.back(source: source, destination: destination, routeBack: routeBack, snrBack: snrBack)
    }

    private func link(_ nodeId: UInt32, _ snr: Int32?) -> TracerouteLink {
        TracerouteLink(nodeId: nodeId, encodedSnr: snr)
    }

    @Test("A direct trace has one link each way")
    func directTrace() {
        #expect(forward(1, 2, snrTowards: [41]) == [link(1, nil), link(2, 41)])
        #expect(back(1, 2, snrBack: [-12]) == [link(2, nil), link(1, -12)])
    }

    @Test("Relays get the SNR they heard the previous hop with")
    func relays() {
        #expect(
            forward(1, 2, route: [3, 4], snrTowards: [10, 20, 30])
                == [link(1, nil), link(3, 10), link(4, 20), link(2, 30)]
        )
        #expect(back(1, 2, routeBack: [4], snrBack: [5, 6]) == [link(2, nil), link(4, 5), link(1, 6)])
    }

    @Test("Missing SNRs stay nil instead of shifting")
    func missingSnrs() {
        #expect(forward(1, 2, route: [3]) == [link(1, nil), link(3, nil), link(2, nil)])
        #expect(back(1, 2, routeBack: [4]) == [link(2, nil), link(4, nil), link(1, nil)])
    }

    @Test("No return leg at all gives an empty back list")
    func noReturnLeg() {
        #expect(back(1, 2).isEmpty)
        #expect(forward(1, 2, snrTowards: [41]).count == 2)
    }

    @Test("Only our own reading on a direct reply is the back leg")
    func directReplyCarriesOwnReading() throws {
        let legs = back(0x75fb_6baa, 0x9c94_2a1d, snrBack: [25])
        #expect(legs.count == 2)
        #expect(legs[0] == link(0x9c94_2a1d, nil))
        #expect(legs[1] == link(0x75fb_6baa, 25))
        #expect(TracerouteHop.decodedSNR(try #require(legs[1].encodedSnr)) == 6.25)
    }

    @Test("Windows SnrBack imports as the return leg ending at the source")
    func windowsImportFillsReturnHops() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-TraceroutePathTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TracerouteStore(storageDirectory: directory)
        let json = """
        {
          "Result": {
            "RequestId": 5, "DestinationNodeId": 300, "SourceNodeId": 100, "IsViaMqtt": false,
            "ReceivedAt": "2026-07-20T10:11:12Z",
            "RouteForward": [200], "SnrTowards": [12, -8],
            "RouteBack": [200], "SnrBack": [-4, 25]
          },
          "DestinationName": "Ziel",
          "Nodes": [
            { "NodeId": 100, "Name": "Ich", "Lat": 50.2, "Lon": 8.2 },
            { "NodeId": 200, "Name": "Relay", "Lat": 50.0, "Lon": 8.0 }
          ]
        }
        """
        let result = try #require(try store.importData(Data(json.utf8)).first)
        let returnHops = try #require(result.returnHops)
        #expect(returnHops.map(\.nodeId) == [200, 100])
        #expect(returnHops.map(\.snr) == [-1, 6.25])
        #expect(returnHops[0].nodeName == "Relay")
        #expect(returnHops[1].latitude == 50.2)
        #expect(result.hops.map(\.nodeId) == [200, 300])
    }

    @Test("Windows files without SnrBack and without a return route have no return leg")
    func windowsImportWithoutReturnLeg() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-TraceroutePathTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TracerouteStore(storageDirectory: directory)
        let json = """
        {
          "Result": {
            "RequestId": 6, "DestinationNodeId": 300, "SourceNodeId": 100, "IsViaMqtt": false,
            "ReceivedAt": "2026-07-20T10:11:12Z",
            "RouteForward": [], "SnrTowards": [12], "RouteBack": []
          },
          "DestinationName": "Ziel",
          "Nodes": []
        }
        """
        let result = try #require(try store.importData(Data(json.utf8)).first)
        #expect(result.returnHops == [])
    }
}
