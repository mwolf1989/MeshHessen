import CoreData
import Foundation

struct CoreDataHydrationStats {
    var nodes: Int = 0
    var channels: Int = 0
    var channelMessages: Int = 0
    var directMessages: Int = 0
    var conversationsWithUnread: Int = 0
    var migratedColors: Int = 0
    var migratedNotes: Int = 0
}

enum ChannelMessageSearchScope: Equatable, Sendable {
    case channel(Int)
    case allChannels
}

final class MeshCoreDataStore {
    private let persistenceController: PersistenceController
    private let isMessageHistoryEnabled: () -> Bool
    private let nodeDatabaseMutationLock = NSLock()
    private var nodeDatabaseGeneration: UInt64 = 0
    /// Node numbers whose node moved (plan 037). A node write queued before the move
    /// must not recreate the old row afterwards. Guarded by `nodeDatabaseMutationLock`.
    private var retiredNodeNumbers: Set<UInt32> = []
    /// Numbers the node writes in call order. Guarded by `nodeDatabaseMutationLock`.
    private var nodeWriteCounter: UInt64 = 0
    /// Number of the newest write that ran, per node. Guarded by `nodeDatabaseMutationLock`.
    private var lastNodeWrites: [UInt32: UInt64] = [:]

    /// Maximum number of messages to keep per channel / conversation.
    /// Older messages are trimmed during retention passes.
    private let maxMessagesPerBucket = 5_000

    /// Nodes not heard from in this many days are considered stale.
    private let staleNodeDays = 90

    /// Initial hydration mirrors the Windows client: recent history is shown
    /// immediately and older messages are available through cursor paging.
    private let initialMessageHistoryInterval: TimeInterval = 24 * 60 * 60
    /// Every channel and DM partner starts with at least its newest messages, even
    /// when nothing arrived in the last 24 h (Windows `HistoryFloor`).
    private let initialMessagesPerConversation = 20
    /// Upper limit for the messages of the last 24 h loaded at start.
    private let initialMessageLimit: Int

    init(
        persistenceController: PersistenceController,
        initialMessageLimit: Int = 10_000,
        isMessageHistoryEnabled: @escaping () -> Bool = { true }
    ) {
        self.persistenceController = persistenceController
        self.initialMessageLimit = initialMessageLimit
        self.isMessageHistoryEnabled = isMessageHistoryEnabled
    }

    // MARK: - UserDefaults → CoreData Migration

    /// Migrates `nodeColor_*` and `nodeNote_*` values from UserDefaults into CoreData.
    /// Idempotent — skips nodes that already have a non-empty value in CoreData.
    func migrateNodeCustomizationsFromUserDefaults() {
        let defaults = UserDefaults.standard
        let allKeys = defaults.dictionaryRepresentation().keys
        let context = persistenceController.newBackgroundContext()

        context.performAndWait {
            var migratedColors = 0
            var migratedNotes = 0

            for key in allKeys {
                if key.hasPrefix("nodeColor_") {
                    let hexPart = String(key.dropFirst("nodeColor_".count))
                    guard let nodeNum = UInt32(hexPart, radix: 16), nodeNum > 0 else { continue }
                    guard let colorHex = defaults.string(forKey: key), !colorHex.isEmpty else { continue }

                    let request = NSFetchRequest<NSManagedObject>(entityName: "MHNodeEntity")
                    request.fetchLimit = 1
                    request.predicate = NSPredicate(format: "nodeNum == %lld", Int64(nodeNum))

                    if let node = try? context.fetch(request).first {
                        let existing = node.value(forKey: "colorHex") as? String ?? ""
                        if existing.isEmpty {
                            node.setValue(colorHex, forKey: "colorHex")
                            migratedColors += 1
                        }
                    }
                }

                if key.hasPrefix("nodeNote_") {
                    let hexPart = String(key.dropFirst("nodeNote_".count))
                    guard let nodeNum = UInt32(hexPart, radix: 16), nodeNum > 0 else { continue }
                    guard let note = defaults.string(forKey: key), !note.isEmpty else { continue }

                    let request = NSFetchRequest<NSManagedObject>(entityName: "MHNodeEntity")
                    request.fetchLimit = 1
                    request.predicate = NSPredicate(format: "nodeNum == %lld", Int64(nodeNum))

                    if let node = try? context.fetch(request).first {
                        let existing = node.value(forKey: "note") as? String ?? ""
                        if existing.isEmpty {
                            node.setValue(note, forKey: "note")
                            migratedNotes += 1
                        }
                    }
                }
            }

            self.save(context: context, label: "migration-colors-notes")

            if migratedColors + migratedNotes > 0 {
                AppLogger.shared.log("[Migration] UserDefaults → CoreData: colors=\(migratedColors), notes=\(migratedNotes)")
            }
        }
    }

    // MARK: - Stale Node Cleanup

