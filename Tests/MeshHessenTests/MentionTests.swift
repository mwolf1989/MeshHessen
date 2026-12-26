import Foundation
import Testing
@testable import MeshHessen

/// @mentions use the cross-app wire token "@!xxxxxxxx" (meshtastic/design#21): the node id,
/// not the name, so every client detects it the same way; the apps show the name
/// (Windows `MentionTests.cs`).
@Suite("Mentions")
struct MentionTests {
    @Test("The wire token is the hex id")
    func wireToken() {
        #expect(Mention.format(0xffccee11) == "@!ffccee11")
        #expect(Mention.format(0x11) == "@!00000011")
        #expect(Mention.parseId("!ffccee11") == 0xffccee11)
        #expect(Mention.parseId("ffccee11") == 0xffccee11)
        #expect(Mention.parseId("!ffccee1") == nil)
        #expect(Mention.parseId("!ffccee1g") == nil)
    }

    @Test("Mentions honour the token boundary", arguments: [
        ("hallo @!ffccee11 wie gehts", UInt32(0xffccee11), true),
        ("HALLO @!FFCCEE11", 0xffccee11, true),            // case-insensitive
        ("@!ffccee11a ist länger", 0xffccee11, false),     // a longer id is a different node
        ("mail@!ffccee11", 0xffccee11, true),              // the token itself needs no leading space
        ("@!ffccee11", 0x11223344, false),
        ("", 0xffccee11, false),
        ("@!ffccee11", 0, false),
    ])
    func mentionsNode(_ text: String, _ nodeId: UInt32, _ expected: Bool) {
        #expect(Mention.mentions(text, nodeId: nodeId) == expected)
    }

    private func tokenAtCaret(_ text: String, _ caret: Int) -> (Int, String)? {
        let caretIndex = text.index(text.startIndex, offsetBy: caret)
        guard let token = Mention.tokenAtCaret(text, caret: caretIndex) else { return nil }
        return (text.distance(from: text.startIndex, to: token.start), String(token.query))
    }

    @Test("The token at the caret is the mention being typed")
    func tokenAtCaret() {
        #expect(tokenAtCaret("@ra", 3).map { $0 == (0, "ra") } == true)
        #expect(tokenAtCaret("Hallo @Ge", 9).map { $0 == (6, "Ge") } == true)
        #expect(tokenAtCaret("Hallo @", 7).map { $0 == (6, "") } == true)
        #expect(tokenAtCaret("mail@host", 9) == nil)       // '@' inside a word is not a mention
        #expect(tokenAtCaret("Hallo @Ge x", 11) == nil)    // caret past the token (whitespace)
        #expect(tokenAtCaret("", 0) == nil)
    }

    @Test("The token at the end of the composer text")
    func tokenAtEnd() {
        #expect(Mention.tokenAtEnd("Hallo @Ge").map { String($0.query) } == "Ge")
        #expect(Mention.tokenAtEnd("Hallo @Ge ") == nil)
        #expect(Mention.tokenAtEnd("mail@host") == nil)
        #expect(Mention.completing("Hallo @Ge", with: 0xaabbccdd) == "Hallo @!aabbccdd ")
        #expect(Mention.completing("@", with: 0x11) == "@!00000011 ")
        #expect(Mention.completing("Hallo", with: 0x11) == nil)
    }

    private func nodes() -> [NodeInfo] {
        let me = NodeInfo(id: 0x11, nodeId: "!00000011", shortName: "ME", longName: "Me Node")
        let georg = NodeInfo(id: 0xaabbccdd, nodeId: "!aabbccdd", shortName: "GEO", longName: "Georg Dach")
        georg.lastHeard = 2_000
        let ralf = NodeInfo(id: 0x22334455, nodeId: "!22334455", shortName: "RS", longName: "Ralf Solar")
        ralf.lastHeard = 1_000
        return [me, georg, ralf]
    }

    @Test("Candidates match short name, long-name words and id, never ourselves")
    func candidates() {
        let nodes = nodes()
        #expect(Mention.candidates(nodes, query: "", myNodeId: 0x11).map(\.id) == [0xaabbccdd, 0x22334455])
        #expect(Mention.candidates(nodes, query: "ge", myNodeId: 0x11).map(\.id) == [0xaabbccdd])
        #expect(Mention.candidates(nodes, query: "sol", myNodeId: 0x11).map(\.id) == [0x22334455])
        #expect(Mention.candidates(nodes, query: "!aabb", myNodeId: 0x11).map(\.id) == [0xaabbccdd])
        #expect(Mention.candidates(nodes, query: "me", myNodeId: 0x11).isEmpty)
    }

