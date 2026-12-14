import AppKit
import SwiftUI

// MARK: - Logic

/// How the scope reacts to a heard packet (Windows `NotifyPacket`).
enum ScopeReaction: Equatable {
    /// A request to us or a text DM: ring out to us, "reflected" back, blip at the sender.
    case sonarPing
    /// Any other unicast to us: one ring from the sender to us.
    case ringIn
    /// An overheard unicast between two located stations: one ring sender → receiver.
    case ringBetween(to: UInt32)
    /// Broadcast or receiver without position: short pulse at the sender.
    case pulse
}

/// One leg of a traceroute path: node ids in travel order; `dashed` = the reply's way back.
struct ScopePathLegSpec: Equatable {
    let nodeIds: [UInt32]
    let dashed: Bool
}

/// Pure decisions and timings of the situation map, ported from `RequestEchoWindow.Scope.cs`.
enum ScopeLogic {
    /// Scope edge (Windows user wish: 76 km).
    static let radiusKm = 76.0
    /// Dashed, dashed, solid "last marking line".
    static let ringsKm: [Double] = [25, 50, 75]
    /// Tiles may be drawn up to 2× before the next zoom level is used.
    static let tileUpscale = 2.0
    /// Distant stations sit this far inside the rim.
    static let rimMargin = 10.0
    static let blipRadius = 5.0

    static let ringDuration: TimeInterval = 1
    static let flashDuration: TimeInterval = 0.45
    static let pulseDuration: TimeInterval = 0.6
    static let popDuration: TimeInterval = 0.26
    static let relayPopDuration: TimeInterval = 0.22

    /// Scope radius for a host size: `min(w, h) / 2 − 18`; nil when the host is too small.
    nonisolated static func scopeRadius(for size: CGSize) -> Double? {
        guard size.width >= 80, size.height >= 80 else { return nil }
        return min(size.width, size.height) / 2 - 18
    }

    nonisolated static func reaction(
        for observation: PacketObservation,
        myNodeId: UInt32,
        receiverLocated: Bool
    ) -> ScopeReaction {
        if observation.isAddressed(to: myNodeId) {
            // Our node's answer is not mirrored to the client, so the way back is implied.
            if observation.isRequest(to: myNodeId)
                || (observation.portnum == .textMessageApp && !observation.isReply) {
                return .sonarPing
            }
            return .ringIn
        }
        if !observation.isBroadcast && receiverLocated {
            return .ringBetween(to: observation.toId)
        }
        return .pulse
    }

    /// Traceroute legs. Request: origin → relays so far → destination. Reply (`from` = traced
    /// node, `to` = requester): requester → relays → traced node, then the dashed way back.
    nonisolated static func tracerouteLegs(for observation: PacketObservation) -> [ScopePathLegSpec] {
        guard observation.isTraceroute else { return [] }
        if observation.isReply {
            var legs = [ScopePathLegSpec(
                nodeIds: [observation.toId] + (observation.route ?? []) + [observation.fromId],
                dashed: false
            )]
            if let back = observation.routeBack {
                legs.append(ScopePathLegSpec(
                    nodeIds: [observation.fromId] + back + [observation.toId],
                    dashed: true
                ))
            }
            return legs
        }
        var ids = [observation.fromId] + (observation.route ?? [])
        if !observation.isBroadcast { ids.append(observation.toId) }
        return [ScopePathLegSpec(nodeIds: ids, dashed: false)]
    }

    /// Draw-in time of a path: ~300 px/s, at least 0.7 s, at most 3 s.
    nonisolated static func pathDuration(length: Double) -> TimeInterval {
        min(max(length * 3.3, 700), 3_000) / 1_000
    }

    /// Items fade over the last third of their life (at least 5 s); nil once expired.
    nonisolated static func fadeOpacity(remaining: TimeInterval, ttl: Double) -> Double? {
        guard remaining > 0 else { return nil }
        let window = max(5, ttl * 0.35)
        return min(max(remaining / window, 0.08), 1)
    }

    /// Label under a blip. A router already named by the overlay keeps only the hop suffix;
    /// a station beyond the rim shows its distance.
    nonisolated static func blipLabel(
        shortName: String,
        routerLabelled: Bool,
        outside: Bool,
        distanceKm: Double,
        hops: Int?
    ) -> String {
        if outside {
            let km = Int(distanceKm.rounded(.toNearestOrEven))
            return String(localized: "\(shortName) · \(km) km (outside)")
        }
        let name = routerLabelled ? "" : shortName
        guard let hops, hops > 0 else { return name }
        return name.isEmpty ? "↪\(hops)" : "\(name) ↪\(hops)"
    }

    /// WPF `BackEase` (EaseOut, amplitude 0.6) for the pop-in of blips.
    nonisolated static func backEaseOut(_ t: Double, amplitude: Double = 0.6) -> Double {
        let u = 1 - min(max(t, 0), 1)
        return 1 - (u * u * u - u * amplitude * sin(.pi * u))
    }
}

