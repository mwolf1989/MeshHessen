import Foundation
import SwiftUI

/// Central application state — injected as environment object
@Observable
@MainActor
final class AppState {
    // MARK: - Connection
    var connectionState: ConnectionState = .disconnected
    var protocolReady: Bool = false {
        didSet { if protocolReady != oldValue { onProtocolReadyChanged?(protocolReady) } }
    }
    var protocolStatusMessage: String?
    var myNodeInfo: MyNodeInfo?

    // MARK: - Nodes
    var nodes: [UInt32: NodeInfo] = [:] {
        didSet { if !isBatchingNodeUpdates { recomputeFilteredNodes() } }
    }
    var nodeFilter: String = "" {
        didSet { recomputeFilteredNodes() }
    }

    private(set) var filteredNodes: [NodeInfo] = []

    @ObservationIgnored
    private var isBatchingNodeUpdates = false

    /// Runs `updates` and sorts the visible node list once afterwards. Restoring a
    /// large node database would otherwise sort the list for every single node.
    func batchNodeUpdates(_ updates: () -> Void) {
        guard !isBatchingNodeUpdates else { return updates() }
        isBatchingNodeUpdates = true
        defer {
            isBatchingNodeUpdates = false
            recomputeFilteredNodes()
        }
        updates()
    }

    /// Called once for every node inserted by `upsertNode` (not for merges).
    /// The coordinator uses it to apply the restored link memory to nodes that
    /// appear later in the session.
    @ObservationIgnored
    var onNodeInserted: ((NodeInfo) -> Void)?

    /// Called when the session becomes ready or stops being it.
    @ObservationIgnored
    var onProtocolReadyChanged: ((Bool) -> Void)?

    private func recomputeFilteredNodes() {
        let sorted = nodes.values.sorted { $0.name.lowercased() < $1.name.lowercased() }
        guard !nodeFilter.isEmpty else { filteredNodes = sorted; return }
        let q = nodeFilter.lowercased()
        filteredNodes = sorted.filter {
            $0.name.lowercased().contains(q) ||
            $0.shortName.lowercased().contains(q) ||
            $0.nodeId.lowercased().contains(q) ||
            $0.note.lowercased().contains(q) ||
            $0.roleLabel.lowercased().contains(q)
        }
    }

    // MARK: - Channels
    var channels: [ChannelInfo] = []

    // MARK: - Messages per channel (index → messages)
    var channelMessages: [Int: [MessageItem]] = [:]
    var allMessages: [MessageItem] = []   // unified feed

    /// Persistence hook installed by AppCoordinator. Keeping the callback on
    /// state avoids coupling this UI model directly to CoreData while allowing
    /// reaction mutations to be stored immediately.
    @ObservationIgnored
    var onMessageMutation: ((MessageItem, MessageStorageContext) -> Void)?

    /// Number of unread messages per channel index.
    /// Only incremented for incoming messages (not from self) while that channel is not active.
    var channelUnreadCounts: [Int: Int] = [:]

    /// True while the "All Channels" feed is on screen: it shows every channel, so
    /// none of them collects unread messages.
    @ObservationIgnored
    var isAllChannelsFeedVisible = false

    var totalChannelUnread: Int { channelUnreadCounts.values.reduce(0, +) }

    // MARK: - Direct Messages
    var dmConversations: [UInt32: DirectMessageConversation] = [:]
    var dmUnreadCount: Int {
        dmConversations.values.filter { $0.hasUnread }.count
    }

    /// Unread messages per DM partner since the conversation last became unread.
    /// Only meaningful while `hasUnread` is true; reset when it turns true again.
    var dmUnreadCounts: [UInt32: Int] = [:]

    /// Messages that brought a hidden chat back, per partner. They get a green ring until
    /// the conversation has been open for a few seconds; while a partner has any, its
    /// newer messages join them (Windows `_dmNewSince` / `HighlightFresh`).
    var freshDirectMessageIds: [UInt32: Set<UUID>] = [:]

    func markFreshDirectMessage(_ messageId: UUID, partner: UInt32) {
        freshDirectMessageIds[partner, default: []].insert(messageId)
    }

    func hasFreshDirectMessages(for partner: UInt32) -> Bool {
        !(freshDirectMessageIds[partner]?.isEmpty ?? true)
    }

    func isFreshDirectMessage(_ messageId: UUID, partner: UInt32) -> Bool {
        freshDirectMessageIds[partner]?.contains(messageId) ?? false
    }

    /// One-shot request to scroll to and highlight a message (jump to a quoted message in
    /// another list); consumed by the chat view whose list holds it.
    var messageJumpRequest: UUID?

    /// Unread count for the sidebar badge: nil when read, 0 when unread but the
    /// count is unknown (e.g. restored from storage).
    func dmUnreadBadgeCount(for nodeId: UInt32) -> Int? {
        guard dmConversations[nodeId]?.hasUnread == true else { return nil }
        return dmUnreadCounts[nodeId] ?? 0
    }

    // MARK: - Messages sidebar
    /// DM partner currently shown inline in the Messages tab (nil when a channel view is shown).
    var activeInlineDMNodeId: UInt32?
    /// One-shot request for the Messages sidebar to select an entry; consumed by the sidebar.
    var messagesSidebarRequest: MessagesSidebarSelection?

    // MARK: - Alert Bell
    var activeAlertBell: MessageItem?
    var showAlertBell: Bool = false

    // MARK: - Funk-Echo
    /// Requests from other stations since the journal was last opened.
    var requestEchoUnread: Int = 0
    /// Most recent fresh request; views observe it to pulse the indicator, show the popover,
    /// post a notification and ping the radar. Backlog requests never set it.
    var lastRequestEcho: RequestEchoEvent?
    /// Bumped for every journaled request (fresh or backlog); the journal reloads on it.
    var requestEchoJournalRevision: Int = 0

