import CoreData
import Foundation
import SQLite3
import SwiftProtobuf
import Testing

@testable import MeshHessen

/// Firmware 2.8 derives the node number from the public key: a node gets a new number
/// with the 2.7 → 2.8 upgrade, a factory reset or a new key. Ports Windows
/// `NodeRenumberTests` (16 facts).
@Suite("Node renumbering")
@MainActor
struct NodeRenumberTests {
    static let me: UInt32 = 0x11
    static let oldA: UInt32 = 0x1234_ABCD
    static let stranger: UInt32 = 0x0BAD_F00D
    static let keyA = Data((1...32).map { UInt8($0) })
    static let keyB = Data((60..<92).map { UInt8($0) })
    static var newA: UInt32 { NodeIdentityRules.canonicalNodeNum(keyA) }

    // MARK: - Rules

    @Test("CRC-32 is the firmware's crc32Buffer")
    func crc32IsTheFirmwaresCrc() {
        #expect(NodeIdentityRules.crc32(Data("123456789".utf8)) == 0xCBF4_3926)
        #expect(NodeIdentityRules.crc32(Data()) == 0)
    }

    @Test("A move needs the same key and the key-derived number")
    func moveNeedsKeyAndCanonicalNumber() {
        let keyA = Self.keyA, oldA = Self.oldA, newA = Self.newA
        #expect(NodeIdentityRules.isCanonical(newA, publicKey: keyA))
        #expect(!NodeIdentityRules.isCanonical(oldA, publicKey: keyA))
        #expect(NodeIdentityRules.isRenumbering(presented: newA, stored: oldA, publicKey: keyA))
        #expect(!NodeIdentityRules.isRenumbering(presented: Self.stranger, stored: oldA, publicKey: keyA))
        #expect(!NodeIdentityRules.isRenumbering(presented: newA, stored: newA, publicKey: keyA))
        #expect(!NodeIdentityRules.isRenumbering(presented: newA, stored: 0, publicKey: keyA))
        let zeroKey = Data(count: 32)
        #expect(!NodeIdentityRules.isCanonical(NodeIdentityRules.crc32(zeroKey), publicKey: zeroKey))
        #expect(NodeIdentityRules.canonicalNodeNum(Data(count: 16)) == 0)
    }

    @Test("Device ids that cannot tell devices apart are not used")
    func unusableDeviceIds() {
        #expect(NodeIdentityRules.isUsableDeviceId(Data([1, 2, 3, 4, 5, 6, 7, 8])))
        #expect(!NodeIdentityRules.isUsableDeviceId(nil))
        #expect(!NodeIdentityRules.isUsableDeviceId(Data(count: 16)))
        #expect(!NodeIdentityRules.isUsableDeviceId(Data(repeating: 0xFF, count: 16)))
        #expect(!NodeIdentityRules.isUsableDeviceId(Data([1, 2])))
    }

    // MARK: - Stores

    @Test("telemetry.db keeps the newer row where both numbers have one")
    func telemetryDbKeepsNewerRow() async {
        let harness = IdentityTestHarness(myNodeNum: nil)
        defer { harness.cleanup() }
        let db = harness.database, me = Self.me, oldA = Self.oldA, newA = Self.newA
        let now = Date()
        db.upsertRfLink(observer: me, neighbor: oldA, snr: 3, source: .rx, timestamp: now.addingTimeInterval(-3_600))
        db.upsertRfLink(observer: me, neighbor: newA, snr: 1, source: .rx, timestamp: now.addingTimeInterval(-5 * 3_600))
        db.upsertRfLink(observer: oldA, neighbor: me, snr: 2, source: .neighborInfo, timestamp: now.addingTimeInterval(-3 * 3_600))
        db.upsertNodeIdentity(.init(nodeId: oldA, shortName: "ALI", longName: "Alice", hwModel: "heltecV3", role: "client"))

        let changed = db.migrateNodeId(old: oldA, new: newA, keyBase64: Self.keyA.base64EncodedString())

        #expect(changed > 0)
        let neighbors = await db.rfNeighbors(of: me)
        #expect(!neighbors.contains { $0.neighborId == oldA })
        let alice = neighbors.first { $0.neighborId == newA }
        #expect(alice?.snrIn == 3)          // the fresher measurement survived
        #expect(alice?.snrOut == 2)         // the link Alice reported came along
        #expect(db.nodeIdentities()[newA]?.longName == "Alice")
        #expect(db.nodeIdentities()[oldA] == nil)
        #expect(db.migrateNodeId(old: oldA, new: oldA, keyBase64: "") == 0)
        #expect(db.retiredNodes()[oldA]?.newId == newA)
        #expect(db.retiredNodes()[oldA]?.keyBase64 == Self.keyA.base64EncodedString())
    }