// MARK: - Scene

/// Live content of the situation map. Points are in scope coordinates of the projection the
/// scene was built for; a relayout clears it.
struct ScopeScene {
    struct Blip {
        let nodeId: UInt32
        let point: CGPoint
        let outside: Bool
        let distanceKm: Double
        let hops: Int?
        let viaMqtt: Bool
        let shortName: String
        let fullName: String
        let start: Date
        var expires: Date
    }

    enum EffectKind {
        case sonar(station: CGPoint, center: CGPoint)
        case ring(from: CGPoint, to: CGPoint)
        case pulse(at: CGPoint)
    }

    struct Effect {
        let kind: EffectKind
        let start: Date

        var duration: TimeInterval {
            switch kind {
            case .sonar: return 2 * ScopeLogic.ringDuration + ScopeLogic.flashDuration
            case .ring: return ScopeLogic.ringDuration + ScopeLogic.flashDuration
            case .pulse: return ScopeLogic.pulseDuration
            }
        }
    }

    struct PathLeg {
        let points: [CGPoint]
        let nodeIds: [UInt32]
        let shortNames: [String]
        /// Cumulative length at each vertex (scope px).
        let cumulative: [Double]
        let dashed: Bool
        let start: Date
        let duration: TimeInterval

        var length: Double { max(cumulative.last ?? 0, 1) }

        /// When the stroke reaches vertex `index`.
        func arrival(at index: Int) -> Date {
            start.addingTimeInterval(duration * cumulative[index] / length)
        }
    }

    struct PathItem {
        var legs: [PathLeg]
        let expires: Date
        /// While the draw-in runs, the animation owns the opacity.
        var holdUntil: Date
    }

    private(set) var blips: [UInt32: Blip] = [:]
    private(set) var effects: [Effect] = []
    private(set) var paths: [PathItem] = []
    private(set) var lastPacketAt: Date?
    private(set) var unplaced = 0
    /// Until then the live layer needs every frame; afterwards a 4 Hz fade is enough.
    private(set) var animatingUntil: Date = .distantPast

    var isEmpty: Bool { blips.isEmpty && effects.isEmpty && paths.isEmpty }

    mutating func clear() {
        blips.removeAll()
        effects.removeAll()
        paths.removeAll()
        animatingUntil = .distantPast
    }

    /// Adds a heard packet. `position` = located node, `name` = (short, full) label.
    mutating func ingest(
        _ observation: PacketObservation,
        myNodeId: UInt32,
        projection: ScopeProjection,
        ttl: Double,
        now: Date,
        position: (UInt32) -> (lat: Double, lon: Double)?,
        name: (UInt32) -> (short: String, full: String)
    ) {
        lastPacketAt = now
        let center = CGPoint(x: projection.centerX, y: projection.centerY)

        func scopePoint(_ nodeId: UInt32) -> CGPoint? {
            if nodeId == myNodeId { return center }
            guard let pos = position(nodeId) else { return nil }
            let raw = projection.toScope(lat: pos.lat, lon: pos.lon)
            let clamped = projection.clampToRim(x: raw.x, y: raw.y, margin: ScopeLogic.rimMargin)
            return CGPoint(x: clamped.x, y: clamped.y)
        }

        // Traceroute paths run through the stations we know — also when the sender itself
        // has no position.
        let legs = ScopeLogic.tracerouteLegs(for: observation)
        if !legs.isEmpty {
            addPath(legs, now: now, ttl: ttl, point: scopePoint, name: name)
        }

        guard let pos = position(observation.fromId) else {
            unplaced += 1
            return
        }
        let raw = projection.toScope(lat: pos.lat, lon: pos.lon)
        let clamped = projection.clampToRim(x: raw.x, y: raw.y, margin: ScopeLogic.rimMargin)
        let point = CGPoint(x: clamped.x, y: clamped.y)
        let expires = now.addingTimeInterval(ttl)
        if blips[observation.fromId] != nil {
            blips[observation.fromId]?.expires = expires   // heard again: stay longer, full brightness
        } else {
            let names = name(observation.fromId)
            blips[observation.fromId] = Blip(
                nodeId: observation.fromId,
                point: point,
                outside: clamped.outside,
                distanceKm: ScopeProjection.distanceKm(
                    lat1: projection.centerLat, lon1: projection.centerLon, lat2: pos.lat, lon2: pos.lon
                ),
                hops: observation.hops,
                viaMqtt: observation.viaMqtt,
                shortName: names.short,
                fullName: names.full,
                start: now,
                expires: expires
            )
            extendAnimation(now.addingTimeInterval(ScopeLogic.popDuration))
        }

        let receiver = observation.isBroadcast || observation.isAddressed(to: myNodeId)
            ? nil : scopePoint(observation.toId)
        let effect: EffectKind
        switch ScopeLogic.reaction(for: observation, myNodeId: myNodeId, receiverLocated: receiver != nil) {
        case .sonarPing: effect = .sonar(station: point, center: center)
        case .ringIn: effect = .ring(from: point, to: center)
        case .ringBetween: effect = .ring(from: point, to: receiver ?? center)
        case .pulse: effect = .pulse(at: point)
        }
        let added = Effect(kind: effect, start: now)
        effects.append(added)
        extendAnimation(now.addingTimeInterval(added.duration))
    }

