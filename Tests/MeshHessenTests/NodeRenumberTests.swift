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

    // MARK: - Protocol: other nodes

    /// Records the moves the protocol service reports.
    @MainActor
    final class MoveRecorder {
        var moves: [NodeRenumbered] = []
        init(_ harness: IdentityTestHarness) {
            harness.service.onNodeRenumbered = { [unowned self] in self.moves.append($0) }
        }
    }

    @Test("A node reappearing under its key-derived number takes its history along")
    func reappearingNodeTakesHistoryAlong() async throws {
        let harness = IdentityTestHarness()
        defer { harness.cleanup() }
        let oldA = Self.oldA, newA = Self.newA, me = Self.me
        harness.database.upsertRfLink(observer: me, neighbor: oldA, snr: 6, source: .rx, timestamp: Date().addingTimeInterval(-7_200))
        harness.store.upsertMessage(
            MessageItem(packetId: 1, time: "", from: "Alice", fromId: oldA, toId: me, message: "hi", channelIndex: 0, channelName: ""),
            isDirect: true, partnerNodeId: oldA, partnerName: "Alice"
        )
        let recorder = MoveRecorder(harness)

        harness.row(oldA, "Alice", key: Self.keyA)           // still listed under the old number
        #expect(harness.state.nodes[oldA]?.name == "Alice")
        #expect(recorder.moves.isEmpty)

        harness.row(newA, "Alice", key: Self.keyA)           // …and now under crc32(key)

        let move = try #require(recorder.moves.first)
        #expect(recorder.moves.count == 1)
        #expect(move.oldId == oldA && move.newId == newA && move.name == "Alice")
        #expect(move.byKey)
        #expect(!move.isOwnNode)

        #expect(harness.state.nodes[oldA] == nil)
        #expect(harness.state.nodes[newA]?.name == "Alice")
        #expect(harness.state.nodes[newA]?.nodeId == String(format: "!%08x", newA))

        #expect(harness.keys.publicKey(for: oldA) == nil)   // the key belongs to the new number
        #expect(harness.keys.publicKey(for: newA) == Self.keyA)

        let neighbors = await harness.database.rfNeighbors(of: me)   // telemetry.db re-filed
        #expect(!neighbors.contains { $0.neighborId == oldA })
        #expect(neighbors.contains { $0.neighborId == newA })
        #expect(harness.database.retiredNodes()[oldA]?.newId == newA)
        #expect(harness.service.resolveRetiredNode(oldA) == newA)
        #expect(harness.store.fetchDirectMessagePage(partnerNodeId: oldA).messages.isEmpty)
        #expect(harness.store.fetchDirectMessagePage(partnerNodeId: newA).messages.map(\.fromId) == [newA])
    }

    @Test("The retired number does not come back until another key uses it")
    func retiredNumberStaysRetired() throws {
        let harness = IdentityTestHarness()
        defer { harness.cleanup() }
        let oldA = Self.oldA, newA = Self.newA
        let recorder = MoveRecorder(harness)
        harness.row(oldA, "Alice", key: Self.keyA)
        harness.row(newA, "Alice", key: Self.keyA)
        #expect(recorder.moves.count == 1)

        harness.row(oldA, "Alice", key: Self.keyA)           // the device's stale row, same key
        harness.row(oldA, "Alice", key: nil)                 // …or a keyless ghost of it
        harness.userPacket(from: oldA, "Alice", key: Self.keyA)   // …or a late NodeInfo packet
        #expect(harness.state.nodes[oldA] == nil)
        #expect(recorder.moves.count == 1)
        #expect(harness.keys.publicKey(for: oldA) == nil)

        // A fresh service on the same database still knows the number is retired.
        let second = IdentityTestHarness(directory: harness.directory, database: harness.database)
        let secondRecorder = MoveRecorder(second)
        second.row(oldA, "Alice", key: Self.keyA)
        #expect(second.state.nodes[oldA] == nil)
        #expect(secondRecorder.moves.isEmpty)

        // A different key under the old number is another node: it is admitted again.
        second.row(oldA, "Bob", key: Self.keyB)
        #expect(second.state.nodes[oldA]?.name == "Bob")
        second.database.waitForPendingWrites()
        #expect(second.database.retiredNodes()[oldA] == nil)
        #expect(second.service.resolveRetiredNode(oldA) == 0)
    }

    @Test("A number that only copies a key moves nothing")
    func copiedKeyMovesNothing() async {
        let harness = IdentityTestHarness()
        defer { harness.cleanup() }
        let oldA = Self.oldA, me = Self.me
        harness.database.upsertRfLink(observer: me, neighbor: oldA, snr: 6, source: .rx, timestamp: Date())
        harness.store.upsertMessage(
            MessageItem(packetId: 1, time: "", from: "Alice", fromId: oldA, toId: me, message: "hi", channelIndex: 0, channelName: ""),
            isDirect: true, partnerNodeId: oldA, partnerName: "Alice"
        )
        let recorder = MoveRecorder(harness)
        harness.row(oldA, "Alice", key: Self.keyA)

        harness.userPacket(from: Self.stranger, "Mallory", key: Self.keyA)   // Alice's key, but not its CRC
        harness.row(Self.stranger, "Mallory", key: Self.keyA)               // …nor as a NodeDB row

        #expect(recorder.moves.isEmpty)
        #expect(harness.state.nodes[oldA]?.name == "Alice")
        #expect(harness.state.nodes[Self.stranger]?.name == "Mallory")
        #expect(harness.keys.publicKey(for: oldA) == Self.keyA)
        #expect(harness.database.retiredNodes().isEmpty)
        #expect(await harness.database.rfNeighbors(of: me).map(\.neighborId) == [oldA])
        #expect(harness.store.fetchDirectMessagePage(partnerNodeId: oldA).messages.count == 1)
        #expect(harness.store.fetchDirectMessagePage(partnerNodeId: Self.stranger).messages.isEmpty)
    }

    @Test("Somebody showing our own key under its CRC is not us moving")
    func ownKeyUnderForeignNumberMovesNothing() {
        let harness = IdentityTestHarness()
        defer { harness.cleanup() }
        let recorder = MoveRecorder(harness)
        harness.row(Self.me, "Home", key: Self.keyA)
        harness.userPacket(from: Self.newA, "Copy", key: Self.keyA)
        #expect(recorder.moves.isEmpty)
        #expect(harness.state.nodes[Self.me]?.name == "Home")
        #expect(harness.state.myNodeInfo?.nodeId == Self.me)
    }

    @Test("A NodeInfo packet under the key-derived number moves the node too")
    func userPacketMovesTheNode() {
        let harness = IdentityTestHarness()
        defer { harness.cleanup() }
        let recorder = MoveRecorder(harness)
        harness.row(Self.oldA, "Alice", key: Self.keyA)

        harness.userPacket(from: Self.newA, "Alice", key: Self.keyA)   // heard on the mesh after her upgrade

        #expect(recorder.moves.count == 1)
        #expect(harness.state.nodes[Self.oldA] == nil)
        #expect(harness.state.nodes[Self.newA]?.name == "Alice")
    }

    @Test("Both rows present fold into the new one")
    func bothRowsFoldIntoNew() throws {
        let harness = IdentityTestHarness()
        defer { harness.cleanup() }
        let recorder = MoveRecorder(harness)
        harness.row(Self.oldA, user: IdentityTestHarness.user(Self.oldA, "Alice", key: Self.keyA), isFavorite: true)
        let old = try #require(harness.state.nodes[Self.oldA])
        old.lastDirectHeard = 1_000
        old.directSnr = 7.5
        // The new number is already in the list without a key (e.g. heard by a text message first).
        harness.row(Self.newA, user: nil)
        #expect(recorder.moves.isEmpty)

        harness.row(Self.newA, "Alice", key: Self.keyA)

        #expect(recorder.moves.count == 1)
        #expect(recorder.moves.first?.wasFavorite == true)
        #expect(harness.state.nodes[Self.oldA] == nil)
        let node = try #require(harness.state.nodes[Self.newA])
        #expect(node.directSnr == 7.5)                      // our link memory came along
        #expect(node.name == "Alice")
        #expect(!node.isFavorite)                           // the device's favourite is per number
    }

    @Test("A key copied before the real move is folded in too (Windows parity)")
    func copyCatBeforeRealMoveIsFolded() {
        let harness = IdentityTestHarness()
        defer { harness.cleanup() }
        let recorder = MoveRecorder(harness)
        harness.row(Self.oldA, "Alice", key: Self.keyA)
        harness.userPacket(from: Self.stranger, "Mallory", key: Self.keyA)
        #expect(recorder.moves.isEmpty)

        harness.row(Self.newA, "Alice", key: Self.keyA)

        // Every number holding the key moves to the key's CRC, the copy included. Note:
        // `from` is unauthenticated and keys are public, so anyone can present a key under
        // its CRC — the rule only stops a node from claiming history under ANOTHER number.
        #expect(Set(recorder.moves.map(\.oldId)) == [Self.oldA, Self.stranger])
        #expect(recorder.moves.allSatisfy { $0.newId == Self.newA })
        #expect(harness.state.nodes[Self.stranger] == nil)
        #expect(harness.state.nodes[Self.newA]?.name == "Alice")
    }

    @Test("First connection after the upgrade: new row first, then the stale old row")
    func coldStartNewRowFirst() async throws {
        let harness = IdentityTestHarness()
        defer { harness.cleanup() }
        let oldA = Self.oldA, newA = Self.newA, me = Self.me
        // The old number exists only in the stores of earlier sessions.
        harness.keys.checkAndUpdate(nodeId: oldA, shortName: "ALI", longName: "Alice", publicKey: Self.keyA)
        let stored = NodeInfo(id: oldA, nodeId: String(format: "!%08x", oldA), shortName: "ALI", longName: "Alice")
        harness.store.upsertNode(stored)
        harness.store.upsertMessage(
            MessageItem(packetId: 1, time: "", from: "Alice", fromId: oldA, toId: me, message: "hi", channelIndex: 0, channelName: ""),
            isDirect: true, partnerNodeId: oldA, partnerName: "Alice"
        )
        harness.database.upsertRfLink(observer: me, neighbor: oldA, snr: 6, source: .rx, timestamp: Date())
        for _ in 0..<200 where Self.nodeNumbers(harness).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(Self.nodeNumbers(harness) == [Int64(oldA)])
        let recorder = MoveRecorder(harness)
        var favourites: [UInt32] = []
        harness.service.onRetiredFavorite = { favourites.append($0) }

        harness.row(newA, "Alice", key: Self.keyA)
        harness.row(oldA, user: IdentityTestHarness.user(oldA, "Alice", key: Self.keyA), isFavorite: true)

        #expect(recorder.moves.count == 1)
        #expect(recorder.moves.first?.wasFavorite == false)   // the old row was not live yet…
        #expect(favourites == [newA])                         // …so the stale row hands the favourite on
        #expect(harness.state.nodes[newA]?.name == "Alice")
        #expect(harness.state.nodes[oldA] == nil)
        #expect(await harness.database.rfNeighbors(of: me).map(\.neighborId) == [newA])
        try await Task.sleep(for: .milliseconds(300))
        #expect(Self.nodeNumbers(harness) == [Int64(newA)])   // the old row is not recreated
        #expect(harness.store.fetchDirectMessagePage(partnerNodeId: newA).messages.map(\.fromId) == [newA])
    }

    private static func nodeNumbers(_ harness: IdentityTestHarness) -> [Int64] {
        let context = harness.persistence.newBackgroundContext()
        return context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHNodeEntity")
            return ((try? context.fetch(request)) ?? []).compactMap { $0.value(forKey: "nodeNum") as? Int64 }.sorted()
        }
    }

    // MARK: - Protocol: our own device

    @Test("Our own node moving within a session is followed")
    func ownNodeMovesWithinSession() throws {
        let harness = IdentityTestHarness()
        defer { harness.cleanup() }
        let recorder = MoveRecorder(harness)
        harness.row(Self.me, "Home", key: Self.keyA)
        #expect(harness.state.myNodeInfo?.nodeId == Self.me)

        harness.myInfo(Self.newA)                           // the firmware re-announces

        let move = try #require(recorder.moves.first)
        #expect(recorder.moves.count == 1)
        #expect(move.oldId == Self.me && move.newId == Self.newA)
        #expect(move.isOwnNode)
        #expect(!move.byKey)
        #expect(harness.state.nodes[Self.me] == nil)
        #expect(harness.state.nodes[Self.newA]?.name == "Home")
        #expect(harness.state.nodes[Self.newA]?.isOwnNode == true)
        #expect(harness.state.myNodeInfo?.nodeId == Self.newA)   // name kept
        #expect(harness.state.myNodeInfo?.longName == "Home")
        #expect(harness.keys.publicKey(for: Self.me) == nil)
        #expect(harness.service.resolveRetiredNode(Self.me) == Self.newA)

        // Our live number is never a ghost, even if it was retired once.
        harness.row(Self.newA, "Home", key: Self.keyA)
        #expect(harness.state.nodes[Self.newA]?.name == "Home")
    }

    @Test("Our own device is followed by its device id across connections")
    func ownDeviceFollowedByDeviceId() throws {
        let first = IdentityTestHarness(myNodeNum: nil)
        defer { first.cleanup() }
        let deviceId = Data([0xDE, 0xAD, 0xBE, 0xEF, 1, 2, 3, 4])
        let firstRecorder = MoveRecorder(first)
        first.myInfo(Self.me, deviceId: deviceId)
        first.database.waitForPendingWrites()
        #expect(firstRecorder.moves.isEmpty)                 // first sighting: just remembered
        #expect(first.database.deviceNodeNum("deadbeef01020304") == Self.me)

        let second = IdentityTestHarness(directory: first.directory, database: first.database, myNodeNum: nil)
        let secondRecorder = MoveRecorder(second)
        second.myInfo(Self.newA, deviceId: deviceId)         // new key → new number
        second.database.waitForPendingWrites()
        let move = try #require(secondRecorder.moves.first)
        #expect(secondRecorder.moves.count == 1)
        #expect(move.oldId == Self.me && move.newId == Self.newA)
        #expect(move.isOwnNode)
        #expect(second.database.deviceNodeNum("deadbeef01020304") == Self.newA)
        #expect(second.service.resolveRetiredNode(Self.me) == Self.newA)

        let third = IdentityTestHarness(directory: first.directory, database: first.database, myNodeNum: nil)
        let thirdRecorder = MoveRecorder(third)
        third.myInfo(Self.stranger, deviceId: Data([9, 8, 7, 6, 5, 4, 3, 2]))
        #expect(thirdRecorder.moves.isEmpty)                 // another device is not a move

        let fourth = IdentityTestHarness(directory: first.directory, database: first.database, myNodeNum: nil)
        let fourthRecorder = MoveRecorder(fourth)
        fourth.myInfo(0x4444_4444, deviceId: Data(repeating: 0xFF, count: 8))
        #expect(fourthRecorder.moves.isEmpty)                // a filler id tells devices apart from nothing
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

        #expect(store.fetchDirectMessagePage(partnerNodeId: oldA).messages.isEmpty)
        let rows = store.fetchDirectMessagePage(partnerNodeId: newA).messages
        #expect(rows.count == 2)
        #expect(rows.contains { $0.fromId == newA && $0.toId == me })
        #expect(rows.contains { $0.fromId == me && $0.toId == newA })
        #expect(store.fetchChannelMessagePage(channelIndex: 0).messages.map(\.fromId) == [newA])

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