    @Test("A chain of moves points at the newest number")
    func chainPointsAtNewest() {
        let harness = IdentityTestHarness(myNodeNum: nil)
        defer { harness.cleanup() }
        let mid: UInt32 = 0x2222_2222, last: UInt32 = 0x3333_3333
        harness.database.migrateNodeId(old: Self.oldA, new: mid, keyBase64: "k")
        harness.database.migrateNodeId(old: mid, new: last, keyBase64: "k")
        let retired = harness.database.retiredNodes()
        #expect(retired[Self.oldA]?.newId == last)
        #expect(retired[mid]?.newId == last)
        #expect(retired[last] == nil)
    }

    @Test("No telemetry table keeps a row under the old number (schema-driven)")
    func everyNodeColumnIsRefiled() throws {
        let harness = IdentityTestHarness(myNodeNum: nil)
        defer { harness.cleanup() }
        let path = harness.directory.appendingPathComponent("telemetry.sqlite").path
        let nodeColumns: Set<String> = ["node_id", "observer", "neighbor", "source_node_id", "dest_node_id"]
        let old = Self.oldA

        var db: OpaquePointer?
        try #require(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5_000)
        let tables = Self.query(db, "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'")
            .map { $0[0] }
        var checked: [(table: String, column: String)] = []
        for table in tables where table != "node_renumber" {
            let columns = Self.query(db, "PRAGMA table_info(\(table))")   // cid, name, type, notnull, dflt, pk
            let names = columns.map { $0[1] }
            let touched = names.filter(nodeColumns.contains)
            guard !touched.isEmpty else { continue }
            let values = columns.map { column -> String in
                if nodeColumns.contains(column[1]) { return String(old) }
                return column[2].uppercased().contains("TEXT") ? "'x'" : "1"
            }
            #expect(Self.exec(db, "INSERT INTO \(table) (\(names.joined(separator: ", "))) VALUES (\(values.joined(separator: ", ")))"))
            checked += touched.map { (table, $0) }
        }
        #expect(checked.count >= 20)

        harness.database.migrateNodeId(old: old, new: Self.newA, keyBase64: "")

        for (table, column) in checked {
            let count = Self.query(db, "SELECT COUNT(*) FROM \(table) WHERE \(column) = \(old)").first?.first
            #expect(count == "0", "\(table).\(column) still references the old number")
        }
    }

    @Test("Messages follow the node in the message database")
    func messagesFollowTheNode() throws {
        let harness = IdentityTestHarness(myNodeNum: nil)
        defer { harness.cleanup() }
        let store = harness.store, oldA = Self.oldA, newA = Self.newA, me = Self.me
        let received = MessageItem(packetId: 1, time: "", from: "Alice", fromId: oldA, toId: me, message: "hi", channelIndex: 0, channelName: "")
        let sent = MessageItem(packetId: 2, time: "", from: "Me", fromId: me, toId: oldA, message: "hello", channelIndex: 0, channelName: "")
        let channel = MessageItem(packetId: 3, time: "", from: "Alice", fromId: oldA, toId: .max, message: "all", channelIndex: 0, channelName: "LongFast")
        store.upsertMessage(received, isDirect: true, partnerNodeId: oldA, partnerName: "Alice")
        store.upsertMessage(sent, isDirect: true, partnerNodeId: oldA, partnerName: "Alice")
        store.upsertMessage(channel, isDirect: false, partnerNodeId: nil)

        #expect(store.remapNode(from: oldA, to: newA) >= 4)

        #expect(store.fetchDirectMessages(partnerNodeId: oldA).isEmpty)
        let rows = store.fetchDirectMessages(partnerNodeId: newA)
        #expect(rows.count == 2)
        #expect(rows.contains { $0.fromId == newA && $0.toId == me })
        #expect(rows.contains { $0.fromId == me && $0.toId == newA })
        #expect(store.fetchChannelMessages(channelIndex: 0).map(\.fromId) == [newA])

        // The derived key moved too: the same message under the new number hits the same row.
        var again = received
        again.fromId = newA
        store.upsertMessage(again, isDirect: true, partnerNodeId: newA, partnerName: "Alice")
        var reacted = again
        reacted.reactionsByEmoji = ["👍": [me]]
        store.replaceReactions(for: reacted, context: .directMessage(partnerNodeId: newA))
        // Read through a fresh context: the view context merges background saves later.
        let after = store.fetchDirectMessagePage(partnerNodeId: newA).messages
        #expect(after.count == 2)
        #expect(after.first { $0.packetId == 1 }?.reactionsByEmoji["👍"] == [me])

        let conversations = try harness.persistence.container.viewContext.fetch(
            NSFetchRequest<NSManagedObject>(entityName: "MHConversationEntity")
        )
        #expect(conversations.compactMap { $0.value(forKey: "partnerNodeId") as? Int64 } == [Int64(newA)])
    }

