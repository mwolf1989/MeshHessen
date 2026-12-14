import Testing
import Foundation
import CoreData
@testable import MeshHessen

// MARK: - CoreData Persistence Tests

@Suite("CoreData Persistence")
struct PersistenceTests {

    // MARK: - Helpers

    /// Creates an in-memory PersistenceController + MeshCoreDataStore for testing.
    /// The model is built programmatically so tests work in SPM (no .momd needed).
    private func makeStore() -> (MeshCoreDataStore, PersistenceController) {
        let model = TestModelFactory.makeModel()
        let pc = PersistenceController(managedObjectModel: model, inMemory: true)
        let store = MeshCoreDataStore(persistenceController: pc)
        return (store, pc)
    }

    private func sampleNode(id: UInt32 = 0xABCD0001) -> NodeInfo {
        let node = NodeInfo(id: id, nodeId: String(format: "!%08x", id), shortName: "TST", longName: "Test Node")
        node.latitude = 50.1
        node.longitude = 8.7
        node.batteryLevel = 80
        node.snrFloat = 5.5
        node.colorHex = "#FF0000"
        node.note = "A test note"
        return node
    }

    private func sampleMessage(packetId: UInt32 = 42, channelIndex: Int = 0) -> MessageItem {
        MessageItem(
            packetId: packetId,
            time: "12:00:00",
            from: "TestNode",
            fromId: 100,
            toId: 0xFFFFFFFF,
            message: "Hello from tests",
            channelIndex: channelIndex,
            channelName: "TestChannel",
            senderShortName: "TST"
        )
    }