    @Test("Candidates skip ignored nodes and stop at the maximum")
    func candidatesIgnoredAndMax() {
        let nodes = nodes()
        nodes[1].isIgnored = true
        #expect(Mention.candidates(nodes, query: "", myNodeId: 0x11).map(\.id) == [0x22334455])
        let many = (1...20).map { NodeInfo(id: UInt32(0x100 + $0), nodeId: "", shortName: "N\($0)", longName: "") }
        #expect(Mention.candidates(many, query: "", myNodeId: 0x11).count == 8)
    }

    @Test("A mention link round-trips the node id")
    func linkRoundTrip() throws {
        let url = try #require(Mention.link(for: 0x0000abcd))
        #expect(url.scheme == Mention.linkScheme)
        #expect(Mention.nodeId(fromLink: url) == 0x0000abcd)
        #expect(Mention.nodeId(fromLink: URL(string: "https://example.com")!) == nil)
        #expect(!MessageFormatting.isAllowedLink(url))
    }

    // MARK: - Rendering

    private static let names: [UInt32: String] = [0xffccee11: "Georg"]

    @Test("A known mention renders as @Name and links to the node")
    func attributedKnown() {
        let result = MessageFormatting.attributed(
            "hi @!ffccee11, see you",
            mentionName: { Self.names[$0] },
            myNodeId: 0x11
        )
        #expect(String(result.characters) == "hi @Georg, see you")
        let mention = result.runs.first { $0.link == Mention.link(for: 0xffccee11) }
        #expect(mention.map { String(result[$0.range].characters) } == "@Georg")
        #expect(mention?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
    }

    @Test("An unknown mention keeps the raw token")
    func attributedUnknown() {
        let result = MessageFormatting.attributed("hi @!12345678", mentionName: { Self.names[$0] }, myNodeId: 0x11)
        #expect(String(result.characters) == "hi @!12345678")
        #expect(result.runs.contains { $0.link == Mention.link(for: 0x12345678) })
    }

    @Test("Mentions inside code and links stay as they are; formatting around them survives")
    func attributedCodeAndLinks() {
        let code = MessageFormatting.attributed("`@!ffccee11`", mentionName: { Self.names[$0] }, myNodeId: 0)
        #expect(String(code.characters) == "@!ffccee11")
        let bold = MessageFormatting.attributed(
            "**x** @!ffccee11 and @!ffccee11 https://example.com",
            mentionName: { Self.names[$0] },
            myNodeId: 0
        )
        #expect(String(bold.characters) == "x @Georg and @Georg https://example.com")
        #expect(bold.runs.contains { $0.link == URL(string: "https://example.com") })
    }

    @Test("Plain text shows names for notifications")
    func plainText() {
        #expect(MessageFormatting.plainText("**hey** @!ffccee11", mentionName: { Self.names[$0] }) == "hey @Georg")
        #expect(MessageFormatting.plainText("hey @!ffccee11", mentionName: { _ in nil }) == "hey @!ffccee11")
    }

    @MainActor
    @Test("Placeholder names keep the raw token")
    func mentionNameSkipsPlaceholders() {
        let state = AppState()
        state.upsertNode(NodeInfo(id: 0xaabbccdd, nodeId: "!aabbccdd", shortName: "", longName: ""))
        state.upsertNode(NodeInfo(id: 0x22334455, nodeId: "!22334455", shortName: "RS", longName: "Ralf Solar"))
        #expect(state.mentionName(for: 0xaabbccdd) == nil)
        #expect(state.mentionName(for: 0x22334455) == "Ralf Solar")
        #expect(state.mentionName(for: 0x99) == nil)
    }

    // MARK: - Composer

    @MainActor
    @Test("The suggestion list follows the typed token and inserts the wire token")
    func autocompleteModel() {
        let model = MentionAutocompleteModel()
        let nodes = nodes()
        var text = "Hallo @ra"
        model.update(text: text, nodes: nodes, myNodeId: 0x11)
        #expect(model.suggestions.map(\.id) == [0x22334455])
        #expect(model.acceptSelection(in: &text))
        #expect(text == "Hallo @!22334455 ")
        #expect(!model.isActive)

        model.update(text: "@", nodes: nodes, myNodeId: 0x11)
        model.moveSelection(by: 1)
        #expect(model.selectedIndex == 1)
        model.moveSelection(by: 1)
        #expect(model.selectedIndex == 0)

        model.dismiss(text: "@")
        model.update(text: "@", nodes: nodes, myNodeId: 0x11)
        #expect(!model.isActive)
        model.update(text: "@g", nodes: nodes, myNodeId: 0x11)
        #expect(model.suggestions.map(\.id) == [0xaabbccdd])

        var plain = "no token"
        model.update(text: plain, nodes: nodes, myNodeId: 0x11)
        #expect(!model.acceptSelection(in: &plain))
    }
}