    /// Drops expired items and finished effects; true when anything changed.
    @discardableResult
    mutating func age(now: Date) -> Bool {
        let before = (blips.count, effects.count, paths.count)
        blips = blips.filter { $0.value.expires > now }
        effects.removeAll { now.timeIntervalSince($0.start) >= $0.duration }
        paths.removeAll { $0.expires <= now }
        return before != (blips.count, effects.count, paths.count)
    }

    private mutating func extendAnimation(_ until: Date) {
        if until > animatingUntil { animatingUntil = until }
    }

    private mutating func addPath(
        _ specs: [ScopePathLegSpec],
        now: Date,
        ttl: Double,
        point: (UInt32) -> CGPoint?,
        name: (UInt32) -> (short: String, full: String)
    ) {
        var legs: [PathLeg] = []
        var delay: TimeInterval = 0
        for spec in specs {
            var points: [CGPoint] = []
            var ids: [UInt32] = []
            for nodeId in spec.nodeIds {
                guard let scopePoint = point(nodeId) else { continue }   // unknown positions are skipped
                points.append(scopePoint)
                ids.append(nodeId)
            }
            guard points.count >= 2 else { continue }
            var cumulative = [0.0]
            for index in 1..<points.count {
                let dx = points[index].x - points[index - 1].x
                let dy = points[index].y - points[index - 1].y
                cumulative.append(cumulative[index - 1] + (dx * dx + dy * dy).squareRoot())
            }
            let duration = ScopeLogic.pathDuration(length: max(cumulative.last ?? 0, 1))
            legs.append(PathLeg(
                points: points,
                nodeIds: ids,
                shortNames: ids.map { name($0).short },
                cumulative: cumulative,
                dashed: spec.dashed,
                start: now.addingTimeInterval(delay),
                duration: duration
            ))
            delay += duration   // the reply travels after the request
        }
        guard !legs.isEmpty else { return }
        let holdUntil = now.addingTimeInterval(delay + 0.3)
        paths.append(PathItem(legs: legs, expires: now.addingTimeInterval(ttl), holdUntil: holdUntil))
        extendAnimation(holdUntil)
    }
}

// MARK: - Routers

/// A permanently shown infrastructure node inside the rim.
struct ScopeRouterMarker: Equatable {
    let nodeId: UInt32
    let point: CGPoint
    let shortName: String
    let fullName: String
    let roleLabel: String
}

// MARK: - View

/// "🗺️ Situation map" tab of the Funk-Echo window: a fixed 76 km phosphor scope around our
/// position on top of the configured raster map. Every packet we hear lights up its sender,
/// requests to us play the sonar ping, overheard exchanges draw rings, traceroutes animate
/// their path. No zoom, no pan — it is a scope, not a map.
struct RequestEchoScopeView: View {
    let actions: RequestEchoRowActions

    @Environment(\.appState) private var appState
    @Environment(AppCoordinator.self) private var coordinator
    @State private var settings = SettingsService.shared
    @State private var offlineManager = OfflineMapManager()

    @State private var hostSize: CGSize = .zero
    @State private var projection: ScopeProjection?
    @State private var noOwnPosition = false
    @State private var rawMap: ScopeRawMap?
    @State private var mapImage: CGImage?
    @State private var noTiles = false
    @State private var scene = ScopeScene()
    @State private var fastFrames = false
    @State private var routers: [ScopeRouterMarker] = []
    @State private var hovered: UInt32?
    @State private var hoverLocation: CGPoint = .zero

    private static let relayoutDebounce: Duration = .milliseconds(400)
    private static let ageTick: Duration = .milliseconds(250)
    private static let routerRefresh: Duration = .seconds(60)

    var body: some View {
        VStack(spacing: 0) {
            controlBar
            Divider()
            GeometryReader { proxy in
                scope(size: proxy.size)
                    .onAppear { hostSize = proxy.size }
                    .onChange(of: proxy.size) { _, size in hostSize = size }
            }
            .frame(minHeight: 240)
            .background(ScopePalette.background)
            .clipped()
            footer
        }
        .task(id: hostSize) {
            try? await Task.sleep(for: Self.relayoutDebounce)
            guard !Task.isCancelled else { return }
            await relayout()
        }
        .task(id: MapRemapKey(generation: rawMap?.generation, brightness: settings.funkEchoScopeBrightness)) {
            await remap()
        }
        .task { await ageLoop() }
        .task { await routerLoop() }
        .task {
            coordinator.protocol_.onPacketObserved = { observation in
                ingest(observation)
            }
        }
        .onDisappear {
            coordinator.protocol_.onPacketObserved = nil
        }
        .onChange(of: settings.funkEchoScopeRouters) { _, _ in refreshRouters() }
    }

