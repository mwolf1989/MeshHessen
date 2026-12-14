import Foundation
import Testing

@testable import MeshHessen

/// Plan 040 (port of Windows `LinkEvidenceTests`): telemetry.db is the client's own
/// memory of how each node reached us. An MQTT copy (no RSSI, via_mqtt) is never radio
/// evidence, an unknown hop count is never direct, and a node's report of hearing us is
/// kept apart.
@Suite("Link Evidence")
@MainActor
struct LinkEvidenceTests {
    private static let me: UInt32 = 0x11
    private static let a: UInt32 = 0xA1
    private static let b: UInt32 = 0xB2
    private static let c: UInt32 = 0xC3
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeDatabase() -> (TelemetryDatabaseService, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-LinkEvidenceTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("telemetry.sqlite")
        return (TelemetryDatabaseService(databaseURL: url, retentionDays: 0, clock: { Self.now }), directory)
    }

    @Test("Evidence separates direct, RF, MQTT and heard-us")
    func evidenceSeparatesKinds() async throws {
        let (db, directory) = makeDatabase()
        defer { try? FileManager.default.removeItem(at: directory) }
        let t0 = Self.now.addingTimeInterval(-5 * 3600)

        // A: heard directly, then an MQTT copy later → direct evidence stays, the MQTT copy is noted
        db.insertPacketRx(nodeId: Self.a, packetId: 1, timestamp: t0.addingTimeInterval(4 * 3600),
                          snr: 7.5, rssi: -80, hopCount: 0, wantAck: false)
        db.insertPacketRx(nodeId: Self.a, packetId: 2, timestamp: t0.addingTimeInterval(5 * 3600),
                          snr: 0, rssi: 0, hopCount: 0, viaMqtt: true, wantAck: false)
        // B: relayed only — and B reports hearing us directly
        db.insertPacketRx(nodeId: Self.b, packetId: 3, timestamp: t0.addingTimeInterval(3 * 3600),
                          snr: 3, rssi: -100, hopCount: 2, wantAck: false)
        db.upsertRfLink(observer: Self.b, neighbor: Self.me, snr: 4.25, source: .neighborInfo,
                        timestamp: t0.addingTimeInterval(3 * 3600))
        // C: MQTT only (0 hops on the wire, but via_mqtt and no RSSI) — neither direct nor RF
        db.insertPacketRx(nodeId: Self.c, packetId: 4, timestamp: t0.addingTimeInterval(2 * 3600),
                          snr: 0, rssi: 0, hopCount: 0, viaMqtt: true, wantAck: false)
        db.waitForPendingWrites()

        let evidence = await db.linkEvidence(myNodeId: Self.me)

        let a = try #require(evidence[Self.a])
        #expect(a.lastDirectAt != nil)
        #expect(a.directSnr == 7.5)
        #expect(a.directRssi == -80)
        #expect(a.lastRfHops == 0)
        #expect((a.lastMqttAt ?? .distantPast) > (a.lastDirectAt ?? .distantFuture))

        let b = try #require(evidence[Self.b])
        #expect(b.lastDirectAt == nil)
        #expect(b.lastRfAt != nil)
        #expect(b.lastRfHops == 2)
        #expect(b.heardUsAt != nil)
        #expect(b.heardUsSnr == 4.25)

        let c = try #require(evidence[Self.c])
        #expect(c.lastRfAt == nil)
        #expect(c.lastDirectAt == nil)
        #expect(c.lastMqttAt != nil)
    }

    @Test("MQTT copies and unknown hops are not direct")
    func mqttAndUnknownHopsNotDirect() async throws {
        let (db, directory) = makeDatabase()
        defer { try? FileManager.default.removeItem(at: directory) }
        db.insertPacketRx(nodeId: Self.a, packetId: 1, timestamp: Self.now.addingTimeInterval(-180),
                          snr: 5, rssi: -90, hopCount: nil, wantAck: false)
        db.insertPacketRx(nodeId: Self.a, packetId: 2, timestamp: Self.now.addingTimeInterval(-120),
                          snr: 0, rssi: 0, hopCount: 0, viaMqtt: true, wantAck: false)
        db.waitForPendingWrites()
        #expect(await db.linkEvidence(myNodeId: Self.me)[Self.a]?.lastDirectAt == nil)
        #expect(db.getDirectNeighborContacts().isEmpty)

        db.insertPacketRx(nodeId: Self.a, packetId: 3, timestamp: Self.now.addingTimeInterval(-60),
                          snr: 6, rssi: -85, hopCount: 0, wantAck: false)
        db.waitForPendingWrites()
        let direct = try #require(await db.linkEvidence(myNodeId: Self.me)[Self.a])
        #expect(direct.lastDirectAt == Self.now.addingTimeInterval(-60))
        #expect(direct.directSnr == 6)
        #expect(direct.directRssi == -85)
    }

