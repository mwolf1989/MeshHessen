import Foundation
import Testing

@testable import MeshHessen

/// Port of Windows `TextMessageBudgetTests`: the encoded `Data` must fit 233 bytes.
@Suite("Text message budget")
struct TextMessageBudgetTests {
    @Test("ASCII fits up to 228 bytes without a reply and encodes to 233")
    func asciiWithoutReply() {
        let fits = String(repeating: "a", count: 228)
        #expect(TextMessageBudget.maxTextBytes() == 228)
        #expect(TextMessageBudget.fits(text: fits))
        #expect(TextMessageBudget.encodedSize(text: fits) == 233)
        #expect(!TextMessageBudget.fits(text: fits + "a"))
    }

    @Test("A reply costs five bytes: 223 fit, 224 do not")
    func replyCostsFiveBytes() {
        let replyId: UInt32 = 0xDEAD_BEEF
        #expect(TextMessageBudget.maxTextBytes(replyId: replyId) == 223)
        #expect(TextMessageBudget.fits(text: String(repeating: "a", count: 223), replyId: replyId))
        #expect(TextMessageBudget.encodedSize(text: String(repeating: "a", count: 223), replyId: replyId) == 233)
        #expect(!TextMessageBudget.fits(text: String(repeating: "a", count: 224), replyId: replyId))
    }

    @Test("Characters are not bytes")
    func charactersAreNotBytes() {
        #expect(TextMessageBudget.bytes(of: "ä") == 2)
        #expect(TextMessageBudget.bytes(of: "😀") == 4)
        #expect(TextMessageBudget.fits(text: String(repeating: "ש", count: 114)))
        #expect(!TextMessageBudget.fits(text: String(repeating: "ש", count: 115)))
    }

    @Test("Empty text is fine")
    func emptyText() {
        #expect(TextMessageBudget.fits(text: ""))
        #expect(TextMessageBudget.bytes(of: "") == 0)
    }

    @Test("Generated text is cut at a character boundary to the budget")
    func truncatingGeneratedText() {
        let text = String(repeating: "ä", count: 120)
        let cut = TextMessageBudget.truncating(text)
        #expect(TextMessageBudget.bytes(of: cut) == 228)
        #expect(TextMessageBudget.fits(text: cut))
        let replyCut = TextMessageBudget.truncating(text, replyId: 1)
        #expect(TextMessageBudget.bytes(of: replyCut) == 222)
        #expect(TextMessageBudget.truncating("short") == "short")
    }

    @Test("The protocol builder is the budget's builder")
    func builderMatches() {
        let data = MeshtasticProtocolService.makeTextMessageData(text: "Hallo", replyToPacketId: 7)
        #expect(data == TextMessageBudget.textMessageData(text: "Hallo", replyToPacketId: 7))
        #expect(data.replyID == 7)
        #expect(data.emoji == 0)
    }
}
