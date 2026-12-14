import Foundation
import Testing
@testable import MeshHessen

/// Hide / delete chat in the DM sidebar (Windows PR #110) and the rx_time gate that keeps
/// a hidden chat hidden against reconnect replays.
@MainActor
@Suite("Hidden chats")
struct HiddenChatTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let hiddenAt = now.addingTimeInterval(-3_600)

    private func settings() -> (SettingsService, () -> Void) {
        let suite = "HiddenChatTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (SettingsService(defaults: defaults), { defaults.removePersistentDomain(forName: suite) })
    }

    // MARK: - Policy

    @Test("The policy table")
    func policy() {
        let hiddenAt = Self.hiddenAt
        let now = Self.now
        let after = UInt32(hiddenAt.timeIntervalSince1970 + 60)
        let before = UInt32(hiddenAt.timeIntervalSince1970 - 60)
        let decide = { (hidden: Date?, rx: UInt32, stored: Bool) in
            HiddenChatPolicy.decide(hiddenAt: hidden, rxTime: rx, alreadyStored: stored, now: now)
        }
        #expect(decide(nil, before, true) == .show)
        #expect(decide(hiddenAt, after, false) == .unhide)
        #expect(decide(hiddenAt, after, true) == .unhide)
        #expect(decide(hiddenAt, before, false) == .drop)
        #expect(decide(hiddenAt, UInt32(hiddenAt.timeIntervalSince1970), false) == .drop)
        // No usable clock: a replay the history holds is dropped, anything else counts as now.
        #expect(decide(hiddenAt, 0, true) == .drop)
        #expect(decide(hiddenAt, 0, false) == .unhide)
        #expect(decide(hiddenAt, 3_600, true) == .drop)
    }

    @Test("Hidden partners round-trip through the settings and follow a renumbered node")
    func settingsRoundTrip() {
        let (settings, cleanUp) = settings()
        defer { cleanUp() }

        #expect(settings.hiddenDirectMessagePartners.isEmpty)
        settings.hideDirectMessageChat(0xAABB_CCDD, at: Self.hiddenAt)
        #expect(settings.isDirectMessageChatHidden(0xAABB_CCDD))
        #expect(settings.hiddenDirectMessagePartners[0xAABB_CCDD] == Self.hiddenAt)

        #expect(settings.moveNodeSettings(from: 0xAABB_CCDD, to: 0x1122_3344))
        #expect(!settings.isDirectMessageChatHidden(0xAABB_CCDD))
        #expect(settings.hiddenDirectMessagePartners[0x1122_3344] == Self.hiddenAt)

        #expect(settings.unhideDirectMessageChat(0x1122_3344))
        #expect(!settings.unhideDirectMessageChat(0x1122_3344))
        #expect(settings.hiddenDirectMessagePartners.isEmpty)
    }

    // MARK: - Delete

    @Test("Deleting a chat removes the conversation and sets the gate")
    func deleteChat() throws {
        let (settings, cleanUp) = settings()
        defer { cleanUp() }
        let logsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-HiddenChat-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: logsDir) }
        let store = MeshCoreDataStore(persistenceController: PersistenceController(
            managedObjectModel: TestModelFactory.makeModel(),
            inMemory: true
        ))
        let state = AppState()
        let partner: UInt32 = 0xA1, other: UInt32 = 0xB2, me: UInt32 = 0x11
        for (index, from) in [partner, other].enumerated() {
            let message = MessageItem(packetId: UInt32(100 + index), time: "", from: "N", fromId: from, toId: me,
                                      message: "hi", channelIndex: 0, channelName: "")
            state.addOrUpdateDM(message, myNodeId: me)
            store.upsertMessage(message, isDirect: true, partnerNodeId: from, partnerName: "N")
        }
        state.activeInlineDMNodeId = partner

        let deleted = AppCoordinator.deleteDirectMessageChat(
            partner,
            appState: state,
            store: store,
            settings: settings,
            logger: MessageLogger(logsDir: logsDir),
            now: Self.now
        )
        #expect(deleted == 1)
        #expect(state.dmConversations[partner] == nil)
        #expect(state.dmUnreadCounts[partner] == nil)
        #expect(state.activeInlineDMNodeId == nil)
        #expect(state.dmConversations[other] != nil)
        #expect(settings.hiddenDirectMessagePartners[partner] == Self.now)
        #expect(!store.messageExists(packetId: 100, senderId: partner, context: .directMessage(partnerNodeId: partner)))
        #expect(store.messageExists(packetId: 101, senderId: other, context: .directMessage(partnerNodeId: other)))
    }

    @Test("Hiding a chat marks it read")
    func hideMarksRead() {
        let (settings, cleanUp) = settings()
        defer { cleanUp() }
        let store = MeshCoreDataStore(persistenceController: PersistenceController(
            managedObjectModel: TestModelFactory.makeModel(),
            inMemory: true
        ))
        let state = AppState()
        let partner: UInt32 = 0xA1
        state.addOrUpdateDM(
            MessageItem(packetId: 1, time: "", from: "N", fromId: partner, toId: 0x11,
                        message: "hi", channelIndex: 0, channelName: ""),
            myNodeId: 0x11
        )
        #expect(state.dmUnreadCount == 1)
        state.activeInlineDMNodeId = partner

        AppCoordinator.hideDirectMessageChat(partner, appState: state, store: store, settings: settings, now: Self.now)
        #expect(state.dmUnreadCount == 0)
        #expect(state.dmUnreadBadgeCount(for: partner) == nil)
        #expect(state.activeInlineDMNodeId == nil)
        #expect(state.dmConversations[partner]?.messages.count == 1)
        #expect(settings.hiddenDirectMessagePartners[partner] == Self.now)
    }

    // MARK: - Incoming DMs

    private func harness() throws -> (PacketTestHarness, SettingsService, () -> Void) {
        let harness = try PacketTestHarness.make()
        let (settings, cleanUpSettings) = settings()
        harness.service.chatSettings = settings
        return (harness, settings, { harness.cleanUp(); cleanUpSettings() })
    }

    private func dm(_ text: String, id: UInt32, rxTime: UInt32) -> Meshtastic_MeshPacket {
        var packet = PacketTestHarness.textPacket(text, id: id, to: PacketTestHarness.me)
        packet.rxTime = rxTime
        return packet
    }

    @Test("A DM heard before the hide is dropped, one heard after brings the chat back")
    func gateOnIncomingDMs() throws {
        let (harness, settings, cleanUp) = try harness()
        defer { cleanUp() }
        let sender = PacketTestHarness.sender
        let hiddenAt = Date().addingTimeInterval(-600)
        settings.hideDirectMessageChat(sender, at: hiddenAt)

        try harness.inject(dm("old", id: 0x601, rxTime: UInt32(hiddenAt.timeIntervalSince1970 - 60)))
        #expect(harness.state.dmConversations[sender] == nil)
        #expect(settings.isDirectMessageChatHidden(sender))

        try harness.inject(dm("new", id: 0x602, rxTime: UInt32(hiddenAt.timeIntervalSince1970 + 60)))
        let messages = harness.state.dmConversations[sender]?.messages ?? []
        #expect(messages.map(\.packetId) == [0x602])
        #expect(!settings.isDirectMessageChatHidden(sender))
        let fresh = try #require(messages.first)
        #expect(harness.state.isFreshDirectMessage(fresh.id, partner: sender))

        // Until the chat has been looked at, later messages join the highlight.
        try harness.inject(dm("more", id: 0x603, rxTime: UInt32(Date().timeIntervalSince1970)))
        let later = try #require(harness.state.dmConversations[sender]?.messages.last)
        #expect(later.packetId == 0x603)
        #expect(harness.state.isFreshDirectMessage(later.id, partner: sender))
    }

    @Test("A replay without rx_time that the history holds stays dropped")
    func replayWithoutClock() throws {
        let (harness, settings, cleanUp) = try harness()
        defer { cleanUp() }
        let sender = PacketTestHarness.sender
        let store = MeshCoreDataStore(persistenceController: PersistenceController(
            managedObjectModel: TestModelFactory.makeModel(),
            inMemory: true
        ))
        harness.service.coreDataStore = store
        store.upsertMessage(
            MessageItem(packetId: 0x701, time: "", from: "N", fromId: sender, toId: PacketTestHarness.me,
                        message: "stored", channelIndex: 0, channelName: ""),
            isDirect: true,
            partnerNodeId: sender
        )
        settings.hideDirectMessageChat(sender)

        try harness.inject(dm("stored", id: 0x701, rxTime: 0))
        #expect(harness.state.dmConversations[sender] == nil)
        #expect(settings.isDirectMessageChatHidden(sender))

        // Not in the history: counts as heard now.
        try harness.inject(dm("unknown", id: 0x702, rxTime: 0))
        #expect(harness.state.dmConversations[sender]?.messages.map(\.packetId) == [0x702])
        #expect(!settings.isDirectMessageChatHidden(sender))
    }

    private func encryptedDM(id: UInt32, rxTime: UInt32) -> Meshtastic_MeshPacket {
        var packet = Meshtastic_MeshPacket()
        packet.from = PacketTestHarness.sender
        packet.to = PacketTestHarness.me
        packet.id = id
        packet.channel = 0
        packet.rxTime = rxTime
        packet.encrypted = Data(repeating: 0x5A, count: 32)
        return packet
    }

    @Test("Encrypted placeholders pass the same gate")
    func gateOnEncryptedPlaceholders() throws {
        let (harness, settings, cleanUp) = try harness()
        defer { cleanUp() }
        let sender = PacketTestHarness.sender
        let hiddenAt = Date().addingTimeInterval(-600)
        settings.hideDirectMessageChat(sender, at: hiddenAt)

        try harness.inject(encryptedDM(id: 0x901, rxTime: UInt32(hiddenAt.timeIntervalSince1970 - 60)))
        #expect(harness.state.dmConversations[sender] == nil)
        #expect(settings.isDirectMessageChatHidden(sender))

        try harness.inject(encryptedDM(id: 0x902, rxTime: UInt32(hiddenAt.timeIntervalSince1970 + 60)))
        let placeholder = try #require(harness.state.dmConversations[sender]?.messages.first)
        #expect(placeholder.isEncrypted)
        #expect(placeholder.packetId == 0x902)
        #expect(!settings.isDirectMessageChatHidden(sender))
        #expect(harness.state.isFreshDirectMessage(placeholder.id, partner: sender))
    }

    @Test("Channel messages from a hidden partner pass the gate")
    func gateOnlyForIncomingDMs() throws {
        let (harness, settings, cleanUp) = try harness()
        defer { cleanUp() }
        let sender = PacketTestHarness.sender
        settings.hideDirectMessageChat(sender, at: Date())

        try harness.inject(dm("channel", id: 0x801, rxTime: 1_700_000_000).with { $0.to = 0xFFFF_FFFF })
        #expect(harness.channelMessages(id: 0x801).count == 1)
        #expect(settings.isDirectMessageChatHidden(sender))
    }
}

private extension Meshtastic_MeshPacket {
    func with(_ change: (inout Meshtastic_MeshPacket) -> Void) -> Meshtastic_MeshPacket {
        var copy = self
        change(&copy)
        return copy
    }
}
