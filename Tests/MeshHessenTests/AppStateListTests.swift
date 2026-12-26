import Foundation
import Testing

@testable import MeshHessen

@Suite("Message and node lists")
@MainActor
struct AppStateListTests {
    private func message(_ packetId: UInt32, channel: Int = 0) -> MessageItem {
        var message = MessageItem(
            time: "12:00:00", from: "Peer", fromId: 7, toId: 0xFFFF_FFFF, message: "Hello",
            channelIndex: channel, channelName: "Test"
        )
        message.packetId = packetId
        return message
    }

    @Test("Nodes restored in one batch are sorted once at the end")
    func nodeBatch() {
        let state = AppState()
        state.batchNodeUpdates {
            state.upsertNode(NodeInfo(id: 1, nodeId: "!00000001", shortName: "B", longName: "Beta"))
            state.upsertNode(NodeInfo(id: 2, nodeId: "!00000002", shortName: "A", longName: "Alpha"))
            #expect(state.filteredNodes.isEmpty)
        }
        #expect(state.filteredNodes.map(\.id) == [2, 1])
    }

    @Test("A second copy of a message is merged unless it is known to be new")
    func duplicates() {
        let state = AppState()
        state.appendMessage(message(1), markUnread: false)
        state.appendMessage(message(1), markUnread: false)
        state.appendMessage(message(2), markUnread: false, isKnownNew: true)
        #expect(state.allMessages.compactMap(\.packetId) == [1, 2])
        #expect(state.channelMessages[0]?.count == 2)
    }

    @Test("No channel collects unread messages while the feed of all channels is open")
    func allChannelsFeed() {
        let state = AppState()
        state.isAllChannelsFeedVisible = true
        state.appendMessage(message(1, channel: 3))
        #expect(state.channelUnreadCounts[3, default: 0] == 0)

        state.isAllChannelsFeedVisible = false
        state.appendMessage(message(2, channel: 3))
        #expect(state.channelUnreadCounts[3] == 1)
    }
}