    /// `announce` = fresh request (see `RequestEchoClassifier.isFreshRequest`); a backlog
    /// request only counts as unread and refreshes the journal.
    func registerRequestEcho(_ event: RequestEchoEvent, announce: Bool) {
        requestEchoUnread += 1
        requestEchoJournalRevision &+= 1
        if announce {
            lastRequestEcho = event
        }
    }

    // MARK: - Map
    var showMap: Bool = false
    /// Set to a node ID to have MapView center on that node's position.
    var mapFocusNodeId: UInt32?
    /// One-shot request from another view to toggle a node's position track.
    var mapPathToggleNodeId: UInt32?
    /// The map is in its own window right now (in memory only). While true the Map tab shows a
    /// placeholder instead of a `MapView`, so there is never more than one live map.
    var mapDetached = false

    // MARK: - DM Window Target
    /// Set before opening the DM window to auto-select a conversation.
    var dmTargetNodeId: UInt32?

    /// Ensures a DM conversation exists for the given node, creating one if needed.
    @discardableResult
    func ensureDMConversation(for nodeId: UInt32) -> DirectMessageConversation {
        if let existing = dmConversations[nodeId] { return existing }
        let name = nodes[nodeId]?.name ?? NodeInfo.placeholderName(for: nodeId)
        let color = nodes[nodeId]?.colorHex ?? ""
        let conv = DirectMessageConversation(nodeId: nodeId, nodeName: name, colorHex: color)
        dmConversations[nodeId] = conv
        return conv
    }

    // MARK: - Active tab
    var selectedTab: MainTab = .messages
    var selectedChannelIndex: Int = 0

    // MARK: - Debug log
    struct DebugLine: Identifiable {
        let id: Int
        let text: String
    }
    var debugLines: [DebugLine] = []
    private var debugLineCounter: Int = 0
    let maxDebugLines = 10_000

    func appendDebugLine(_ line: String) {
        debugLineCounter += 1
        debugLines.append(DebugLine(id: debugLineCounter, text: line))
        if debugLines.count > maxDebugLines {
            debugLines.removeFirst(debugLines.count - maxDebugLines)
        }
    }

    // MARK: - Message helpers

    /// `isKnownNew` skips the search for a stored copy; pass it only when the caller
    /// has already ruled out a duplicate.
    func appendMessage(_ incomingMessage: MessageItem, markUnread: Bool = true, isKnownNew: Bool = false) {
        let msg = incomingMessage.normalizingUnknownChannel()
        let storageContext = MessageStorageContext.channel(msg.channelIndex)
        let persistenceKey = msg.persistenceKey(in: storageContext)
        if !isKnownNew, let existingIdx = allMessages.firstIndex(where: {
            $0.persistenceKey(in: .channel($0.channelIndex)) == persistenceKey
        }) {
            let merged = mergeMessage(existing: allMessages[existingIdx], incoming: msg)
            allMessages[existingIdx] = merged

            let existingChannel = merged.channelIndex
            if let channelIdx = channelMessages[existingChannel]?.firstIndex(where: {
                $0.persistenceKey(in: .channel(existingChannel)) == persistenceKey
            }) {
                channelMessages[existingChannel]?[channelIdx] = merged
            }
            return
        }

        // Backlog replayed after a reconnect carries older radio times: keep the lists sorted.
        allMessages.insert(msg, at: MessageItem.insertionIndex(for: msg, in: allMessages))
        if msg.hasKnownChannel {
            // Only the index is kept: a copy of the list held here would be duplicated by the insert.
            let index = MessageItem.insertionIndex(for: msg, in: channelMessages[msg.channelIndex] ?? [])
            channelMessages[msg.channelIndex, default: []].insert(msg, at: index)
        }

        // Increment unread counter for incoming messages that arrive in an inactive channel
        let isOwn = msg.fromId != 0 && msg.fromId == myNodeInfo?.nodeId
        let isActive = selectedTab == .messages
            && activeInlineDMNodeId == nil
            && (msg.channelIndex == selectedChannelIndex || isAllChannelsFeedVisible)
        if markUnread && !isOwn && !isActive {
            channelUnreadCounts[msg.channelIndex, default: 0] += 1
        }
    }

    /// Adds a persisted channel page without duplicating live or previously hydrated
    /// messages, and returns the messages that were not loaded yet.
    @discardableResult
    func prependChannelMessages(_ messages: [MessageItem], channelIndex: Int) -> [MessageItem] {
        let knownMessages = messages
            .map { $0.normalizingUnknownChannel() }
            .filter { $0.hasKnownChannel && $0.channelIndex == channelIndex }
        guard !knownMessages.isEmpty else { return [] }

        let context = MessageStorageContext.channel(channelIndex)
        let existingKeys = Set(
            (channelMessages[channelIndex] ?? []).map { $0.persistenceKey(in: context) }
        )
        let uniqueOlder = knownMessages.filter {
            !existingKeys.contains($0.persistenceKey(in: context))
        }
        guard !uniqueOlder.isEmpty else { return [] }

        channelMessages[channelIndex] = MessageItem.merge(
            stored: uniqueOlder,
            into: channelMessages[channelIndex] ?? []
        )
        let allKeys = Set(allMessages.map {
            $0.persistenceKey(in: .channel($0.channelIndex))
        })
        allMessages.append(contentsOf: uniqueOlder.filter {
            !allKeys.contains($0.persistenceKey(in: context))
        })
        allMessages.sort { $0.createdAt < $1.createdAt }
        return uniqueOlder
    }

