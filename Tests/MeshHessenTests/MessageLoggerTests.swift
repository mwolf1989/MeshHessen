import Foundation
import Testing

@testable import MeshHessen

@Suite("Message Logger")
struct MessageLoggerTests {
    private func makeLogger() throws -> (logger: MessageLogger, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-MessageLoggerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (MessageLogger(logsDir: directory), directory)
    }

    @Test("Deleting channel messages removes logs from before and after a rename")
    func deleteChannelMessages() throws {
        let (logger, directory) = try makeLogger()
        defer { try? FileManager.default.removeItem(at: directory) }

        logger.logChannelMessage(message(channelIndex: 1, channelName: "Old Name"))
        logger.logChannelMessage(message(channelIndex: 1, channelName: "New Name"))
        logger.logChannelMessage(message(channelIndex: 2, channelName: "Other Channel"))

        #expect(logger.deleteChannelMessages(channelIndex: 1) == 2)
        #expect(logger.discoverChannelLogFiles().map(\.index) == [2])
        #expect(logger.loadChannelMessages(channelIndex: 1, channelName: "Old Name").isEmpty)
        #expect(logger.loadChannelMessages(channelIndex: 1, channelName: "New Name").isEmpty)
    }

    @Test("Deleting direct messages removes logs across partner name changes")
    func deleteDirectMessages() throws {
        let (logger, directory) = try makeLogger()
        defer { try? FileManager.default.removeItem(at: directory) }

        let partnerNodeId: UInt32 = 0x1234ABCD
        let directMessage = MessageItem(
            time: "12:00:00",
            from: "Peer",
            fromId: partnerNodeId,
            toId: 1,
            message: "Hello",
            channelIndex: 0,
            channelName: ""
        )
        logger.logDirectMessage(directMessage, partnerName: "Old Name", partnerNodeId: partnerNodeId)
        logger.logDirectMessage(directMessage, partnerName: "New Name", partnerNodeId: partnerNodeId)

        #expect(logger.deleteDirectMessages(partnerNodeId: partnerNodeId) == 2)
        #expect(logger.discoverDMLogFiles().isEmpty)
        #expect(logger.loadDirectMessages(partnerNodeId: partnerNodeId, partnerName: "Old Name").isEmpty)
        #expect(logger.loadDirectMessages(partnerNodeId: partnerNodeId, partnerName: "New Name").isEmpty)
    }

    private func message(channelIndex: Int, channelName: String, text: String = "Hello") -> MessageItem {
        MessageItem(
            time: "12:00:00",
            from: "Tester",
            fromId: 1,
            toId: 0xFFFFFFFF,
            message: text,
            channelIndex: channelIndex,
            channelName: channelName
        )
    }

    @Test("A message with several lines is read back as one message")
    func multiLineMessages() throws {
        let (logger, directory) = try makeLogger()
        defer { try? FileManager.default.removeItem(at: directory) }
        let text = "First line\nSecond: line\r\npath C:\\new"

        logger.logChannelMessage(message(channelIndex: 1, channelName: "Test", text: text))
        logger.logChannelMessage(message(channelIndex: 1, channelName: "Test"))
        _ = logger.deleteChannelMessages(channelIndex: 99) // waits for the pending writes

        let loaded = logger.loadChannelMessages(channelIndex: 1, channelName: "Test")
        #expect(loaded.map(\.message) == ["First line\nSecond: line\npath C:\\new", "Hello"])
    }

    @Test("Nothing is written while the message history is off")
    func disabledHistory() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-MessageLoggerTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logger = MessageLogger(logsDir: directory, isEnabled: { false })

        logger.logChannelMessage(message(channelIndex: 1, channelName: "Test"))
        logger.logDirectMessage(message(channelIndex: 0, channelName: ""), partnerName: "Peer", partnerNodeId: 0x42)
        _ = logger.deleteChannelMessages(channelIndex: 99) // waits for the pending writes

        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test("Backslashes of older logs stay as they are")
    func olderBackslashes() {
        #expect(MessageLogger.unescapeLineBreaks("a\\b c\\") == "a\\b c\\")
    }
}
