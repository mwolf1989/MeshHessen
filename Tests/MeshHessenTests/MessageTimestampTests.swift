import Foundation
import Testing

import SwiftProtobuf

@testable import MeshHessen

/// Port of Windows `MessageTimestampTests`: a message carries the time the radio heard
/// it (`rx_time`), the label is derived when shown, and backlog sorts into place.
@MainActor
@Suite("Message timestamps")
struct MessageTimestampTests {
    nonisolated private static let sender: UInt32 = 0x0000_0077

    @MainActor
    private struct Harness {
        let base: RemoteAdminHarness
        let scratch: URL

        var service: MeshtasticProtocolService { base.service }
        var state: AppState { base.state }

        func cleanUp() {
            base.cleanUp()
            try? FileManager.default.removeItem(at: scratch)
        }

        /// Feeds a text packet as the radio would deliver it.
        func injectText(
            _ text: String,
            id: UInt32,
            from: UInt32 = MessageTimestampTests.sender,
            to: UInt32 = 0xFFFF_FFFF,
            rxTime: UInt32,
            viaMqtt: Bool = false,
            pkiEncrypted: Bool = false
        ) throws {
            var data = Meshtastic_Data()
            data.portnum = .textMessageApp
            data.payload = Data(text.utf8)
            var packet = Meshtastic_MeshPacket()
            packet.from = from
            packet.to = to
            packet.id = id
            packet.rxTime = rxTime
            packet.viaMqtt = viaMqtt
            packet.pkiEncrypted = pkiEncrypted
            packet.decoded = data
            var fromRadio = Meshtastic_FromRadio()
            fromRadio.packet = packet
            service.onVirtualFromRadioPayload(try fromRadio.serializedData())
        }

        func channelMessage(id: UInt32) -> MessageItem? {
            state.allMessages.first { $0.packetId == id }
        }
    }

    private func makeHarness() throws -> Harness {
        let base = RemoteAdminHarness.make()
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-Timestamps-\(UUID().uuidString)", isDirectory: true)
        // Keep test chat lines and keys out of the user's real files.
        base.service.messageLogger = MessageLogger(logsDir: scratch.appendingPathComponent("logs"))
        base.service.nodeKeyService = NodeKeyService(
            csvURL: scratch.appendingPathComponent("node_keys.csv"),
            policyProvider: { .warn }
        )
        try base.setMyNode()
        base.state.upsertNode(NodeInfo(id: Self.sender, nodeId: "!00000077", shortName: "ALT", longName: "Alter Funk"))
        return Harness(base: base, scratch: scratch)
    }

    private static func unix(_ date: Date) -> UInt32 {
        UInt32(date.timeIntervalSince1970)
    }

    // MARK: - rx_time

    @Test("rx_time drives createdAt; 0 falls back to now")
    func rxTimeDrivesCreatedAt() throws {
        let harness = try makeHarness()
        defer { harness.cleanUp() }
        let now = Date()
        let twoHoursAgo = now.addingTimeInterval(-2 * 3600)
        let yesterday = now.addingTimeInterval(-26 * 3600)

        try harness.injectText("über MQTT", id: 0x101, rxTime: Self.unix(twoHoursAgo), viaMqtt: true)
        try harness.injectText("gestern", id: 0x102, rxTime: Self.unix(yesterday))
        try harness.injectText("ohne Uhr", id: 0x103, rxTime: 0)

        let mqtt = try #require(harness.channelMessage(id: 0x101))
        let old = try #require(harness.channelMessage(id: 0x102))
        let clockless = try #require(harness.channelMessage(id: 0x103))
        #expect(abs(mqtt.createdAt.timeIntervalSince(twoHoursAgo)) < 2)
        #expect(abs(old.createdAt.timeIntervalSince(yesterday)) < 2)
        #expect(abs(clockless.createdAt.timeIntervalSince(now)) < 5)
        #expect(harness.state.allMessages.map(\.packetId) == [0x102, 0x101, 0x103])
    }

    @Test("A radio clock an hour ahead is capped at now")
    func futureRxTimeIsNow() throws {
        let harness = try makeHarness()
        defer { harness.cleanUp() }
        let now = Date()

        try harness.injectText("aus der Zukunft", id: 0x201, rxTime: Self.unix(now.addingTimeInterval(3600)))

        let message = try #require(harness.channelMessage(id: 0x201))
        #expect(abs(message.createdAt.timeIntervalSince(now)) < 5)
    }

    @Test("A backlog message older than a live one is inserted before it")
    func backlogSortsBeforeLive() throws {
        let harness = try makeHarness()
        defer { harness.cleanUp() }

        try harness.injectText("live", id: 0x301, rxTime: 0)
        try harness.injectText("Rückstand", id: 0x302, rxTime: Self.unix(Date().addingTimeInterval(-3600)))

        #expect(harness.state.allMessages.map(\.packetId) == [0x302, 0x301])
        #expect(harness.state.channelMessages[0]?.map(\.packetId) == [0x302, 0x301])
    }

