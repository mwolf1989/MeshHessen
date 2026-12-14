import Foundation

/// A network node the client can connect to: host or IP, API port and an optional display name
/// (the alias of a favourite, or the node name learned while connected). Windows `TcpEndpoint`.
struct TcpEndpoint: Codable, Hashable, Sendable {
    static let defaultPort = 4403

    var host: String
    var port: Int
    var name: String

    init(host: String, port: Int = TcpEndpoint.defaultPort, name: String = "") {
        self.host = host
        self.port = port
        self.name = name
    }

    /// "host:port"; an IPv6 literal is bracketed.
    var address: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    /// Same node: same port and the host compared case-insensitively.
    func sameAddress(_ other: TcpEndpoint) -> Bool {
        port == other.port && host.caseInsensitiveCompare(other.host) == .orderedSame
    }

    /// Accepts "host", "host:port", "[v6]", "[v6]:port" and a bare IPv6 literal.
    /// A missing port is the Meshtastic API default.
    static func tryParseAddress(_ text: String) -> (host: String, port: Int)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("[") {
            guard let close = trimmed.firstIndex(of: "]"),
                  trimmed.distance(from: trimmed.startIndex, to: close) >= 2
            else { return nil }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let rest = trimmed[trimmed.index(after: close)...]
            if rest.isEmpty { return (host, defaultPort) }
            guard rest.first == ":", let port = parsePort(rest.dropFirst()) else { return nil }
            return (host, port)
        }

        let colons = trimmed.filter { $0 == ":" }.count
        if colons != 1 {
            // Plain host, or a bare IPv6 literal (several colons).
            return (trimmed, defaultPort)
        }
        let parts = trimmed.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let host = String(parts[0])
        guard !host.isEmpty, let port = parsePort(parts[1]) else { return nil }
        return (host, port)
    }

    private static func parsePort(_ text: Substring) -> Int? {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }),
              let port = Int(text), (1...65_535).contains(port)
        else { return nil }
        return port
    }
}

/// Where an entry of the host list comes from.
enum TcpHostKind: Sendable {
    case favorite
    case recent
    case discovered

    var glyph: String {
        switch self {
        case .favorite: return "★"
        case .recent: return "🕘"
        case .discovered: return "🔍"
        }
    }
}

/// One entry of the host list. Picking it fills host and port.
struct TcpHostChoice: Identifiable, Hashable, Sendable {
    var host: String
    var port: Int
    var label: String
    var kind: TcpHostKind

    var id: String { "\(kind.glyph)\(host.lowercased()):\(port)" }
}

/// Favourites, recently used addresses and nodes found on the network (Windows `TcpEndpointLists`).
enum TcpEndpointLists {
    static let maxRecent = 8

    /// Puts an address at the top of the recently used list. A name already known for the address
    /// is kept when the new entry brings none.
    static func remember(_ recent: inout [TcpEndpoint], _ endpoint: TcpEndpoint) {
        var entry = endpoint
        if let index = recent.firstIndex(where: { $0.sameAddress(endpoint) }) {
            let known = recent.remove(at: index)
            if entry.name.isEmpty { entry.name = known.name }
        }
        recent.insert(entry, at: 0)
        if recent.count > maxRecent {
            recent.removeLast(recent.count - maxRecent)
        }
    }

    /// Stores the connected node's name on its recent entry. Returns true when something changed.
    @discardableResult
    static func noteName(_ recent: inout [TcpEndpoint], host: String, port: Int, name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "Unknown" else { return false }
        let here = TcpEndpoint(host: host, port: port, name: trimmed)
        guard let index = recent.firstIndex(where: { $0.sameAddress(here) }),
              recent[index].name != trimmed
        else { return false }
        recent[index].name = trimmed
        return true
    }

    /// Adds a favourite or renames the one with the same address; the list stays sorted by name.
    static func setFavorite(_ favorites: inout [TcpEndpoint], _ endpoint: TcpEndpoint) {
        favorites.removeAll { $0.sameAddress(endpoint) }
        favorites.append(endpoint)
        favorites.sort {
            displayName($0).localizedCaseInsensitiveCompare(displayName($1)) == .orderedAscending
        }
    }

    @discardableResult
    static func removeFavorite(_ favorites: inout [TcpEndpoint], _ endpoint: TcpEndpoint) -> Bool {
        let before = favorites.count
        favorites.removeAll { $0.sameAddress(endpoint) }
        return favorites.count != before
    }

    private static func displayName(_ endpoint: TcpEndpoint) -> String {
        endpoint.name.isEmpty ? endpoint.host : endpoint.name
    }

    /// The host list: favourites, then recent addresses that are no favourite, then nodes found on
    /// the network that are neither.
    static func buildChoices(
        favorites: [TcpEndpoint],
        recent: [TcpEndpoint],
        discovered: [TcpEndpoint]
    ) -> [TcpHostChoice] {
        var choices: [TcpHostChoice] = []
        var seen: [TcpEndpoint] = []

        func add(_ source: [TcpEndpoint], kind: TcpHostKind) {
            for endpoint in source where !seen.contains(where: { $0.sameAddress(endpoint) }) {
                seen.append(endpoint)
                let label = endpoint.name.isEmpty
                    ? "\(kind.glyph) \(endpoint.address)"
                    : "\(kind.glyph) \(endpoint.name)  ·  \(endpoint.address)"
                choices.append(TcpHostChoice(host: endpoint.host, port: endpoint.port, label: label, kind: kind))
            }
        }

        add(favorites, kind: .favorite)
        add(recent, kind: .recent)
        add(discovered, kind: .discovered)
        return choices
    }
}