    /// Adds a persisted direct-message page to the selected partner, and returns the
    /// messages that were not loaded yet.
    @discardableResult
    func prependDirectMessages(_ messages: [MessageItem], partnerNodeId: UInt32) -> [MessageItem] {
        let conversation = ensureDMConversation(for: partnerNodeId)
        let context = MessageStorageContext.directMessage(partnerNodeId: partnerNodeId)
        let existingKeys = Set(conversation.messages.map { $0.persistenceKey(in: context) })
        let uniqueOlder = messages.filter { !existingKeys.contains($0.persistenceKey(in: context)) }
        guard !uniqueOlder.isEmpty else { return [] }
        conversation.messages = MessageItem.merge(stored: uniqueOlder, into: conversation.messages)
        return uniqueOlder
    }

    /// Mark all messages in `index` as read.
    func clearChannelUnread(_ index: Int) {
        channelUnreadCounts[index] = 0
    }

    /// Remove all in-memory messages for a given channel.
    func clearChannelMessages(_ index: Int) {
        channelMessages[index]?.removeAll()
        allMessages.removeAll { $0.channelIndex == index }
        channelUnreadCounts[index] = 0
    }

    /// Removes only channel messages older than `cutoff`, keeping the live
    /// in-memory view consistent with a scoped persistence deletion.
    func clearChannelMessages(_ index: Int, olderThan cutoff: Date) {
        channelMessages[index]?.removeAll { $0.createdAt < cutoff }
        allMessages.removeAll { $0.channelIndex == index && $0.createdAt < cutoff }
    }

    /// Remove all in-memory messages for a DM conversation.
    func clearDMMessages(for nodeId: UInt32) {
        dmConversations[nodeId]?.messages.removeAll()
    }

    func clearDMMessages(for nodeId: UInt32, olderThan cutoff: Date) {
        dmConversations[nodeId]?.messages.removeAll { $0.createdAt < cutoff }
    }

    func addOrUpdateDM(
        _ msg: MessageItem,
        myNodeId: UInt32,
        partnerNodeId: UInt32? = nil,
        markUnread: Bool = true,
        isKnownNew: Bool = false
    ) {
        let partnerId = partnerNodeId ?? (msg.fromId == myNodeId ? msg.toId : msg.fromId)
        let partnerName = nodes[partnerId]?.name ?? msg.from
        let colorHex = nodes[partnerId]?.colorHex ?? ""
        let storageContext = MessageStorageContext.directMessage(partnerNodeId: partnerId)
        let persistenceKey = msg.persistenceKey(in: storageContext)

        if dmConversations[partnerId] == nil {
            dmConversations[partnerId] = DirectMessageConversation(
                nodeId: partnerId, nodeName: partnerName, colorHex: colorHex
            )
        }
        var isNewMessage = false
        if !isKnownNew, let existing = dmConversations[partnerId]?.messages.firstIndex(where: {
            $0.persistenceKey(in: storageContext) == persistenceKey
        }) {
            if let current = dmConversations[partnerId]?.messages[existing] {
                dmConversations[partnerId]?.messages[existing] = mergeMessage(existing: current, incoming: msg)
            }
        } else if let conversation = dmConversations[partnerId] {
            conversation.messages.insert(
                msg,
                at: MessageItem.insertionIndex(for: msg, in: conversation.messages)
            )
            isNewMessage = true
        }
        // Only mark unread for incoming messages, not our own, and not while
        // the conversation is open inline in the Messages tab.
        let isShownInline = selectedTab == .messages && activeInlineDMNodeId == partnerId
        if markUnread && msg.fromId != myNodeId && !isShownInline,
           let conversation = dmConversations[partnerId] {
            if !conversation.hasUnread { dmUnreadCounts[partnerId] = 0 }
            conversation.hasUnread = true
            if isNewMessage { dmUnreadCounts[partnerId, default: 0] += 1 }
        }
    }

    /// Look up a message by its packet ID, searching channel messages first, then DMs.
    func findMessageByPacketId(
        _ packetId: UInt32,
        context: MessageStorageContext? = nil
    ) -> MessageItem? {
        if let msg = allMessages.first(where: {
            $0.packetId == packetId && (context == nil || context == .channel($0.channelIndex))
        }) {
            return msg
        }
        for conv in dmConversations.values where context == nil || context == .directMessage(partnerNodeId: conv.id) {
            if let msg = conv.messages.first(where: { $0.packetId == packetId }) {
                return msg
            }
        }
        return nil
    }

    func addReaction(
        emoji: String,
        from senderId: UInt32,
        toPacketId: UInt32,
        context: MessageStorageContext? = nil
    ) {
        if let allIdx = allMessages.firstIndex(where: {
            $0.packetId == toPacketId && (context == nil || context == .channel($0.channelIndex))
        }) {
            allMessages[allIdx].addReaction(emoji: emoji, from: senderId)
            let channelIndex = allMessages[allIdx].channelIndex
            if let channelMsgIdx = channelMessages[channelIndex]?.firstIndex(where: {
                $0.persistenceKey(in: .channel(channelIndex))
                    == allMessages[allIdx].persistenceKey(in: .channel(channelIndex))
            }) {
                channelMessages[channelIndex]?[channelMsgIdx].addReaction(emoji: emoji, from: senderId)
            }
            onMessageMutation?(allMessages[allIdx], .channel(channelIndex))
        }
        for key in dmConversations.keys where context == nil || context == .directMessage(partnerNodeId: key) {
            guard let msgIdx = dmConversations[key]?.messages.firstIndex(where: { $0.packetId == toPacketId }) else { continue }
            dmConversations[key]?.messages[msgIdx].addReaction(emoji: emoji, from: senderId)
            if let message = dmConversations[key]?.messages[msgIdx] {
                onMessageMutation?(message, .directMessage(partnerNodeId: key))
            }
        }
    }

