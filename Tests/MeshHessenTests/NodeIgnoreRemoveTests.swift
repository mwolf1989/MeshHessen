import Foundation
import SwiftProtobuf
import Testing

@testable import MeshHessen

/// Plan 038: the device's "ignored" and "key verified" flags, the NodeDB admin
/// messages, removing a node and dropping text from ignored nodes.
@Suite("Node ignore and remove")
@MainActor
struct NodeIgnoreRemoveTests {
    private static let me: UInt32 = 0x0000_0011
    private static let nodeA: UInt32 = 0x0000_00A1
    private static let nodeB: UInt32 = 0x0000_00B2

    // MARK: - Harness

    private struct Harness {
        let service: MeshtasticProtocolService
        let state: AppState
        let directory: URL
    }

    private func makeHarness() throws -> Harness {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-NodeIgnoreTests-\(UUID().uuidString)", isDirectory: true)
        let database = TelemetryDatabaseService(
            databaseURL: directory.appendingPathComponent("telemetry.sqlite"),
            retentionDays: 0
        )
        let service = MeshtasticProtocolService(telemetryDatabase: database)
        let state = AppState()
        service.appState = state

        var info = Meshtastic_MyNodeInfo()
        info.myNodeNum = Self.me
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.myInfo = info
        service.onVirtualFromRadioPayload(try fromRadio.serializedData())
        return Harness(service: service, state: state, directory: directory)
    }

    /// A NodeDB row without a public key (a key would be written to the real `node_keys.csv`).
    private func ingestNodeDBRow(
        _ num: UInt32,
        ignored: Bool,
        verified: Bool,
        through service: MeshtasticProtocolService
    ) throws {
        var user = Meshtastic_User()
        user.id = String(format: "!%08x", num)
        user.shortName = "IGN"
        user.longName = "Ignored"
        var row = Meshtastic_NodeInfo()
        row.num = num
        row.user = user
        row.isIgnored = ignored
        row.isKeyManuallyVerified = verified
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.nodeInfo = row
        service.onVirtualFromRadioPayload(try fromRadio.serializedData())
    }

    private func ingest(
        _ data: Meshtastic_Data,
        from sender: UInt32,
        to destination: UInt32 = UInt32.max,
        packetID: UInt32,
        through service: MeshtasticProtocolService
    ) throws {
        var packet = Meshtastic_MeshPacket()
        packet.from = sender
        packet.to = destination
        packet.id = packetID
        packet.hopStart = 3
        packet.hopLimit = 3
        packet.decoded = data
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.packet = packet
        service.onVirtualFromRadioPayload(try fromRadio.serializedData())
    }

    // MARK: - Step 1: flags and builders

