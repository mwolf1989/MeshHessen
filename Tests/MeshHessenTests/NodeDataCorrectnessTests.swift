import CoreData
import Foundation
import SwiftProtobuf
import Testing

@testable import MeshHessen

/// Plan 031: unknown hop counts are not direct contacts, names are never blanked,
/// battery has one source of truth and storage is stamped with the packet's rx_time.
@Suite("Node Data Correctness")
@MainActor
struct NodeDataCorrectnessTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Harness

    private struct Harness {
        let service: MeshtasticProtocolService
        let state: AppState
        let database: TelemetryDatabaseService
        let directory: URL
    }

    private func makeHarness(myNodeId: UInt32 = 0) -> Harness {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-NodeDataTests-\(UUID().uuidString)", isDirectory: true)
        let database = TelemetryDatabaseService(
            databaseURL: directory.appendingPathComponent("telemetry.sqlite"),
            retentionDays: 0
        )
        let service = MeshtasticProtocolService(telemetryDatabase: database)
        let state = AppState()
        service.appState = state
        return Harness(service: service, state: state, database: database, directory: directory)
    }

    private func makeTelemetryDatabase() -> (TelemetryDatabaseService, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-NodeDataDB-\(UUID().uuidString)", isDirectory: true)
        let database = TelemetryDatabaseService(
            databaseURL: directory.appendingPathComponent("telemetry.sqlite"),
            retentionDays: 0,
            clock: { Self.now }
        )
        return (database, directory)
    }

    private func ingest(
        _ data: Meshtastic_Data,
        from senderID: UInt32,
        packetID: UInt32,
        hopStart: UInt32,
        hopLimit: UInt32,
        rxTime: UInt32 = 0,
        snr: Float = 6.5,
        rssi: Int32 = -90,
        through service: MeshtasticProtocolService
    ) throws {
        var packet = Meshtastic_MeshPacket()
        packet.from = senderID
        packet.to = UInt32.max
        packet.id = packetID
        packet.hopStart = hopStart
        packet.hopLimit = hopLimit
        packet.rxTime = rxTime
        packet.rxSnr = snr
        packet.rxRssi = rssi
        packet.decoded = data

        var fromRadio = Meshtastic_FromRadio()
        fromRadio.packet = packet
        service.onVirtualFromRadioPayload(try fromRadio.serializedData())
    }

    private func positionData() throws -> Meshtastic_Data {
        var position = Meshtastic_Position()
        position.latitudeI = 501_000_000
        position.longitudeI = 87_000_000
        var data = Meshtastic_Data()
        data.portnum = .positionApp
        data.payload = try position.serializedData()
        return data
    }

    // MARK: - Step 1: unknown hop count

    @Test("Signal samples are not recorded for an unknown hop count")
    func signalSamplesUnknownHops() {
        #expect(TelemetryDatabaseService.signalSamples(snr: 5.5, rssi: -90, hopCount: nil, viaMqtt: false).isEmpty)
        #expect(!TelemetryDatabaseService.signalSamples(snr: 5.5, rssi: -90, hopCount: 0, viaMqtt: false).isEmpty)
    }

    @Test("A packet without hop_start is not a direct contact")
    func packetWithoutHopStartIsNotDirect() throws {
        let harness = makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.directory) }
        let senderID: UInt32 = 0x0000_1234
        harness.state.upsertNode(NodeInfo(id: senderID, nodeId: "!00001234", shortName: "AL", longName: "Alice"))

        try ingest(positionData(), from: senderID, packetID: 1, hopStart: 0, hopLimit: 3, through: harness.service)

        let node = try #require(harness.state.node(forId: senderID))
        #expect(node.hopsAway == nil)
        #expect(node.lastDirectHeard == 0)
        #expect(node.directSnr == nil)
        #expect(!node.isDirectRF)
        #expect(harness.service.directNeighborContacts.isEmpty)

        try ingest(positionData(), from: senderID, packetID: 2, hopStart: 3, hopLimit: 3, through: harness.service)
        #expect(node.hopsAway == 0)
        #expect(node.lastDirectHeard > 0)
        #expect(node.directSnr == 6.5)
    }

    @Test("A packet_rx row with unknown hops is not a direct RSSI sample")
    func unknownHopsAreNotDirectRssi() async {
        let (database, directory) = makeTelemetryDatabase()
        defer { try? FileManager.default.removeItem(at: directory) }

        database.insertPacketRx(
            nodeId: 7, packetId: 1, timestamp: Self.now, snr: 4, rssi: -90, hopCount: nil, wantAck: false
        )
        database.insertPacketRx(
            nodeId: 7, packetId: 2, timestamp: Self.now, snr: 4, rssi: -80, hopCount: 0, wantAck: false
        )
        let samples = await database.directRssiSamples(nodeId: 7, since: Self.now.addingTimeInterval(-60))
        #expect(samples == [-80])
    }

    @Test("A NodeDB snapshot without hop information keeps the live hop count")
    func snapshotWithoutHopsKeepsLiveCount() {
        let state = AppState()
        let live = NodeInfo(id: 9, nodeId: "!00000009", shortName: "N", longName: "Nine")
        live.hopsAway = 2
        state.upsertNode(live)

        let snapshot = NodeInfo(id: 9, nodeId: "!00000009", shortName: "N", longName: "Nine")
        state.upsertNode(snapshot, refreshNodeDatabaseFlags: true)
        #expect(state.node(forId: 9)?.hopsAway == 2)

        let withHops = NodeInfo(id: 9, nodeId: "!00000009", shortName: "N", longName: "Nine")
        withHops.hopsAway = 1
        state.upsertNode(withHops, refreshNodeDatabaseFlags: true)
        #expect(state.node(forId: 9)?.hopsAway == 1)
    }

    // MARK: - Step 2: names only from a real user

    private func makeStore() -> (MeshCoreDataStore, PersistenceController) {
        let controller = PersistenceController(managedObjectModel: TestModelFactory.makeModel(), inMemory: true)
        return (MeshCoreDataStore(persistenceController: controller), controller)
    }

    private func storedNode(_ id: UInt32, in controller: PersistenceController) throws -> NSManagedObject? {
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHNodeEntity")
        request.predicate = NSPredicate(format: "nodeNum == %lld", Int64(id))
        return try controller.container.viewContext.fetch(request).first
    }

    @Test("A snapshot without names keeps the known name and role")
    func emptyNamesKeepKnownNameAndRole() {
        let state = AppState()
        let alice = NodeInfo(id: 0x42, nodeId: "!00000042", shortName: "AL", longName: "Alice")
        alice.role = "router"
        alice.isInfrastructure = true
        state.upsertNode(alice)

        // NodeDB row known by id only: no names, no role.
        let nameless = NodeInfo(id: 0x42, nodeId: "!00000042", shortName: "", longName: "")
        state.upsertNode(nameless, refreshNodeDatabaseFlags: true)

        let node = state.node(forId: 0x42)
        #expect(node?.name == "Alice")
        #expect(node?.longName == "Alice")
        #expect(node?.shortName == "AL")
        #expect(node?.role == "router")
        #expect(node?.isInfrastructure == true)
    }

    @Test("A new node without names gets the Meshtastic placeholder")
    func newNodeWithoutNamesGetsPlaceholder() {
        let state = AppState()
        state.upsertNode(NodeInfo(id: 0x1234_ABCD, nodeId: "!1234abcd", shortName: "", longName: ""))
        let node = state.node(forId: 0x1234_ABCD)
        #expect(node?.name == NodeInfo.placeholderName(for: 0x1234_ABCD))
        #expect(node.map { NodeInfo.isPlaceholderName($0.name, for: $0.id) } == true)
    }

    @Test("A User packet with empty names keeps the known name and role")
    func emptyUserPacketKeepsName() throws {
        let harness = makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.directory) }
        let senderID: UInt32 = 0x42

        func userData(_ short: String, _ long: String, role: Meshtastic_Config.DeviceConfig.Role) throws -> Meshtastic_Data {
            var user = Meshtastic_User()
            user.id = "!00000042"
            user.shortName = short
            user.longName = long
            user.role = role
            var data = Meshtastic_Data()
            data.portnum = .nodeinfoApp
            data.payload = try user.serializedData()
            return data
        }

        try ingest(userData("ABC", "ABC Node", role: .router), from: senderID, packetID: 1,
                   hopStart: 3, hopLimit: 3, through: harness.service)
        try ingest(userData("", "", role: .client), from: senderID, packetID: 2,
                   hopStart: 3, hopLimit: 3, through: harness.service)

        let node = try #require(harness.state.node(forId: senderID))
        #expect(node.name == "ABC Node")
        #expect(node.shortName == "ABC")
        #expect(node.isInfrastructure)
    }

    @Test("Core Data keeps a stored name and battery when a nameless snapshot is saved")
    func coreDataKeepsNameAndBattery() async throws {
        let (store, controller) = makeStore()
        let alice = NodeInfo(id: 0x42, nodeId: "!00000042", shortName: "AL", longName: "Alice")
        alice.batteryLevel = 87
        alice.voltage = 4.1
        store.upsertNode(alice)
        try await Task.sleep(for: .milliseconds(200))

        store.upsertNode(NodeInfo(id: 0x42, nodeId: "!00000042", shortName: "", longName: ""))
        try await Task.sleep(for: .milliseconds(200))

        let object = try #require(try storedNode(0x42, in: controller))
        #expect(object.value(forKey: "displayName") as? String == "Alice")
        #expect(object.value(forKey: "shortName") as? String == "AL")
        #expect(object.value(forKey: "longName") as? String == "Alice")
        #expect(object.value(forKey: "batteryLevel") as? Int64 == 87)
        #expect(object.value(forKey: "voltage") as? Float == 4.1)
    }

    @Test("Hydration restores the stored name onto a live placeholder node")
    func hydrateRestoresStoredName() async throws {
        let (store, _) = makeStore()
        let alice = NodeInfo(id: 0x42, nodeId: "!00000042", shortName: "AL", longName: "Alice")
        alice.batteryLevel = 87
        store.upsertNode(alice)
        try await Task.sleep(for: .milliseconds(200))

        let state = AppState()
        state.upsertNode(NodeInfo(id: 0x42, nodeId: "!00000042", shortName: "", longName: ""))
        _ = store.hydrate(appState: state)

        let node = state.node(forId: 0x42)
        #expect(node?.name == "Alice")
        #expect(node?.shortName == "AL")
        #expect(node?.batteryLevel == 87)
    }

    @Test("The key store keeps names for an update with empty names")
    func keyStoreKeepsNames() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("node-key-031-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = NodeKeyService(csvURL: directory.appendingPathComponent("keys.csv"), policyProvider: { .warn })
        let key = Data(repeating: 0x11, count: 32)

        service.checkAndUpdate(nodeId: 0x42, shortName: "AL", longName: "Alice", publicKey: key)
        service.checkAndUpdate(nodeId: 0x42, shortName: "", longName: "", publicKey: key)
        #expect(service.storedNames(for: 0x42)?.shortName == "AL")
        #expect(service.storedNames(for: 0x42)?.longName == "Alice")

        // Key change branch (warn) keeps the names too.
        service.checkAndUpdate(nodeId: 0x42, shortName: "", longName: "", publicKey: Data(repeating: 0x22, count: 32))
        #expect(service.storedNames(for: 0x42)?.longName == "Alice")

        service.checkAndUpdate(nodeId: 0x42, shortName: "AB", longName: "Alice B", publicKey: key)
        #expect(service.storedNames(for: 0x42)?.longName == "Alice B")
    }

    // MARK: - Step 3: battery

    @Test("Battery text and icon derive from the level", arguments: [
        (UInt32(0), "-", "battery.0"),
        (UInt32(87), "87%", "battery.100"),
        (UInt32(100), "100%", "battery.100"),
        (UInt32(101), "🔌", "battery.100.bolt"),
    ])
    func batteryText(level: UInt32, text: String, image: String) {
        let node = NodeInfo(id: 1, nodeId: "!00000001", shortName: "", longName: "")
        node.batteryLevel = level
        #expect(node.battery == text)
        #expect(node.batterySystemImage == image)
        #expect(node.isExternallyPowered == (level > 100))
    }

    @Test("An update without a battery level keeps the known level")
    func batteryLevelZeroKeepsKnownLevel() {
        let state = AppState()
        let node = NodeInfo(id: 5, nodeId: "!00000005", shortName: "F", longName: "Five")
        node.batteryLevel = 87
        state.upsertNode(node)
        state.upsertNode(NodeInfo(id: 5, nodeId: "!00000005", shortName: "F", longName: "Five"), refreshNodeDatabaseFlags: true)
        #expect(state.node(forId: 5)?.batteryLevel == 87)
        #expect(state.node(forId: 5)?.battery == "87%")
    }

    @Test("Core Data keeps the battery level after a level-0 upsert")
    func coreDataBatteryLevelZero() async throws {
        let (store, controller) = makeStore()
        let node = NodeInfo(id: 6, nodeId: "!00000006", shortName: "S", longName: "Six")
        node.batteryLevel = 87
        store.upsertNode(node)
        try await Task.sleep(for: .milliseconds(200))
        node.batteryLevel = 0
        store.upsertNode(node)
        try await Task.sleep(for: .milliseconds(200))

        let object = try #require(try storedNode(6, in: controller))
        #expect(object.value(forKey: "batteryLevel") as? Int64 == 87)
    }

    // MARK: - Step 4: rx_time stamping

    @Test("heardAt trusts a plausible rx_time and falls back to now otherwise")
    func heardAtPlausibility() {
        let now = Self.now
        #expect(PacketTime.heardAt(rxTime: 0, now: now) == now)
        #expect(PacketTime.heardAt(rxTime: 3_600, now: now) == now)
        let hourAgo = UInt32(now.timeIntervalSince1970 - 3_600)
        #expect(PacketTime.heardAt(rxTime: hourAgo, now: now) == Date(timeIntervalSince1970: TimeInterval(hourAgo)))
        let inTenMinutes = UInt32(now.timeIntervalSince1970 + 600)
        #expect(PacketTime.heardAt(rxTime: inTenMinutes, now: now) == now)
        let inFourMinutes = UInt32(now.timeIntervalSince1970 + 240)
        #expect(PacketTime.heardAt(rxTime: inFourMinutes, now: now) == Date(timeIntervalSince1970: TimeInterval(inFourMinutes)))
        #expect(MessageNotificationService.messageDate(rxTime: inTenMinutes, now: now) == now)
    }

    @Test("An older RF-link observation keeps last_seen and the SNR of the newer one")
    func rfLinkIsForwardOnly() async throws {
        let (database, directory) = makeTelemetryDatabase()
        defer { try? FileManager.default.removeItem(at: directory) }

        database.upsertRfLink(observer: 1, neighbor: 2, snr: 7.5, source: .rx, timestamp: Self.now)
        database.upsertRfLink(observer: 1, neighbor: 2, snr: 2, source: .rx, timestamp: Self.now.addingTimeInterval(-3_600))

        let partner = try #require(await database.rfNeighbors(of: 1).first)
        #expect(partner.lastSeen == Self.now)
        #expect(partner.snrIn == 7.5)
    }

    @Test("Two packets in the same second both count")
    func packetCountSameSecond() {
        let (database, directory) = makeTelemetryDatabase()
        defer { try? FileManager.default.removeItem(at: directory) }
        let second = Date(timeIntervalSince1970: (Self.now.timeIntervalSince1970 - 120).rounded(.down))

        for packetId in [UInt32(1), 2] {
            database.insertPacketRx(
                nodeId: 7, packetId: packetId, timestamp: second, snr: 4, rssi: -90, hopCount: 2, wantAck: false
            )
        }
        database.waitForPendingWrites()

        let points = database.getTimeSeries(nodeIds: [7], metric: .packetCount, days: 1)
        #expect(points.reduce(0) { $0 + $1.value } == 2)
    }

    @Test("A replayed backlog packet stamps lastHeard with its rx_time and never moves it back")
    func lastHeardFollowsRxTimeForwardOnly() throws {
        let harness = makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.directory) }
        let senderID: UInt32 = 0x42
        harness.state.upsertNode(NodeInfo(id: senderID, nodeId: "!00000042", shortName: "AL", longName: "Alice"))
        let node = try #require(harness.state.node(forId: senderID))

        let twoHoursAgo = UInt32(Date().timeIntervalSince1970 - 7_200)
        try ingest(positionData(), from: senderID, packetID: 1, hopStart: 3, hopLimit: 3,
                   rxTime: twoHoursAgo, through: harness.service)
        #expect(node.lastHeard == Int32(twoHoursAgo))
        #expect(node.lastDirectHeard == Int32(twoHoursAgo))

        let oneHourAgo = UInt32(Date().timeIntervalSince1970 - 3_600)
        try ingest(positionData(), from: senderID, packetID: 2, hopStart: 3, hopLimit: 3,
                   rxTime: oneHourAgo, through: harness.service)
        try ingest(positionData(), from: senderID, packetID: 3, hopStart: 3, hopLimit: 3,
                   rxTime: twoHoursAgo, through: harness.service)
        #expect(node.lastHeard == Int32(oneHourAgo))
        #expect(node.lastDirectHeard == Int32(oneHourAgo))
    }

    @Test("An older direct backlog packet does not replace the newer direct SNR")
    func olderDirectPacketKeepsNewerSnr() throws {
        let harness = makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.directory) }
        let senderID: UInt32 = 0x43
        harness.state.upsertNode(NodeInfo(id: senderID, nodeId: "!00000043", shortName: "BO", longName: "Bob"))
        let node = try #require(harness.state.node(forId: senderID))

        let oneHourAgo = UInt32(Date().timeIntervalSince1970 - 3_600)
        let twoHoursAgo = UInt32(Date().timeIntervalSince1970 - 7_200)
        try ingest(positionData(), from: senderID, packetID: 1, hopStart: 3, hopLimit: 3,
                   rxTime: oneHourAgo, snr: 8, through: harness.service)
        try ingest(positionData(), from: senderID, packetID: 2, hopStart: 3, hopLimit: 3,
                   rxTime: twoHoursAgo, snr: -3, through: harness.service)
        #expect(node.directSnr == 8)
    }
}