    func updateDeliveryState(
        requestId: UInt32,
        state: MessageDeliveryState,
        context: MessageStorageContext? = nil,
        ackProof: AckProof = .absent
    ) {
        if let allIdx = allMessages.firstIndex(where: {
            $0.packetId == requestId && (context == nil || context == .channel($0.channelIndex))
        }) {
            let mergedState = allMessages[allIdx].deliveryState.merging(state)
            allMessages[allIdx].deliveryState = mergedState
            let mergedProof = Self.mergedAckProof(allMessages[allIdx].ackProof, incoming: ackProof, state: state)
            allMessages[allIdx].ackProof = mergedProof
            let channelIndex = allMessages[allIdx].channelIndex
            if let channelMessageIndex = channelMessages[channelIndex]?.firstIndex(where: { $0.packetId == requestId }) {
                channelMessages[channelIndex]?[channelMessageIndex].deliveryState = mergedState
                channelMessages[channelIndex]?[channelMessageIndex].ackProof = mergedProof
            }
        }

        for key in dmConversations.keys where context == nil || context == .directMessage(partnerNodeId: key) {
            guard let msgIndex = dmConversations[key]?.messages.firstIndex(where: { $0.packetId == requestId }) else {
                continue
            }
            let currentState = dmConversations[key]?.messages[msgIndex].deliveryState ?? .none
            dmConversations[key]?.messages[msgIndex].deliveryState = currentState.merging(state)
            let currentProof = dmConversations[key]?.messages[msgIndex].ackProof ?? .absent
            dmConversations[key]?.messages[msgIndex].ackProof = Self.mergedAckProof(
                currentProof,
                incoming: ackProof,
                state: state
            )
        }
    }

    /// Whether messages on this channel slot carry an AEAD authentication tag, which
    /// shortens the text that fits (`TextMessageBudget`).
    func channelUsesAead(_ channelIndex: Int) -> Bool {
        channels.first { $0.id == channelIndex }?.useAead ?? false
    }

    /// Our own message with this packet id (packet ids are not unique across senders).
    func findOwnMessage(packetId: UInt32, myNodeId: UInt32) -> MessageItem? {
        if let message = allMessages.first(where: { $0.packetId == packetId && $0.fromId == myNodeId }) {
            return message
        }
        for conversation in dmConversations.values {
            if let message = conversation.messages.first(where: { $0.packetId == packetId && $0.fromId == myNodeId }) {
                return message
            }
        }
        return nil
    }

    /// Applies a routing ACK/NAK to our own message in every in-memory copy
    /// (`MessageItem.applyDelivery`), keeping the `mergedAckProof` rule.
    func applyDelivery(
        requestId: UInt32,
        event: DeliveryEvent,
        myNodeId: UInt32,
        context: MessageStorageContext? = nil,
        ackProof: AckProof = .absent
    ) {
        let proofState: MessageDeliveryState = event.isAck ? .acknowledged : .none
        func apply(_ message: inout MessageItem) {
            message.applyDelivery(event, myNodeId: myNodeId)
            message.ackProof = Self.mergedAckProof(message.ackProof, incoming: ackProof, state: proofState)
        }
        let isOwn: (MessageItem) -> Bool = { $0.packetId == requestId && $0.fromId == myNodeId }

        if let allIdx = allMessages.firstIndex(where: {
            isOwn($0) && (context == nil || context == .channel($0.channelIndex))
        }) {
            apply(&allMessages[allIdx])
            let channelIndex = allMessages[allIdx].channelIndex
            if let channelMessageIndex = channelMessages[channelIndex]?.firstIndex(where: isOwn) {
                apply(&channelMessages[channelIndex]![channelMessageIndex])
            }
        }

        for key in dmConversations.keys where context == nil || context == .directMessage(partnerNodeId: key) {
            guard let msgIndex = dmConversations[key]?.messages.firstIndex(where: isOwn) else { continue }
            apply(&dmConversations[key]!.messages[msgIndex])
        }
    }

    /// Only an acknowledgement carries a proof verdict, and an absent verdict
    /// from a duplicate ACK never erases a verdict already recorded. A valid proof is
    /// final: a forged copy that follows must not taint the genuine receipt.
    nonisolated static func mergedAckProof(_ current: AckProof, incoming: AckProof, state: MessageDeliveryState) -> AckProof {
        guard state == .acknowledged, incoming != .absent, current != .valid else { return current }
        return incoming
    }

    private func mergeMessage(existing: MessageItem, incoming: MessageItem) -> MessageItem {
        // A late encrypted copy of an already readable message must not turn it
        // back into a placeholder.
        if incoming.isEncrypted, !existing.isEncrypted, !existing.message.isEmpty {
            return existing
        }
        var merged = existing
        merged.cipher = incoming.cipher

        if !incoming.message.isEmpty { merged.message = incoming.message }
        if !incoming.from.isEmpty { merged.from = incoming.from }
        if !incoming.channelName.isEmpty { merged.channelName = incoming.channelName }
        if !incoming.senderShortName.isEmpty { merged.senderShortName = incoming.senderShortName }
        if !incoming.senderColorHex.isEmpty { merged.senderColorHex = incoming.senderColorHex }
        if !incoming.senderNote.isEmpty { merged.senderNote = incoming.senderNote }
        if let replyToPacketId = incoming.replyToPacketId {
            merged.replyToPacketId = replyToPacketId
        }

        merged.time = incoming.time
        merged.fromId = incoming.fromId
        merged.toId = incoming.toId
        merged.channelIndex = incoming.channelIndex
        merged.isEncrypted = incoming.isEncrypted
        merged.isViaMqtt = incoming.isViaMqtt
        merged.hasAlertBell = incoming.hasAlertBell
        if let hopCount = incoming.hopCount { merged.hopCount = hopCount }
        if let receivedSnr = incoming.receivedSnr { merged.receivedSnr = receivedSnr }
        if let receivedRssi = incoming.receivedRssi { merged.receivedRssi = receivedRssi }
        if let isPki = incoming.isPki { merged.isPki = isPki }
        // A verified signature is never taken back by an unsigned copy.
        if incoming.isSigned { merged.isSigned = true }
        if incoming.isAutomated { merged.isAutomated = true }

        if incoming.deliveryState != .none {
            merged.deliveryState = incoming.deliveryState
        }
        if incoming.ackProof != .absent {
            merged.ackProof = incoming.ackProof
        }

        for (emoji, senders) in incoming.reactionsByEmoji {
            for senderId in senders {
                merged.addReaction(emoji: emoji, from: senderId)
            }
        }

        if incoming.createdAt < merged.createdAt {
            merged.createdAt = incoming.createdAt
        }

        return merged
    }