    @Test("Core Data node and conversation rows merge when the new number has its own")
    func coreDataMergesIntoExistingRows() async throws {
        let harness = IdentityTestHarness(myNodeNum: nil)
        defer { harness.cleanup() }
        let store = harness.store, oldA = Self.oldA, newA = Self.newA
        let oldNode = NodeInfo(id: oldA, nodeId: String(format: "!%08x", oldA), shortName: "ALI", longName: "Alice")
        oldNode.colorHex = "#112233"
        oldNode.isPinned = true
        oldNode.latitude = 50.1
        oldNode.longitude = 8.6
        let newNode = NodeInfo(id: newA, nodeId: String(format: "!%08x", newA), shortName: "", longName: "")
        store.upsertNode(oldNode)
        store.upsertNode(newNode)
        store.upsertMessage(
            MessageItem(packetId: 5, time: "", from: "Alice", fromId: oldA, toId: Self.me, message: "a", channelIndex: 0, channelName: ""),
            isDirect: true, partnerNodeId: oldA, partnerName: "Alice"
        )
        store.upsertMessage(
            MessageItem(packetId: 6, time: "", from: "Meshtastic", fromId: newA, toId: Self.me, message: "b", channelIndex: 0, channelName: ""),
            isDirect: true, partnerNodeId: newA, partnerName: NodeInfo.placeholderName(for: newA)
        )
        // Read through fresh contexts; node upserts run asynchronously on their own contexts.
        func rows(_ entity: String) -> [[String: Any]] {
            let context = harness.persistence.newBackgroundContext()
            return context.performAndWait {
                let request = NSFetchRequest<NSManagedObject>(entityName: entity)
                return ((try? context.fetch(request)) ?? []).map { object in
                    object.entity.attributesByName.keys.reduce(into: [String: Any]()) { result, key in
                        if let value = object.value(forKey: key) { result[key] = value }
                    }
                }
            }
        }
        for _ in 0..<200 where rows("MHNodeEntity").count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(rows("MHNodeEntity").count == 2)   // both numbers have a row before the move

        store.remapNode(from: oldA, to: newA)
        store.upsertNode(oldNode)   // a write for the old number queued before the move
        try await Task.sleep(for: .milliseconds(300))

        let nodes = rows("MHNodeEntity")
        #expect(nodes.count == 1)
        let node = try #require(nodes.first)
        #expect(node["nodeNum"] as? Int64 == Int64(newA))
        #expect(node["displayName"] as? String == "Alice")
        #expect(node["colorHex"] as? String == "#112233")
        #expect(node["isPinned"] as? Bool == true)
        #expect(node["latitude"] as? Double == 50.1)

        let conversations = rows("MHConversationEntity")
        #expect(conversations.count == 1)
        #expect(conversations.first?["partnerNodeId"] as? Int64 == Int64(newA))
        #expect(conversations.first?["nodeName"] as? String == "Alice")
        #expect(store.fetchDirectMessagePage(partnerNodeId: newA).messages.count == 2)
    }

