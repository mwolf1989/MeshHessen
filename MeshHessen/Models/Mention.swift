import Foundation

/// @mentions in the wire format shared with Android and Windows (meshtastic/design#21):
/// `@` followed by the node's hex user id, e.g. `@!ffccee11`. The id, not the name,
/// travels, so every client recognises the same node; the apps show the node's name.
/// The 8-hex run plus the negative lookahead reject a partial match against a longer id
/// (Windows `Models/Mention.cs`).
enum Mention {
    /// Group 1 is the `!xxxxxxxx` id token.
    static let tokenPattern = "@(![0-9a-fA-F]{8})(?![0-9a-fA-F])"

    // swiftlint:disable:next force_try
    private static let tokenRegex = try! NSRegularExpression(pattern: tokenPattern)

    /// URL scheme of the link a rendered mention carries; the bubble opens the node info for it.
    static let linkScheme = "meshhessen-node"

    /// The wire token for `nodeId` (`@!ffccee11`).
    static func format(_ nodeId: UInt32) -> String {
        String(format: "@!%08x", nodeId)
    }

    /// Node id of an id token (`!ffccee11` or `ffccee11`); nil unless exactly 8 hex digits.
    static func parseId(_ token: some StringProtocol) -> UInt32? {
        var hex = Substring(token)
        if hex.hasPrefix("!") { hex = hex.dropFirst() }
        guard hex.count == 8, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        return UInt32(hex, radix: 16)
    }

    /// Every mention token in `text`: its range and the mentioned node id.
    static func tokens(in text: String) -> [(range: Range<String.Index>, nodeId: UInt32)] {
        guard text.contains("@!") else { return [] }
        let nsRange = NSRange(text.startIndex..., in: text)
        return tokenRegex.matches(in: text, range: nsRange).compactMap { match in
            guard let range = Range(match.range, in: text),
                  let idRange = Range(match.range(at: 1), in: text),
                  let nodeId = parseId(text[idRange])
            else { return nil }
            return (range, nodeId)
        }
    }

    /// True when `text` @mentions `nodeId` (case-insensitive, token boundary honoured).
    static func mentions(_ text: String, nodeId: UInt32) -> Bool {
        guard nodeId != 0 else { return false }
        return tokens(in: text).contains { $0.nodeId == nodeId }
    }

    /// The "@…" token being typed before `caret`: index of the `@` and the text after it,
    /// or nil when the caret is not inside such a token (the `@` must start the text or
    /// follow whitespace) — Windows `TokenAtCaret`.
    static func tokenAtCaret(_ text: String, caret: String.Index) -> (start: String.Index, query: Substring)? {
        guard !text.isEmpty, caret > text.startIndex, caret <= text.endIndex else { return nil }
        var index = text.index(before: caret)
        while !text[index].isWhitespace, text[index] != "@" {
            guard index > text.startIndex else { return nil }
            index = text.index(before: index)
        }
        guard text[index] == "@" else { return nil }
        if index > text.startIndex, !text[text.index(before: index)].isWhitespace { return nil }
        return (index, text[text.index(after: index)..<caret])
    }

    /// `tokenAtCaret` with the caret at the end: SwiftUI's `TextField` exposes no caret on macOS 14.
    static func tokenAtEnd(_ text: String) -> (start: String.Index, query: Substring)? {
        tokenAtCaret(text, caret: text.endIndex)
    }

    /// Replaces the token being typed at the end of `text` with the wire token for
    /// `nodeId` plus a space; nil when no token is being typed.
    static func completing(_ text: String, with nodeId: UInt32) -> String? {
        guard let token = tokenAtEnd(text) else { return nil }
        return String(text[..<token.start]) + format(nodeId) + " "
    }

    /// Nodes matching the typed `query`: prefix of the short name, of a word of the long
    /// name, of the display name or of the hex id; an empty query lists everything. Never
    /// ourselves, id 0 or an ignored node. Most recently heard first, at most `max`.
    static func candidates(
        _ nodes: some Sequence<NodeInfo>,
        query: some StringProtocol,
        myNodeId: UInt32,
        max: Int = 8
    ) -> [NodeInfo] {
        var trimmed = Substring(query.trimmingCharacters(in: .whitespaces))
        while trimmed.hasPrefix("!") { trimmed = trimmed.dropFirst() }
        let needle = String(trimmed)
        func hasPrefix(_ value: String) -> Bool {
            value.range(of: needle, options: [.anchored, .caseInsensitive]) != nil
        }
        func matches(_ node: NodeInfo) -> Bool {
            if needle.isEmpty { return true }
            if hasPrefix(node.shortName) { return true }
            if hasPrefix(String(format: "%08x", node.id)) { return true }
            if node.longName.split(separator: " ").contains(where: { hasPrefix(String($0)) }) { return true }
            return hasPrefix(node.name)
        }
        return nodes
            .filter { $0.id != myNodeId && $0.id != 0 && !$0.isIgnored && matches($0) }
            .sorted { $0.lastHeard > $1.lastHeard }
            .prefix(max)
            .map { $0 }
    }

    // MARK: - Link

    /// Link a rendered mention carries (`meshhessen-node://ffccee11`).
    static func link(for nodeId: UInt32) -> URL? {
        URL(string: String(format: "%@://%08x", linkScheme, nodeId))
    }

    /// Node id of a mention link; nil for any other URL.
    static func nodeId(fromLink url: URL) -> UInt32? {
        guard url.scheme?.lowercased() == linkScheme, let host = url.host else { return nil }
        return parseId(host)
    }
}