    // MARK: - Node helpers

    func node(forId id: UInt32) -> NodeInfo? { nodes[id] }

    /// Name an @mention of `id` is shown with; nil for unknown nodes and placeholder
    /// names, which keep the raw `@!xxxxxxxx` token (Windows `ResolveNodeName`).
    func mentionName(for id: UInt32) -> String? {
        if let name = nodes[id]?.name, !NodeInfo.isPlaceholderName(name, for: id) {
            return name
        }
        if let myNode = myNodeInfo, myNode.nodeId == id {
            let name = NodeInfo.resolvedName(id: id, shortName: myNode.shortName, longName: myNode.longName)
            return NodeInfo.isPlaceholderName(name, for: id) ? nil : name
        }
        return nil
    }

    /// Merges `info` into the known node with the same id, or inserts it.
    ///
    /// Partial updates (e.g. a NodeInfo broadcast, which never carries a
    /// position) must not erase what is already known: coordinates are never
    /// cleared or replaced by the 0/0 "no fix" value, `lastHeard` only moves forward, and
    /// NodeDB-only flags (`isFavorite`, `isIgnored`, `isKeyManuallyVerified`, `isOwnNode`,
    /// `viaMqtt`) are only taken from device NodeDB snapshots (`refreshNodeDatabaseFlags`).
    func upsertNode(_ info: NodeInfo, refreshNodeDatabaseFlags: Bool = false) {
        let previousName = nodes[info.id]?.name
        defer {
            if previousName.map({ NodeInfo.isPlaceholderName($0, for: info.id) }) ?? true {
                applyResolvedSenderName(for: info.id)
            }
        }
        if let existing = nodes[info.id] {
            // Names come only from a real user record: a NodeDB row known by id
            // only or a User packet with empty names must not blank a known name.
            if Self.hasRealUserNames(info) {
                existing.shortName = info.shortName
                existing.longName = info.longName
                existing.name = info.name
            }
            if info.snr != "-"       { existing.snr = info.snr; existing.snrFloat = info.snrFloat }
            if info.lastSeen != "-", info.lastHeard > existing.lastHeard {
                existing.lastSeen = info.lastSeen
                existing.lastHeard = info.lastHeard
            }
            if info.batteryLevel > 0 { existing.batteryLevel = info.batteryLevel }
            if info.rssi != "-"      { existing.rssi = info.rssi; existing.rssiInt = info.rssiInt }
            if !Self.isNoFixPosition(info) {
                if let lat = info.latitude  { existing.latitude = lat }
                if let lon = info.longitude { existing.longitude = lon }
                if let alt = info.altitude  { existing.altitude = alt }
            }
            if !info.hardwareModel.isEmpty,
               info.hardwareModel != "Unknown" || existing.hardwareModel.isEmpty {
                existing.hardwareModel = info.hardwareModel
            }
            if !info.role.isEmpty {
                existing.role = info.role
                existing.isInfrastructure = info.isInfrastructure
            }
            if !info.publicKey.isEmpty {
                // The device drops the "verified" flag together with the old key.
                if !existing.publicKey.isEmpty, existing.publicKey != info.publicKey {
                    existing.isKeyManuallyVerified = false
                }
                existing.publicKey = info.publicKey
            }
            // A signer stays one: a signed packet seen live is not forgotten because
            // a later NodeDB row has not caught up yet (Windows `MergeNode`).
            if info.signsPackets { existing.signsPackets = true }
            if refreshNodeDatabaseFlags {
                existing.isFavorite = info.isFavorite
                existing.isIgnored = info.isIgnored
                existing.isKeyManuallyVerified = info.isKeyManuallyVerified
                existing.isOwnNode = info.isOwnNode
                existing.viaMqtt = info.viaMqtt
                existing.heardOnCurrentLora = info.heardOnCurrentLora
                // A snapshot without hop information keeps the live count.
                if let hopsAway = info.hopsAway { existing.hopsAway = hopsAway }
            }
            // Preserve pin state from existing node (don't overwrite with incoming data)
            if info.isPinned { existing.isPinned = info.isPinned }
            if info.lastTracerouteHopCount > 0 {
                existing.lastTracerouteHopCount = info.lastTracerouteHopCount
            }
        } else {
            if Self.isNoFixPosition(info) {
                info.latitude = nil
                info.longitude = nil
            }
            nodes[info.id] = info
            onNodeInserted?(info)
        }
        // Recalculate distance if we have own position and node GPS
        recalculateDistance(for: info.id)
    }