    // MARK: Control bar

    private var controlBar: some View {
        HStack(spacing: 10) {
            Slider(
                value: Binding(
                    get: { Double(settings.funkEchoScopeTtl) },
                    set: { settings.funkEchoScopeTtl = Int($0.rounded()) }
                ),
                in: 30...60,
                step: 5
            )
            .frame(width: 140)
            .help("How long a heard packet stays on the situation map (30–60 s). Hearing the node again restarts the time.")
            Text("Show \(settings.funkEchoScopeTtl) s")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 70, alignment: .leading)

            Slider(
                value: Binding(
                    get: { Double(settings.funkEchoScopeBrightness) },
                    set: { settings.funkEchoScopeBrightness = Int($0.rounded()) }
                ),
                in: 20...100,
                step: 5
            )
            .frame(width: 110)
            .help("Brightness of the map underneath. Nodes, pings and traceroute lines always glow at full strength – the darker the map, the better they stand out. Saved.")
            Text("Map \(settings.funkEchoScopeBrightness) %")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 60, alignment: .leading)

            Toggle("Routers", isOn: Binding(
                get: { settings.funkEchoScopeRouters },
                set: { settings.funkEchoScopeRouters = $0 }
            ))
            .toggleStyle(.checkbox)
            .font(.caption)
            .help("Show routers, router-clients, repeaters and router-late nodes with a known position permanently as diamonds – the infrastructure around you stays visible even without packets. Saved.")

            Text("Dot = packet heard · ring = packet to its receiver (request to us: out and back) · line = traceroute · radius 76 km")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var footer: some View {
        let last = scene.lastPacketAt.map { $0.formatted(date: .omitted, time: .standard) } ?? "–"
        return Text("\(scene.blips.count) nodes on the map · last packet \(last) · \(scene.unplaced) packets without position")
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(ScopePalette.mid)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(ScopePalette.background)
    }

    // MARK: Scope

    @ViewBuilder
    private func scope(size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            if let mapImage, let rawMap, projection != nil {
                Image(decorative: mapImage, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: CGFloat(rawMap.width), height: CGFloat(rawMap.height))
                    .allowsHitTesting(false)
            }
            if let projection {
                ScopeStaticLayer(projection: projection, routers: settings.funkEchoScopeRouters ? routers : [])
                    .equatable()
                    .allowsHitTesting(false)

                TimelineView(.animation(minimumInterval: fastFrames ? nil : 0.25, paused: scene.isEmpty)) { timeline in
                    Canvas { context, _ in
                        ScopeLiveRenderer(
                            scene: scene,
                            now: timeline.date,
                            ttl: Double(settings.funkEchoScopeTtl),
                            myNodeId: coordinator.protocol_.currentNodeId,
                            routerIds: routerIds,
                            hostSize: size
                        ).draw(in: &context)
                    }
                }
                .allowsHitTesting(false)
            }
            statusText
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .onContinuousHover(coordinateSpace: .local) { phase in
            switch phase {
            case .active(let location):
                hoverLocation = location
                hovered = node(at: location)
            case .ended:
                hovered = nil
            }
        }
        .overlay(alignment: .topLeading) {
            if let hovered, let text = tooltip(for: hovered) {
                Text(verbatim: text)
                    .font(.caption)
                    .padding(6)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                    .fixedSize()
                    .offset(x: min(hoverLocation.x + 14, max(0, size.width - 220)), y: hoverLocation.y + 14)
                    .allowsHitTesting(false)
            }
        }
        .contextMenu {
            if let hovered {
                RequestEchoNodeMenu(nodeId: hovered, routeRecord: nil, actions: actions)
            }
        }
    }

    private var statusMessage: LocalizedStringKey? {
        if noOwnPosition {
            return "No own position known – set it in the settings (map). Without a centre there is no situation map."
        }
        if noTiles && projection != nil {
            return "No map tiles for this area (offline or not loaded) – heard nodes are still shown."
        }
        return nil
    }

    @ViewBuilder
    private var statusText: some View {
        if let message = statusMessage {
            Text(message)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(ScopePalette.mid)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
        }
    }

    private var routerIds: Set<UInt32> {
        settings.funkEchoScopeRouters ? Set(routers.map(\.nodeId)) : []
    }

    // MARK: Hit testing

    private func node(at location: CGPoint) -> UInt32? {
        let blip = scene.blips.values
            .map { (id: $0.nodeId, distance: hypot($0.point.x - location.x, $0.point.y - location.y)) }
            .filter { $0.distance <= ScopeLogic.blipRadius + 4 }
            .min { $0.distance < $1.distance }
        if let blip { return blip.id }
        guard settings.funkEchoScopeRouters else { return nil }
        return routers
            .map { (id: $0.nodeId, distance: hypot($0.point.x - location.x, $0.point.y - location.y)) }
            .filter { $0.distance <= 8 }
            .min { $0.distance < $1.distance }?
            .id
    }