    @Test("Persistence keys follow the sender and the DM partner only")
    func persistenceKeyRewrite() {
        let old: UInt32 = 7, new: UInt32 = 9
        #expect(MeshCoreDataStore.remappedPersistenceKey("packet:7:5:dm:7", from: old, to: new) == "packet:9:5:dm:9")
        #expect(MeshCoreDataStore.remappedPersistenceKey("packet:17:7:dm:7", from: old, to: new) == "packet:17:7:dm:9")
        #expect(MeshCoreDataStore.remappedPersistenceKey("packet:7:5:channel:7", from: old, to: new) == "packet:9:5:channel:7")
        #expect(MeshCoreDataStore.remappedPersistenceKey("packet:7:5:channel:-1:hash:7", from: old, to: new)
            == "packet:9:5:channel:-1:hash:7")
        #expect(MeshCoreDataStore.remappedPersistenceKey("local:abc", from: old, to: new) == "local:abc")
    }

    @Test("Key store finds and renames entries")
    func keyStoreFindsAndRenames() {
        let harness = IdentityTestHarness(myNodeNum: nil)
        defer { harness.cleanup() }
        let keys = harness.keys, oldA = Self.oldA, newA = Self.newA
        keys.checkAndUpdate(nodeId: oldA, shortName: "ALI", longName: "Alice", publicKey: Self.keyA)
        keys.checkAndUpdate(nodeId: Self.stranger, shortName: "BOB", longName: "Bob", publicKey: Self.keyB)

        #expect(keys.nodeIds(withKey: Self.keyA, excluding: newA) == [oldA])
        #expect(keys.nodeIds(withKey: Self.keyA, excluding: oldA).isEmpty)

        keys.rename(from: oldA, to: newA)
        #expect(keys.storedNames(for: oldA) == nil)
        #expect(keys.storedNames(for: newA)?.longName == "Alice")
        #expect(keys.remove(Self.stranger))
        #expect(!keys.remove(Self.stranger))

        let reloaded = NodeKeyService(
            csvURL: harness.directory.appendingPathComponent("node_keys.csv"),
            policyProvider: { .warn }
        )
        #expect(reloaded.publicKey(for: newA) == Self.keyA)
        #expect(reloaded.publicKey(for: Self.stranger) == nil)
    }

    @Test("Dashboards follow the node; its old zone states are dropped")
    func dashboardsFollowTheNode() throws {
        let suite = "MeshHessen.NodeRenumberTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dashboards = TelemetryDashboardStore(defaults: defaults)
        dashboards.addWidget(TelemetryDashboardWidget(metric: .snr, nodeIds: [Self.oldA, Self.me]))
        dashboards.addWidget(TelemetryDashboardWidget(metric: .battery, nodeIds: [Self.me]))
        dashboards.addWidget(TelemetryDashboardWidget(metric: .snr, nodeIds: [Self.oldA, Self.newA]))

        #expect(dashboards.remapNode(from: Self.oldA, to: Self.newA))

        let widgets = dashboards.dashboards.flatMap(\.widgets)
        #expect(!widgets.contains { $0.nodeIds.contains(Self.oldA) })
        #expect(Set(widgets[0].nodeIds) == [Self.newA, Self.me])
        #expect(widgets[1].nodeIds == [Self.me])
        #expect(widgets[2].nodeIds == [Self.newA])
        #expect(!dashboards.remapNode(from: 4711, to: Self.newA))
        // Persisted
        #expect(!TelemetryDashboardStore(defaults: defaults).dashboards.flatMap(\.widgets)
            .contains { $0.nodeIds.contains(Self.oldA) })

        let zoneKey = "telemetryAlarmZones.test"
        defaults.set(
            try JSONEncoder().encode(["\(Self.oldA):snr:none:none:none:none": TelemetryZone.alarmHigh,
                                      "\(Self.me):snr:none:none:none:none": TelemetryZone.warnLow]),
            forKey: zoneKey
        )
        let alarms = TelemetryAlarmService(dashboardStore: dashboards, defaults: defaults, stateStorageKey: zoneKey)
        #expect(alarms.dropZoneStates(for: Self.oldA) == 1)
        let stored = try JSONDecoder().decode([String: TelemetryZone].self, from: try #require(defaults.data(forKey: zoneKey)))
        #expect(stored.keys.sorted() == ["\(Self.me):snr:none:none:none:none"])
    }

    @Test("Node settings move without overwriting what the new number has")
    func nodeSettingsMove() throws {
        let suite = "MeshHessen.NodeRenumberTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsService(defaults: defaults)
        settings.setNote("old note", for: Self.oldA)
        settings.setColorHex("#111111", for: Self.oldA)
        settings.setColorHex("#222222", for: Self.newA)
        settings.setStationName("Hilltop", for: Self.oldA)

        #expect(settings.moveNodeSettings(from: Self.oldA, to: Self.newA))

        #expect(settings.note(for: Self.newA) == "old note")
        #expect(settings.colorHex(for: Self.newA) == "#222222")   // the new number's own choice stays
        #expect(settings.stationName(for: Self.newA) == "Hilltop")
        #expect(settings.note(for: Self.oldA).isEmpty)
        #expect(settings.colorHex(for: Self.oldA).isEmpty)
        #expect(!settings.moveNodeSettings(from: Self.oldA, to: Self.newA))   // nothing left to move
    }

    @Test("The polling plan, waypoints and DM logs follow the node")
    func pollingWaypointsAndLogsFollow() async throws {
        let harness = IdentityTestHarness(myNodeNum: nil)
        defer { harness.cleanup() }
        let polling = TelemetryPollingService(fileURL: harness.directory.appendingPathComponent("polling.json"))
        try polling.addEntry(nodeId: Self.oldA, type: .environmentMetrics, intervalMinutes: 60)
        try polling.addEntry(nodeId: Self.oldA, type: .deviceMetrics, intervalMinutes: 60)
        try polling.addEntry(nodeId: Self.newA, type: .deviceMetrics, intervalMinutes: 120)
        #expect(polling.remapNode(from: Self.oldA, to: Self.newA))
        #expect(!polling.plan.entries.contains { $0.nodeId == Self.oldA })
        #expect(polling.plan.entries.count == 2)
        #expect(polling.plan.entries.first { $0.type == .deviceMetrics }?.intervalMinutes == 120)
        #expect(!polling.remapNode(from: Self.oldA, to: Self.newA))

        let waypoints = WaypointPersistenceService(fileURL: harness.directory.appendingPathComponent("waypoints.json"))
        try await waypoints.upsert(MeshWaypoint(
            id: 1, latitude: 50, longitude: 8, name: "Hut", detail: "", icon: 0, expiration: nil,
            lockedTo: Self.oldA, sourceNodeId: Self.oldA, channelIndex: 0, receivedAt: Date()
        ))
        #expect(try await waypoints.remapNode(from: Self.oldA, to: Self.newA) == 1)
        let stored = try await waypoints.loadAll()
        #expect(stored[1]?.sourceNodeId == Self.newA)
        #expect(stored[1]?.lockedTo == Self.newA)

        let logger = MessageLogger(logsDir: harness.directory.appendingPathComponent("logs"))
        let dm = MessageItem(time: "", from: "Alice", fromId: Self.oldA, toId: Self.me, message: "hi", channelIndex: 0, channelName: "")
        logger.logDirectMessage(dm, partnerName: "Alice", partnerNodeId: Self.oldA)
        #expect(logger.remapDirectMessageLogs(from: Self.oldA, to: Self.newA) == 1)
        let files = logger.discoverDMLogFiles()
        #expect(files.map(\.nodeId) == [Self.newA])
        #expect(logger.loadDirectMessages(partnerNodeId: Self.newA, partnerName: "Alice").map(\.message) == ["hi"])
    }

    @Test("App state: the node, its messages, conversation, unread count and selection follow")
    func appStateFollows() {
        let state = AppState()
        let oldA = Self.oldA, newA = Self.newA, me = Self.me
        state.myNodeInfo = MyNodeInfo(nodeId: me, shortName: "ME", longName: "Me", hardwareModel: "", firmwareVersion: "")
        let alice = NodeInfo(id: oldA, nodeId: String(format: "!%08x", oldA), shortName: "ALI", longName: "Alice")
        alice.directSnr = 7.5
        alice.lastDirectHeard = 100
        state.upsertNode(alice)
        state.appendMessage(MessageItem(packetId: 3, time: "", from: "Alice", fromId: oldA, toId: .max, message: "all", channelIndex: 0, channelName: ""))
        state.addOrUpdateDM(MessageItem(packetId: 1, time: "", from: "Alice", fromId: oldA, toId: me, message: "hi", channelIndex: 0, channelName: ""), myNodeId: me)
        state.activeInlineDMNodeId = oldA
        state.dmConversations[oldA]?.hasUnread = true
        state.dmUnreadCounts[oldA] = 2

        state.remapNode(from: oldA, to: newA, name: "Alice", isOwn: false)

        #expect(state.nodes[oldA] == nil)
        let moved = state.nodes[newA]
        #expect(moved?.name == "Alice")
        #expect(moved?.nodeId == String(format: "!%08x", newA))
        #expect(moved?.directSnr == 7.5)
        #expect(state.allMessages.map(\.fromId) == [newA])
        #expect(state.channelMessages[0]?.map(\.fromId) == [newA])
        #expect(state.dmConversations[oldA] == nil)
        #expect(state.dmConversations[newA]?.messages.map(\.fromId) == [newA])
        #expect(state.dmConversations[newA]?.nodeName == "Alice")
        #expect(state.dmConversations[newA]?.hasUnread == true)
        #expect(state.dmUnreadCounts[newA] == 2)
        #expect(state.activeInlineDMNodeId == newA)
        #expect(state.messagesSidebarRequest == .directMessage(newA))
    }

    // MARK: - Helpers

    private static func query(_ db: OpaquePointer?, _ sql: String) -> [[String]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        var rows: [[String]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append((0..<sqlite3_column_count(statement)).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
            })
        }
        return rows
    }

    private static func exec(_ db: OpaquePointer?, _ sql: String) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }
}