    @Test("A backlog DM is inserted before a newer one in the conversation")
    func backlogDirectMessageSorts() throws {
        let harness = try makeHarness()
        defer { harness.cleanUp() }

        try harness.injectText("neu", id: 0x401, to: RemoteAdminHarness.me, rxTime: 0)
        try harness.injectText("alt", id: 0x402, to: RemoteAdminHarness.me,
                               rxTime: Self.unix(Date().addingTimeInterval(-7200)))

        let messages = try #require(harness.state.dmConversations[Self.sender]?.messages)
        #expect(messages.map(\.packetId) == [0x402, 0x401])
    }

    @Test("Equal times keep arrival order")
    func tiesKeepArrivalOrder() {
        let instant = Date(timeIntervalSince1970: 1_800_000_000)
        let first = Self.message(createdAt: instant, text: "eins")
        let second = Self.message(createdAt: instant, text: "zwei")
        let earlier = Self.message(createdAt: instant.addingTimeInterval(-1), text: "null")

        #expect(MessageItem.insertionIndex(for: second, in: [first]) == 1)
        #expect(MessageItem.insertionIndex(for: earlier, in: [first, second]) == 0)
        #expect(MessageItem.insertionIndex(for: first, in: []) == 0)
    }

    // MARK: - 🔒 / 🔓

    @Test("A PKI DM is marked 🔒, a channel-key DM 🔓, a broadcast stays unknown")
    func incomingPkiFlag() throws {
        let harness = try makeHarness()
        defer { harness.cleanUp() }

        try harness.injectText("geheim", id: 0x501, to: RemoteAdminHarness.me, rxTime: 0, pkiEncrypted: true)
        try harness.injectText("offen", id: 0x502, to: RemoteAdminHarness.me, rxTime: 0, pkiEncrypted: false)
        try harness.injectText("an alle", id: 0x503, rxTime: 0, pkiEncrypted: false)

        let dms = try #require(harness.state.dmConversations[Self.sender]?.messages)
        #expect(dms.first { $0.packetId == 0x501 }?.isPki == true)
        #expect(dms.first { $0.packetId == 0x502 }?.isPki == false)
        let broadcast = try #require(harness.channelMessage(id: 0x503))
        #expect(broadcast.isPki == nil)
    }

    @Test("An outgoing DM is 🔒 when the peer's key is known; its echo keeps the flag")
    func outgoingPkiFlag() async throws {
        let harness = try makeHarness()
        defer { harness.cleanUp() }
        var metadata = Meshtastic_DeviceMetadata()
        metadata.firmwareVersion = "2.7.14"
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.metadata = metadata
        harness.service.onVirtualFromRadioPayload(try fromRadio.serializedData())

        let keyless: UInt32 = 0x0000_0088
        harness.service.nodeKeyService.checkAndUpdate(
            nodeId: Self.sender, shortName: "ALT", longName: "Alter Funk",
            publicKey: Data((0..<32).map { UInt8($0 + 1) })
        )

        await harness.service.sendTextMessage("mit Schlüssel", toNodeId: Self.sender)
        await harness.service.sendTextMessage("ohne Schlüssel", toNodeId: keyless)

        let withKey = try #require(harness.state.dmConversations[Self.sender]?.messages.last)
        #expect(withKey.isPki == true)
        #expect(harness.state.dmConversations[keyless]?.messages.last?.isPki == false)

        // The radio echoes our own DM decoded and without the flag: the bubble keeps 🔒.
        let packetId = try #require(withKey.packetId)
        try harness.injectText("mit Schlüssel", id: packetId, from: RemoteAdminHarness.me, to: Self.sender, rxTime: 0)
        #expect(harness.state.dmConversations[Self.sender]?.messages.last?.isPki == true)
    }

    // MARK: - Label

    private static var berlin: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        calendar.locale = Locale(identifier: "de_DE")
        return calendar
    }

    private static func date(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
        berlin.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private static func message(createdAt: Date, text: String = "", time: String = "") -> MessageItem {
        MessageItem(
            createdAt: createdAt,
            time: time,
            from: "Alter Funk",
            fromId: sender,
            toId: 0xFFFF_FFFF,
            message: text,
            channelIndex: 0,
            channelName: "Primary"
        )
    }

    @Test("Label: today HH:mm, yesterday, older with the date")
    func timeLabels() {
        let now = Self.date(14, 10, 0)
        let calendar = Self.berlin

        #expect(Self.message(createdAt: Self.date(14, 8, 31)).timeLabel(now: now, calendar: calendar) == "08:31")
        #expect(Self.message(createdAt: Self.date(13, 8, 31)).timeLabel(now: now, calendar: calendar)
            == "Yesterday 08:31")
        #expect(Self.message(createdAt: Self.date(9, 8, 31)).timeLabel(now: now, calendar: calendar) == "09.12. 08:31")
        #expect(Self.message(createdAt: .distantPast, time: "07:15:00").timeLabel(now: now, calendar: calendar)
            == "07:15:00")
    }

    @Test("Shortly after midnight the evening before is yesterday")
    func midnightBoundary() {
        let now = Self.date(14, 0, 5)
        #expect(Self.message(createdAt: Self.date(13, 23, 58)).timeLabel(now: now, calendar: Self.berlin)
            == "Yesterday 23:58")
    }
}