    private func tooltip(for nodeId: UInt32) -> String? {
        if let blip = scene.blips[nodeId] {
            var line = "\(Int(blip.distanceKm.rounded(.toNearestOrEven))) km"
            if let hops = blip.hops { line += " · ↪ \(hops)" }
            if blip.viaMqtt { line += " · MQTT" }
            return "\(blip.fullName)\n\(line)"
        }
        if let router = routers.first(where: { $0.nodeId == nodeId }) {
            return "\(router.fullName)\n\(router.roleLabel)"
        }
        return nil
    }

    // MARK: Live

    private func ingest(_ observation: PacketObservation) {
        guard let projection else { return }
        let now = Date()
        scene.ingest(
            observation,
            myNodeId: coordinator.protocol_.currentNodeId,
            projection: projection,
            ttl: Double(settings.funkEchoScopeTtl),
            now: now,
            position: { position(of: $0) },
            name: { names(of: $0) }
        )
        if now < scene.animatingUntil { fastFrames = true }
    }

    private func ageLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: Self.ageTick)
            let now = Date()
            var aged = scene
            if aged.age(now: now) { scene = aged }
            let animating = now < scene.animatingUntil
            if animating != fastFrames { fastFrames = animating }
        }
    }

    private func routerLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: Self.routerRefresh)
            refreshRouters()   // routers learned meanwhile
        }
    }

    private func refreshRouters() {
        guard let projection, settings.funkEchoScopeRouters else {
            routers = []
            return
        }
        routers = appState.nodes.values
            .filter(\.isScopeRouter)
            .compactMap { node -> ScopeRouterMarker? in
                guard let pos = Self.position(of: node) else { return nil }
                let raw = projection.toScope(lat: pos.lat, lon: pos.lon)
                guard !projection.clampToRim(x: raw.x, y: raw.y, margin: 6).outside else { return nil }
                let names = Self.names(of: node)
                return ScopeRouterMarker(
                    nodeId: node.id,
                    point: CGPoint(x: raw.x, y: raw.y),
                    shortName: names.short,
                    fullName: names.full,
                    roleLabel: node.roleLabel
                )
            }
            .sorted { $0.nodeId < $1.nodeId }
    }

    private func position(of nodeId: UInt32) -> (lat: Double, lon: Double)? {
        guard let node = appState.node(forId: nodeId) else { return nil }
        return Self.position(of: node)
    }

    private static func position(of node: NodeInfo) -> (lat: Double, lon: Double)? {
        guard let lat = node.latitude, let lon = node.longitude, lat != 0 || lon != 0 else { return nil }
        return (lat, lon)
    }

    private func names(of nodeId: UInt32) -> (short: String, full: String) {
        let labels = RequestEchoNodeLabels(nodes: appState.nodes)
        return (labels.shortLabel(nodeId), labels.fullName(nodeId))
    }

    private static func names(of node: NodeInfo) -> (short: String, full: String) {
        let labels = RequestEchoNodeLabels(nodes: [node.id: node])
        return (labels.shortLabel(node.id), labels.fullName(node.id))
    }

    // MARK: Layout & base map

    private func relayout() async {
        let size = hostSize
        guard let radius = ScopeLogic.scopeRadius(for: size) else { return }
        scene.clear()   // old items were placed for another projection
        rawMap = nil
        mapImage = nil
        noTiles = false

        guard let center = appState.effectiveOwnCoordinate() else {
            projection = nil
            noOwnPosition = true
            routers = []
            return
        }
        noOwnPosition = false
        let projection = ScopeProjection(
            centerLat: center.latitude,
            centerLon: center.longitude,
            radiusKm: ScopeLogic.radiusKm,
            radiusPx: radius,
            centerX: size.width / 2,
            centerY: size.height / 2,
            maxUpscale: ScopeLogic.tileUpscale
        )
        self.projection = projection
        refreshRouters()

        if offlineManager.liveCacheDirectory == nil {
            await offlineManager.refresh()
        }
        guard !Task.isCancelled else { return }
        let runtime = MapRuntimeConfiguration(settings: settings)
        let configuration = MapTileOverlayConfiguration(
            descriptor: runtime.descriptor,
            liveCacheDirectory: offlineManager.liveCacheDirectory
                ?? FileManager.default.temporaryDirectory.appendingPathComponent("MeshHessen-TileCache", isDirectory: true),
            offlinePackageDirectories: offlineManager.packageDirectories,
            offlineOnly: runtime.offlineOnly
        )
        let width = Int(size.width.rounded(.up))
        let height = Int(size.height.rounded(.up))
        let build = Task.detached(priority: .userInitiated) {
            let tiles = await ScopeTileFetcher.fetch(configuration: configuration, projection: projection)
            guard !Task.isCancelled else { return (ScopeRawMap?.none, 0) }
            return (ScopeTileCompositor.composite(tiles: tiles, projection: projection, width: width, height: height), tiles.count)
        }
        // A relayout cancels this task; pass that on to the detached fetch.
        let result = await withTaskCancellationHandler {
            await build.value
        } onCancel: {
            build.cancel()
        }
        guard !Task.isCancelled, self.projection == projection else { return }
        rawMap = result.0
        noTiles = result.1 == 0
        if result.1 == 0 {
            AppLogger.shared.log("[Scope] No map tiles for zoom \(projection.zoom) around the own position", debug: true)
        }
    }

    private func remap() async {
        guard let rawMap else {
            mapImage = nil
            return
        }
        let brightness = settings.funkEchoScopeBrightness
        let image = await Task.detached(priority: .userInitiated) {
            ScopePhosphor.image(from: rawMap, brightnessPercent: brightness)
        }.value
        guard !Task.isCancelled, self.rawMap?.generation == rawMap.generation else { return }
        mapImage = image
    }
}