    private func loadPersistentStores(for container: NSPersistentContainer) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            container.loadPersistentStores { _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    // MARK: - Node CRUD

    @Test("upsertNode persists a node")
    func upsertNode() async throws {
        let (store, pc) = makeStore()
        let node = sampleNode()

        store.upsertNode(node)

        // Give background context time to complete
        try await Task.sleep(for: .milliseconds(200))

        let context = pc.container.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHNodeEntity")
        request.predicate = NSPredicate(format: "nodeNum == %lld", Int64(node.id))
        let results = try context.fetch(request)
        #expect(results.count == 1)

        let obj = results[0]
        #expect(obj.value(forKey: "shortName") as? String == "TST")
        #expect(obj.value(forKey: "longName") as? String == "Test Node")
        #expect(obj.value(forKey: "colorHex") as? String == "#FF0000")
        #expect(obj.value(forKey: "note") as? String == "A test note")
    }

    @Test("upsertNode updates existing node")
    func upsertNodeUpdate() async throws {
        let (store, pc) = makeStore()
        let node = sampleNode()

        store.upsertNode(node)
        try await Task.sleep(for: .milliseconds(200))

        // Update values
        node.longName = "Updated Name"
        node.note = "Updated note"
        store.upsertNode(node)
        try await Task.sleep(for: .milliseconds(200))

        let context = pc.container.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHNodeEntity")
        request.predicate = NSPredicate(format: "nodeNum == %lld", Int64(node.id))
        let results = try context.fetch(request)
        #expect(results.count == 1)
        #expect(results[0].value(forKey: "longName") as? String == "Updated Name")
        #expect(results[0].value(forKey: "note") as? String == "Updated note")
    }

    // MARK: - Channel CRUD

    @Test("upsertChannel persists a channel")
    func upsertChannel() async throws {
        let (store, pc) = makeStore()
        let ch = ChannelInfo(id: 0, name: "Mesh Hessen", psk: "abc==", role: "PRIMARY",
                            uplinkEnabled: true, downlinkEnabled: false)

        store.upsertChannel(ch)
        try await Task.sleep(for: .milliseconds(200))

        let context = pc.container.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHChannelEntity")
        let results = try context.fetch(request)
        #expect(results.count == 1)
        #expect(results[0].value(forKey: "name") as? String == "Mesh Hessen")
        #expect(results[0].value(forKey: "role") as? String == "PRIMARY")
        #expect(results[0].value(forKey: "uplinkEnabled") as? Bool == true)
    }

    // MARK: - Message CRUD

    @Test("upsertMessage persists a channel message")
    func upsertMessage() async throws {
        let (store, pc) = makeStore()
        let msg = sampleMessage()

        store.upsertMessage(msg, isDirect: false, partnerNodeId: nil)
        try await Task.sleep(for: .milliseconds(200))

        let context = pc.container.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
        request.predicate = NSPredicate(format: "packetId == %lld", Int64(42))
        let results = try context.fetch(request)
        #expect(results.count == 1)
        #expect(results[0].value(forKey: "messageText") as? String == "Hello from tests")
        #expect(results[0].value(forKey: "isDirect") as? Bool == false)
    }

    @Test("message reply target survives persistence hydration")
    @MainActor
    func messageReplyTargetRoundTrip() async throws {
        let (store, _) = makeStore()
        var message = sampleMessage(packetId: 43)
        message.replyToPacketId = 42

        store.upsertMessage(message, isDirect: false, partnerNodeId: nil)
        try await Task.sleep(for: .milliseconds(200))

        // A duplicate transport echo can omit reply metadata. It must not clear
        // the original relation before the next app launch.
        store.upsertMessage(sampleMessage(packetId: 43), isDirect: false, partnerNodeId: nil)
        try await Task.sleep(for: .milliseconds(200))

        let restartedState = AppState()
        _ = store.hydrate(appState: restartedState)

        let hydrated = try #require(restartedState.channelMessages[0]?.first)
        #expect(hydrated.packetId == 43)
        #expect(hydrated.replyToPacketId == 42)
    }

    @Test("pre-1.0.18 message stores migrate to the reply-capable schema")
    func legacyMessageStoreMigration() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessenMigrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let legacyURL = directory.appendingPathComponent("legacy.sqlite")
        let migratedURL = directory.appendingPathComponent("migrated.sqlite")
        let legacyModel = TestModelFactory.makeLegacyModel()
        let currentModel = TestModelFactory.makeModel()

        let legacyContainer = NSPersistentContainer(name: "MeshHessenLegacy", managedObjectModel: legacyModel)
        let legacyDescription = NSPersistentStoreDescription(url: legacyURL)
        legacyDescription.type = NSSQLiteStoreType
        legacyContainer.persistentStoreDescriptions = [legacyDescription]
        try await loadPersistentStores(for: legacyContainer)

        let legacyMessage = NSEntityDescription.insertNewObject(
            forEntityName: "MHMessageEntity",
            into: legacyContainer.viewContext
        )
        legacyMessage.setValue(Int64(77), forKey: "packetId")
        legacyMessage.setValue("before migration", forKey: "messageText")
        let legacyNode = NSEntityDescription.insertNewObject(
            forEntityName: "MHNodeEntity",
            into: legacyContainer.viewContext
        )
        legacyNode.setValue(Int64(0x1234), forKey: "nodeNum")
        legacyNode.setValue("Legacy Node", forKey: "longName")
        try legacyContainer.viewContext.save()

        let legacyStore = try #require(legacyContainer.persistentStoreCoordinator.persistentStores.first)
        try legacyContainer.persistentStoreCoordinator.remove(legacyStore)

        let mapping = try NSMappingModel.inferredMappingModel(
            forSourceModel: legacyModel,
            destinationModel: currentModel
        )
        let migrationManager = NSMigrationManager(sourceModel: legacyModel, destinationModel: currentModel)
        try migrationManager.migrateStore(
            from: legacyURL,
            sourceType: NSSQLiteStoreType,
            options: nil,
            with: mapping,
            toDestinationURL: migratedURL,
            destinationType: NSSQLiteStoreType,
            destinationOptions: nil
        )

        let currentContainer = NSPersistentContainer(name: "MeshHessenCurrent", managedObjectModel: currentModel)
        let currentDescription = NSPersistentStoreDescription(url: migratedURL)
        currentDescription.type = NSSQLiteStoreType
        currentContainer.persistentStoreDescriptions = [currentDescription]
        try await loadPersistentStores(for: currentContainer)

        let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
        let migratedMessage = try #require(currentContainer.viewContext.fetch(request).first)
        #expect(migratedMessage.value(forKey: "packetId") as? Int64 == 77)
        #expect((migratedMessage.value(forKey: "replyToPacketId") as? Int64 ?? 0) == 0)
        #expect(migratedMessage.value(forKey: "messageText") as? String == "before migration")

        let nodeRequest = NSFetchRequest<NSManagedObject>(entityName: "MHNodeEntity")
        let migratedNode = try #require(currentContainer.viewContext.fetch(nodeRequest).first)
        #expect(migratedNode.value(forKey: "isInNodeDatabase") as? Bool == true)
    }

