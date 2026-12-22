import Foundation

/// Where the knowledge of a radio link comes from. A link can carry several sources.
struct MeshLinkSources: OptionSet, Hashable, Sendable {
    let rawValue: Int

    /// Our own radio heard the neighbour directly (0 hops, not MQTT).
    static let ownReception = Self(rawValue: 1 << 0)
    /// A hop of a traceroute this client saw.
    static let traceroute = Self(rawValue: 1 << 1)
    /// The observer listed the neighbour in a NeighborInfo packet.
    static let neighborInfo = Self(rawValue: 1 << 2)

    /// Sources that list everything the observer hears. A traceroute only shows the one path a
    /// packet took: it proves a link and says nothing about the observer's other neighbours.
    static let wholeNeighbourhood: Self = [.ownReception, .neighborInfo]

    init(rawValue: Int) { self.rawValue = rawValue }

    init(_ source: RfLinkSource) {
        switch source {
        case .rx: self = .ownReception
        case .neighborInfo: self = .neighborInfo
        case .traceroute: self = .traceroute
        }
    }
}

/// What is known about a node before the graph is built.
struct MeshGraphNodeInput: Equatable, Sendable {
    var id: UInt32
    var name = ""
    var role = ""
    var latitude: Double?
    var longitude: Double?
    var lastHeard: Date?
    var heardOverRf = false
    var heardViaMqtt = false
}

/// One directed observation: `observer` heard `neighbor`.
struct MeshGraphLinkInput: Equatable, Sendable {
    var observer: UInt32
    var neighbor: UInt32
    var snr: Double?
    var sources: MeshLinkSources
    var lastSeen: Date
}

struct MeshGraphNode: Equatable, Identifiable, Sendable {
    let id: UInt32
    var name = ""
    var role = ""
    var latitude: Double?
    var longitude: Double?
    var lastHeard: Date?
    /// Our radio received a packet of the node, over any number of hops.
    var heardOverRf = false
    var heardViaMqtt = false
    var isOwn = false
    /// The node reports its whole neighbourhood from at least one source. Only then does a
    /// missing link of this node say anything.
    var reportsNeighbourhood = false

    var isHeard: Bool { heardOverRf || heardViaMqtt }
    var isOnlyViaMqtt: Bool { heardViaMqtt && !heardOverRf }
    var displayName: String { name.isEmpty ? String(format: "!%08x", id) : name }

    private var knownRole: Meshtastic_Config.DeviceConfig.Role? { .init(storedName: role) }

    /// Whether the node rebroadcasts. The firmware relays in every role except Client Mute; a
    /// rebroadcast mode of "none" cannot be seen from outside.
    var relays: Bool { knownRole != .clientMute }
    /// Set up as infrastructure that always relays; every other role drops its own rebroadcast
    /// when it hears another station relay the packet first.
    var isRouter: Bool { knownRole.map(NodeInfo.isScopeRouterRole) ?? false }
    var roleLabel: String { knownRole?.displayLabel ?? role }
}

/// `observer` heard `neighbor`, merged over all sources.
struct MeshGraphLink: Equatable, Sendable {
    let observer: UInt32
    let neighbor: UInt32
    /// The most recent reading.
    var snr: Double?
    var sources: MeshLinkSources
    var lastSeen: Date
}

/// The two directions of one pair of nodes; `a` is the smaller number.
struct MeshGraphEdge: Equatable, Sendable {
    let a: UInt32
    let b: UInt32
    var aHearsB: MeshGraphLink?
    var bHearsA: MeshGraphLink?

    var isBidirectional: Bool { aHearsB != nil && bHearsA != nil }
    var sources: MeshLinkSources { (aHearsB?.sources ?? []).union(bHearsA?.sources ?? []) }
    var lastSeen: Date { max(aHearsB?.lastSeen ?? .distantPast, bHearsA?.lastSeen ?? .distantPast) }
    /// The weaker of the known directions: a link is as good as its worse direction.
    var weakestSnr: Double? { [aHearsB?.snr, bHearsA?.snr].compactMap { $0 }.min() }

    func other(than id: UInt32) -> UInt32 { id == a ? b : a }
}

/// The mesh as far as it was observed: nodes, directed links "who heard whom" and the pairs they
/// form. It is a picture of the observations, not of the mesh: a link that is missing here was not
/// seen, which is not the same as not being there.
struct MeshGraph: Sendable {
    let ownNodeId: UInt32
    let nodes: [UInt32: MeshGraphNode]
    let links: [MeshGraphLink]
    let edges: [MeshGraphEdge]