    /// Deletes nodes that haven't been heard from in `staleNodeDays`.
    /// Does NOT delete the user's own node.
    func clearStaleNodes(ownNodeId: UInt32? = nil) {
        let context = persistenceController.newBackgroundContext()
        context.perform {
            let cutoff = Int32(Date().addingTimeInterval(-Double(self.staleNodeDays) * 86400).timeIntervalSince1970)
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHNodeEntity")
            // lastHeard > 0 (has been heard at all) AND lastHeard < cutoff
            var predicates: [NSPredicate] = [
                NSPredicate(format: "lastHeard > 0"),
                NSPredicate(format: "lastHeard < %d", cutoff)
            ]
            if let ownId = ownNodeId {
                predicates.append(NSPredicate(format: "nodeNum != %lld", Int64(ownId)))
            }
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)

            guard let stale = try? context.fetch(request) else { return }
            for obj in stale { context.delete(obj) }
            self.save(context: context, label: "stale-nodes")

            if !stale.isEmpty {
                AppLogger.shared.log("[Retention] Removed \(stale.count) stale nodes (>\(self.staleNodeDays) days)")
            }
        }
    }

    // MARK: - Message Retention / Trimming

    /// Applies the user-selected age retention to all persisted messages.
    /// `unlimited` deliberately performs no write.
    @discardableResult
    func enforceMessageRetention(
        _ retention: MessageHistoryRetention,
        relativeTo referenceDate: Date = Date()
    ) -> Int {
        guard let cutoff = retention.cutoffDate(relativeTo: referenceDate) else { return 0 }

        let context = persistenceController.newBackgroundContext()
        var deleted = 0
        context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
            request.predicate = NSPredicate(format: "createdAt < %@", cutoff as NSDate)
            guard let messages = try? context.fetch(request) else { return }
            messages.forEach(context.delete)
            deleted = messages.count
            self.removeEmptyConversations(in: context)
            self.save(context: context, label: "message-retention")
        }

        if deleted > 0 {
            AppLogger.shared.log("[Retention] Removed \(deleted) messages older than \(retention.rawValue) days")
        }
        return deleted
    }

    /// Trims old messages so each channel/conversation keeps at most `maxMessagesPerBucket`.
    func trimOldMessages() {
        let context = persistenceController.newBackgroundContext()
        context.perform {
            var totalDeleted = 0

            // Channel messages: group by channelIndex where isDirect == false
            totalDeleted += self.trimMessages(
                in: context,
                predicate: NSPredicate(format: "isDirect == NO"),
                groupKey: "channelIndex"
            )

            // DM messages: group by partnerNodeId where isDirect == true
            totalDeleted += self.trimMessages(
                in: context,
                predicate: NSPredicate(format: "isDirect == YES"),
                groupKey: "partnerNodeId"
            )

            if totalDeleted > 0 {
                AppLogger.shared.log("[Retention] Trimmed \(totalDeleted) old messages (limit: \(self.maxMessagesPerBucket) per bucket)")
            }
        }
    }

    private func trimMessages(in context: NSManagedObjectContext, predicate: NSPredicate, groupKey: String) -> Int {
        // Get distinct group values using NSDictionaryResultType
        let distinctRequest = NSFetchRequest<NSDictionary>(entityName: "MHMessageEntity")
        distinctRequest.predicate = predicate
        distinctRequest.propertiesToFetch = [groupKey]
        distinctRequest.returnsDistinctResults = true
        distinctRequest.resultType = .dictionaryResultType

        guard let groups = try? context.fetch(distinctRequest) else { return 0 }
        var deleted = 0

        for group in groups {
            guard let groupValue = group[groupKey] else { continue }

            let countRequest = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
            if let stringVal = groupValue as? String {
                countRequest.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                    predicate,
                    NSPredicate(format: "\(groupKey) == %@", stringVal)
                ])
            } else if let numVal = groupValue as? NSNumber {
                countRequest.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                    predicate,
                    NSPredicate(format: "\(groupKey) == %@", numVal)
                ])
            } else {
                continue
            }
            let count = (try? context.count(for: countRequest)) ?? 0
            guard count > maxMessagesPerBucket else { continue }

            // Find oldest messages to delete
            let toDelete = count - maxMessagesPerBucket
            let deleteRequest = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
            deleteRequest.predicate = countRequest.predicate
            deleteRequest.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
            deleteRequest.fetchLimit = toDelete

            if let old = try? context.fetch(deleteRequest) {
                for obj in old { context.delete(obj) }
                deleted += old.count
            }
        }

        save(context: context, label: "trim-\(groupKey)")
        return deleted
    }

    // MARK: - Conversation Unread Persistence

    /// Updates the `hasUnread` flag in CoreData for a conversation.
    func setConversationUnread(partnerNodeId: UInt32, hasUnread: Bool) {
        let context = persistenceController.newBackgroundContext()
        context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHConversationEntity")
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "partnerNodeId == %lld", Int64(partnerNodeId))

            let existingObject = try? context.fetch(request).first
            let object = existingObject
                ?? NSEntityDescription.insertNewObject(forEntityName: "MHConversationEntity", into: context)
            if (object.value(forKey: "partnerNodeId") as? Int64 ?? 0) == 0 {
                object.setValue(Int64(partnerNodeId), forKey: "partnerNodeId")
                object.setValue("Node \(partnerNodeId)", forKey: "nodeName")
                object.setValue(Date(), forKey: "updatedAt")
            }
            let current = object.value(forKey: "hasUnread") as? Bool ?? false
            if current != hasUnread {
                object.setValue(hasUnread, forKey: "hasUnread")
            }
            self.save(context: context, label: "unread")
        }
    }

    // MARK: - Batch Operations

    /// Deletes all messages for a specific channel.
    @discardableResult
    func deleteChannelMessages(
        channelIndex: Int,
        scope: MessageHistoryDeletionScope = .all,
        relativeTo referenceDate: Date = Date()
    ) -> Int {
        let context = persistenceController.newBackgroundContext()
        var deleted = 0
        context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
            var predicates = [
                NSPredicate(format: "isDirect == NO"),
                NSPredicate(format: "channelIndex == %d", Int32(channelIndex))
            ]
            if let cutoff = scope.cutoffDate(relativeTo: referenceDate) {
                predicates.append(NSPredicate(format: "createdAt < %@", cutoff as NSDate))
            }
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
            if let messages = try? context.fetch(request) {
                for obj in messages { context.delete(obj) }
                deleted = messages.count
                self.save(context: context, label: "delete-channel-msgs")
                AppLogger.shared.log("[Persistence] Deleted \(messages.count) messages for channel \(channelIndex)", debug: true)
            }
        }
        return deleted
    }

    /// Deletes all DM messages for a specific conversation partner.
    @discardableResult
    func deleteConversationMessages(
        partnerNodeId: UInt32,
        scope: MessageHistoryDeletionScope = .all,
        relativeTo referenceDate: Date = Date()
    ) -> Int {
        let context = persistenceController.newBackgroundContext()
        var deleted = 0
        context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
            var predicates = [
                NSPredicate(format: "isDirect == YES"),
                NSPredicate(format: "partnerNodeId == %lld", Int64(partnerNodeId))
            ]
            if let cutoff = scope.cutoffDate(relativeTo: referenceDate) {
                predicates.append(NSPredicate(format: "createdAt < %@", cutoff as NSDate))
            }
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
            if let messages = try? context.fetch(request) {
                for obj in messages { context.delete(obj) }
                deleted = messages.count
            }

            if scope == .all {
                let convRequest = NSFetchRequest<NSManagedObject>(entityName: "MHConversationEntity")
                convRequest.fetchLimit = 1
                convRequest.predicate = NSPredicate(format: "partnerNodeId == %lld", Int64(partnerNodeId))
                if let conv = try? context.fetch(convRequest).first {
                    context.delete(conv)
                }
            }
            self.save(context: context, label: "delete-conv-msgs")
        }
        return deleted
    }

    /// Nuclear option: clears the entire database.
    func clearAllData() {
        let context = persistenceController.newBackgroundContext()
        context.perform {
            for entity in ["MHMessageEntity", "MHConversationEntity", "MHChannelEntity", "MHNodeEntity"] {
                let request = NSFetchRequest<NSManagedObject>(entityName: entity)
                if let objects = try? context.fetch(request) {
                    for obj in objects { context.delete(obj) }
                }
            }
            self.save(context: context, label: "clear-all")
            AppLogger.shared.log("[Persistence] Database cleared")
        }
    }

    /// Hides every persisted node from NodeDB hydration without deleting local
    /// customizations. Nodes received from the radio become visible again when
    /// `upsertNode(_:)` stores fresh NodeDB data for them.
    @discardableResult
    func resetNodeDatabaseMirror() -> Int {
        let context = persistenceController.newBackgroundContext()
        var resetCount = 0

        nodeDatabaseMutationLock.lock()
        nodeDatabaseGeneration &+= 1
        defer { nodeDatabaseMutationLock.unlock() }

        context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHNodeEntity")
            guard let nodes = try? context.fetch(request) else { return }

            for node in nodes where node.value(forKey: "isInNodeDatabase") as? Bool != false {
                node.setValue(false, forKey: "isInNodeDatabase")
                resetCount += 1
            }
            self.save(context: context, label: "reset-node-database-mirror")
        }

        persistenceController.container.viewContext.performAndWait {
            persistenceController.container.viewContext.refreshAllObjects()
        }
        return resetCount
    }

    // MARK: - Node renumbering (plan 037)

    /// Replaces the retired numbers (loaded from telemetry.db for each session).
    func setRetiredNodeNumbers(_ numbers: Set<UInt32>) {
        nodeDatabaseMutationLock.withLock { retiredNodeNumbers = numbers }
    }

    /// A retired number is used by another node again: its rows may be written.
    func unretireNodeNumber(_ nodeNum: UInt32) {
        nodeDatabaseMutationLock.withLock { _ = retiredNodeNumbers.remove(nodeNum) }
    }

    /// Re-files a node that moved to a new number: its node row (merged into an existing
    /// row of the new number: empty names, colour, note and position filled, pin kept),
    /// its messages (`fromId`, `toId`, `partnerNodeId` and the derived `persistenceKey`)
    /// and its conversation (merged into an existing one). Synchronous, so a move found
    /// during the handshake is filed before the history is hydrated. Returns the rows changed.
    @discardableResult
    func remapNode(from old: UInt32, to new: UInt32) -> Int {
        guard old != 0, new != 0, old != new else { return 0 }
        let context = persistenceController.newBackgroundContext()
        var changed = 0

        nodeDatabaseMutationLock.lock()
        retiredNodeNumbers.insert(old)
        retiredNodeNumbers.remove(new)
        defer { nodeDatabaseMutationLock.unlock() }

        context.performAndWait {
            changed += self.remapNodeRow(from: old, to: new, in: context)
            changed += self.remapMessages(from: old, to: new, in: context)
            changed += self.remapConversation(from: old, to: new, in: context)
            self.save(context: context, label: "remap-node")
        }
        persistenceController.container.viewContext.performAndWait {
            persistenceController.container.viewContext.refreshAllObjects()
        }
        return changed
    }

    /// `packet:<fromId>:<packetId>:<context>` with the node's old number replaced in the
    /// sender and in a DM context (`dm:<partner>`); local keys are unchanged.
    static func remappedPersistenceKey(_ key: String, from old: UInt32, to new: UInt32) -> String {
        guard key.hasPrefix("packet:") else { return key }
        var parts = key.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 5 else { return key }
        if parts[1] == String(old) { parts[1] = String(new) }
        if parts[3] == "dm", parts[4] == String(old) { parts[4] = String(new) }
        return parts.joined(separator: ":")
    }

    private func fetchFirst(
        _ entity: String,
        _ format: String,
        _ value: UInt32,
        in context: NSManagedObjectContext
    ) -> NSManagedObject? {
        let request = NSFetchRequest<NSManagedObject>(entityName: entity)
        request.fetchLimit = 1
        request.predicate = NSPredicate(format: format, Int64(value))
        return try? context.fetch(request).first
    }

    private func remapNodeRow(from old: UInt32, to new: UInt32, in context: NSManagedObjectContext) -> Int {
        guard let oldNode = fetchFirst("MHNodeEntity", "nodeNum == %lld", old, in: context) else { return 0 }
        func string(_ object: NSManagedObject, _ key: String) -> String {
            object.value(forKey: key) as? String ?? ""
        }

        guard let newNode = fetchFirst("MHNodeEntity", "nodeNum == %lld", new, in: context) else {
            oldNode.setValue(Int64(new), forKey: "nodeNum")
            oldNode.setValue(String(format: "!%08x", new), forKey: "nodeId")
            if NodeInfo.isPlaceholderName(string(oldNode, "displayName"), for: old) {
                oldNode.setValue(
                    NodeInfo.resolvedName(
                        id: new,
                        shortName: string(oldNode, "shortName"),
                        longName: string(oldNode, "longName")
                    ),
                    forKey: "displayName"
                )
            }
            return 1
        }

        // Both numbers have a row: fold into the new one what only the old one knows.
        let oldName = string(oldNode, "displayName")
        if NodeInfo.isPlaceholderName(string(newNode, "displayName"), for: new),
           !NodeInfo.isPlaceholderName(oldName, for: old) {
            newNode.setValue(string(oldNode, "shortName"), forKey: "shortName")
            newNode.setValue(string(oldNode, "longName"), forKey: "longName")
            newNode.setValue(oldName, forKey: "displayName")
        }
        for key in ["colorHex", "note"] where string(newNode, key).isEmpty && !string(oldNode, key).isEmpty {
            newNode.setValue(string(oldNode, key), forKey: key)
        }
        if newNode.value(forKey: "latitude") == nil || newNode.value(forKey: "longitude") == nil,
           oldNode.value(forKey: "latitude") != nil, oldNode.value(forKey: "longitude") != nil {
            for key in ["latitude", "longitude", "altitude"] {
                newNode.setValue(oldNode.value(forKey: key), forKey: key)
            }
        }
        if oldNode.value(forKey: "isPinned") as? Bool == true {
            newNode.setValue(true, forKey: "isPinned")
        }
        context.delete(oldNode)
        return 1
    }

    private func remapMessages(from old: UInt32, to new: UInt32, in context: NSManagedObjectContext) -> Int {
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
        request.predicate = NSPredicate(
            format: "fromId == %lld OR toId == %lld OR partnerNodeId == %lld",
            Int64(old), Int64(old), Int64(old)
        )
        guard let messages = try? context.fetch(request) else { return 0 }
        var changed = 0
        for message in messages {
            for key in ["fromId", "toId", "partnerNodeId"]
            where (message.value(forKey: key) as? Int64) == Int64(old) {
                message.setValue(Int64(new), forKey: key)
            }
            let oldKey = message.value(forKey: "persistenceKey") as? String ?? ""
            let newKey = Self.remappedPersistenceKey(oldKey, from: old, to: new)
            if newKey != oldKey {
                // The same message already filed under the new number: keep that copy.
                let duplicate = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
                duplicate.fetchLimit = 1
                duplicate.predicate = NSPredicate(format: "persistenceKey == %@ AND SELF != %@", newKey, message)
                if let kept = try? context.fetch(duplicate).first {
                    // Packet markers only ever turn on: the kept copy inherits them.
                    for marker in ["isSigned", "isAutomated"] where message.value(forKey: marker) as? Bool == true {
                        kept.setValue(true, forKey: marker)
                    }
                    context.delete(message)
                    changed += 1
                    continue
                }
                message.setValue(newKey, forKey: "persistenceKey")
            }
            changed += 1
        }
        return changed
    }

    private func remapConversation(from old: UInt32, to new: UInt32, in context: NSManagedObjectContext) -> Int {
        guard let oldConversation = fetchFirst(
            "MHConversationEntity", "partnerNodeId == %lld", old, in: context
        ) else { return 0 }

        guard let newConversation = fetchFirst(
            "MHConversationEntity", "partnerNodeId == %lld", new, in: context
        ) else {
            oldConversation.setValue(Int64(new), forKey: "partnerNodeId")
            let name = oldConversation.value(forKey: "nodeName") as? String ?? ""
            if NodeInfo.isPlaceholderName(name, for: old) {
                oldConversation.setValue(NodeInfo.placeholderName(for: new), forKey: "nodeName")
            }
            return 1
        }

        let oldName = oldConversation.value(forKey: "nodeName") as? String ?? ""
        if NodeInfo.isPlaceholderName(newConversation.value(forKey: "nodeName") as? String ?? "", for: new),
           !NodeInfo.isPlaceholderName(oldName, for: old) {
            newConversation.setValue(oldName, forKey: "nodeName")
        }
        if (newConversation.value(forKey: "colorHex") as? String ?? "").isEmpty {
            newConversation.setValue(oldConversation.value(forKey: "colorHex"), forKey: "colorHex")
        }
        if oldConversation.value(forKey: "hasUnread") as? Bool == true {
            newConversation.setValue(true, forKey: "hasUnread")
        }
        if let oldDate = oldConversation.value(forKey: "updatedAt") as? Date,
           oldDate > (newConversation.value(forKey: "updatedAt") as? Date ?? .distantPast) {
            newConversation.setValue(oldDate, forKey: "updatedAt")
        }
        context.delete(oldConversation)
        return 1
    }

    /// Hides one node from NodeDB hydration after it was removed from the radio's NodeDB.
    /// Color, note, pin and history stay; the next `upsertNode(_:)` for it shows it again.
    @discardableResult
    func hideNodeFromNodeDatabaseMirror(nodeId: UInt32) -> Bool {
        let context = persistenceController.newBackgroundContext()
        var hidden = false

        nodeDatabaseMutationLock.lock()
        defer { nodeDatabaseMutationLock.unlock() }

        context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHNodeEntity")
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "nodeNum == %lld", Int64(nodeId))
            guard let object = try? context.fetch(request).first,
                  object.value(forKey: "isInNodeDatabase") as? Bool != false
            else { return }
            object.setValue(false, forKey: "isInNodeDatabase")
            hidden = true
            self.save(context: context, label: "hide-node-from-node-database-mirror")
        }

        persistenceController.container.viewContext.performAndWait {
            persistenceController.container.viewContext.refreshAllObjects()
        }
        return hidden
    }

    // MARK: - Paged Message Fetch

    /// Cursor-based page of channel history. Results are returned oldest to
    /// newest so they can be prepended directly to the visible conversation.
    func fetchChannelMessagePage(
        channelIndex: Int,
        limit: Int = 50,
        before cursor: MessagePageCursor? = nil
    ) -> MessagePage {
        fetchMessagePage(
            predicate: Self.channelHistoryPredicate(channelIndex: channelIndex),
            limit: limit,
            before: cursor
        )
    }

    private static func channelHistoryPredicate(channelIndex: Int) -> NSPredicate {
        NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "isDirect == NO"),
            NSPredicate(format: "channelIndex == %d", Int32(channelIndex)),
        ])
    }

    /// Cursor-based page of direct-message history.
    func fetchDirectMessagePage(
        partnerNodeId: UInt32,
        limit: Int = 50,
        before cursor: MessagePageCursor? = nil
    ) -> MessagePage {
        fetchMessagePage(
            predicate: Self.directHistoryPredicate(partnerNodeId: partnerNodeId),
            limit: limit,
            before: cursor
        )
    }

    /// Loads the newest stored channel messages that are not in memory yet and returns them.
    ///
    /// The page is counted from the newest stored message, not from the oldest one in memory: a
    /// message that arrives late with an old time lies before stored messages that were never
    /// loaded, and paging from it would skip them.
    @MainActor
    func loadOlderChannelMessages(_ channelIndex: Int, into appState: AppState, limit: Int = 50) -> MessagePage {
        let loadedCount = appState.channelMessages[channelIndex]?.count ?? 0
        let page = fetchChannelMessagePage(channelIndex: channelIndex, limit: loadedCount + limit)
        let added = appState.prependChannelMessages(page.messages, channelIndex: channelIndex)
        return MessagePage(messages: added, nextCursor: page.nextCursor)
    }

    /// The same for a direct conversation.
    @MainActor
    func loadOlderDirectMessages(partnerNodeId: UInt32, into appState: AppState, limit: Int = 50) -> MessagePage {
        let loadedCount = appState.dmConversations[partnerNodeId]?.messages.count ?? 0
        let page = fetchDirectMessagePage(partnerNodeId: partnerNodeId, limit: loadedCount + limit)
        let added = appState.prependDirectMessages(page.messages, partnerNodeId: partnerNodeId)
        return MessagePage(messages: added, nextCursor: page.nextCursor)
    }

    private static func directHistoryPredicate(partnerNodeId: UInt32) -> NSPredicate {
        NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "isDirect == YES"),
            NSPredicate(format: "partnerNodeId == %lld", Int64(partnerNodeId)),
        ])
    }

    /// Fetches channel messages with paging support.
    func fetchChannelMessages(channelIndex: Int, limit: Int = 200, offset: Int = 0) -> [MessageItem] {
        preparePersistedMessagesForRead()
        let context = persistenceController.container.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "isDirect == NO"),
            NSPredicate(format: "channelIndex == %d", Int32(channelIndex))
        ])
        request.sortDescriptors = [
            NSSortDescriptor(key: "createdAt", ascending: false),
            NSSortDescriptor(key: "persistenceKey", ascending: false),
        ]
        request.fetchLimit = limit
        request.fetchOffset = offset

        guard let results = try? context.fetch(request) else { return [] }
        return results.reversed().compactMap(Self.makeMessage(from:))
    }

    /// Fetches DM messages for a conversation with paging support.
    func fetchDirectMessages(partnerNodeId: UInt32, limit: Int = 200, offset: Int = 0) -> [MessageItem] {
        preparePersistedMessagesForRead()
        let context = persistenceController.container.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "isDirect == YES"),
            NSPredicate(format: "partnerNodeId == %lld", Int64(partnerNodeId))
        ])
        request.sortDescriptors = [
            NSSortDescriptor(key: "createdAt", ascending: false),
            NSSortDescriptor(key: "persistenceKey", ascending: false),
        ]
        request.fetchLimit = limit
        request.fetchOffset = offset

        guard let results = try? context.fetch(request) else { return [] }
        return results.reversed().compactMap(Self.makeMessage(from:))
    }

    /// Searches every retained channel message without hydrating older history
    /// into `AppState`. Direct messages are deliberately outside this scope.
    func searchChannelMessages(
        query: String,
        scope: ChannelMessageSearchScope
    ) async -> [MessageItem] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return [] }

        preparePersistedMessagesForRead()
        let context = persistenceController.newBackgroundContext()

        return await context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
            var predicates = [NSPredicate(format: "isDirect == NO")]

            switch scope {
            case .channel(let channelIndex):
                predicates.append(NSPredicate(format: "channelIndex == %d", Int32(channelIndex)))
                predicates.append(NSCompoundPredicate(orPredicateWithSubpredicates: [
                    NSPredicate(format: "messageText CONTAINS[cd] %@", trimmedQuery),
                    NSPredicate(format: "fromName CONTAINS[cd] %@", trimmedQuery),
                    NSPredicate(format: "senderShortName CONTAINS[cd] %@", trimmedQuery),
                ]))
            case .allChannels:
                predicates.append(NSCompoundPredicate(orPredicateWithSubpredicates: [
                    NSPredicate(format: "messageText CONTAINS[cd] %@", trimmedQuery),
                    NSPredicate(format: "fromName CONTAINS[cd] %@", trimmedQuery),
                    NSPredicate(format: "senderShortName CONTAINS[cd] %@", trimmedQuery),
                    NSPredicate(format: "channelName CONTAINS[cd] %@", trimmedQuery),
                ]))
            }

            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
            request.sortDescriptors = [
                NSSortDescriptor(key: "createdAt", ascending: true),
                NSSortDescriptor(key: "persistenceKey", ascending: true),
            ]

            return ((try? context.fetch(request)) ?? []).compactMap(Self.makeMessage(from:))
        }
    }

    func upsertNode(_ node: NodeInfo) {
        // `node` is live UI state: copy it here, on the caller's thread. The Core Data
        // queue below must not read it while the main actor changes it.
        let node = NodeRecord(node)
        let context = persistenceController.newBackgroundContext()
        nodeDatabaseMutationLock.lock()
        let generation = nodeDatabaseGeneration
        nodeWriteCounter &+= 1
        let writeNumber = nodeWriteCounter
        nodeDatabaseMutationLock.unlock()

        context.perform {
            self.nodeDatabaseMutationLock.lock()
            defer { self.nodeDatabaseMutationLock.unlock() }
            guard generation == self.nodeDatabaseGeneration,
                  !self.retiredNodeNumbers.contains(node.id),
                  // Every write has its own context, so an older copy can run last.
                  writeNumber > self.lastNodeWrites[node.id, default: 0] else { return }
            self.lastNodeWrites[node.id] = writeNumber

            let request = NSFetchRequest<NSManagedObject>(entityName: "MHNodeEntity")
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "nodeNum == %lld", Int64(node.id))

            let object = (try? context.fetch(request).first) ?? NSEntityDescription.insertNewObject(forEntityName: "MHNodeEntity", into: context)

            object.setValue(Int64(node.id), forKey: "nodeNum")
            object.setValue(node.nodeId, forKey: "nodeId")
            // A snapshot without a real user (NodeDB row by id only, empty User packet)
            // must not blank a stored name.
            let storedName = object.value(forKey: "displayName") as? String ?? ""
            if node.hasRealNames || NodeInfo.isPlaceholderName(storedName, for: node.id) {
                object.setValue(node.shortName, forKey: "shortName")
                object.setValue(node.longName, forKey: "longName")
                object.setValue(node.name, forKey: "displayName")
            }
            object.setValue(node.distance, forKey: "distanceText")
            object.setValue(node.snr, forKey: "snrText")
            object.setValue(node.rssi, forKey: "rssiText")
            object.setValue(node.lastSeen, forKey: "lastSeenText")
            object.setValue(node.latitude, forKey: "latitude")
            object.setValue(node.longitude, forKey: "longitude")
            object.setValue(node.altitude.map { Int64($0) }, forKey: "altitude")
            object.setValue(node.colorHex, forKey: "colorHex")
            object.setValue(node.note, forKey: "note")
            object.setValue(Int32(node.lastHeard), forKey: "lastHeard")
            object.setValue(node.snrFloat, forKey: "snrFloat")
            object.setValue(Int32(node.rssiInt), forKey: "rssiInt")
            // A NodeDB row without device metrics must not wipe the known level.
            if node.batteryLevel > 0 || object.value(forKey: "batteryLevel") == nil {
                object.setValue(Int64(node.batteryLevel), forKey: "batteryLevel")
                object.setValue(node.battery, forKey: "batteryText")
            }
            if node.voltage > 0 || object.value(forKey: "voltage") == nil {
                object.setValue(node.voltage, forKey: "voltage")
            }
            object.setValue(node.channelUtilization, forKey: "channelUtilization")
            object.setValue(node.airUtilTx, forKey: "airUtilTx")
            object.setValue(node.distanceMeters, forKey: "distanceMeters")
            object.setValue(node.viaMqtt, forKey: "viaMqtt")
            object.setValue(true, forKey: "isInNodeDatabase")
            if node.lastTracerouteHopCount > 0 {
                object.setValue(Int32(node.lastTracerouteHopCount), forKey: "lastTracerouteHopCount")
            }
            // Preserve existing pin state — only set to true, never overwrite with false
            if node.isPinned {
                object.setValue(true, forKey: "isPinned")
            }

            self.save(context: context, label: "node")
        }
    }

    /// The values of a node that `upsertNode(_:)` stores, copied from the live model.
    private struct NodeRecord: Sendable {
        let id: UInt32
        let nodeId: String
        let shortName: String
        let longName: String
        let name: String
        let distance: String
        let snr: String
        let rssi: String
        let lastSeen: String
        let latitude: Double?
        let longitude: Double?
        let altitude: Int?
        let colorHex: String
        let note: String
        let lastHeard: Int32
        let snrFloat: Float
        let rssiInt: Int32
        let batteryLevel: UInt32
        let battery: String
        let voltage: Float
        let channelUtilization: Float
        let airUtilTx: Float
        let distanceMeters: Double
        let viaMqtt: Bool
        let lastTracerouteHopCount: Int
        let isPinned: Bool

        init(_ node: NodeInfo) {
            id = node.id
            nodeId = node.nodeId
            shortName = node.shortName
            longName = node.longName
            name = node.name
            distance = node.distance
            snr = node.snr
            rssi = node.rssi
            lastSeen = node.lastSeen
            latitude = node.latitude
            longitude = node.longitude
            altitude = node.altitude
            colorHex = node.colorHex
            note = node.note
            lastHeard = node.lastHeard
            snrFloat = node.snrFloat
            rssiInt = node.rssiInt
            batteryLevel = node.batteryLevel
            battery = node.battery
            voltage = node.voltage
            channelUtilization = node.channelUtilization
            airUtilTx = node.airUtilTx
            distanceMeters = node.distanceMeters
            viaMqtt = node.viaMqtt
            lastTracerouteHopCount = node.lastTracerouteHopCount
            isPinned = node.isPinned
        }

        /// Whether the node carries names from a real user record, not only the placeholder.
        var hasRealNames: Bool {
            !shortName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !longName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !NodeInfo.isPlaceholderName(name, for: id)
        }
    }

    func upsertChannel(_ channel: ChannelInfo) {
        let context = persistenceController.newBackgroundContext()
        context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHChannelEntity")
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "channelIndex == %d", channel.id)

            let object = (try? context.fetch(request).first) ?? NSEntityDescription.insertNewObject(forEntityName: "MHChannelEntity", into: context)

            object.setValue(Int32(channel.id), forKey: "channelIndex")
            object.setValue(channel.name, forKey: "name")
            object.setValue(channel.psk, forKey: "psk")
            object.setValue(channel.role, forKey: "role")
            object.setValue(channel.uplinkEnabled, forKey: "uplinkEnabled")
            object.setValue(channel.downlinkEnabled, forKey: "downlinkEnabled")

            self.save(context: context, label: "channel")
        }
    }

    /// Removes any persisted channels whose index is NOT in the given set.
    func removeChannelsNotIn(indices: Set<Int>) {
        let context = persistenceController.newBackgroundContext()
        context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHChannelEntity")
            guard let all = try? context.fetch(request) else { return }
            for obj in all {
                let idx = Int(obj.value(forKey: "channelIndex") as? Int32 ?? -1)
                if !indices.contains(idx) {
                    context.delete(obj)
                }
            }
            self.save(context: context, label: "removeStaleChannels")
        }
    }

    func upsertMessage(
        _ incomingMessage: MessageItem,
        isDirect: Bool,
        partnerNodeId: UInt32?,
        partnerName: String? = nil
    ) {
        guard isMessageHistoryEnabled() else { return }
        let message = isDirect
            ? incomingMessage
            : incomingMessage.normalizingUnknownChannel()
        let storageContext = messageStorageContext(
            isDirect: isDirect,
            partnerNodeId: partnerNodeId,
            channelIndex: message.channelIndex
        )
        let persistenceKey = message.persistenceKey(in: storageContext)

        let context = persistenceController.newBackgroundContext()
        context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "persistenceKey == %@", persistenceKey)

            var object = try? context.fetch(request).first
            if object == nil,
               storageContext != .channel(MessageItem.unknownChannelIndex),
               let packetId = message.packetId,
               packetId != 0 {
                object = self.findLegacyMessage(
                    in: context,
                    packetId: packetId,
                    senderId: message.fromId,
                    storageContext: storageContext
                )
            }
            // A late encrypted copy must not turn a readable message back into a placeholder.
            if message.isEncrypted,
               let object,
               object.value(forKey: "isEncrypted") as? Bool == false,
               !((object.value(forKey: "messageText") as? String) ?? "").isEmpty {
                return
            }
            let isNewMessage = object == nil
            let messageObject = object
                ?? NSEntityDescription.insertNewObject(forEntityName: "MHMessageEntity", into: context)

            if messageObject.value(forKey: "messageUUID") == nil {
                messageObject.setValue(message.id, forKey: "messageUUID")
            }
            messageObject.setValue(persistenceKey, forKey: "persistenceKey")
            messageObject.setValue(message.packetId.map(Int64.init) ?? 0, forKey: "packetId")
            // A later duplicate/echo without reply metadata must not erase the
            // target captured from the original packet or optimistic send.
            if let replyToPacketId = message.replyToPacketId {
                messageObject.setValue(Int64(replyToPacketId), forKey: "replyToPacketId")
            }
            if messageObject.value(forKey: "createdAt") == nil {
                messageObject.setValue(message.createdAt, forKey: "createdAt")
            }
            messageObject.setValue(message.time, forKey: "timeText")
            messageObject.setValue(message.from, forKey: "fromName")
            messageObject.setValue(Int64(message.fromId), forKey: "fromId")
            messageObject.setValue(Int64(message.toId), forKey: "toId")
            messageObject.setValue(message.message, forKey: "messageText")
            messageObject.setValue(Int32(message.channelIndex), forKey: "channelIndex")
            messageObject.setValue(message.channelName, forKey: "channelName")
            messageObject.setValue(message.isEncrypted, forKey: "isEncrypted")
            messageObject.setValue(message.isViaMqtt, forKey: "isViaMqtt")
            messageObject.setValue(message.senderShortName, forKey: "senderShortName")
            messageObject.setValue(message.senderColorHex, forKey: "senderColorHex")
            messageObject.setValue(message.senderNote, forKey: "senderNote")
            messageObject.setValue(message.hasAlertBell, forKey: "hasAlertBell")
            if message.deliveryState != .none || messageObject.value(forKey: "deliveryState") == nil {
                messageObject.setValue(Self.deliveryStateString(from: message.deliveryState), forKey: "deliveryState")
                messageObject.setValue(Self.deliveryErrorString(from: message.deliveryState), forKey: "deliveryError")
            }
            messageObject.setValue(isDirect, forKey: "isDirect")
            messageObject.setValue(partnerNodeId.map { Int64($0) } ?? 0, forKey: "partnerNodeId")
            if let hopCount = message.hopCount {
                messageObject.setValue(Int32(clamping: hopCount), forKey: "hopCount")
            }
            if let receivedSnr = message.receivedSnr {
                messageObject.setValue(receivedSnr, forKey: "receivedSnr")
            }
            if let receivedRssi = message.receivedRssi {
                messageObject.setValue(Int32(clamping: receivedRssi), forKey: "receivedRssi")
            }
            // nil means unknown: never erase a flag captured earlier.
            if let isPki = message.isPki {
                messageObject.setValue(isPki, forKey: "isPki")
            }
            // Markers only ever turn on: an unmarked copy never clears them.
            if message.isSigned {
                messageObject.setValue(true, forKey: "isSigned")
            }
            if message.isAutomated {
                messageObject.setValue(true, forKey: "isAutomated")
            }

            let persistedReactions = Self.decodeReactions(messageObject.value(forKey: "reactionsData") as? Data)
            let mergedReactions = Self.mergingReactions(persistedReactions, with: message.reactionsByEmoji)
            messageObject.setValue(Self.encodeReactions(mergedReactions), forKey: "reactionsData")
            messageObject.setValue(message.cipher, forKey: "cipher")

            if isDirect, let partnerNodeId {
                let resolvedPartnerName = partnerName ?? message.from
                self.upsertConversation(
                    in: context,
                    partnerNodeId: partnerNodeId,
                    nodeName: resolvedPartnerName,
                    colorHex: message.senderColorHex,
                    markUnread: isNewMessage && message.fromId == partnerNodeId
                )
            }

            self.save(context: context, label: "message")
        }
    }

    /// Replaces reaction state after an in-memory reaction mutation. Unlike
    /// `upsertMessage`, this exact replacement also supports reaction removal.
    func replaceReactions(for message: MessageItem, context storageContext: MessageStorageContext) {
        guard isMessageHistoryEnabled() else { return }
        let persistenceKey = message.persistenceKey(in: storageContext)
        let context = persistenceController.newBackgroundContext()
        context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "persistenceKey == %@", persistenceKey)
            guard let object = try? context.fetch(request).first else { return }
            object.setValue(Self.encodeReactions(message.reactionsByEmoji), forKey: "reactionsData")
            self.save(context: context, label: "message-reactions")
        }
    }

    func updateDeliveryState(
        requestId: UInt32,
        state: MessageDeliveryState,
        storageContext: MessageStorageContext? = nil
    ) {
        guard requestId != 0, isMessageHistoryEnabled() else { return }

        let context = persistenceController.newBackgroundContext()
        context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
            request.fetchLimit = 1
            switch storageContext {
            case .channel(let channelIndex):
                request.predicate = NSPredicate(
                    format: "packetId == %lld AND isDirect == NO AND channelIndex == %d",
                    Int64(requestId),
                    channelIndex
                )
            case .directMessage(let partnerNodeId):
                request.predicate = NSPredicate(
                    format: "packetId == %lld AND isDirect == YES AND partnerNodeId == %lld",
                    Int64(requestId),
                    Int64(partnerNodeId)
                )
            case nil:
                request.predicate = NSPredicate(format: "packetId == %lld", Int64(requestId))
            }

            guard let object = try? context.fetch(request).first else { return }

            let currentState = Self.deliveryState(
                from: object.value(forKey: "deliveryState") as? String,
                error: object.value(forKey: "deliveryError") as? String
            )
            let mergedState = currentState.merging(state)
            object.setValue(Self.deliveryStateString(from: mergedState), forKey: "deliveryState")
            object.setValue(Self.deliveryErrorString(from: mergedState), forKey: "deliveryError")

            self.save(context: context, label: "delivery")
        }
    }

    /// Applies a routing ACK/NAK to our own stored message with the same rules as
    /// `MessageItem.applyDelivery` (receipt test against the row's `toId`).
    func updateDeliveryState(
        requestId: UInt32,
        event: DeliveryEvent,
        myNodeId: UInt32,
        storageContext: MessageStorageContext? = nil
    ) {
        guard requestId != 0, isMessageHistoryEnabled() else { return }

        let context = persistenceController.newBackgroundContext()
        context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
            request.fetchLimit = 1
            let own = NSPredicate(format: "packetId == %lld AND fromId == %lld", Int64(requestId), Int64(myNodeId))
            switch storageContext {
            case .channel(let channelIndex):
                request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                    own, NSPredicate(format: "isDirect == NO AND channelIndex == %d", channelIndex),
                ])
            case .directMessage(let partnerNodeId):
                request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                    own, NSPredicate(format: "isDirect == YES AND partnerNodeId == %lld", Int64(partnerNodeId)),
                ])
            case nil:
                request.predicate = own
            }

            guard let object = try? context.fetch(request).first,
                  var message = Self.makeMessage(from: object),
                  message.applyDelivery(event, myNodeId: myNodeId)
            else { return }
            object.setValue(Self.deliveryStateString(from: message.deliveryState), forKey: "deliveryState")
            object.setValue(Self.deliveryErrorString(from: message.deliveryState), forKey: "deliveryError")

            self.save(context: context, label: "delivery")
        }
    }

    private func upsertConversation(
        in context: NSManagedObjectContext,
        partnerNodeId: UInt32,
        nodeName: String,
        colorHex: String,
        markUnread: Bool
    ) {
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHConversationEntity")
        request.fetchLimit = 1
        request.predicate = NSPredicate(format: "partnerNodeId == %lld", Int64(partnerNodeId))

        let object = (try? context.fetch(request).first) ?? NSEntityDescription.insertNewObject(forEntityName: "MHConversationEntity", into: context)

        object.setValue(Int64(partnerNodeId), forKey: "partnerNodeId")
        object.setValue(nodeName, forKey: "nodeName")
        object.setValue(colorHex, forKey: "colorHex")
        object.setValue(Date(), forKey: "updatedAt")
        if markUnread {
            object.setValue(true, forKey: "hasUnread")
        }
    }

    private func save(context: NSManagedObjectContext, label: String) {
        guard context.hasChanges else { return }
        do {
            try context.save()
        } catch {
            AppLogger.shared.log("[Persistence] Failed to save \(label): \(error.localizedDescription)")
        }
    }

    private static func deliveryStateString(from state: MessageDeliveryState) -> String {
        switch state {
        case .none: return "none"
        case .pending: return "pending"
        case .forwarded: return "forwarded"
        case .unproven: return "unproven"
        case .acknowledged: return "acknowledged"
        case .failed: return "failed"
        }
    }

    private static func deliveryErrorString(from state: MessageDeliveryState) -> String? {
        switch state {
        case .failed(let reason): return reason
        default: return nil
        }
    }

    @MainActor
    func hydrate(appState: AppState) -> CoreDataHydrationStats {
        preparePersistedMessagesForRead()
        let context = persistenceController.container.viewContext
        var stats = CoreDataHydrationStats()

        // 1. Hydrate nodes. Live node packets may arrive before hydration finishes,
        // so merge local-only fields without replacing fresher network data.
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHNodeEntity")
        request.sortDescriptors = [NSSortDescriptor(key: "lastHeard", ascending: false)]
        if let nodes = try? context.fetch(request) {
            appState.batchNodeUpdates {
                for object in nodes {
                    guard let node = makeNode(from: object) else { continue }
                    if let liveNode = appState.node(forId: node.id) {
                        liveNode.colorHex = node.colorHex
                        liveNode.note = node.note
                        liveNode.isPinned = node.isPinned
                        liveNode.lastTracerouteHopCount = node.lastTracerouteHopCount
                        // The live node arrived without a user record: restore the stored
                        // names through `upsertNode` so placeholder message senders follow.
                        if NodeInfo.isPlaceholderName(liveNode.name, for: node.id),
                           !NodeInfo.isPlaceholderName(node.name, for: node.id) {
                            let named = NodeInfo(
                                id: node.id,
                                nodeId: liveNode.nodeId,
                                shortName: node.shortName,
                                longName: node.longName
                            )
                            named.name = node.name
                            appState.upsertNode(named)
                        }
                        if liveNode.batteryLevel == 0, node.batteryLevel > 0 {
                            liveNode.batteryLevel = node.batteryLevel
                        }
                        if liveNode.voltage == 0, node.voltage > 0 {
                            liveNode.voltage = node.voltage
                        }
                    } else if object.value(forKey: "isInNodeDatabase") as? Bool != false {
                        appState.upsertNode(node)
                    } else {
                        continue
                    }
                    stats.nodes += 1
                }
            }
        }

        // 2. Hydrate channels
        if appState.channels.isEmpty {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHChannelEntity")
            request.sortDescriptors = [NSSortDescriptor(key: "channelIndex", ascending: true)]
            if let channels = try? context.fetch(request) {
                let mapped = channels.compactMap(makeChannel(from:))
                if !mapped.isEmpty {
                    appState.channels = mapped
                    stats.channels = mapped.count
                }
            }
        }

        // 3. Hydrate conversations (metadata + unread state)
        let convRequest = NSFetchRequest<NSManagedObject>(entityName: "MHConversationEntity")
        convRequest.sortDescriptors = [NSSortDescriptor(key: "updatedAt", ascending: false)]
        if let conversations = try? context.fetch(convRequest) {
            for convObj in conversations {
                let partnerNodeId = UInt32((convObj.value(forKey: "partnerNodeId") as? Int64) ?? 0)
                guard partnerNodeId > 0 else { continue }
                var nodeName = convObj.value(forKey: "nodeName") as? String ?? NodeInfo.placeholderName(for: partnerNodeId)
                if NodeInfo.isPlaceholderName(nodeName, for: partnerNodeId),
                   let knownName = appState.node(forId: partnerNodeId)?.name {
                    nodeName = knownName
                }
                let colorHex = convObj.value(forKey: "colorHex") as? String ?? ""
                let hasUnread = convObj.value(forKey: "hasUnread") as? Bool ?? false

                if appState.dmConversations[partnerNodeId] == nil {
                    let conv = DirectMessageConversation(nodeId: partnerNodeId, nodeName: nodeName, colorHex: colorHex)
                    conv.hasUnread = hasUnread
                    appState.dmConversations[partnerNodeId] = conv
                    if hasUnread { stats.conversationsWithUnread += 1 }
                }
            }
        }

        // 4. Hydrate messages (with limit for performance)
        let messageRequest = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
        messageRequest.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
        let recentCutoff = Date().addingTimeInterval(-initialMessageHistoryInterval)
        messageRequest.predicate = NSCompoundPredicate(orPredicateWithSubpredicates: [
            NSPredicate(format: "createdAt >= %@", recentCutoff as NSDate),
            NSPredicate(format: "createdAt == nil"),
        ])
        // Safety cap for large databases: the newest ones, so that no recent message is missing.
        let recentCount = (try? context.count(for: messageRequest)) ?? 0
        messageRequest.fetchOffset = max(0, recentCount - initialMessageLimit)
        var seenPersistenceKeys = Set<String>()
        // Messages received before the history was loaded. Everything else is new to
        // the state, so it is added without searching the lists for a copy.
        var liveKeys = Set(appState.allMessages.map { $0.persistenceKey(in: .channel($0.channelIndex)) })
        for (partnerNodeId, conversation) in appState.dmConversations {
            liveKeys.formUnion(conversation.messages.map {
                $0.persistenceKey(in: .directMessage(partnerNodeId: partnerNodeId))
            })
        }

        func apply(_ object: NSManagedObject) {
            guard var message = Self.makeMessage(from: object) else { return }
            // Stored before the sender's NodeInfo was known: show the name now known.
            if NodeInfo.isPlaceholderName(message.from, for: message.fromId),
               let senderName = appState.node(forId: message.fromId)?.name,
               !NodeInfo.isPlaceholderName(senderName, for: message.fromId) {
                message.from = senderName
            }

            let isDirect = object.value(forKey: "isDirect") as? Bool ?? false
            let storedPartnerNodeId = UInt32(clamping: (object.value(forKey: "partnerNodeId") as? Int64) ?? 0)
            let partnerNodeId = storedPartnerNodeId == 0
                ? (message.fromId == appState.myNodeInfo?.nodeId ? message.toId : message.fromId)
                : storedPartnerNodeId
            let storageContext = messageStorageContext(
                isDirect: isDirect,
                partnerNodeId: partnerNodeId,
                channelIndex: message.channelIndex
            )
            let persistenceKey = message.persistenceKey(in: storageContext)
            guard seenPersistenceKeys.insert(persistenceKey).inserted else { return }
            let isKnownNew = !liveKeys.contains(persistenceKey)

            if isDirect {
                appState.addOrUpdateDM(
                    message,
                    myNodeId: appState.myNodeInfo?.nodeId ?? 0,
                    partnerNodeId: partnerNodeId,
                    markUnread: false,
                    isKnownNew: isKnownNew
                )
                stats.directMessages += 1
            } else {
                appState.appendMessage(message, markUnread: false, isKnownNew: isKnownNew)
                stats.channelMessages += 1
            }
        }

        if let messages = try? context.fetch(messageRequest) {
            messages.forEach(apply)
        }

        // 5. A quiet channel or an older DM conversation still opens with context:
        // each one with fewer than the floor gets its newest messages.
        var floorObjects: [NSManagedObject] = []
        let historyFloor = initialMessagesPerConversation
        for channelIndex in Set(appState.channels.map(\.id)).sorted()
        where (appState.channelMessages[channelIndex]?.count ?? 0) < historyFloor {
            floorObjects += newestMessages(
                matching: Self.channelHistoryPredicate(channelIndex: channelIndex),
                limit: historyFloor,
                in: context
            )
        }
        for (partnerNodeId, conversation) in appState.dmConversations
        where conversation.messages.count < historyFloor {
            floorObjects += newestMessages(
                matching: Self.directHistoryPredicate(partnerNodeId: partnerNodeId),
                limit: historyFloor,
                in: context
            )
        }
        floorObjects
            .sorted {
                ($0.value(forKey: "createdAt") as? Date ?? .distantPast)
                    < ($1.value(forKey: "createdAt") as? Date ?? .distantPast)
            }
            .forEach(apply)

        return stats
    }

    /// Newest `limit` rows matching `predicate`, newest first.
    private func newestMessages(
        matching predicate: NSPredicate,
        limit: Int,
        in context: NSManagedObjectContext
    ) -> [NSManagedObject] {
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
        request.predicate = predicate
        request.sortDescriptors = [
            NSSortDescriptor(key: "createdAt", ascending: false),
            NSSortDescriptor(key: "persistenceKey", ascending: false),
        ]
        request.fetchLimit = limit
        return (try? context.fetch(request)) ?? []
    }

    private func makeNode(from object: NSManagedObject) -> NodeInfo? {
        let nodeNum = object.value(forKey: "nodeNum") as? Int64 ?? 0
        guard nodeNum > 0 else { return nil }

        let shortName = object.value(forKey: "shortName") as? String ?? ""
        let longName = object.value(forKey: "longName") as? String ?? ""
        let nodeId = object.value(forKey: "nodeId") as? String ?? String(format: "!%08x", UInt32(nodeNum))

        let node = NodeInfo(id: UInt32(nodeNum), nodeId: nodeId, shortName: shortName, longName: longName)
        let persistedName = object.value(forKey: "displayName") as? String ?? ""
        node.name = persistedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? NodeInfo.resolvedName(id: node.id, shortName: shortName, longName: longName)
            : persistedName
        node.distance = object.value(forKey: "distanceText") as? String ?? "-"
        node.snr = object.value(forKey: "snrText") as? String ?? "-"
        node.rssi = object.value(forKey: "rssiText") as? String ?? "-"
        node.lastSeen = object.value(forKey: "lastSeenText") as? String ?? "-"
        node.latitude = object.value(forKey: "latitude") as? Double
        node.longitude = object.value(forKey: "longitude") as? Double
        if let altitude = object.value(forKey: "altitude") as? Int64 {
            node.altitude = Int(altitude)
        }
        node.colorHex = object.value(forKey: "colorHex") as? String ?? ""
        node.note = object.value(forKey: "note") as? String ?? ""
        node.lastHeard = object.value(forKey: "lastHeard") as? Int32 ?? 0
        node.snrFloat = object.value(forKey: "snrFloat") as? Float ?? 0
        node.rssiInt = object.value(forKey: "rssiInt") as? Int32 ?? 0
        node.batteryLevel = UInt32((object.value(forKey: "batteryLevel") as? Int64) ?? 0)
        node.voltage = object.value(forKey: "voltage") as? Float ?? 0
        node.channelUtilization = object.value(forKey: "channelUtilization") as? Float ?? 0
        node.airUtilTx = object.value(forKey: "airUtilTx") as? Float ?? 0
        node.distanceMeters = object.value(forKey: "distanceMeters") as? Double ?? 0
        node.viaMqtt = object.value(forKey: "viaMqtt") as? Bool ?? false
        node.isPinned = object.value(forKey: "isPinned") as? Bool ?? false
        node.lastTracerouteHopCount = Int(object.value(forKey: "lastTracerouteHopCount") as? Int32 ?? 0)
        return node
    }

    private func makeChannel(from object: NSManagedObject) -> ChannelInfo? {
        let index = Int((object.value(forKey: "channelIndex") as? Int32) ?? 0)
        let name = object.value(forKey: "name") as? String ?? "Channel \(index)"
        let psk = object.value(forKey: "psk") as? String ?? ""
        let role = object.value(forKey: "role") as? String ?? "SECONDARY"
        let uplinkEnabled = object.value(forKey: "uplinkEnabled") as? Bool ?? false
        let downlinkEnabled = object.value(forKey: "downlinkEnabled") as? Bool ?? false

        return ChannelInfo(
            id: index,
            name: name,
            psk: psk,
            role: role,
            uplinkEnabled: uplinkEnabled,
            downlinkEnabled: downlinkEnabled
        )
    }

    private static func makeMessage(from object: NSManagedObject) -> MessageItem? {
        let fromId = UInt32((object.value(forKey: "fromId") as? Int64) ?? 0)
        let toId = UInt32((object.value(forKey: "toId") as? Int64) ?? 0)
        let channelIndex = Int((object.value(forKey: "channelIndex") as? Int32) ?? 0)
        let rawPacketId = object.value(forKey: "packetId") as? Int64 ?? 0
        let packetId = UInt32(exactly: rawPacketId).flatMap { $0 == 0 ? nil : $0 }
        let rawReplyToPacketId = object.value(forKey: "replyToPacketId") as? Int64 ?? 0
        let replyToPacketId = UInt32(exactly: rawReplyToPacketId).flatMap { $0 == 0 ? nil : $0 }
        let messageId = object.value(forKey: "messageUUID") as? UUID ?? UUID()
        let createdAt = object.value(forKey: "createdAt") as? Date ?? .distantPast
        let hopCount = (object.value(forKey: "hopCount") as? NSNumber).map(\.intValue)
        let receivedSnr = (object.value(forKey: "receivedSnr") as? NSNumber).map(\.floatValue)
        let receivedRssi = (object.value(forKey: "receivedRssi") as? NSNumber).map(\.intValue)

        let message = MessageItem(
            id: messageId,
            createdAt: createdAt,
            packetId: packetId,
            replyToPacketId: replyToPacketId,
            time: object.value(forKey: "timeText") as? String ?? "",
            from: object.value(forKey: "fromName") as? String ?? "",
            fromId: fromId,
            toId: toId,
            message: object.value(forKey: "messageText") as? String ?? "",
            channelIndex: channelIndex,
            channelName: object.value(forKey: "channelName") as? String ?? "",
            isEncrypted: object.value(forKey: "isEncrypted") as? Bool ?? false,
            isViaMqtt: object.value(forKey: "isViaMqtt") as? Bool ?? false,
            senderShortName: object.value(forKey: "senderShortName") as? String ?? "",
            senderColorHex: object.value(forKey: "senderColorHex") as? String ?? "",
            senderNote: object.value(forKey: "senderNote") as? String ?? "",
            hasAlertBell: object.value(forKey: "hasAlertBell") as? Bool ?? false,
            deliveryState: Self.deliveryState(from: object.value(forKey: "deliveryState") as? String,
                                             error: object.value(forKey: "deliveryError") as? String),
            hopCount: hopCount,
            receivedSnr: receivedSnr,
            receivedRssi: receivedRssi,
            reactionsByEmoji: Self.decodeReactions(object.value(forKey: "reactionsData") as? Data),
            cipher: object.value(forKey: "cipher") as? Data,
            isPki: (object.value(forKey: "isPki") as? NSNumber)?.boolValue,
            isSigned: object.value(forKey: "isSigned") as? Bool ?? false,
            isAutomated: object.value(forKey: "isAutomated") as? Bool ?? false
        )
        let isDirect = object.value(forKey: "isDirect") as? Bool ?? false
        return isDirect ? message : message.normalizingUnknownChannel()
    }

    private static func deliveryState(from value: String?, error: String?) -> MessageDeliveryState {
        switch value {
        case "pending":
            return .pending
        case "forwarded":
            return .forwarded
        case "unproven":
            return .unproven
        case "acknowledged":
            return .acknowledged
        case "failed":
            return .failed(error ?? "Failed")
        default:
            return .none
        }
    }

    // MARK: - Message Identity / Paging Helpers

    private func messageStorageContext(
        isDirect: Bool,
        partnerNodeId: UInt32?,
        channelIndex: Int
    ) -> MessageStorageContext {
        if isDirect {
            return .directMessage(partnerNodeId: partnerNodeId ?? 0)
        }
        return .channel(channelIndex)
    }

    private func findLegacyMessage(
        in context: NSManagedObjectContext,
        packetId: UInt32,
        senderId: UInt32,
        storageContext: MessageStorageContext
    ) -> NSManagedObject? {
        var predicates = [
            NSPredicate(format: "packetId == %lld", Int64(packetId)),
            NSPredicate(format: "fromId == %lld", Int64(senderId)),
        ]
        switch storageContext {
        case .channel(let channelIndex):
            predicates.append(NSPredicate(format: "isDirect == NO"))
            predicates.append(NSPredicate(format: "channelIndex == %d", Int32(channelIndex)))
        case .directMessage(let partnerNodeId):
            predicates.append(NSPredicate(format: "isDirect == YES"))
            predicates.append(NSPredicate(format: "partnerNodeId == %lld", Int64(partnerNodeId)))
        }

        let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
        request.fetchLimit = 1
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
        return try? context.fetch(request).first
    }

    private func preparePersistedMessagesForRead() {
        backfillMessageMetadataIfNeeded()
        normalizeEncryptedBroadcastChannelsIfNeeded()
    }

    /// Backfills optional v3 attributes after an inferred lightweight
    /// migration. This is idempotent and intentionally does not rewrite
    /// message content or timestamps that already exist.
    private func backfillMessageMetadataIfNeeded() {
        let context = persistenceController.newBackgroundContext()
        context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
            request.predicate = NSCompoundPredicate(orPredicateWithSubpredicates: [
                NSPredicate(format: "messageUUID == nil"),
                NSPredicate(format: "persistenceKey == nil"),
                NSPredicate(format: "createdAt == nil"),
            ])
            guard let objects = try? context.fetch(request), !objects.isEmpty else { return }

            for object in objects {
                let messageId = object.value(forKey: "messageUUID") as? UUID ?? UUID()
                object.setValue(messageId, forKey: "messageUUID")
                if object.value(forKey: "createdAt") == nil {
                    object.setValue(Date.distantPast, forKey: "createdAt")
                }

                guard object.value(forKey: "persistenceKey") as? String == nil else { continue }
                let fromId = UInt32(clamping: object.value(forKey: "fromId") as? Int64 ?? 0)
                let rawPacketId = object.value(forKey: "packetId") as? Int64 ?? 0
                let packetId = UInt32(exactly: rawPacketId).flatMap { $0 == 0 ? nil : $0 }
                let isDirect = object.value(forKey: "isDirect") as? Bool ?? false
                let channelIndex = Int(object.value(forKey: "channelIndex") as? Int32 ?? 0)
                let partnerNodeId = UInt32(clamping: object.value(forKey: "partnerNodeId") as? Int64 ?? 0)
                let storageContext = self.messageStorageContext(
                    isDirect: isDirect,
                    partnerNodeId: partnerNodeId,
                    channelIndex: channelIndex
                )
                var message = MessageItem(
                    id: messageId,
                    packetId: packetId,
                    time: "",
                    from: "",
                    fromId: fromId,
                    toId: 0,
                    message: "",
                    channelIndex: channelIndex,
                    channelName: ""
                )
                message.createdAt = object.value(forKey: "createdAt") as? Date ?? .distantPast
                object.setValue(message.persistenceKey(in: storageContext), forKey: "persistenceKey")
            }
            self.save(context: context, label: "message-v3-backfill")
        }
    }

    /// Versions before 1.1.1 could interpret a small channel hash as a local
    /// channel slot, while larger hashes fell back to Primary. Move every
    /// encrypted broadcast into the explicit unknown bucket without requiring
    /// a Core Data schema migration.
    private func normalizeEncryptedBroadcastChannelsIfNeeded() {
        let context = persistenceController.newBackgroundContext()
        context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSPredicate(format: "isDirect == NO"),
                NSPredicate(format: "isEncrypted == YES"),
                NSPredicate(
                    format: "channelIndex != %d",
                    Int32(MessageItem.unknownChannelIndex)
                ),
            ])
            guard let objects = try? context.fetch(request), !objects.isEmpty else { return }

            for object in objects {
                guard let message = Self.makeMessage(from: object) else { continue }
                let normalized = message.normalizingUnknownChannel()
                object.setValue(Int32(normalized.channelIndex), forKey: "channelIndex")
                object.setValue(normalized.channelName, forKey: "channelName")
                object.setValue(
                    normalized.persistenceKey(in: .channel(MessageItem.unknownChannelIndex)),
                    forKey: "persistenceKey"
                )
            }

            self.save(context: context, label: "encrypted-channel-normalization")
            AppLogger.shared.log(
                "[Migration] Moved \(objects.count) encrypted broadcasts to the unknown channel"
            )
        }
    }

    private func fetchMessagePage(
        predicate basePredicate: NSPredicate,
        limit: Int,
        before cursor: MessagePageCursor?
    ) -> MessagePage {
        guard limit > 0 else { return MessagePage(messages: [], nextCursor: nil) }
        preparePersistedMessagesForRead()

        let context = persistenceController.newBackgroundContext()
        var page = MessagePage(messages: [], nextCursor: nil)
        context.performAndWait {
            var predicates = [basePredicate]
            if let cursor {
                predicates.append(NSPredicate(
                    format: "(createdAt < %@) OR (createdAt == %@ AND persistenceKey < %@)",
                    cursor.createdAt as NSDate,
                    cursor.createdAt as NSDate,
                    cursor.persistenceKey
                ))
            }

            let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
            request.sortDescriptors = [
                NSSortDescriptor(key: "createdAt", ascending: false),
                NSSortDescriptor(key: "persistenceKey", ascending: false),
            ]
            request.fetchLimit = limit + 1

            guard let results = try? context.fetch(request) else { return }
            let hasMore = results.count > limit
            let selected = Array(results.prefix(limit))
            let messages = selected.reversed().compactMap(Self.makeMessage(from:))
            let nextCursor: MessagePageCursor?
            if hasMore,
               let oldest = selected.last,
               let createdAt = oldest.value(forKey: "createdAt") as? Date,
               let persistenceKey = oldest.value(forKey: "persistenceKey") as? String {
                nextCursor = MessagePageCursor(createdAt: createdAt, persistenceKey: persistenceKey)
            } else {
                nextCursor = nil
            }
            page = MessagePage(messages: messages, nextCursor: nextCursor)
        }
        return page
    }

    private func removeEmptyConversations(in context: NSManagedObjectContext) {
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHConversationEntity")
        guard let conversations = try? context.fetch(request) else { return }
        for conversation in conversations {
            let partnerNodeId = conversation.value(forKey: "partnerNodeId") as? Int64 ?? 0
            let countRequest = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
            countRequest.fetchLimit = 1
            countRequest.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSPredicate(format: "isDirect == YES"),
                NSPredicate(format: "partnerNodeId == %lld", partnerNodeId),
            ])
            if (try? context.count(for: countRequest)) == 0 {
                context.delete(conversation)
            }
        }
    }

    private static func encodeReactions(_ reactions: [String: [UInt32]]) -> Data? {
        try? JSONEncoder().encode(reactions)
    }

    private static func decodeReactions(_ data: Data?) -> [String: [UInt32]] {
        guard let data else { return [:] }
        return (try? JSONDecoder().decode([String: [UInt32]].self, from: data)) ?? [:]
    }

    private static func mergingReactions(
        _ existing: [String: [UInt32]],
        with incoming: [String: [UInt32]]
    ) -> [String: [UInt32]] {
        var merged = existing
        for (emoji, senders) in incoming {
            var mergedSenders = merged[emoji, default: []]
            for sender in senders where !mergedSenders.contains(sender) {
                mergedSenders.append(sender)
            }
            merged[emoji] = mergedSenders
        }
        return merged
    }

    // MARK: - Targeted Node Customization

    /// Updates only the color and note for a specific node, without overwriting
    /// other fields. Creates the entity if it doesn't exist yet.
    func updateNodeCustomization(nodeId: UInt32, colorHex: String, note: String) {
        let context = persistenceController.newBackgroundContext()
        context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHNodeEntity")
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "nodeNum == %lld", Int64(nodeId))

            let existing = try? context.fetch(request).first
            let object = existing
                ?? NSEntityDescription.insertNewObject(forEntityName: "MHNodeEntity", into: context)

            // Ensure nodeNum is set for new entities
            if (object.value(forKey: "nodeNum") as? Int64 ?? 0) == 0 {
                object.setValue(Int64(nodeId), forKey: "nodeNum")
                object.setValue(String(format: "!%08x", nodeId), forKey: "nodeId")
                object.setValue(false, forKey: "isInNodeDatabase")
            }
            object.setValue(colorHex, forKey: "colorHex")
            object.setValue(note, forKey: "note")

            self.save(context: context, label: "node-customization")
        }
    }

    /// Updates only the pin state for a specific node.
    func updateNodePinState(nodeId: UInt32, isPinned: Bool) {
        let context = persistenceController.newBackgroundContext()
        context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHNodeEntity")
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "nodeNum == %lld", Int64(nodeId))

            let existing = try? context.fetch(request).first
            let object = existing
                ?? NSEntityDescription.insertNewObject(forEntityName: "MHNodeEntity", into: context)

            if (object.value(forKey: "nodeNum") as? Int64 ?? 0) == 0 {
                object.setValue(Int64(nodeId), forKey: "nodeNum")
                object.setValue(String(format: "!%08x", nodeId), forKey: "nodeId")
                object.setValue(false, forKey: "isInNodeDatabase")
            }
            object.setValue(isPinned, forKey: "isPinned")

            self.save(context: context, label: "node-pin")
        }
    }

    /// Persists the most recent successful route length without replacing node metadata.
    func updateNodeTracerouteHopCount(nodeId: UInt32, hopCount: Int) {
        let context = persistenceController.newBackgroundContext()
        context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "MHNodeEntity")
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "nodeNum == %lld", Int64(nodeId))

            let existing = try? context.fetch(request).first
            let object = existing
                ?? NSEntityDescription.insertNewObject(forEntityName: "MHNodeEntity", into: context)

            if (object.value(forKey: "nodeNum") as? Int64 ?? 0) == 0 {
                object.setValue(Int64(nodeId), forKey: "nodeNum")
                object.setValue(String(format: "!%08x", nodeId), forKey: "nodeId")
                object.setValue(false, forKey: "isInNodeDatabase")
            }
            object.setValue(Int32(clamping: hopCount), forKey: "lastTracerouteHopCount")
            self.save(context: context, label: "node-traceroute-hop-count")
        }
    }

    // MARK: - Robust PacketId Deduplication

    /// Checks whether a message with the given packetId already exists.
    func messageExists(packetId: UInt32) -> Bool {
        guard packetId != 0 else { return false }
        let context = persistenceController.container.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
        request.fetchLimit = 1
        request.predicate = NSPredicate(format: "packetId == %lld", Int64(packetId))
        return (try? context.count(for: request)) ?? 0 > 0
    }

    /// Context-aware existence check for callers that have the complete mesh
    /// identity. Prefer this overload to the legacy packet-only query.
    func messageExists(
        packetId: UInt32,
        senderId: UInt32,
        context storageContext: MessageStorageContext
    ) -> Bool {
        guard packetId != 0, senderId != 0 else { return false }
        let probe = MessageItem(
            packetId: packetId,
            time: "",
            from: "",
            fromId: senderId,
            toId: 0,
            message: "",
            channelIndex: 0,
            channelName: ""
        )
        let persistenceKey = probe.persistenceKey(in: storageContext)
        let context = persistenceController.container.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "MHMessageEntity")
        request.fetchLimit = 1
        request.predicate = NSPredicate(format: "persistenceKey == %@", persistenceKey)
        return (try? context.count(for: request)) ?? 0 > 0
    }
}