    static func hasRealUserNames(_ info: NodeInfo) -> Bool {
        !info.shortName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !info.longName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Replaces placeholder sender names ("Meshtastic abcd", "!xxxxxxxx") of
    /// existing messages and the DM conversation title once the node's real
    /// name is known. Only display-name strings change.
    private func applyResolvedSenderName(for nodeId: UInt32) {
        guard let name = nodes[nodeId]?.name, !NodeInfo.isPlaceholderName(name, for: nodeId) else { return }
        let needsRename: (MessageItem) -> Bool = {
            $0.fromId == nodeId && NodeInfo.isPlaceholderName($0.from, for: nodeId)
        }

        if allMessages.contains(where: needsRename) {
            for index in allMessages.indices where needsRename(allMessages[index]) {
                allMessages[index].from = name
            }
        }
        for (channelIndex, messages) in channelMessages where messages.contains(where: needsRename) {
            channelMessages[channelIndex] = messages.map {
                guard needsRename($0) else { return $0 }
                var renamed = $0
                renamed.from = name
                return renamed
            }
        }
        if let conversation = dmConversations[nodeId] {
            if NodeInfo.isPlaceholderName(conversation.nodeName, for: nodeId) {
                conversation.nodeName = name
            }
            if conversation.messages.contains(where: needsRename) {
                for index in conversation.messages.indices where needsRename(conversation.messages[index]) {
                    conversation.messages[index].from = name
                }
            }
        }
    }

    /// Latitude and longitude both `0` is the firmware's "no fix" value, not a position.
    private static func isNoFixPosition(_ node: NodeInfo) -> Bool {
        node.latitude == 0 && node.longitude == 0
    }

    func recalculateDistance(for nodeId: UInt32) {
        // A new position of the connected node moves "here" when it is the source of it.
        if nodeId == myNodeInfo?.nodeId,
           SettingsService.shared.ownPositionFromNode || !SettingsService.shared.hasExplicitOwnPosition {
            recalculateAllDistances()
            return
        }
        recalculateSingleDistance(for: nodeId)
    }

    private func recalculateSingleDistance(for nodeId: UInt32) {
        guard let node = nodes[nodeId],
              let nLat = node.latitude, let nLon = node.longitude
        else { return }

        guard let myCoordinate = effectiveOwnCoordinate() else {
            node.distanceMeters = 0
            node.distance = "-"
            return
        }
        let myLat = myCoordinate.latitude
        let myLon = myCoordinate.longitude

        // Haversine
        let R = 6371000.0
        let dLat = (nLat - myLat) * .pi / 180
        let dLon = (nLon - myLon) * .pi / 180
        let a = sin(dLat/2) * sin(dLat/2)
             + cos(myLat * .pi/180) * cos(nLat * .pi/180)
             * sin(dLon/2) * sin(dLon/2)
        let c = 2 * atan2(sqrt(a), sqrt(1-a))
        let dist = R * c

        node.distanceMeters = dist
        if dist < 1000 {
            node.distance = String(format: "%.0f m", dist)
        } else {
            node.distance = String(format: "%.1f km", dist / 1000)
        }
    }

    func effectiveOwnCoordinate() -> (latitude: Double, longitude: Double)? {
        let settings = SettingsService.shared
        let nodePosition: (Double, Double)? = myNodeInfo.flatMap { nodes[$0.nodeId] }.flatMap { node in
            guard let latitude = node.latitude, let longitude = node.longitude else { return nil }
            return (latitude, longitude)
        }
        return Self.resolveOwnCoordinate(
            fromNode: settings.ownPositionFromNode,
            explicit: settings.hasExplicitOwnPosition ? (settings.myLatitude, settings.myLongitude) : nil,
            node: nodePosition
        )
    }

    /// "Here": with `fromNode` the connected node's position wins while it reports one (exact
    /// 0/0 is the firmware's "no fix"), else the position set in the client. Without it the
    /// client position wins and the node's position is the fallback.
    nonisolated static func resolveOwnCoordinate(
        fromNode: Bool,
        explicit: (Double, Double)?,
        node: (Double, Double)?
    ) -> (latitude: Double, longitude: Double)? {
        if fromNode, let node, node.0 != 0 || node.1 != 0 {
            return (node.0, node.1)
        }
        if let explicit {
            return (explicit.0, explicit.1)
        }
        if !fromNode, let node {
            return (node.0, node.1)
        }
        return nil
    }

    func recalculateAllDistances() {
        for id in nodes.keys { recalculateSingleDistance(for: id) }
    }

    // MARK: - Node renumbering (plan 037)

    /// A node moved to a new number (firmware 2.8: number = crc32(public key)). The
    /// node, its messages, its conversation, unread count and selections follow; the
    /// old number disappears. `NodeInfo.id` is immutable, so the node is rebuilt under
    /// the new number, or folded into the node the new number already has.
    func remapNode(from old: UInt32, to new: UInt32, name: String, isOwn: Bool) {
        guard old != 0, new != 0, old != new else { return }

        if let oldNode = nodes[old] {
            var updated = nodes
            updated.removeValue(forKey: old)
            if let existing = updated[new] {
                Self.carryOver(from: oldNode, into: existing)
            } else {
                updated[new] = Self.renumberedCopy(of: oldNode, to: new)
            }
            nodes = updated
        }
        if isOwn {
            if myNodeInfo?.nodeId == old { myNodeInfo?.nodeId = new }
            nodes[new]?.isOwnNode = true
        }

        let involves: (MessageItem) -> Bool = { $0.fromId == old || $0.toId == old }
        let remapped: (MessageItem) -> MessageItem = { message in
            var message = message
            if message.fromId == old { message.fromId = new }
            if message.toId == old { message.toId = new }
            return message
        }
        if allMessages.contains(where: involves) {
            allMessages = allMessages.map { involves($0) ? remapped($0) : $0 }
        }
        for (index, messages) in channelMessages where messages.contains(where: involves) {
            channelMessages[index] = messages.map { involves($0) ? remapped($0) : $0 }
        }
        for conversation in dmConversations.values where conversation.messages.contains(where: involves) {
            conversation.messages = conversation.messages.map { involves($0) ? remapped($0) : $0 }
        }

        if let oldConversation = dmConversations.removeValue(forKey: old) {
            let unread = dmUnreadCounts.removeValue(forKey: old)
            if let target = dmConversations[new] {
                let context = MessageStorageContext.directMessage(partnerNodeId: new)
                let known = Set(target.messages.map { $0.persistenceKey(in: context) })
                let added = oldConversation.messages.filter { !known.contains($0.persistenceKey(in: context)) }
                if !added.isEmpty {
                    target.messages = (target.messages + added).sorted { $0.createdAt < $1.createdAt }
                }
                if oldConversation.hasUnread { target.hasUnread = true }
                if NodeInfo.isPlaceholderName(target.nodeName, for: new),
                   !NodeInfo.isPlaceholderName(oldConversation.nodeName, for: old) {
                    target.nodeName = oldConversation.nodeName
                }
            } else {
                let title: String
                if !NodeInfo.isPlaceholderName(name, for: new) {
                    title = name
                } else if !NodeInfo.isPlaceholderName(oldConversation.nodeName, for: old) {
                    title = oldConversation.nodeName
                } else {
                    title = NodeInfo.placeholderName(for: new)
                }
                let conversation = DirectMessageConversation(
                    nodeId: new,
                    nodeName: title,
                    colorHex: oldConversation.colorHex
                )
                conversation.messages = oldConversation.messages
                conversation.hasUnread = oldConversation.hasUnread
                dmConversations[new] = conversation
            }
            if let unread { dmUnreadCounts[new, default: 0] += unread }
            if let fresh = freshDirectMessageIds.removeValue(forKey: old) {
                freshDirectMessageIds[new, default: []].formUnion(fresh)
            }
        }

        if activeInlineDMNodeId == old {
            activeInlineDMNodeId = new
            messagesSidebarRequest = .directMessage(new)
        }
        if messagesSidebarRequest == .directMessage(old) { messagesSidebarRequest = .directMessage(new) }
        if dmTargetNodeId == old { dmTargetNodeId = new }
        if mapFocusNodeId == old { mapFocusNodeId = new }

        applyResolvedSenderName(for: new)
        recalculateDistance(for: new)
    }

    /// The node rebuilt under its new number with everything it knows.
    private static func renumberedCopy(of node: NodeInfo, to new: UInt32) -> NodeInfo {
        let copy = NodeInfo(id: new, nodeId: String(format: "!%08x", new), shortName: node.shortName, longName: node.longName)
        if !NodeInfo.isPlaceholderName(node.name, for: node.id) { copy.name = node.name }
        copy.distance = node.distance
        copy.snr = node.snr
        copy.rssi = node.rssi
        copy.lastSeen = node.lastSeen
        copy.latitude = node.latitude
        copy.longitude = node.longitude
        copy.altitude = node.altitude
        copy.groundSpeed = node.groundSpeed
        copy.groundTrack = node.groundTrack
        copy.colorHex = node.colorHex
        copy.note = node.note
        copy.isPinned = node.isPinned
        // Device favourites are per number: the new one is not a favourite until the
        // device says so (the coordinator re-sends set_favorite after the handshake).
        copy.isFavorite = false
        copy.isOwnNode = node.isOwnNode
        copy.lastTracerouteHopCount = node.lastTracerouteHopCount
        copy.status = node.status
        copy.hardwareModel = node.hardwareModel
        copy.firmwareVersion = node.firmwareVersion
        copy.role = node.role
        copy.isInfrastructure = node.isInfrastructure
        copy.lastHeard = node.lastHeard
        copy.snrFloat = node.snrFloat
        copy.rssiInt = node.rssiInt
        copy.batteryLevel = node.batteryLevel
        copy.voltage = node.voltage
        copy.channelUtilization = node.channelUtilization
        copy.airUtilTx = node.airUtilTx
        copy.distanceMeters = node.distanceMeters
        copy.viaMqtt = node.viaMqtt
        copy.publicKey = node.publicKey
        copy.heardOnCurrentLora = node.heardOnCurrentLora
        // The signer flag follows the key holder, which kept its key.
        copy.signsPackets = node.signsPackets
        copy.hopsAway = node.hopsAway
        copy.lastDirectHeard = node.lastDirectHeard
        // Plan 040 link memory is ours and follows the node; `isIgnored` and
        // `isKeyManuallyVerified` belong to the device's row of the old number.
        copy.lastRfAt = node.lastRfAt
        copy.lastRfHops = node.lastRfHops
        copy.lastMqttAt = node.lastMqttAt
        copy.heardUsDirectAt = node.heardUsDirectAt
        copy.heardUsSnr = node.heardUsSnr
        copy.directSnr = node.directSnr
        copy.directRssi = node.directRssi
        copy.temperature = node.temperature
        copy.relativeHumidity = node.relativeHumidity
        copy.barometricPressure = node.barometricPressure
        copy.airQualityIndex = node.airQualityIndex
        copy.pm25 = node.pm25
        copy.pm10 = node.pm10
        copy.powerMetrics = node.powerMetrics
        copy.localStats = node.localStats
        copy.hostMetrics = node.hostMetrics
        copy.healthMetrics = node.healthMetrics
        copy.trafficStats = node.trafficStats
        copy.paxMetrics = node.paxMetrics
        return copy
    }

    /// Both numbers are known at the moment of the move (the device streamed the old
    /// row first): fold into the new node what only the old one knows (Windows
    /// `CarryOverNodeState_NoLock`).
    private static func carryOver(from old: NodeInfo, into target: NodeInfo) {
        if NodeInfo.isPlaceholderName(target.name, for: target.id),
           !NodeInfo.isPlaceholderName(old.name, for: old.id) {
            target.shortName = old.shortName
            target.longName = old.longName
            target.name = old.name
        }
        if target.hardwareModel.isEmpty || target.hardwareModel == "Unknown" { target.hardwareModel = old.hardwareModel }
        if target.role.isEmpty, !old.role.isEmpty {
            target.role = old.role
            target.isInfrastructure = old.isInfrastructure
        }
        if target.latitude == nil || target.longitude == nil, old.latitude != nil, old.longitude != nil {
            target.latitude = old.latitude
            target.longitude = old.longitude
            target.altitude = old.altitude
        }
        if target.batteryLevel == 0 { target.batteryLevel = old.batteryLevel }
        if target.voltage == 0 { target.voltage = old.voltage }
        target.temperature = target.temperature ?? old.temperature
        target.relativeHumidity = target.relativeHumidity ?? old.relativeHumidity
        target.barometricPressure = target.barometricPressure ?? old.barometricPressure
        target.airQualityIndex = target.airQualityIndex ?? old.airQualityIndex
        target.pm25 = target.pm25 ?? old.pm25
        target.pm10 = target.pm10 ?? old.pm10
        target.localStats = target.localStats ?? old.localStats
        target.hostMetrics = target.hostMetrics ?? old.hostMetrics
        target.healthMetrics = target.healthMetrics ?? old.healthMetrics
        target.trafficStats = target.trafficStats ?? old.trafficStats
        target.paxMetrics = target.paxMetrics ?? old.paxMetrics
        if target.powerMetrics.isEmpty { target.powerMetrics = old.powerMetrics }
        if target.status.isEmpty { target.status = old.status }
        if target.publicKey.isEmpty { target.publicKey = old.publicKey }
        if old.signsPackets { target.signsPackets = true }
        if target.colorHex.isEmpty { target.colorHex = old.colorHex }
        if target.note.isEmpty { target.note = old.note }
        if old.isPinned { target.isPinned = true }
        target.hopsAway = target.hopsAway ?? old.hopsAway
        // Our own link memory: whichever contact is more recent.
        if old.lastDirectHeard > target.lastDirectHeard {
            target.lastDirectHeard = old.lastDirectHeard
            target.directSnr = old.directSnr
            target.directRssi = old.directRssi
        }
        func later(_ a: Date?, _ b: Date?) -> Bool { (a ?? .distantPast) > (b ?? .distantPast) }
        if later(old.lastRfAt, target.lastRfAt) {
            target.lastRfAt = old.lastRfAt
            target.lastRfHops = old.lastRfHops
        }
        if later(old.lastMqttAt, target.lastMqttAt) { target.lastMqttAt = old.lastMqttAt }
        if later(old.heardUsDirectAt, target.heardUsDirectAt) {
            target.heardUsDirectAt = old.heardUsDirectAt
            target.heardUsSnr = old.heardUsSnr
        }
        if old.lastHeard > target.lastHeard {
            target.lastHeard = old.lastHeard
            target.lastSeen = old.lastSeen
            target.snr = old.snr
            target.snrFloat = old.snrFloat
            target.rssi = old.rssi
            target.rssiInt = old.rssiInt
        }
    }

    // MARK: - Reset on disconnect

    /// Clears the client-side mirror of the radio's NodeDB while preserving
    /// channels, messages, and conversations.
    func resetNodeDatabaseMirror() {
        nodes.removeAll()
    }

    /// Forgets one node after it was removed from the radio's NodeDB. Messages and
    /// conversations stay; the node comes back when it is heard again.
    func removeNode(_ nodeId: UInt32) {
        nodes.removeValue(forKey: nodeId)
        if mapFocusNodeId == nodeId { mapFocusNodeId = nil }
    }

    /// Resets transient connection state. CoreData-backed data (nodes, channels,
    /// messages) is preserved so it can be rehydrated on reconnect.
    func resetForDisconnect() {
        protocolReady = false
        protocolStatusMessage = nil
        myNodeInfo = nil
        // Keep nodes, channels, and messages — they live in CoreData
        // and will be re-merged on next connect.
        activeAlertBell = nil
        showAlertBell = false
    }

    /// Full reset: clears everything including in-memory caches.
    /// Used after a "Clear All Data" action.
    func resetAll() {
        protocolReady = false
        protocolStatusMessage = nil
        myNodeInfo = nil
        nodes.removeAll()
        channels.removeAll()
        channelMessages.removeAll()
        allMessages.removeAll()
        dmConversations.removeAll()
        dmUnreadCounts.removeAll()
        activeAlertBell = nil
        showAlertBell = false
    }
}

/// An entry of the Messages tab sidebar.
enum MessagesSidebarSelection: Hashable, Sendable {
    case allChannels
    case channel(Int)
    case directMessage(UInt32)