    @Test("isPki true, false and nil survive persistence; channel messages stay nil")
    @MainActor
    func isPkiRoundTrip() async throws {
        let (store, _) = makeStore()
        let partner: UInt32 = 0x0000_0333
        for (id, flag) in [(UInt32(901), Bool?.some(true)), (902, false), (903, nil)] {
            var message = MessageItem(
                packetId: id, time: "", from: "Peer", fromId: partner, toId: 1,
                message: "DM \(id)", channelIndex: 0, channelName: ""
            )
            message.isPki = flag
            store.upsertMessage(message, isDirect: true, partnerNodeId: partner, partnerName: "Peer")
        }
        // A later copy without the flag must not erase it.
        store.upsertMessage(
            MessageItem(packetId: 901, time: "", from: "Peer", fromId: partner, toId: 1,
                        message: "DM 901", channelIndex: 0, channelName: ""),
            isDirect: true, partnerNodeId: partner, partnerName: "Peer"
        )
        store.upsertMessage(sampleMessage(packetId: 904), isDirect: false, partnerNodeId: nil)
        try await Task.sleep(for: .milliseconds(200))

        let state = AppState()
        _ = store.hydrate(appState: state)
        let dms = try #require(state.dmConversations[partner]?.messages)
        #expect(dms.first { $0.packetId == 901 }?.isPki == true)
        #expect(dms.first { $0.packetId == 902 }?.isPki == false)
        #expect(dms.first { $0.packetId == 903 }.map { $0.isPki == nil } == true)
        let channelMessage = try #require(state.channelMessages[0]?.first { $0.packetId == 904 })
        #expect(channelMessage.isPki == nil)
    }

    @Test("isSigned and isAutomated survive persistence; an unmarked copy does not clear them")
    @MainActor
    func packetMarkersRoundTrip() async throws {
        let (store, _) = makeStore()
        var signed = sampleMessage(packetId: 1001)
        signed.isSigned = true
        signed.isAutomated = true
        store.upsertMessage(signed, isDirect: false, partnerNodeId: nil)
        store.upsertMessage(sampleMessage(packetId: 1002), isDirect: false, partnerNodeId: nil)
        // A later unsigned copy of the signed message keeps the marker.
        store.upsertMessage(sampleMessage(packetId: 1001), isDirect: false, partnerNodeId: nil)
        try await Task.sleep(for: .milliseconds(200))

        let state = AppState()
        _ = store.hydrate(appState: state)
        let messages = try #require(state.channelMessages[0])
        #expect(messages.first { $0.packetId == 1001 }?.isSigned == true)
        #expect(messages.first { $0.packetId == 1001 }?.isAutomated == true)
        #expect(messages.first { $0.packetId == 1002 }?.isSigned == false)
        #expect(messages.first { $0.packetId == 1002 }?.isAutomated == false)
    }

    @Test("Packet markers follow a renumbered node, also into a copy already filed under the new number")
    func packetMarkersSurviveRemap() throws {
        let (store, _) = makeStore()
        let old: UInt32 = 0x0000_0A01, new: UInt32 = 0x0000_0B02
        func message(_ id: UInt32, from: UInt32, signed: Bool, automated: Bool) -> MessageItem {
            var item = MessageItem(packetId: id, time: "", from: "A", fromId: from, toId: 0xFFFF_FFFF,
                                   message: "m\(id)", channelIndex: 0, channelName: "")
            item.isSigned = signed
            item.isAutomated = automated
            return item
        }
        store.upsertMessage(message(1, from: old, signed: true, automated: true), isDirect: false, partnerNodeId: nil)
        store.upsertMessage(message(2, from: old, signed: true, automated: true), isDirect: false, partnerNodeId: nil)
        // Message 2 was already heard under the new number, unmarked.
        store.upsertMessage(message(2, from: new, signed: false, automated: false), isDirect: false, partnerNodeId: nil)

        store.remapNode(from: old, to: new)

        let rows = store.fetchChannelMessages(channelIndex: 0)
        #expect(rows.count == 2)
        for id in [UInt32(1), 2] {
            let row = try #require(rows.first { $0.packetId == id })
            #expect(row.fromId == new)
            #expect(row.isSigned && row.isAutomated)
        }
    }

    @Test("A version 6 store migrates and its messages read back unmarked")
    func version6StoreMigration() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessenMigrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let oldURL = directory.appendingPathComponent("v6.sqlite")
        let migratedURL = directory.appendingPathComponent("v7.sqlite")
        let oldModel = TestModelFactory.makeVersion6Model()
        let currentModel = TestModelFactory.makeModel()
        let markers = ["isSigned", "isAutomated"]
        for marker in markers {
            #expect(oldModel.entitiesByName["MHMessageEntity"]?.attributesByName[marker] == nil)
            #expect(currentModel.entitiesByName["MHMessageEntity"]?.attributesByName[marker] != nil)
        }
        #expect(oldModel.entitiesByName["MHMessageEntity"]?.attributesByName["isPki"] != nil)

