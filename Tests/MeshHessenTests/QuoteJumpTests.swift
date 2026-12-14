import Foundation
import Testing
@testable import MeshHessen

/// Click on a quote jumps to the original (Windows `ReplyQuote_Click`).
@MainActor
@Suite("Jump to quote")
struct QuoteJumpTests {
    private let me: UInt32 = 0x11

    private func channelMessage(_ packetId: UInt32, channel: Int) -> MessageItem {
        MessageItem(packetId: packetId, time: "", from: "N", fromId: 0xA1, toId: 0xFFFF_FFFF,
                    message: "channel \(packetId)", channelIndex: channel, channelName: "")
    }

    private func state() -> (AppState, MessageItem, MessageItem, MessageItem) {
        let state = AppState()
        let first = channelMessage(100, channel: 0)
        let second = channelMessage(200, channel: 1)
        state.appendMessage(first)
        state.appendMessage(second)
        let direct = MessageItem(packetId: 300, time: "", from: "N", fromId: 0xB2, toId: me,
                                 message: "dm", channelIndex: 0, channelName: "")
        state.addOrUpdateDM(direct, myNodeId: me)
        return (state, first, second, direct)
    }

    @Test("A quote in the same list stays there")
    func sameList() {
        let (state, first, _, _) = state()
        let target = QuoteJump.resolve(replyTo: 100, localMessages: [first], appState: state)
        #expect(target == .sameList(first.id))
    }

    @Test("A quote in another channel opens that channel")
    func otherChannel() {
        let (state, first, second, _) = state()
        let target = QuoteJump.resolve(replyTo: 200, localMessages: [first], appState: state)
        #expect(target == .channel(1, second.id))
    }

    @Test("A quote in a direct message opens the conversation")
    func directMessage() {
        let (state, first, _, direct) = state()
        let target = QuoteJump.resolve(replyTo: 300, localMessages: [first], appState: state)
        #expect(target == .directMessage(0xB2, direct.id))
    }

    @Test("A quote of an unknown-channel message opens the All Channels feed")
    func unknownChannel() {
        let state = AppState()
        let unknown = channelMessage(400, channel: MessageItem.unknownChannelIndex)
        state.appendMessage(unknown)
        let target = QuoteJump.resolve(replyTo: 400, localMessages: [], appState: state)
        #expect(target == .allChannels(unknown.id))
    }

    @Test("A quote that is not loaded finds nothing")
    func notFound() {
        let (state, first, _, _) = state()
        #expect(QuoteJump.resolve(replyTo: 999, localMessages: [first], appState: state) == nil)
        #expect(QuoteJump.resolve(replyTo: 0, localMessages: [first], appState: state) == nil)
    }
}