    /// Compact string form for `@SceneStorage` and notification user info.
    var storageValue: String {
        switch self {
        case .allChannels: return "all"
        case .channel(let index): return "ch:\(index)"
        case .directMessage(let nodeId): return "dm:\(nodeId)"
        }
    }

    init?(storageValue: String) {
        if storageValue == "all" {
            self = .allChannels
        } else if storageValue.hasPrefix("ch:"), let index = Int(storageValue.dropFirst(3)) {
            self = .channel(index)
        } else if storageValue.hasPrefix("dm:"), let nodeId = UInt32(storageValue.dropFirst(3)) {
            self = .directMessage(nodeId)
        } else {
            return nil
        }
    }
}

enum MainTab: String, CaseIterable, Identifiable {
    case messages  = "Messages"
    case nodes     = "Nodes"
    case channels  = "Channels"
    case map       = "Map"
    case debug     = "Debug"
    case info      = "Info"

    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .messages: return "Messages"
        case .nodes:    return "Nodes"
        case .channels: return "Channels"
        case .map:      return "Map"
        case .debug:    return "Debug"
        case .info:     return "Info"
        }
    }

    var icon: String {
        switch self {
        case .messages: return "envelope"
        case .nodes:    return "wifi"
        case .channels: return "antenna.radiowaves.left.and.right"
        case .map:      return "map"
        case .debug:    return "ladybug"
        case .info:     return "info.circle"
        }
    }
}