        let oldContainer = NSPersistentContainer(name: "MeshHessenV6", managedObjectModel: oldModel)
        let oldDescription = NSPersistentStoreDescription(url: oldURL)
        oldDescription.type = NSSQLiteStoreType
        oldContainer.persistentStoreDescriptions = [oldDescription]
        try await loadPersistentStores(for: oldContainer)

        let stored = NSEntityDescription.insertNewObject(forEntityName: "MHMessageEntity", into: oldContainer.viewContext)
        stored.setValue(UUID(), forKey: "messageUUID")
        stored.setValue("packet:66:56:channel:0", forKey: "persistenceKey")
        stored.setValue(Int64(56), forKey: "packetId")
        stored.setValue(Int64(66), forKey: "fromId")
        stored.setValue(Int64(0xFFFF_FFFF), forKey: "toId")
        stored.setValue(Date(), forKey: "createdAt")
        stored.setValue("vor den Markern", forKey: "messageText")
        try oldContainer.viewContext.save()
        let oldStore = try #require(oldContainer.persistentStoreCoordinator.persistentStores.first)
        try oldContainer.persistentStoreCoordinator.remove(oldStore)

        let mapping = try NSMappingModel.inferredMappingModel(forSourceModel: oldModel, destinationModel: currentModel)
        let migrationManager = NSMigrationManager(sourceModel: oldModel, destinationModel: currentModel)
        try migrationManager.migrateStore(
            from: oldURL,
            sourceType: NSSQLiteStoreType,
            options: nil,
            with: mapping,
            toDestinationURL: migratedURL,
            destinationType: NSSQLiteStoreType,
            destinationOptions: nil
        )

        let currentContainer = NSPersistentContainer(name: "MeshHessenV7", managedObjectModel: currentModel)
        let currentDescription = NSPersistentStoreDescription(url: migratedURL)
        currentDescription.type = NSSQLiteStoreType
        currentContainer.persistentStoreDescriptions = [currentDescription]
        try await loadPersistentStores(for: currentContainer)