private struct MapRemapKey: Equatable {
    let generation: UUID?
    let brightness: Int
}

// MARK: - Rendering

enum ScopePalette {
    static let bright = Color(red: 0x53 / 255, green: 0xFF / 255, blue: 0xB0 / 255)
    static let mid = Color(red: 0x20 / 255, green: 0xC9 / 255, blue: 0x97 / 255)
    static let dim = Color(red: 0x17 / 255, green: 0x6B / 255, blue: 0x4E / 255)
    static let grid = Color(red: 0x14 / 255, green: 0x52 / 255, blue: 0x3C / 255)
    static let background = Color(red: 0x01 / 255, green: 0x05 / 255, blue: 0x03 / 255)
}

/// Rings, mast and router diamonds: a separate view with equatable inputs, so live packets
/// and the age tick do not redraw it.
private struct ScopeStaticLayer: View, Equatable {
    let projection: ScopeProjection
    let routers: [ScopeRouterMarker]

    var body: some View {
        Canvas { context, _ in
            ScopeStaticRenderer(projection: projection).draw(in: &context)
            ScopeRouterRenderer(routers: routers).draw(in: &context)
        }
    }
}

private func scopeCircle(_ center: CGPoint, _ radius: Double) -> Path {
    Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
}

/// Rim, range rings with labels, crosshair, north mark and our mast in the centre.
private struct ScopeStaticRenderer {
    let projection: ScopeProjection

    func draw(in context: inout GraphicsContext) {
        let center = CGPoint(x: projection.centerX, y: projection.centerY)
        let maxRadius = projection.radiusPx

        context.stroke(scopeCircle(center, maxRadius), with: .color(ScopePalette.dim), lineWidth: 1.5)

        // 25 / 50 km dashed, the last marking line at 75 km solid; the rim at 76 km is the clip edge.
        for km in ScopeLogic.ringsKm {
            let radius = maxRadius * km / ScopeLogic.radiusKm
            let isLast = km == ScopeLogic.ringsKm.last
            context.stroke(
                scopeCircle(center, radius),
                with: .color(isLast ? ScopePalette.dim.opacity(210 / 255) : ScopePalette.grid.opacity(120 / 255)),
                style: StrokeStyle(lineWidth: isLast ? 1.5 : 1, dash: isLast ? [] : [4, 4])
            )
            let label = Text("\(Int(km)) km")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(ScopePalette.dim.opacity(200 / 255))
            context.draw(label, at: CGPoint(x: center.x + 4, y: center.y - radius + 2), anchor: .topLeading)
        }

        var cross = Path()
        cross.move(to: CGPoint(x: center.x - maxRadius, y: center.y))
        cross.addLine(to: CGPoint(x: center.x + maxRadius, y: center.y))
        cross.move(to: CGPoint(x: center.x, y: center.y - maxRadius))
        cross.addLine(to: CGPoint(x: center.x, y: center.y + maxRadius))
        context.stroke(cross, with: .color(ScopePalette.grid.opacity(120 / 255)), lineWidth: 1)

        let north = Text(verbatim: "N")
            .font(.system(size: 11, weight: .bold, design: .monospaced))
            .foregroundStyle(ScopePalette.mid)
        context.draw(north, at: CGPoint(x: center.x, y: center.y - maxRadius - 16), anchor: .top)

        var mast = Path()
        mast.move(to: CGPoint(x: center.x, y: center.y - 7))
        mast.addLine(to: CGPoint(x: center.x - 4.8, y: center.y + 7))
        mast.addLine(to: CGPoint(x: center.x + 4.8, y: center.y + 7))
        mast.closeSubpath()
        mast.move(to: CGPoint(x: center.x - 3, y: center.y + 2.8))
        mast.addLine(to: CGPoint(x: center.x + 3, y: center.y + 2.8))
        mast.move(to: CGPoint(x: center.x - 2, y: center.y - 1.4))
        mast.addLine(to: CGPoint(x: center.x + 2, y: center.y - 1.4))
        mast.move(to: CGPoint(x: center.x, y: center.y - 7))
        mast.addLine(to: CGPoint(x: center.x, y: center.y - 10))
        context.drawLayer { layer in
            layer.addFilter(.shadow(color: ScopePalette.bright.opacity(0.9), radius: 6))
            layer.stroke(
                mast,
                with: .color(ScopePalette.bright),
                style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
            )
        }
    }
}

