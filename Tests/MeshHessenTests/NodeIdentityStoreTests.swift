import Foundation
import SwiftProtobuf
import Testing

@testable import MeshHessen

/// Protocol service on a temporary telemetry.db, key store and in-memory Core Data,
/// fed through `onVirtualFromRadioPayload`.
@MainActor
struct IdentityTestHarness {
    let service: MeshtasticProtocolService
    let state: AppState
    let database: TelemetryDatabaseService
    let keys: NodeKeyService
    let persistence: PersistenceController
    let store: MeshCoreDataStore
    let directory: URL

    init(directory: URL? = nil, database: TelemetryDatabaseService? = nil, myNodeNum: UInt32? = 0x11) {
        let directory = directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-Identity-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        self.database = database ?? TelemetryDatabaseService(
            databaseURL: directory.appendingPathComponent("telemetry.sqlite"),
            retentionDays: 0
        )
        keys = NodeKeyService(
            csvURL: directory.appendingPathComponent("node_keys.csv"),
            policyProvider: { .warn }
        )
        persistence = PersistenceController(managedObjectModel: TestModelFactory.makeModel(), inMemory: true)
        store = MeshCoreDataStore(persistenceController: persistence)
        service = MeshtasticProtocolService(telemetryDatabase: self.database)
        // Keep test chat lines out of the user's real log.
        service.messageLogger = MessageLogger(logsDir: directory.appendingPathComponent("logs"))
        state = AppState()
        service.appState = state
        service.coreDataStore = store
        service.nodeKeyService = keys
        service.loadIdentityState()
        if let myNodeNum { myInfo(myNodeNum) }
    }

    func cleanup() {
        database.waitForPendingWrites()
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Feeding

    func feed(_ fromRadio: Meshtastic_FromRadio) {
        guard let payload = try? fromRadio.serializedData() else {
            Issue.record("FromRadio did not serialize")
            return
        }
        service.onVirtualFromRadioPayload(payload)
    }

    func myInfo(_ num: UInt32, deviceId: Data? = nil) {
        var info = Meshtastic_MyNodeInfo()
        info.myNodeNum = num
        if let deviceId { info.deviceID = deviceId }
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.myInfo = info
        feed(fromRadio)
    }

    /// A row of the connected device's NodeDB (`user == nil`: the device knows only the number).
    func row(_ num: UInt32, user: Meshtastic_User?, isFavorite: Bool = false) {
        var info = Meshtastic_NodeInfo()
        info.num = num
        if let user { info.user = user }
        info.isFavorite = isFavorite
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.nodeInfo = info
        feed(fromRadio)
    }

    func row(_ num: UInt32, _ longName: String, key: Data?) {
        row(num, user: Self.user(num, longName, key: key))
    }

    /// A NodeInfo (User) packet heard on the mesh.
    func userPacket(from num: UInt32, user: Meshtastic_User, packetId: UInt32 = 9) {
        var data = Meshtastic_Data()
        data.portnum = .nodeinfoApp
        data.payload = (try? user.serializedData()) ?? Data()
        var packet = Meshtastic_MeshPacket()
        packet.from = num
        packet.to = UInt32.max
        packet.id = packetId
        packet.hopStart = 3
        packet.hopLimit = 1
        packet.decoded = data
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.packet = packet
        feed(fromRadio)
    }

    func userPacket(from num: UInt32, _ longName: String, key: Data?) {
        userPacket(from: num, user: Self.user(num, longName, key: key))
    }

    static func user(
        _ num: UInt32,
        _ longName: String,
        shortName: String? = nil,
        key: Data? = nil,
        hwModel: Meshtastic_HardwareModel = .unset,
        role: Meshtastic_Config.DeviceConfig.Role = .client
    ) -> Meshtastic_User {
        var user = Meshtastic_User()
        user.id = String(format: "!%08x", num)
        user.longName = longName
        user.shortName = shortName ?? String(longName.prefix(3)).uppercased()
        if let key { user.publicKey = key }
        user.hwModel = hwModel
        user.role = role
        return user
    }
}

@Suite("Node identity store")
@MainActor
struct NodeIdentityStoreTests {
    @Test("An identity survives a new connection and a new database instance")
    func identitySurvivesNewConnection() {
        let first = IdentityTestHarness()
        defer { first.cleanup() }
        first.userPacket(
            from: 0x42,
            user: IdentityTestHarness.user(0x42, "ABC Node", shortName: "ABC", hwModel: .heltecV3, role: .router)
        )
        first.database.waitForPendingWrites()

        // New connection = new service and a new database instance on the same file;
        // the device only has the number.
        let reopened = TelemetryDatabaseService(
            databaseURL: first.directory.appendingPathComponent("telemetry.sqlite"),
            retentionDays: 0
        )
        let second = IdentityTestHarness(directory: first.directory, database: reopened)
        second.row(0x42, user: nil)

        let node = second.state.node(forId: 0x42)
        #expect(node?.name == "ABC Node")
        #expect(node?.shortName == "ABC")
        #expect(node?.hardwareModel == "heltecV3")
        #expect(node?.role == "router")
        #expect(node?.isInfrastructure == true)
    }

