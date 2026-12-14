import Foundation
import SwiftProtobuf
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

@Suite("Neighbour-info request")
struct NeighborInfoRequestTests {
    private let ownNodeId: UInt32 = 0x75fb_6baa

    @Test("A remote request asks NEIGHBORINFO_APP for a reply with an empty payload")
    func remoteRequest() throws {
        let data = try MeshtasticProtocolService.makeNodeInfoRequestData(
            .neighborInfo,
            destinationId: 0x9c94_2a1d,
            timestamp: 1_700_000_000,
            ownNodeId: ownNodeId
        )
        #expect(data.portnum == .neighborinfoApp)
        #expect(data.wantResponse)
        #expect(data.dest == 0x9c94_2a1d)
        #expect(data.payload.isEmpty)
    }

    @Test("The own node gets the dummy table with one neighbour id 0 / SNR 0")
    func ownNodeRequest() throws {
        let data = try MeshtasticProtocolService.makeNodeInfoRequestData(
            .neighborInfo,
            destinationId: ownNodeId,
            timestamp: 1_700_000_000,
            ownNodeId: ownNodeId
        )
        let info = try Meshtastic_NeighborInfo(serializedBytes: data.payload)
        #expect(data.portnum == .neighborinfoApp)
        #expect(data.wantResponse)
        #expect(info.nodeID == ownNodeId)
        #expect(info.lastSentByID == ownNodeId)
        #expect(info.nodeBroadcastIntervalSecs == 3600)
        #expect(info.neighbors.count == 1)
        #expect(info.neighbors.first?.nodeID == 0)
        #expect(info.neighbors.first?.snr == 0)
        #expect(info.neighbors.first?.lastRxTime == 1_700_000_000)
        #expect(info.neighbors.first?.nodeBroadcastIntervalSecs == 3600)
    }

    @Test("Neighbour info is not pollable and is the only own-node request")
    func notPollable() {
        #expect(!TelemetryPollPlan.allowedTypes.contains(.neighborInfo))
        #expect(NodeInfoRequestType.ownNodeCases == [.neighborInfo])
        #expect(NodeInfoRequestType.neighborInfo.helpText != nil)
        #expect(NodeInfoRequestType.position.helpText == nil)
    }
}

@Suite("All RF links map layer")
struct MeshRfLinkSegmentTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private let positions: [UInt32: MapPointCoordinate] = [
        1: .init(latitude: 50.0, longitude: 8.0),
        2: .init(latitude: 50.1, longitude: 8.1),
        3: .init(latitude: 50.2, longitude: 8.2),
        4: .init(latitude: 50.3, longitude: 8.3),
    ]

    @Test("Links touching our node are left to the own-contact lines")
    func ownLinksDropped() {
        let rows = [
            RfLinkSnrRow(observer: 1, neighbor: 2, snr: 5),
            RfLinkSnrRow(observer: 3, neighbor: 1, snr: 4),
            RfLinkSnrRow(observer: 2, neighbor: 3, snr: -3),
        ]
        let segments = MeshRfLinkSegments.build(rows: rows, myNodeId: 1, positions: positions)
        #expect(segments == [MeshRfLinkSegment(start: positions[2]!, end: positions[3]!, snr: -3)])
    }

    @Test("One segment per unordered pair; the first (newest) row wins; self pairs are skipped")
    func pairDeduplication() {
        let rows = [
            RfLinkSnrRow(observer: 3, neighbor: 2, snr: 7),
            RfLinkSnrRow(observer: 2, neighbor: 3, snr: -10),
            RfLinkSnrRow(observer: 3, neighbor: 2, snr: 1),
            RfLinkSnrRow(observer: 4, neighbor: 4, snr: 9),
        ]
        let segments = MeshRfLinkSegments.build(rows: rows, myNodeId: 1, positions: positions)
        #expect(segments.count == 1)
        #expect(segments.first?.snr == 7)
        #expect(segments.first?.start == positions[3])
    }

    @Test("Nodes without a position give no segment")
    func missingPositionSkipped() {
        let rows = [
            RfLinkSnrRow(observer: 2, neighbor: 99, snr: 2),
            RfLinkSnrRow(observer: 3, neighbor: 4, snr: 2),
        ]
        let segments = MeshRfLinkSegments.build(rows: rows, myNodeId: 1, positions: positions)
        #expect(segments == [MeshRfLinkSegment(start: positions[3]!, end: positions[4]!, snr: 2)])
    }

    @Test("meshRfLinkRows returns measured links newest first within the cutoff")
    func meshRfLinkRowsOrdering() async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-MeshRfLinkTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = TelemetryDatabaseService(
            databaseURL: directory.appendingPathComponent("telemetry.sqlite"),
            retentionDays: 0,
            clock: { Self.now }
        )

        db.upsertRfLink(observer: 2, neighbor: 3, snr: 4, source: .neighborInfo, timestamp: Self.now.addingTimeInterval(-3_600))
        db.upsertRfLink(observer: 3, neighbor: 2, snr: -2, source: .traceroute, timestamp: Self.now.addingTimeInterval(-60))
        db.upsertRfLink(observer: 4, neighbor: 5, snr: 6, source: .neighborInfo, timestamp: Self.now.addingTimeInterval(-1_800))
        db.upsertRfLink(observer: 6, neighbor: 7, snr: 3, source: .neighborInfo, timestamp: Self.now.addingTimeInterval(-3 * 86_400))
        db.upsertRfLink(observer: 8, neighbor: 9, snr: nil, source: .traceroute, timestamp: Self.now)

        let rows = await db.meshRfLinkRows(since: Self.now.addingTimeInterval(-86_400))
        #expect(rows == [
            RfLinkSnrRow(observer: 3, neighbor: 2, snr: -2),
            RfLinkSnrRow(observer: 4, neighbor: 5, snr: 6),
            RfLinkSnrRow(observer: 2, neighbor: 3, snr: 4),
        ])
        let older = await db.meshRfLinkRows(since: Self.now.addingTimeInterval(-30 * 86_400))
        #expect(older.count == 4)
    }
}