        let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
        let migrated = try #require(currentContainer.viewContext.fetch(request).first)
        #expect(migrated.value(forKey: "messageText") as? String == "vor den Markern")
        for marker in markers {
            #expect((migrated.value(forKey: marker) as? Bool ?? false) == false)
        }
    }

    @Test("A version 5 store migrates and its messages read back with isPki unknown")
    func version5StoreMigration() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessenMigrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let oldURL = directory.appendingPathComponent("v5.sqlite")
        let migratedURL = directory.appendingPathComponent("v6.sqlite")
        let oldModel = TestModelFactory.makeVersion5Model()
        let currentModel = TestModelFactory.makeModel()
        #expect(oldModel.entitiesByName["MHMessageEntity"]?.attributesByName["isPki"] == nil)
        #expect(currentModel.entitiesByName["MHMessageEntity"]?.attributesByName["isPki"] != nil)

        let oldContainer = NSPersistentContainer(name: "MeshHessenV5", managedObjectModel: oldModel)
        let oldDescription = NSPersistentStoreDescription(url: oldURL)
        oldDescription.type = NSSQLiteStoreType
        oldContainer.persistentStoreDescriptions = [oldDescription]
        try await loadPersistentStores(for: oldContainer)

        let stored = NSEntityDescription.insertNewObject(forEntityName: "MHMessageEntity", into: oldContainer.viewContext)
        stored.setValue(UUID(), forKey: "messageUUID")
        stored.setValue("packet:66:55:dm:66", forKey: "persistenceKey")
        stored.setValue(Int64(55), forKey: "packetId")
        stored.setValue(Int64(66), forKey: "fromId")
        stored.setValue(Int64(1), forKey: "toId")
        stored.setValue(Date(), forKey: "createdAt")
        stored.setValue("vor dem Update", forKey: "messageText")
        stored.setValue(true, forKey: "isDirect")
        stored.setValue(Int64(66), forKey: "partnerNodeId")
        try oldContainer.viewContext.save()
        let oldStore = try #require(oldContainer.persistentStoreCoordinator.persistentStores.first)
        try oldContainer.persistentStoreCoordinator.remove(oldStore)

        let mapping = try NSMappingModel.inferredMappingModel(forSourceModel: oldModel, destinationModel: currentModel)
        let migrationManager = NSMigrationManager(sourceModel: oldModel, destinationModel: currentModel)
        try migrationManager.migrateStore(
            from: oldURL,
            sourceType: NSSQLiteStoreType,
            options: nil,
            with: mapping,
            toDestinationURL: migratedURL,
            destinationType: NSSQLiteStoreType,
            destinationOptions: nil
        )

        let currentContainer = NSPersistentContainer(name: "MeshHessenV6", managedObjectModel: currentModel)
        let currentDescription = NSPersistentStoreDescription(url: migratedURL)
        currentDescription.type = NSSQLiteStoreType
        currentContainer.persistentStoreDescriptions = [currentDescription]
        try await loadPersistentStores(for: currentContainer)

        let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
        let migrated = try #require(currentContainer.viewContext.fetch(request).first)
        #expect(migrated.value(forKey: "messageText") as? String == "vor dem Update")
        #expect(migrated.value(forKey: "isPki") == nil)
    }

    @Test("messageExists returns true for existing packetId")
    func messageExistsTrue() async throws {
        let (store, _) = makeStore()
        let msg = sampleMessage(packetId: 999)

        store.upsertMessage(msg, isDirect: false, partnerNodeId: nil)
        try await Task.sleep(for: .milliseconds(200))

        #expect(store.messageExists(packetId: 999))
    }

    @Test("messageExists returns false for unknown packetId")
    func messageExistsFalse() {
        let (store, _) = makeStore()
        #expect(!store.messageExists(packetId: 12345))
    }

    @Test("messageExists returns false for packetId 0")
    func messageExistsZero() {
        let (store, _) = makeStore()
        #expect(!store.messageExists(packetId: 0))
    }

    // MARK: - Delivery State

    @Test("updateDeliveryState updates to acknowledged")
    func updateDeliveryState() async throws {
        let (store, pc) = makeStore()
        let msg = sampleMessage(packetId: 500)
        store.upsertMessage(msg, isDirect: false, partnerNodeId: nil)
        try await Task.sleep(for: .milliseconds(200))

        store.updateDeliveryState(requestId: 500, state: .acknowledged)
        try await Task.sleep(for: .milliseconds(200))

        let context = pc.container.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
        request.predicate = NSPredicate(format: "packetId == %lld", Int64(500))
        let results = try context.fetch(request)
        #expect(results.count == 1)
        #expect(results[0].value(forKey: "deliveryState") as? String == "acknowledged")
    }

    @Test("updateDeliveryState updates to failed with reason")
    func updateDeliveryStateFailed() async throws {
        let (store, pc) = makeStore()
        let msg = sampleMessage(packetId: 501)
        store.upsertMessage(msg, isDirect: false, partnerNodeId: nil)
        try await Task.sleep(for: .milliseconds(200))

        store.updateDeliveryState(requestId: 501, state: .failed("Timeout"))
        try await Task.sleep(for: .milliseconds(200))

        let context = pc.container.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
        request.predicate = NSPredicate(format: "packetId == %lld", Int64(501))
        let results = try context.fetch(request)
        #expect(results.count == 1)
        #expect(results[0].value(forKey: "deliveryState") as? String == "failed")
        #expect(results[0].value(forKey: "deliveryError") as? String == "Timeout")
    }

    @Test("late failure does not overwrite persisted acknowledgement")
    func acknowledgedDeliveryStaysAcknowledged() async throws {
        let (store, pc) = makeStore()
        store.upsertMessage(sampleMessage(packetId: 502), isDirect: false, partnerNodeId: nil)
        try await Task.sleep(for: .milliseconds(200))

        store.updateDeliveryState(requestId: 502, state: .acknowledged)
        try await Task.sleep(for: .milliseconds(200))
        store.updateDeliveryState(requestId: 502, state: .failed("No response"))
        try await Task.sleep(for: .milliseconds(200))

        let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
        request.predicate = NSPredicate(format: "packetId == %lld", Int64(502))
        let object = try #require(pc.container.viewContext.fetch(request).first)
        #expect(object.value(forKey: "deliveryState") as? String == "acknowledged")
        #expect(object.value(forKey: "deliveryError") == nil)
    }

    // MARK: - Node Customization

    @Test("updateNodeCustomization creates/updates node color and note")
    func updateNodeCustomization() async throws {
        let (store, pc) = makeStore()

        store.updateNodeCustomization(nodeId: 0x1234, colorHex: "#00FF00", note: "Green node")
        try await Task.sleep(for: .milliseconds(200))

        let context = pc.container.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHNodeEntity")
        request.predicate = NSPredicate(format: "nodeNum == %lld", Int64(0x1234))
        let results = try context.fetch(request)
        #expect(results.count == 1)
        #expect(results[0].value(forKey: "colorHex") as? String == "#00FF00")
        #expect(results[0].value(forKey: "note") as? String == "Green node")
    }

    @Test("pin state survives app state hydration")
    @MainActor
    func pinStatePersistsAcrossRestart() async throws {
        let (store, _) = makeStore()
        let node = sampleNode()
        store.upsertNode(node)
        try await Task.sleep(for: .milliseconds(200))
        store.updateNodePinState(nodeId: node.id, isPinned: true)
        try await Task.sleep(for: .milliseconds(200))

        let restartedState = AppState()
        _ = store.hydrate(appState: restartedState)

        #expect(restartedState.node(forId: node.id)?.isPinned == true)
    }

    @Test("hydration overlays persisted local fields onto an existing live node")
    @MainActor
    func hydrationMergesLocalFieldsIntoLiveNode() async throws {
        let (store, _) = makeStore()
        let persistedNode = sampleNode()
        persistedNode.snr = "1.0 dB"
        persistedNode.snrFloat = 1
        persistedNode.lastHeard = 100
        store.upsertNode(persistedNode)
        try await Task.sleep(for: .milliseconds(200))
        store.updateNodePinState(nodeId: persistedNode.id, isPinned: true)
        try await Task.sleep(for: .milliseconds(200))
        store.updateNodeTracerouteHopCount(nodeId: persistedNode.id, hopCount: 5)
        try await Task.sleep(for: .milliseconds(200))

        let liveNode = NodeInfo(
            id: persistedNode.id,
            nodeId: persistedNode.nodeId,
            shortName: "LIVE",
            longName: "Fresh Live Node"
        )
        liveNode.snr = "9.0 dB"
        liveNode.snrFloat = 9
        liveNode.lastHeard = 900
        liveNode.latitude = 51.5
        liveNode.colorHex = "#0000FF"
        liveNode.note = "Live placeholder"

        let restartedState = AppState()
        restartedState.upsertNode(liveNode)
        let stats = store.hydrate(appState: restartedState)
        let hydratedNode = try #require(restartedState.node(forId: persistedNode.id))

        #expect(hydratedNode === liveNode)
        #expect(hydratedNode.name == "Fresh Live Node")
        #expect(hydratedNode.shortName == "LIVE")
        #expect(hydratedNode.snr == "9.0 dB")
        #expect(hydratedNode.snrFloat == 9)
        #expect(hydratedNode.lastHeard == 900)
        #expect(hydratedNode.latitude == 51.5)
        #expect(hydratedNode.colorHex == "#FF0000")
        #expect(hydratedNode.note == "A test note")
        #expect(hydratedNode.isPinned)
        #expect(hydratedNode.lastTracerouteHopCount == 5)
        #expect(stats.nodes == 1)
    }

    @Test("last traceroute hop count survives app state hydration")
    @MainActor
    func tracerouteHopCountPersistsAcrossRestart() async throws {
        let (store, _) = makeStore()
        let node = sampleNode()
        store.upsertNode(node)
        try await Task.sleep(for: .milliseconds(200))
        store.updateNodeTracerouteHopCount(nodeId: node.id, hopCount: 5)
        try await Task.sleep(for: .milliseconds(200))

        let restartedState = AppState()
        _ = store.hydrate(appState: restartedState)

        #expect(restartedState.node(forId: node.id)?.lastTracerouteHopCount == 5)
    }

    // MARK: - Conversation Unread

    @Test("upsertMessage with isDirect creates conversation entity")
    func dmCreatesConversation() async throws {
        let (store, pc) = makeStore()
        let msg = MessageItem(
            packetId: 700, time: "12:00", from: "Node42", fromId: 42, toId: 1,
            message: "DM test", channelIndex: 0, channelName: "ch0"
        )

        store.upsertMessage(msg, isDirect: true, partnerNodeId: 42, partnerName: "Node42")
        try await Task.sleep(for: .milliseconds(200))

        let context = pc.container.viewContext
        let convRequest = NSFetchRequest<NSManagedObject>(entityName: "MHConversationEntity")
        convRequest.predicate = NSPredicate(format: "partnerNodeId == %lld", Int64(42))
        let results = try context.fetch(convRequest)
        #expect(results.count == 1)
        #expect(results[0].value(forKey: "nodeName") as? String == "Node42")
    }

    @Test("setConversationUnread updates hasUnread flag")
    func setConversationUnread() async throws {
        let (store, pc) = makeStore()
        // First create a DM so conversation entity exists
        let msg = MessageItem(
            packetId: 800, time: "12:00", from: "Peer", fromId: 55, toId: 1,
            message: "Hello", channelIndex: 0, channelName: "ch0"
        )
        store.upsertMessage(msg, isDirect: true, partnerNodeId: 55, partnerName: "Peer")
        try await Task.sleep(for: .milliseconds(200))

        store.setConversationUnread(partnerNodeId: 55, hasUnread: true)
        try await Task.sleep(for: .milliseconds(200))

        let context = pc.container.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHConversationEntity")
        request.predicate = NSPredicate(format: "partnerNodeId == %lld", Int64(55))
        let results = try context.fetch(request)
        #expect(results.count == 1)
        #expect(results[0].value(forKey: "hasUnread") as? Bool == true)
    }

    // MARK: - Batch Operations

    @Test("NodeDB reset hides cached nodes while retaining local metadata and history")
    @MainActor
    func resetNodeDatabaseMirror() async throws {
        let (store, _) = makeStore()
        let node = sampleNode()
        let channel = ChannelInfo(
            id: 0,
            name: "Mesh Hessen",
            psk: "",
            role: "PRIMARY",
            uplinkEnabled: false,
            downlinkEnabled: false
        )

        store.upsertNode(node)
        store.upsertChannel(channel)
        store.upsertMessage(sampleMessage(), isDirect: false, partnerNodeId: nil)
        try await Task.sleep(for: .milliseconds(200))
        store.updateNodePinState(nodeId: node.id, isPinned: true)
        try await Task.sleep(for: .milliseconds(200))

        let currentState = AppState()
        _ = store.hydrate(appState: currentState)
        #expect(currentState.node(forId: node.id) != nil)

        #expect(store.resetNodeDatabaseMirror() == 1)
        currentState.resetNodeDatabaseMirror()
        #expect(currentState.nodes.isEmpty)
        #expect(currentState.channels.count == 1)
        #expect(currentState.channelMessages[0]?.count == 1)

        let resetState = AppState()
        let resetStats = store.hydrate(appState: resetState)
        #expect(resetState.nodes.isEmpty)
        #expect(resetStats.nodes == 0)
        #expect(resetState.channels.count == 1)
        #expect(resetState.channelMessages[0]?.count == 1)

        let liveNode = NodeInfo(
            id: node.id,
            nodeId: node.nodeId,
            shortName: "LIVE",
            longName: "Fresh after reset"
        )
        resetState.upsertNode(liveNode)
        let liveStats = store.hydrate(appState: resetState)

        #expect(liveStats.nodes == 1)
        #expect(resetState.node(forId: node.id) === liveNode)
        #expect(liveNode.colorHex == "#FF0000")
        #expect(liveNode.note == "A test note")
        #expect(liveNode.isPinned)

        store.upsertNode(liveNode)
        try await Task.sleep(for: .milliseconds(200))

        let nextLaunchState = AppState()
        _ = store.hydrate(appState: nextLaunchState)
        #expect(nextLaunchState.node(forId: node.id) != nil)
    }

    @Test("Node writes queued before a NodeDB reset cannot resurrect stale nodes")
    @MainActor
    func resetNodeDatabaseMirrorRejectsQueuedWrites() async throws {
        let (store, _) = makeStore()
        let node = sampleNode(id: 0xABCD0002)

        store.upsertNode(node)
        _ = store.resetNodeDatabaseMirror()
        try await Task.sleep(for: .milliseconds(200))

        let resetState = AppState()
        _ = store.hydrate(appState: resetState)
        #expect(resetState.nodes.isEmpty)
    }

    @Test("clearAllData removes all entities")
    func clearAllData() async throws {
        let (store, pc) = makeStore()

        // Seed some data
        store.upsertNode(sampleNode())
        store.upsertChannel(ChannelInfo(id: 0, name: "Ch", psk: "", role: "PRIMARY",
                                        uplinkEnabled: false, downlinkEnabled: false))
        store.upsertMessage(sampleMessage(), isDirect: false, partnerNodeId: nil)
        try await Task.sleep(for: .milliseconds(300))

        store.clearAllData()
        try await Task.sleep(for: .milliseconds(300))

        let context = pc.container.viewContext
        for entity in ["MHNodeEntity", "MHChannelEntity", "MHMessageEntity"] {
            let request = NSFetchRequest<NSManagedObject>(entityName: entity)
            let count = try context.count(for: request)
            #expect(count == 0, "Expected 0 \(entity) objects after clearAllData")
        }
    }

    @Test("deleteChannelMessages removes only targeted channel")
    func deleteChannelMessages() async throws {
        let (store, pc) = makeStore()

        // Create messages on different channels
        store.upsertMessage(sampleMessage(packetId: 1, channelIndex: 0), isDirect: false, partnerNodeId: nil)
        store.upsertMessage(sampleMessage(packetId: 2, channelIndex: 0), isDirect: false, partnerNodeId: nil)
        store.upsertMessage(sampleMessage(packetId: 3, channelIndex: 1), isDirect: false, partnerNodeId: nil)
        try await Task.sleep(for: .milliseconds(300))

        store.deleteChannelMessages(channelIndex: 0)
        try await Task.sleep(for: .milliseconds(300))

        let context = pc.container.viewContext

        // Channel 0 should be empty
        let req0 = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
        req0.predicate = NSPredicate(format: "channelIndex == 0 AND isDirect == NO")
        let count0 = try context.count(for: req0)
        #expect(count0 == 0)

        // Channel 1 should still have its message
        let req1 = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
        req1.predicate = NSPredicate(format: "channelIndex == 1 AND isDirect == NO")
        let count1 = try context.count(for: req1)
        #expect(count1 == 1)
    }

    // MARK: - Paged Fetch

    @Test("fetchChannelMessages returns messages for specific channel")
    func fetchChannelMessages() async throws {
        let (store, _) = makeStore()

        for i: UInt32 in 1...5 {
            var msg = sampleMessage(packetId: i, channelIndex: 0)
            msg.message = "Msg \(i)"
            store.upsertMessage(msg, isDirect: false, partnerNodeId: nil)
        }
        try await Task.sleep(for: .milliseconds(300))

        let messages = store.fetchChannelMessages(channelIndex: 0, limit: 3)
        #expect(messages.count == 3)
    }

    // MARK: - Hydration floor

    @Test("Newest per partner lists every conversation and the newest per channel floors the history")
    @MainActor
    func hydrationFloorPerConversation() async throws {
        let (store, _) = makeStore()
        let now = Date()
        let quietPartner: UInt32 = 0x0000_0101
        let busyPartner: UInt32 = 0x0000_0102
        let me: UInt32 = 0x0000_0001

        func dm(_ id: UInt32, from partner: UInt32, at date: Date) -> MessageItem {
            MessageItem(
                createdAt: date, packetId: id, time: "", from: "Peer", fromId: partner, toId: me,
                message: "DM \(id)", channelIndex: 0, channelName: ""
            )
        }

        store.upsertChannel(ChannelInfo(id: 0, name: "Primary", psk: "", role: "PRIMARY",
                                        uplinkEnabled: false, downlinkEnabled: false))
        store.upsertChannel(ChannelInfo(id: 2, name: "Ruhig", psk: "", role: "SECONDARY",
                                        uplinkEnabled: false, downlinkEnabled: false))

        // A partner whose only message is three days old.
        store.upsertMessage(dm(1, from: quietPartner, at: now.addingTimeInterval(-3 * 86_400)),
                            isDirect: true, partnerNodeId: quietPartner, partnerName: "Quiet")
        // A busy partner with 25 messages in the last hours: the 24-h rule keeps all of them.
        for index in 0..<25 {
            store.upsertMessage(
                dm(UInt32(100 + index), from: busyPartner, at: now.addingTimeInterval(-Double(25 - index) * 300)),
                isDirect: true, partnerNodeId: busyPartner, partnerName: "Busy"
            )
        }
        // A quiet channel with 30 messages from last week: only its newest 20.
        let lastWeek = now.addingTimeInterval(-7 * 86_400)
        for index in 0..<30 {
            var message = sampleMessage(packetId: UInt32(1_000 + index), channelIndex: 2)
            message.createdAt = lastWeek.addingTimeInterval(Double(index) * 60)
            store.upsertMessage(message, isDirect: false, partnerNodeId: nil)
        }
        try await Task.sleep(for: .milliseconds(300))

        let state = AppState()
        _ = store.hydrate(appState: state)

        #expect(state.dmConversations[quietPartner]?.messages.map(\.packetId) == [1])
        #expect(state.dmConversations[busyPartner]?.messages.count == 25)
        let quietChannel = try #require(state.channelMessages[2])
        #expect(quietChannel.count == 20)
        #expect(quietChannel.map(\.packetId) == (1_010..<1_030).map { UInt32($0) })
        #expect(state.channelMessages[0]?.isEmpty ?? true)
    }
}