/// Infrastructure nodes with a known position as permanent diamonds with their short name.
private struct ScopeRouterRenderer {
    let routers: [ScopeRouterMarker]

    func draw(in context: inout GraphicsContext) {
        guard !routers.isEmpty else { return }
        var diamonds = Path()
        for router in routers {
            let p = router.point
            diamonds.move(to: CGPoint(x: p.x, y: p.y - 6))
            diamonds.addLine(to: CGPoint(x: p.x + 6, y: p.y))
            diamonds.addLine(to: CGPoint(x: p.x, y: p.y + 6))
            diamonds.addLine(to: CGPoint(x: p.x - 6, y: p.y))
            diamonds.closeSubpath()
        }
        context.fill(diamonds, with: .color(ScopePalette.mid.opacity(70 / 255)))
        context.stroke(diamonds, with: .color(ScopePalette.mid), lineWidth: 1.5)
        for router in routers {
            let label = Text(verbatim: router.shortName)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(ScopePalette.mid.opacity(200 / 255))
            context.draw(label, at: CGPoint(x: router.point.x + 8, y: router.point.y - 7), anchor: .topLeading)
        }
    }
}

/// Blips, traceroute paths and ring effects at `now`. Glows are drawn in one shadowed layer
/// per kind so the cost does not grow with one filter per item.
private struct ScopeLiveRenderer {
    let scene: ScopeScene
    let now: Date
    let ttl: Double
    let myNodeId: UInt32
    let routerIds: Set<UInt32>
    let hostSize: CGSize

    func draw(in context: inout GraphicsContext) {
        drawPaths(in: &context)
        drawBlips(in: &context)
        drawEffects(in: &context)
    }

    // MARK: Paths

    private func drawPaths(in context: inout GraphicsContext) {
        guard !scene.paths.isEmpty else { return }
        struct Stroke {
            let path: Path
            /// The reply's way back: thinner and dimmer from the start.
            let returnLeg: Bool
            /// Dash pattern only once the leg is drawn in.
            let dashed: Bool
            let opacity: Double
        }
        var strokes: [Stroke] = []
        var dots: [(point: CGPoint, opacity: Double, scale: Double)] = []
        var names: [(text: String, point: CGPoint, opacity: Double)] = []

        for item in scene.paths {
            guard let fade = ScopeLogic.fadeOpacity(remaining: item.expires.timeIntervalSince(now), ttl: ttl) else {
                continue
            }
            let holding = now < item.holdUntil
            for leg in item.legs {
                let elapsed = now.timeIntervalSince(leg.start)
                guard elapsed > 0 else { continue }
                let progress = min(elapsed / leg.duration, 1)
                var polyline = Path()
                polyline.addLines(leg.points)
                let drawn = progress < 1 ? polyline.trimmedPath(from: 0, to: progress) : polyline
                strokes.append(Stroke(
                    path: drawn,
                    returnLeg: leg.dashed,
                    dashed: leg.dashed && progress >= 1,
                    opacity: holding ? 1 : fade
                ))

                for index in leg.points.indices {
                    let sinceArrival = now.timeIntervalSince(leg.arrival(at: index))
                    guard sinceArrival >= 0 else { continue }
                    let pop = min(sinceArrival / ScopeLogic.relayPopDuration, 1)
                    let opacity = holding ? pop : fade
                    dots.append((leg.points[index], opacity, 0.2 + 0.8 * pop))
                    let nodeId = leg.nodeIds[index]
                    // Not ours (the mast), not one with a blip label, not one the router overlay names.
                    if nodeId != myNodeId, scene.blips[nodeId] == nil, !routerIds.contains(nodeId) {
                        names.append((leg.shortNames[index], leg.points[index], opacity))
                    }
                }
            }
        }

        context.drawLayer { layer in
            layer.addFilter(.shadow(color: ScopePalette.mid.opacity(0.8), radius: 4))
            for stroke in strokes {
                layer.stroke(
                    stroke.path,
                    with: .color(ScopePalette.mid.opacity((stroke.returnLeg ? 170 : 230) / 255 * stroke.opacity)),
                    style: StrokeStyle(
                        lineWidth: stroke.returnLeg ? 1.5 : 2,
                        lineCap: .round,
                        lineJoin: .round,
                        dash: stroke.dashed ? [6, 4.5] : []
                    )
                )
            }
        }
        for dot in dots {
            context.fill(scopeCircle(dot.point, 3 * dot.scale), with: .color(ScopePalette.mid.opacity(dot.opacity)))
        }
        for name in names {
            let text = Text(verbatim: name.text)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(ScopePalette.mid.opacity(230 / 255 * name.opacity))
            context.draw(text, at: CGPoint(x: name.point.x + 6, y: name.point.y + 3), anchor: .topLeading)
        }
    }