    /// The nodes by position, ascending; `partners` and `relays` use the same positions.
    let ids: [UInt32]
    let index: [UInt32: Int]
    /// Distinct partners of each node, whatever the direction.
    let partners: [[Int]]
    let relays: [Bool]

    /// Several inputs for one node are merged, the first one that states a value wins. An input
    /// alone makes no node: it must have been heard, take part in a link or be our own.
    init(ownNodeId: UInt32, nodes nodeInputs: [MeshGraphNodeInput], links linkInputs: [MeshGraphLinkInput]) {
        var nodes: [UInt32: MeshGraphNode] = [:]
        for input in nodeInputs where Self.isUsableId(input.id) {
            var node = nodes[input.id] ?? MeshGraphNode(id: input.id)
            if node.name.isEmpty { node.name = input.name }
            if node.role.isEmpty { node.role = input.role }
            if node.latitude == nil, let latitude = input.latitude, let longitude = input.longitude,
               Self.isUsablePosition(latitude: latitude, longitude: longitude) {
                node.latitude = latitude
                node.longitude = longitude
            }
            node.lastHeard = [node.lastHeard, input.lastHeard].compactMap { $0 }.max()
            node.heardOverRf = node.heardOverRf || input.heardOverRf
            node.heardViaMqtt = node.heardViaMqtt || input.heardViaMqtt
            nodes[input.id] = node
        }

        struct Pair: Hashable { let first: UInt32; let second: UInt32 }
        var links: [Pair: MeshGraphLink] = [:]
        for input in linkInputs {
            guard Self.isUsableId(input.observer), Self.isUsableId(input.neighbor),
                  input.observer != input.neighbor, !input.sources.isEmpty else { continue }
            let pair = Pair(first: input.observer, second: input.neighbor)
            guard var link = links[pair] else {
                links[pair] = MeshGraphLink(
                    observer: input.observer, neighbor: input.neighbor,
                    snr: input.snr, sources: input.sources, lastSeen: input.lastSeen
                )
                continue
            }
            if let snr = input.snr, link.snr == nil || input.lastSeen >= link.lastSeen { link.snr = snr }
            link.sources.formUnion(input.sources)
            link.lastSeen = max(link.lastSeen, input.lastSeen)
            links[pair] = link
        }

        var edges: [Pair: MeshGraphEdge] = [:]
        var linked: Set<UInt32> = []
        for link in links.values {
            linked.insert(link.observer)
            linked.insert(link.neighbor)
            if !link.sources.isDisjoint(with: .wholeNeighbourhood) {
                nodes[link.observer, default: MeshGraphNode(id: link.observer)].reportsNeighbourhood = true
            }
            let pair = Pair(first: min(link.observer, link.neighbor), second: max(link.observer, link.neighbor))
            var edge = edges[pair] ?? MeshGraphEdge(a: pair.first, b: pair.second)
            if link.observer == edge.a { edge.aHearsB = link } else { edge.bHearsA = link }
            edges[pair] = edge
        }
        for id in linked where nodes[id] == nil { nodes[id] = MeshGraphNode(id: id) }
        if ownNodeId != 0 { nodes[ownNodeId, default: MeshGraphNode(id: ownNodeId)].isOwn = true }
        nodes = nodes.filter { $0.value.isHeard || $0.value.isOwn || linked.contains($0.key) }

        let ids = nodes.keys.sorted()
        let index = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
        var partners = [[Int]](repeating: [], count: ids.count)
        for pair in edges.keys {
            guard let first = index[pair.first], let second = index[pair.second] else { continue }
            partners[first].append(second)
            partners[second].append(first)
        }

        self.ownNodeId = ownNodeId
        self.nodes = nodes
        self.links = links.values.sorted { ($0.observer, $0.neighbor) < ($1.observer, $1.neighbor) }
        self.edges = edges.values.sorted { ($0.a, $0.b) < ($1.a, $1.b) }
        self.ids = ids
        self.index = index
        self.partners = partners.map { $0.sorted() }
        self.relays = ids.map { nodes[$0]?.relays ?? true }
    }

    func partnerCount(of id: UInt32) -> Int { index[id].map { partners[$0].count } ?? 0 }

    func edges(of id: UInt32) -> [MeshGraphEdge] { edges.filter { $0.a == id || $0.b == id } }

    /// Neither "no node" nor the number that stands for everyone or an unknown hop.
    private static func isUsableId(_ id: UInt32) -> Bool { id != 0 && id != .max }

    /// Rejects the junk positions that circulate: null island and values out of range.
    static func isUsablePosition(latitude: Double, longitude: Double) -> Bool {
        GeoMath.isValidCoordinate(latitude: latitude, longitude: longitude)
            && !(abs(latitude) < 0.01 && abs(longitude) < 0.01)
    }
}
