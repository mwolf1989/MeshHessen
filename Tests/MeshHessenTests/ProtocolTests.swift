import Foundation
import Testing

@testable import MeshHessen

@Suite("Emoji Reaction Protocol")
struct EmojiReactionProtocolTests {
    @Test("Standard reaction marker decodes emoji from UTF-8 payload")
    func standardPayload() {
        var data = Meshtastic_Data()
        data.emoji = 1
        data.payload = Data("❤️".utf8)

        #expect(MeshtasticProtocolService.decodeEmojiReaction(data) == "❤️")
    }

    @Test("Outgoing reactions use marker value one and preserve multi-scalar emoji")
    func outgoingPayload() {
        let data = MeshtasticProtocolService.makeEmojiReactionData(emoji: "👨‍👩‍👧‍👦", replyID: 42)

        #expect(data.emoji == 1)
        #expect(data.replyID == 42)
        #expect(String(data: data.payload, encoding: .utf8) == "👨‍👩‍👧‍👦")
    }

    @Test("Legacy scalar reactions remain readable")
    func legacyScalar() {
        var data = Meshtastic_Data()
        data.emoji = 0x1F44D

        #expect(MeshtasticProtocolService.decodeEmojiReaction(data) == "👍")
    }

    @Test("Empty or malformed reaction payload has a visible fallback")
    func visibleFallback() {
        var data = Meshtastic_Data()
        data.emoji = 1
        data.payload = Data([0xFF])

        #expect(MeshtasticProtocolService.decodeEmojiReaction(data) == "👍")
    }
}

@Suite("Text Reply Protocol")
struct TextReplyProtocolTests {
    @Test("Ordinary replies preserve their target without becoming reactions")
    func outgoingReplyPayload() {
        let data = MeshtasticProtocolService.makeTextMessageData(
            text: "Das ist die Antwort",
            replyToPacketId: 0x12345678
        )

        #expect(data.portnum == .textMessageApp)
        #expect(String(data: data.payload, encoding: .utf8) == "Das ist die Antwort")
        #expect(data.replyID == 0x12345678)
        #expect(data.emoji == 0)
    }

    @Test("Plain text messages do not contain reply metadata")
    func ordinaryTextPayload() {
        let data = MeshtasticProtocolService.makeTextMessageData(text: "Ohne Antwortbezug")

        #expect(data.replyID == 0)
        #expect(data.emoji == 0)
    }

    @Test("Zero is not emitted as a reply target")
    func zeroReplyTarget() {
        let data = MeshtasticProtocolService.makeTextMessageData(
            text: "Ohne Antwortbezug",
            replyToPacketId: 0
        )

        #expect(data.replyID == 0)
    }
}