    @Test("Links we observed ourselves are direct evidence without a time limit")
    func ownObservationsAreDirect() async throws {
        let (db, directory) = makeDatabase()
        defer { try? FileManager.default.removeItem(at: directory) }
        db.upsertRfLink(observer: Self.me, neighbor: Self.a, snr: 2, source: .traceroute,
                        timestamp: Self.now.addingTimeInterval(-30 * 86_400))
        // A newer rx row without SNR keeps the SNR of the traceroute row.
        db.upsertRfLink(observer: Self.me, neighbor: Self.a, snr: nil, source: .rx,
                        timestamp: Self.now.addingTimeInterval(-20 * 86_400))
        db.waitForPendingWrites()

        let a = try #require(await db.linkEvidence(myNodeId: Self.me)[Self.a])
        #expect(a.lastDirectAt == Self.now.addingTimeInterval(-20 * 86_400))
        #expect(a.directSnr == 2)
        #expect(a.heardUsAt == nil)
        #expect(a.lastRfAt == nil)
    }

    @Test("A 0-hop reception without RSSI is no direct map contact")
    func directContactsNeedRssi() {
        let (db, directory) = makeDatabase()
        defer { try? FileManager.default.removeItem(at: directory) }
        db.insertPacketRx(nodeId: Self.a, packetId: 1, timestamp: Self.now.addingTimeInterval(-60),
                          snr: 6, rssi: 0, hopCount: 0, wantAck: false)
        db.waitForPendingWrites()
        #expect(db.getDirectNeighborContacts().isEmpty)

        db.insertPacketRx(nodeId: Self.a, packetId: 2, timestamp: Self.now.addingTimeInterval(-120),
                          snr: 5, rssi: -88, hopCount: 0, wantAck: false)
        db.waitForPendingWrites()
        let contacts = db.getDirectNeighborContacts()
        #expect(contacts.count == 1)
        #expect(contacts.first?.rssi == -88)
    }

    // MARK: - Apply

    @Test("Applying evidence only moves forward")
    func applyIsForwardOnly() {
        let node = NodeInfo(id: Self.a, nodeId: "!000000a1", shortName: "A", longName: "Alpha")
        let live = Self.now.addingTimeInterval(-60)
        node.lastDirectHeard = Int32(live.timeIntervalSince1970)
        node.directSnr = 9
        node.lastRfAt = live

        var evidence = NodeLinkEvidence()
        evidence.lastDirectAt = Self.now.addingTimeInterval(-3600)
        evidence.directSnr = 1
        evidence.lastRfAt = Self.now.addingTimeInterval(-3600)
        evidence.lastRfHops = 3
        evidence.lastMqttAt = Self.now.addingTimeInterval(-7200)
        evidence.apply(to: node, now: Self.now)

        #expect(node.lastDirectHeard == Int32(live.timeIntervalSince1970))
        #expect(node.directSnr == 9)
        #expect(node.lastRfAt == live)
        #expect(node.lastRfHops == nil)
        #expect(node.lastMqttAt == Self.now.addingTimeInterval(-7200))
    }

    @Test("A restored heard-us report needs RF evidence for the node")
    func heardUsNeedsRf() {
        var report = NodeLinkEvidence()
        report.heardUsAt = Self.now.addingTimeInterval(-600)
        report.heardUsSnr = 3

        let mqttOnly = NodeInfo(id: Self.b, nodeId: "!000000b2", shortName: "B", longName: "Bravo")
        mqttOnly.viaMqtt = true
        report.apply(to: mqttOnly, now: Self.now)
        #expect(mqttOnly.heardUsDirectAt == nil)
        #expect(NodeLinkClass.classify(mqttOnly, now: Self.now) == .mqttOnly)

        var withRf = report
        withRf.lastRfAt = Self.now.addingTimeInterval(-1800)
        withRf.lastRfHops = 2
        let relayed = NodeInfo(id: Self.c, nodeId: "!000000c3", shortName: "C", longName: "Charlie")
        withRf.apply(to: relayed, now: Self.now)
        #expect(relayed.heardUsDirectAt == Self.now.addingTimeInterval(-600))
        #expect(relayed.heardUsSnr == 3)
        #expect(NodeLinkClass.classify(relayed, now: Self.now) == .direct)
    }
}