    @Test("Ignored and verified flags come from the NodeDB, not from User packets")
    func ignoredAndVerifiedFlagsComeFromNodeDB() throws {
        let harness = try makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.directory) }

        try ingestNodeDBRow(Self.nodeA, ignored: true, verified: true, through: harness.service)
        let node = try #require(harness.state.node(forId: Self.nodeA))
        #expect(node.isIgnored)
        #expect(node.isKeyManuallyVerified)

        // A live User packet carries neither flag and must not reset them.
        var user = Meshtastic_User()
        user.id = "!000000a1"
        user.shortName = "IGN"
        user.longName = "Ignored again"
        var data = Meshtastic_Data()
        data.portnum = .nodeinfoApp
        data.payload = try user.serializedData()
        try ingest(data, from: Self.nodeA, packetID: 1, through: harness.service)
        #expect(node.longName == "Ignored again")
        #expect(node.isIgnored)
        #expect(node.isKeyManuallyVerified)

        // A later snapshot is authoritative in both directions.
        try ingestNodeDBRow(Self.nodeA, ignored: false, verified: false, through: harness.service)
        #expect(!node.isIgnored)
        #expect(!node.isKeyManuallyVerified)
    }

    @Test("A changed public key clears the verified flag")
    func keyChangeClearsVerified() {
        let state = AppState()
        let stored = NodeInfo(id: 7, nodeId: "!00000007", shortName: "S", longName: "Seven")
        stored.publicKey = Data(repeating: 1, count: 32)
        stored.isKeyManuallyVerified = true
        state.upsertNode(stored)

        let sameKey = NodeInfo(id: 7, nodeId: "!00000007", shortName: "S", longName: "Seven")
        sameKey.publicKey = Data(repeating: 1, count: 32)
        state.upsertNode(sameKey)
        #expect(stored.isKeyManuallyVerified)

        let noKey = NodeInfo(id: 7, nodeId: "!00000007", shortName: "S", longName: "Seven")
        state.upsertNode(noKey)
        #expect(stored.isKeyManuallyVerified)

        let newKey = NodeInfo(id: 7, nodeId: "!00000007", shortName: "S", longName: "Seven")
        newKey.publicKey = Data(repeating: 2, count: 32)
        state.upsertNode(newKey)
        #expect(!stored.isKeyManuallyVerified)
        #expect(stored.publicKey == Data(repeating: 2, count: 32))

        // A snapshot that brings a new key together with the device's flag keeps the flag.
        let snapshot = NodeInfo(id: 7, nodeId: "!00000007", shortName: "S", longName: "Seven")
        snapshot.publicKey = Data(repeating: 3, count: 32)
        snapshot.isKeyManuallyVerified = true
        state.upsertNode(snapshot, refreshNodeDatabaseFlags: true)
        #expect(stored.isKeyManuallyVerified)
    }

    @Test("NodeDB admin builders set the right oneof field")
    func adminBuildersSetTheRightOneofField() {
        let passkey = Data([1, 2, 3, 4])

        let remove = MeshtasticProtocolService.nodeManagementAdmin(.remove, nodeId: Self.nodeA, sessionPasskey: passkey)
        #expect(remove.payloadVariant == .removeByNodenum(Self.nodeA))
        #expect(remove.sessionPasskey == passkey)

        let ignore = MeshtasticProtocolService.nodeManagementAdmin(.ignore, nodeId: Self.nodeA, sessionPasskey: passkey)
        #expect(ignore.payloadVariant == .setIgnoredNode(Self.nodeA))
        #expect(ignore.sessionPasskey == passkey)

        let unignore = MeshtasticProtocolService.nodeManagementAdmin(.unignore, nodeId: Self.nodeB, sessionPasskey: passkey)
        #expect(unignore.payloadVariant == .removeIgnoredNode(Self.nodeB))
        #expect(unignore.sessionPasskey == passkey)
    }

    // MARK: - Step 2: remove from NodeDB

    @Test("Hiding one node keeps the other nodes and its local data; a later upsert shows it again")
    func hideSingleNodeFromMirror() async throws {
        let store = MeshCoreDataStore(persistenceController: PersistenceController(
            managedObjectModel: TestModelFactory.makeModel(),
            inMemory: true
        ))
        let removed = NodeInfo(id: Self.nodeA, nodeId: "!000000a1", shortName: "DEL", longName: "Delete me")
        removed.colorHex = "#FF0000"
        removed.note = "keep me"
        let kept = NodeInfo(id: Self.nodeB, nodeId: "!000000b2", shortName: "KEP", longName: "Keep me")
        store.upsertNode(removed)
        store.upsertNode(kept)
        try await Task.sleep(for: .milliseconds(200))
        store.updateNodePinState(nodeId: Self.nodeA, isPinned: true)
        try await Task.sleep(for: .milliseconds(200))

        #expect(store.hideNodeFromNodeDatabaseMirror(nodeId: Self.nodeA))
        #expect(!store.hideNodeFromNodeDatabaseMirror(nodeId: Self.nodeA))   // already hidden

        let afterRemoval = AppState()
        let stats = store.hydrate(appState: afterRemoval)
        #expect(stats.nodes == 1)
        #expect(afterRemoval.node(forId: Self.nodeA) == nil)
        #expect(afterRemoval.node(forId: Self.nodeB) != nil)

        // Heard again: the live node gets its local customizations back.
        let live = NodeInfo(id: Self.nodeA, nodeId: "!000000a1", shortName: "DEL", longName: "Back again")
        afterRemoval.upsertNode(live)
        _ = store.hydrate(appState: afterRemoval)
        #expect(live.colorHex == "#FF0000")
        #expect(live.note == "keep me")
        #expect(live.isPinned)

        store.upsertNode(live)
        try await Task.sleep(for: .milliseconds(200))
        let nextLaunch = AppState()
        _ = store.hydrate(appState: nextLaunch)
        #expect(nextLaunch.node(forId: Self.nodeA) != nil)
        #expect(nextLaunch.node(forId: Self.nodeB) != nil)
    }

    @Test("AppState forgets a removed node but keeps its conversation")
    func appStateRemoveNode() {
        let state = AppState()
        state.upsertNode(NodeInfo(id: Self.nodeA, nodeId: "!000000a1", shortName: "A", longName: "Alpha"))
        state.upsertNode(NodeInfo(id: Self.nodeB, nodeId: "!000000b2", shortName: "B", longName: "Bravo"))
        state.ensureDMConversation(for: Self.nodeA)
        state.mapFocusNodeId = Self.nodeA

        state.removeNode(Self.nodeA)
        #expect(state.node(forId: Self.nodeA) == nil)
        #expect(state.node(forId: Self.nodeB) != nil)
        #expect(!state.filteredNodes.contains { $0.id == Self.nodeA })
        #expect(state.dmConversations[Self.nodeA] != nil)
        #expect(state.mapFocusNodeId == nil)
    }

    // MARK: - Step 3: ignore

    private func textData(_ text: String, emoji: UInt32 = 0, replyID: UInt32 = 0) -> Meshtastic_Data {
        var data = Meshtastic_Data()
        data.portnum = .textMessageApp
        data.payload = Data(text.utf8)
        data.emoji = emoji
        data.replyID = replyID
        return data
    }

    @Test("Text and reactions from an ignored node are dropped")
    func textFromIgnoredNodeIsDropped() throws {
        let harness = try makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.directory) }
        let ignored = NodeInfo(id: Self.nodeA, nodeId: "!000000a1", shortName: "IGN", longName: "Ignored")
        ignored.isIgnored = true
        harness.state.upsertNode(ignored)
        harness.state.upsertNode(NodeInfo(id: Self.nodeB, nodeId: "!000000b2", shortName: "OK", longName: "Other"))

        try ingest(textData("spam"), from: Self.nodeA, packetID: 0x100, through: harness.service)
        #expect(harness.state.channelMessages.values.allSatisfy { $0.isEmpty })
        #expect(harness.state.allMessages.isEmpty)
        #expect(harness.state.dmConversations.isEmpty)

        try ingest(textData("hallo"), from: Self.nodeB, packetID: 0x101, through: harness.service)
        #expect(harness.state.allMessages.map(\.message) == ["hallo"])

        // A reaction from the ignored node does not reach the message either.
        try ingest(textData("👍", emoji: 1, replyID: 0x101), from: Self.nodeA, packetID: 0x102, through: harness.service)
        let stored = try #require(harness.state.allMessages.first)
        #expect(stored.reactionsByEmoji.isEmpty)
    }

    @Test("Ignore and remove refuse the own node and node 0 without sending")
    func managementRefusesOwnNode() async throws {
        let harness = try makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.directory) }
        #expect(await !harness.service.setNodeIgnored(true, nodeId: Self.me))
        #expect(await !harness.service.removeNodeFromDevice(Self.me))
        #expect(await !harness.service.removeNodeFromDevice(0))
    }

    @Test("The ignored filter hides ignored nodes but never the own node")
    func ignoredFilterKeepsOwnNode() {
        let plain = NodeInfo(id: 1, nodeId: "!00000001", shortName: "P", longName: "Plain")
        let ignored = NodeInfo(id: 2, nodeId: "!00000002", shortName: "I", longName: "Ignored")
        ignored.isIgnored = true
        let own = NodeInfo(id: 3, nodeId: "!00000003", shortName: "O", longName: "Own")
        own.isIgnored = true
        own.isOwnNode = true

        #expect(plain.passesIgnoredFilter(showIgnored: false))
        #expect(!ignored.passesIgnoredFilter(showIgnored: false))
        #expect(ignored.passesIgnoredFilter(showIgnored: true))
        #expect(own.passesIgnoredFilter(showIgnored: false))
    }
}