    // MARK: Blips

    private func drawBlips(in context: inout GraphicsContext) {
        guard !scene.blips.isEmpty else { return }
        let blips = scene.blips.values.sorted { $0.start < $1.start }
        var placed: [(blip: ScopeScene.Blip, opacity: Double, radius: Double)] = []
        for blip in blips {
            guard let opacity = ScopeLogic.fadeOpacity(remaining: blip.expires.timeIntervalSince(now), ttl: ttl) else {
                continue
            }
            let pop = ScopeLogic.backEaseOut(now.timeIntervalSince(blip.start) / ScopeLogic.popDuration)
            placed.append((blip, opacity, ScopeLogic.blipRadius * (0.2 + 0.8 * pop)))
        }

        context.drawLayer { layer in
            layer.addFilter(.shadow(color: ScopePalette.bright.opacity(0.9), radius: 6))
            for entry in placed {
                let circle = scopeCircle(entry.blip.point, entry.radius)
                let colour = ScopePalette.bright.opacity(entry.opacity)
                if entry.blip.outside {
                    layer.stroke(circle, with: .color(colour), lineWidth: 1.5)
                } else {
                    layer.fill(circle, with: .color(colour))
                }
            }
        }

        for entry in placed {
            let blip = entry.blip
            let text = ScopeLogic.blipLabel(
                shortName: blip.shortName,
                routerLabelled: routerIds.contains(blip.nodeId),
                outside: blip.outside,
                distanceKm: blip.distanceKm,
                hops: blip.hops
            )
            guard !text.isEmpty else { continue }
            let label = context.resolve(
                Text(verbatim: text)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(ScopePalette.mid.opacity(230 / 255 * entry.opacity))
            )
            let size = label.measure(in: CGSize(width: CGFloat.infinity, height: .infinity))
            // Keep the label inside the scope host.
            var x = blip.point.x - size.width / 2
            x = min(max(x, 2), max(2, hostSize.width - size.width - 2))
            var y = blip.point.y + ScopeLogic.blipRadius + 2
            if y + size.height > hostSize.height - 2 {
                y = blip.point.y - ScopeLogic.blipRadius - size.height - 2
            }
            context.draw(label, at: CGPoint(x: x, y: y), anchor: .topLeading)
        }
    }

    // MARK: Effects

    private func drawEffects(in context: inout GraphicsContext) {
        for effect in scene.effects {
            let elapsed = now.timeIntervalSince(effect.start)
            guard elapsed >= 0, elapsed < effect.duration else { continue }
            switch effect.kind {
            case .sonar(let station, let center):
                let distance = max(hypot(station.x - center.x, station.y - center.y), 12)
                let leg = ScopeLogic.ringDuration
                if elapsed < leg {
                    drawRing(in: &context, origin: station, target: distance, progress: elapsed / leg)
                } else if elapsed < 2 * leg {
                    drawRing(in: &context, origin: center, target: distance, progress: (elapsed - leg) / leg)
                } else {
                    drawFlash(in: &context, at: station, progress: (elapsed - 2 * leg) / ScopeLogic.flashDuration)
                }
            case .ring(let from, let to):
                let distance = max(hypot(to.x - from.x, to.y - from.y), 12)
                let leg = ScopeLogic.ringDuration
                if elapsed < leg {
                    drawRing(in: &context, origin: from, target: distance, progress: elapsed / leg)
                } else {
                    drawFlash(in: &context, at: to, progress: (elapsed - leg) / ScopeLogic.flashDuration)
                }
            case .pulse(let point):
                let progress = elapsed / ScopeLogic.pulseDuration
                let radius = 16 * (0.3 + 0.7 * progress)
                context.stroke(
                    scopeCircle(point, radius),
                    with: .color(ScopePalette.bright.opacity(0.8 * (1 - progress))),
                    lineWidth: 1.5
                )
            }
        }
    }

    /// Ring expanding from `origin` to `target` radius, fading from 0.9 to 0.25.
    private func drawRing(in context: inout GraphicsContext, origin: CGPoint, target: Double, progress: Double) {
        let radius = target * (0.04 + 0.96 * progress)
        context.stroke(
            scopeCircle(origin, radius),
            with: .color(ScopePalette.bright.opacity(0.9 - 0.65 * progress)),
            lineWidth: 2
        )
    }

    /// Short bright flash at a station (the ping "arriving").
    private func drawFlash(in context: inout GraphicsContext, at point: CGPoint, progress: Double) {
        let radius = 13 * (0.3 + 1.1 * progress)
        context.fill(scopeCircle(point, radius), with: .color(ScopePalette.bright.opacity(160 / 255 * (1 - progress))))
    }
}