@Suite("Bearing to a node")
struct GeoMathTests {
    @Test("Bearings format as degrees plus one of eight compass points", arguments: [
        (0.0, "0° N"),
        (47.0, "47° NE"),
        (180.0, "180° S"),
        (359.6, "0° N"),
        (22.4, "22° N"),
        (22.6, "23° NE"),
        (270.0, "270° W"),
    ])
    func formatting(degrees: Double, expected: String) {
        #expect(GeoMath.formattedBearing(degrees) == expected)
    }

    @Test("Frankfurt → Kassel points north-north-east (about 23°)")
    func frankfurtToKassel() {
        let bearing = GeoMath.bearingDegrees(
            from: (latitude: 50.1109, longitude: 8.6821),
            to: (latitude: 51.3127, longitude: 9.4797)
        )
        #expect(bearing > 20 && bearing < 25)
    }

    @Test("Bearings are normalised to 0 ..< 360")
    func normalised() {
        let west = GeoMath.bearingDegrees(from: (latitude: 50, longitude: 9), to: (latitude: 50, longitude: 8))
        #expect(west > 260 && west < 280)
        let south = GeoMath.bearingDegrees(from: (latitude: 51, longitude: 9), to: (latitude: 50, longitude: 9))
        #expect(abs(south - 180) < 0.001)
        let distance = GeoMath.distanceMeters(from: (latitude: 51, longitude: 9), to: (latitude: 50, longitude: 9))
        #expect(abs(distance - 111_195) < 100)
    }
}

@Suite("Own position source")
struct OwnPositionSourceTests {
    private let explicit = (50.1, 8.6)
    private let node = (51.3, 9.5)

    private func resolve(fromNode: Bool, explicit: (Double, Double)?, node: (Double, Double)?) -> [Double]? {
        AppState.resolveOwnCoordinate(fromNode: fromNode, explicit: explicit, node: node)
            .map { [$0.latitude, $0.longitude] }
    }

    @Test("Off: the client position wins, the node's position is the fallback")
    func clientFirst() {
        #expect(resolve(fromNode: false, explicit: explicit, node: node) == [50.1, 8.6])
        #expect(resolve(fromNode: false, explicit: nil, node: node) == [51.3, 9.5])
        #expect(resolve(fromNode: false, explicit: nil, node: nil) == nil)
    }

    @Test("On: the node's position wins while it reports one")
    func nodeFirst() {
        #expect(resolve(fromNode: true, explicit: explicit, node: node) == [51.3, 9.5])
        #expect(resolve(fromNode: true, explicit: explicit, node: nil) == [50.1, 8.6])
        #expect(resolve(fromNode: true, explicit: nil, node: nil) == nil)
    }

    @Test("On: an exact 0/0 node position is no fix")
    func zeroIsNoFix() {
        #expect(resolve(fromNode: true, explicit: explicit, node: (0, 0)) == [50.1, 8.6])
        #expect(resolve(fromNode: true, explicit: nil, node: (0, 0)) == nil)
    }

    @Test("The setting defaults to off and persists")
    func settingDefault() throws {
        let suiteName = "MeshHessenTests-OwnPosition-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = SettingsService(defaults: defaults)
        #expect(settings.ownPositionFromNode == false)
        settings.ownPositionFromNode = true
        #expect(SettingsService(defaults: defaults).ownPositionFromNode)
    }
}