    @Test("A stored identity does not override a newer real user, and the store follows")
    func storedIdentityDoesNotOverrideRealUser() {
        let harness = IdentityTestHarness()
        defer { harness.cleanup() }
        harness.database.upsertNodeIdentity(.init(nodeId: 0x42, shortName: "OLD", longName: "Old Name", hwModel: "", role: ""))
        harness.service.loadIdentityState()

        harness.row(0x42, user: IdentityTestHarness.user(0x42, "New Name", shortName: "NEW"))

        #expect(harness.state.node(forId: 0x42)?.name == "New Name")
        #expect(harness.database.nodeIdentities()[0x42]?.longName == "New Name")
    }

    @Test("Rows without names are skipped; empty hardware and role keep the stored value")
    func storeSkipsNamelessRowsAndKeepsHardware() {
        let harness = IdentityTestHarness(myNodeNum: nil)
        defer { harness.cleanup() }
        let db = harness.database
        db.upsertNodeIdentity(.init(nodeId: 1, shortName: "ABC", longName: "ABC Node", hwModel: "heltecV3", role: "router"))
        db.upsertNodeIdentity(.init(nodeId: 1, shortName: "ABC", longName: "ABC Node 2", hwModel: "", role: ""))
        db.upsertNodeIdentity(.init(nodeId: 2, shortName: "", longName: "", hwModel: "rak4631", role: ""))

        let ids = db.nodeIdentities()
        #expect(ids[1]?.longName == "ABC Node 2")
        #expect(ids[1]?.hwModel == "heltecV3")
        #expect(ids[1]?.role == "router")
        #expect(ids[2] == nil)
    }

    @Test("Placeholder hardware is never stored, and a known hardware model is kept")
    func unknownHardwareIsNotStored() {
        let harness = IdentityTestHarness()
        defer { harness.cleanup() }
        harness.row(0x42, user: IdentityTestHarness.user(0x42, "Alpha", hwModel: .tbeam))
        harness.row(0x42, user: IdentityTestHarness.user(0x42, "Alpha 2"))   // hw unset

        let stored = harness.database.nodeIdentities()[0x42]
        #expect(stored?.longName == "Alpha 2")
        #expect(stored?.hwModel == "tbeam")
    }

    @Test("A telemetry sender without NodeInfo is named from the store")
    func telemetryFallbackNodeIsNamed() throws {
        let harness = IdentityTestHarness()
        defer { harness.cleanup() }
        harness.database.upsertNodeIdentity(.init(nodeId: 0xBEEF, shortName: "BF", longName: "Beef Station", hwModel: "", role: ""))
        harness.service.loadIdentityState()

        var telemetry = Meshtastic_Telemetry()
        var environment = Meshtastic_EnvironmentMetrics()
        environment.temperature = 20
        telemetry.environmentMetrics = environment
        var data = Meshtastic_Data()
        data.portnum = .telemetryApp
        data.payload = try telemetry.serializedData()
        var packet = Meshtastic_MeshPacket()
        packet.from = 0xBEEF
        packet.to = UInt32.max
        packet.id = 77
        packet.decoded = data
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.packet = packet
        harness.feed(fromRadio)

        #expect(harness.state.node(forId: 0xBEEF)?.name == "Beef Station")
    }

    @Test("A row without key keeps the key stored for the node")
    func keylessRowRestoresStoredKey() {
        let harness = IdentityTestHarness()
        defer { harness.cleanup() }
        let key = Data((1...32).map { UInt8($0) })
        harness.row(0x42, "Alpha", key: key)
        harness.state.nodes.removeAll()

        harness.row(0x42, user: nil)

        #expect(harness.state.node(forId: 0x42)?.publicKey == key)
        #expect(harness.state.node(forId: 0x42)?.name == "Alpha")
    }
}
