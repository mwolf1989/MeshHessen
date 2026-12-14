import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import MeshHessen

// Funk-Echo situation map ("Lagebild"): packet observations fed to it, the fixed-scale
// projection, the phosphor mapping and the scope's live decisions (ported from the Windows
// client's ScopeTests).

private let scopeMe: UInt32 = 0x75FB_6BAA
private let scopePeer: UInt32 = 0x9C94_2A1D
private let scopeR1: UInt32 = 0x1111_1111
private let scopeR2: UInt32 = 0x2222_2222

private func scopePacket(
    from: UInt32,
    to: UInt32,
    port: Meshtastic_PortNum,
    payload: Data = Data(),
    wantResponse: Bool = false,
    requestId: UInt32 = 0,
    hopStart: UInt32 = 3,
    hopLimit: UInt32 = 3
) -> Meshtastic_MeshPacket {
    var data = Meshtastic_Data()
    data.portnum = port
    data.payload = payload
    data.wantResponse = wantResponse
    data.requestID = requestId
    var packet = Meshtastic_MeshPacket()
    packet.from = from
    packet.to = to
    packet.id = 42
    packet.hopStart = hopStart
    packet.hopLimit = hopLimit
    packet.decoded = data
    return packet
}

@Suite("Scope packet observation")
struct PacketObservationTests {
    @Test("A text message observation carries hops and addressing")
    func textMessage() throws {
        let obs = try #require(PacketObservation.from(
            scopePacket(from: scopePeer, to: 0xFFFF_FFFF, port: .textMessageApp, hopStart: 3, hopLimit: 1),
            now: Date()
        ))
        #expect(obs.fromId == scopePeer)
        #expect(obs.isBroadcast)
        #expect(obs.hops == 2)
        #expect(!obs.isTraceroute)
        #expect(!obs.isRequest(to: scopeMe))
        #expect(obs.route == nil)
    }

    @Test("A traceroute request lists the relays so far and counts as a request to us")
    func tracerouteRequest() throws {
        var discovery = Meshtastic_RouteDiscovery()
        discovery.route = [scopeR1, scopeR2]
        let obs = try #require(PacketObservation.from(
            scopePacket(
                from: scopePeer, to: scopeMe, port: .tracerouteApp,
                payload: try discovery.serializedData(), wantResponse: true
            ),
            now: Date()
        ))
        #expect(obs.isTraceroute)
        #expect(!obs.isReply)
        #expect(obs.isRequest(to: scopeMe))
        #expect(obs.route == [scopeR1, scopeR2])
        #expect(obs.routeBack == nil)
    }

    @Test("A traceroute reply lists both legs and is no request")
    func tracerouteReply() throws {
        var discovery = Meshtastic_RouteDiscovery()
        discovery.route = [scopeR1]
        discovery.routeBack = [scopeR2]
        discovery.snrTowards = [10, 20]
        discovery.snrBack = [5, 6]
        let obs = try #require(PacketObservation.from(
            scopePacket(
                from: scopePeer, to: scopeMe, port: .tracerouteApp,
                payload: try discovery.serializedData(), requestId: 77
            ),
            now: Date()
        ))
        #expect(obs.isReply)
        #expect(!obs.isRequest(to: scopeMe))
        #expect(obs.route == [scopeR1])
        #expect(obs.routeBack == [scopeR2])
    }

    @Test("An admin packet to us is a request even without want_response")
    func adminRequest() throws {
        let obs = try #require(PacketObservation.from(
            scopePacket(from: scopePeer, to: scopeMe, port: .adminApp),
            now: Date()
        ))
        #expect(obs.isRequest(to: scopeMe))
        #expect(!obs.isRequest(to: 0))
    }

    @Test("Undecoded or senderless packets give no observation")
    func undecodedOrSenderless() {
        var encrypted = Meshtastic_MeshPacket()
        encrypted.from = scopePeer
        encrypted.to = scopeMe
        encrypted.encrypted = Data([1, 2, 3])
        #expect(PacketObservation.from(encrypted, now: Date()) == nil)
        #expect(PacketObservation.from(scopePacket(from: 0, to: scopeMe, port: .textMessageApp), now: Date()) == nil)
    }

    @Test("A malformed traceroute payload still yields an observation without a path")
    func malformedTraceroute() throws {
        let obs = try #require(PacketObservation.from(
            scopePacket(from: scopePeer, to: scopeMe, port: .tracerouteApp, payload: Data([0xFF, 0xFF, 0xFF])),
            now: Date()
        ))
        #expect(obs.route == nil)
    }
}

@Suite("Scope projection")
struct ScopeProjectionTests {
    private func frankfurt(radiusPx: Double = 250) -> ScopeProjection {
        ScopeProjection(centerLat: 50.11, centerLon: 8.68, radiusKm: 70, radiusPx: radiusPx, centerX: 300, centerY: 300)
    }

    @Test("The centre maps to the scope centre")
    func centre() {
        let p = frankfurt()
        let point = p.toScope(lat: 50.11, lon: 8.68)
        #expect(abs(point.x - 300) < 1e-6)
        #expect(abs(point.y - 300) < 1e-6)
    }

    @Test("Seventy km lands on the rim and north is up")
    func seventyKmOnRim() {
        let p = frankfurt()
        // ~70 km north: 70 / 111.2 degrees of latitude
        let north = p.toScope(lat: 50.11 + 70 / 111.2, lon: 8.68)
        #expect(abs(north.x - 300) < 0.05)
        #expect((p.radiusPx * 0.97)...(p.radiusPx * 1.03) ~= 300 - north.y)   // Mercator stretch at 50° is ~1 %
        // ~70 km east
        let east = p.toScope(lat: 50.11, lon: 8.68 + 70 / (111.32 * cos(50.11 * .pi / 180)))
        #expect(abs(east.y - 300) < 0.05)
        #expect((p.radiusPx * 0.97)...(p.radiusPx * 1.03) ~= east.x - 300)
    }

    @Test("Zoom is the coarsest level that needs little upscaling")
    func zoomChoice() {
        #expect(ScopeProjection.chooseZoom(lat: 50.11, radiusKm: 70, radiusPx: 250, minZoom: 6, maxZoom: 11, maxUpscale: 1.5) == 8)
        #expect(ScopeProjection.chooseZoom(lat: 50.11, radiusKm: 70, radiusPx: 400, minZoom: 6, maxZoom: 11, maxUpscale: 1.5) == 9)
        #expect(ScopeProjection.chooseZoom(lat: 50.11, radiusKm: 70, radiusPx: 5_000, minZoom: 6, maxZoom: 11, maxUpscale: 1.5) == 11)
    }

    @Test("The tile range covers the centre tile and tiles align with points")
    func tileRange() {
        let p = frankfurt()
        let range = p.tileRange()
        let world = ScopeProjection.worldPixel(lat: 50.11, lon: 8.68, zoom: p.zoom)
        let tileX = Int(world.x / 256)
        let tileY = Int(world.y / 256)
        #expect((range.x0...range.x1).contains(tileX))
        #expect((range.y0...range.y1).contains(tileY))

        let rect = p.tileRect(tileX: tileX, tileY: tileY)
        #expect((rect.x...(rect.x + rect.size)).contains(300))
        #expect((rect.y...(rect.y + rect.size)).contains(300))
    }

    @Test("Points beyond the rim are clamped onto it")
    func clampToRim() {
        let p = frankfurt()
        let far = p.toScope(lat: 50.11, lon: 10.5)   // ~130 km east
        let clamped = p.clampToRim(x: far.x, y: far.y, margin: 10)
        #expect(clamped.outside)
        #expect(abs(hypot(clamped.x - 300, clamped.y - 300) - (p.radiusPx - 10)) < 1e-3)
        #expect(abs(clamped.y - 300) < 0.05)

        let inside = p.clampToRim(x: 320, y: 290)
        #expect(!inside.outside)
        #expect(inside.x == 320 && inside.y == 290)
    }

    @Test("Haversine distance is sane")
    func haversine() {
        // Frankfurt → Mainz ≈ 32 km
        #expect((30.0...34.0).contains(ScopeProjection.distanceKm(lat1: 50.11, lon1: 8.68, lat2: 49.99, lon2: 8.27)))
        #expect(abs(ScopeProjection.distanceKm(lat1: 50.11, lon1: 8.68, lat2: 50.11, lon2: 8.68)) < 1e-6)
    }
}

@Suite("Scope phosphor mapping")
struct ScopePhosphorTests {
    private static let size = 100

    /// RGBA image of `background` with every tenth row in `line` (10 % of the pixels).
    private func striped(background: UInt8, line: UInt8) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: Self.size * Self.size * 4)
        for y in 0..<Self.size {
            let value = y % 10 == 0 ? line : background
            for x in 0..<Self.size {
                let i = (y * Self.size + x) * 4
                pixels[i] = value; pixels[i + 1] = value; pixels[i + 2] = value; pixels[i + 3] = 255
            }
        }
        return pixels
    }

    private func map(_ pixels: [UInt8], brightness: Int = 100) -> [UInt8] {
        ScopePhosphor.map(
            rgba: pixels, width: Self.size, height: Self.size,
            centerX: 50, centerY: 50, radius: 45, brightnessPercent: brightness
        )
    }

    /// RGBA of the pixel at (x, y).
    private func pixel(_ pixels: [UInt8], _ x: Int, _ y: Int) -> [UInt8] {
        let i = (y * Self.size + x) * 4
        return Array(pixels[i..<(i + 4)])
    }

    private func rgba(_ level: Int, brightness: Double = 1) -> [UInt8] {
        let colour = ScopePhosphor.ramp[level]
        return [
            UInt8(Double(colour.r) * brightness), UInt8(Double(colour.g) * brightness),
            UInt8(Double(colour.b) * brightness), 255,
        ]
    }

    // Samples stay inside 0.8 r (36 px) so the vignette does not change the level.

    @Test("A light map is inverted: lines glow, land goes dark")
    func lightMapInverted() {
        let mapped = map(striped(background: 255, line: 0))
        #expect(pixel(mapped, 50, 50) == rgba(5))   // row 50 is a line
        #expect(pixel(mapped, 50, 55) == rgba(0))
    }

    @Test("A dark map keeps its polarity")
    func darkMapKeepsPolarity() {
        let mapped = map(striped(background: 0, line: 255))
        #expect(pixel(mapped, 50, 50) == rgba(5))
        #expect(pixel(mapped, 50, 55) == rgba(0))
    }

    @Test("Pixels outside the circle are transparent")
    func outsideTransparent() {
        let mapped = map(striped(background: 255, line: 0))
        #expect(pixel(mapped, 0, 0) == [0, 0, 0, 0])
        #expect(pixel(mapped, 99, 50) == [0, 0, 0, 0])
        #expect(pixel(mapped, 50, 50)[3] == 255)
    }

    @Test("Brightness 50 halves the top ramp colour")
    func brightnessHalves() {
        let mapped = map(striped(background: 255, line: 0), brightness: 50)
        #expect(pixel(mapped, 50, 50) == rgba(5, brightness: 0.5))
        #expect(pixel(mapped, 50, 50) == [0x25, 0x74, 0x54, 255])
    }

    @Test("The vignette dims the rim")
    func vignette() {
        let mapped = map(striped(background: 255, line: 0))
        // Row 10 is a line; (50, 10) lies 40 px out, beyond 0.8 r.
        #expect(pixel(mapped, 50, 10)[1] < rgba(5)[1])
    }
}

@Suite("Scope live logic")
struct ScopeLogicTests {
    private func observation(
        from: UInt32 = scopePeer,
        to: UInt32,
        port: Meshtastic_PortNum,
        wantResponse: Bool = false,
        requestId: UInt32 = 0,
        route: [UInt32]? = nil,
        routeBack: [UInt32]? = nil
    ) -> PacketObservation {
        PacketObservation(
            fromId: from, toId: to, portnum: port, hops: 1, viaMqtt: false, timestamp: Date(),
            packetId: 1, wantResponse: wantResponse, requestId: requestId, route: route, routeBack: routeBack
        )
    }

    @Test("Requests and text DMs to us play the sonar ping")
    func sonarPing() {
        let request = observation(to: scopeMe, port: .positionApp, wantResponse: true)
        #expect(ScopeLogic.reaction(for: request, myNodeId: scopeMe, receiverLocated: false) == .sonarPing)
        let dm = observation(to: scopeMe, port: .textMessageApp)
        #expect(ScopeLogic.reaction(for: dm, myNodeId: scopeMe, receiverLocated: false) == .sonarPing)
        let admin = observation(to: scopeMe, port: .adminApp)
        #expect(ScopeLogic.reaction(for: admin, myNodeId: scopeMe, receiverLocated: false) == .sonarPing)
    }

    @Test("Other unicasts to us ring in once")
    func ringIn() {
        let reply = observation(to: scopeMe, port: .positionApp, requestId: 9)
        #expect(ScopeLogic.reaction(for: reply, myNodeId: scopeMe, receiverLocated: true) == .ringIn)
        let routing = observation(to: scopeMe, port: .routingApp)
        #expect(ScopeLogic.reaction(for: routing, myNodeId: scopeMe, receiverLocated: false) == .ringIn)
    }

    @Test("Overheard unicasts ring towards a located receiver, else pulse")
    func overheard() {
        let overheard = observation(to: scopeR1, port: .nodeinfoApp, wantResponse: true)
        #expect(ScopeLogic.reaction(for: overheard, myNodeId: scopeMe, receiverLocated: true) == .ringBetween(to: scopeR1))
        #expect(ScopeLogic.reaction(for: overheard, myNodeId: scopeMe, receiverLocated: false) == .pulse)
        let broadcast = observation(to: PacketObservation.broadcast, port: .textMessageApp)
        #expect(ScopeLogic.reaction(for: broadcast, myNodeId: scopeMe, receiverLocated: true) == .pulse)
    }

    @Test("Traceroute request path: origin, relays so far, destination")
    func tracerouteRequestLegs() {
        let request = observation(to: scopeMe, port: .tracerouteApp, wantResponse: true, route: [scopeR1, scopeR2])
        #expect(ScopeLogic.tracerouteLegs(for: request) == [
            ScopePathLegSpec(nodeIds: [scopePeer, scopeR1, scopeR2, scopeMe], dashed: false),
        ])
        let broadcast = observation(to: PacketObservation.broadcast, port: .tracerouteApp, route: [scopeR1])
        #expect(ScopeLogic.tracerouteLegs(for: broadcast) == [
            ScopePathLegSpec(nodeIds: [scopePeer, scopeR1], dashed: false),
        ])
    }

    @Test("Traceroute reply: forward leg, then the dashed way back")
    func tracerouteReplyLegs() {
        let reply = observation(
            from: scopePeer, to: scopeMe, port: .tracerouteApp, requestId: 5, route: [scopeR1], routeBack: [scopeR2]
        )
        #expect(ScopeLogic.tracerouteLegs(for: reply) == [
            ScopePathLegSpec(nodeIds: [scopeMe, scopeR1, scopePeer], dashed: false),
            ScopePathLegSpec(nodeIds: [scopePeer, scopeR2, scopeMe], dashed: true),
        ])
        #expect(ScopeLogic.tracerouteLegs(for: observation(to: scopeMe, port: .textMessageApp)).isEmpty)
    }

    @Test("Paths draw in at ~300 px/s within 0.7…3 s")
    func pathDuration() {
        #expect(ScopeLogic.pathDuration(length: 10) == 0.7)
        #expect(abs(ScopeLogic.pathDuration(length: 500) - 1.65) < 1e-9)
        #expect(ScopeLogic.pathDuration(length: 5_000) == 3)
    }

    @Test("Items fade over the last third of their life")
    func fade() {
        #expect(ScopeLogic.fadeOpacity(remaining: 0, ttl: 45) == nil)
        #expect(ScopeLogic.fadeOpacity(remaining: 30, ttl: 45) == 1)
        #expect(abs((ScopeLogic.fadeOpacity(remaining: 7.875, ttl: 45) ?? 0) - 0.5) < 1e-9)   // window 15.75 s
        #expect(ScopeLogic.fadeOpacity(remaining: 0.1, ttl: 45) == 0.08)
    }

    @Test("Blip labels: hop suffix, router overlay and stations beyond the rim")
    func labels() {
        #expect(ScopeLogic.blipLabel(shortName: "ABC", routerLabelled: false, outside: false, distanceKm: 10, hops: 2) == "ABC ↪2")
        #expect(ScopeLogic.blipLabel(shortName: "ABC", routerLabelled: false, outside: false, distanceKm: 10, hops: 0) == "ABC")
        #expect(ScopeLogic.blipLabel(shortName: "ABC", routerLabelled: true, outside: false, distanceKm: 10, hops: 3) == "↪3")
        #expect(ScopeLogic.blipLabel(shortName: "ABC", routerLabelled: true, outside: false, distanceKm: 10, hops: nil).isEmpty)
        #expect(ScopeLogic.blipLabel(shortName: "ABC", routerLabelled: false, outside: true, distanceKm: 130.4, hops: 1)
            == "ABC · 130 km (outside)")
    }

    @Test("Scope radius leaves room for the north mark")
    func radius() {
        #expect(ScopeLogic.scopeRadius(for: CGSize(width: 600, height: 400)) == 182)
        #expect(ScopeLogic.scopeRadius(for: CGSize(width: 70, height: 400)) == nil)
    }

    @Test("Only router, router-client, repeater and router-late are scope routers")
    func scopeRouterRoles() {
        #expect(NodeInfo.isScopeRouterRole(.router))
        #expect(NodeInfo.isScopeRouterRole(.routerClient))
        #expect(NodeInfo.isScopeRouterRole(.repeater))
        #expect(NodeInfo.isScopeRouterRole(.routerLate))
        #expect(!NodeInfo.isScopeRouterRole(.clientBase))
        #expect(!NodeInfo.isScopeRouterRole(.client))

        let node = NodeInfo(id: 1, nodeId: "!00000001", shortName: "R", longName: "Router")
        node.role = String(describing: Meshtastic_Config.DeviceConfig.Role.routerLate)
        #expect(node.isScopeRouter)
        node.role = String(describing: Meshtastic_Config.DeviceConfig.Role.clientBase)
        #expect(!node.isScopeRouter)
        #expect(node.isInfrastructure == false)   // set by the protocol service, not derived
    }
}

@Suite("Scope scene")
struct ScopeSceneTests {
    private let projection = ScopeProjection(
        centerLat: 50.11, centerLon: 8.68, radiusKm: 76, radiusPx: 250, centerX: 300, centerY: 300, maxUpscale: 2
    )
    private let positions: [UInt32: (lat: Double, lon: Double)] = [
        scopePeer: (50.2, 8.7),
        scopeR1: (50.0, 8.6),
    ]

    private func ingest(_ scene: inout ScopeScene, _ observation: PacketObservation, now: Date) {
        scene.ingest(
            observation, myNodeId: scopeMe, projection: projection, ttl: 45, now: now,
            position: { positions[$0] }, name: { (String(format: "%04x", $0 & 0xFFFF), "Node") }
        )
    }

    private func observation(from: UInt32, to: UInt32, port: Meshtastic_PortNum, route: [UInt32]? = nil) -> PacketObservation {
        PacketObservation(
            fromId: from, toId: to, portnum: port, hops: 0, viaMqtt: false, timestamp: Date(),
            packetId: 1, wantResponse: false, requestId: 0, route: route, routeBack: nil
        )
    }

    @Test("A located sender gets a blip; hearing it again extends its life")
    func blipExtends() {
        var scene = ScopeScene()
        let start = Date(timeIntervalSince1970: 1_000)
        ingest(&scene, observation(from: scopePeer, to: PacketObservation.broadcast, port: .textMessageApp), now: start)
        #expect(scene.blips.count == 1)
        #expect(scene.effects.count == 1)
        ingest(&scene, observation(from: scopePeer, to: PacketObservation.broadcast, port: .textMessageApp),
               now: start.addingTimeInterval(30))
        #expect(scene.blips.count == 1)
        #expect(scene.blips[scopePeer]?.expires == start.addingTimeInterval(75))

        scene.age(now: start.addingTimeInterval(50))
        #expect(scene.blips.count == 1)
        #expect(scene.effects.isEmpty)
        scene.age(now: start.addingTimeInterval(76))
        #expect(scene.blips.isEmpty)
    }

    @Test("A sender without position is counted, its traceroute still drawn")
    func unplacedTraceroute() {
        var scene = ScopeScene()
        let now = Date()
        // Unknown sender → R1 (located) → us (the centre).
        ingest(&scene, observation(from: 0x0BAD, to: scopeMe, port: .tracerouteApp, route: [scopeR1]), now: now)
        #expect(scene.unplaced == 1)
        #expect(scene.blips.isEmpty)
        #expect(scene.paths.count == 1)
        let leg = scene.paths[0].legs[0]
        #expect(leg.nodeIds == [scopeR1, scopeMe])
        #expect(leg.points.last == CGPoint(x: 300, y: 300))
        #expect(scene.animatingUntil > now)
    }
}

@Suite("Scope base map")
struct ScopeBaseMapTests {
    /// 256 × 256 PNG: top half white, bottom half black.
    private func topWhiteTile() throws -> Data {
        let side = 256
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        for y in 0..<side {
            let value: UInt8 = y < side / 2 ? 255 : 0
            for x in 0..<side {
                let i = (y * side + x) * 4
                pixels[i] = value; pixels[i + 1] = value; pixels[i + 2] = value; pixels[i + 3] = 255
            }
        }
        let image = try #require(ScopePhosphor.cgImage(rgba: pixels, width: side, height: side))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func luminance(_ raw: ScopeRawMap, _ x: Int, _ y: Int) -> UInt8 {
        raw.rgba[(y * raw.width + x) * 4 + 1]
    }

    @Test("The composite keeps tiles upright (north at the top)")
    func compositeOrientation() throws {
        // The centre tile drawn at the scope's scale; sample just above and below its middle.
        let projection = ScopeProjection(
            centerLat: 50.11, centerLon: 8.68, radiusKm: 76, radiusPx: 250, centerX: 300, centerY: 300, maxUpscale: 2
        )
        let world = ScopeProjection.worldPixel(lat: 50.11, lon: 8.68, zoom: projection.zoom)
        let tileX = Int(world.x / 256)
        let tileY = Int(world.y / 256)
        let raw = try #require(ScopeTileCompositor.composite(
            tiles: [ScopeTile(x: tileX, y: tileY, data: try topWhiteTile())],
            projection: projection, width: 600, height: 600
        ))
        let rect = projection.tileRect(tileX: tileX, tileY: tileY)
        let midX = Int(rect.x + rect.size / 2)
        let upper = Int(rect.y + rect.size * 0.25)
        let lower = Int(rect.y + rect.size * 0.75)
        try #require((0..<600).contains(upper) && (0..<600).contains(lower) && (0..<600).contains(midX))
        #expect(luminance(raw, midX, upper) > 200)
        #expect(luminance(raw, midX, lower) < 50)
    }

    @Test("Tiles load through CachingTileOverlay outside a map view")
    func fetchThroughOverlay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ScopeTiles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let package = root.appendingPathComponent("package", isDirectory: true)
        let projection = ScopeProjection(
            centerLat: 50.11, centerLon: 8.68, radiusKm: 76, radiusPx: 250, centerX: 300, centerY: 300, maxUpscale: 2
        )
        let world = ScopeProjection.worldPixel(lat: 50.11, lon: 8.68, zoom: projection.zoom)
        let tileX = Int(world.x / 256)
        let tileY = Int(world.y / 256)
        let source = MapTileSource.osm
        let file = package
            .appendingPathComponent("tiles/\(source.rawValue)/\(projection.zoom)/\(tileX)", isDirectory: true)
            .appendingPathComponent("\(tileY).\(source.fileExtension)")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tileData = try topWhiteTile()
        try tileData.write(to: file)

        let configuration = MapTileOverlayConfiguration(
            descriptor: MapTileSourceDescriptor(source: source, urlTemplate: "https://tile.invalid/{z}/{x}/{y}.png"),
            liveCacheDirectory: root.appendingPathComponent("cache", isDirectory: true),
            offlinePackageDirectories: [package],
            offlineOnly: true
        )
        let tiles = await ScopeTileFetcher.fetch(configuration: configuration, projection: projection)
        #expect(tiles.count == 1)
        #expect(tiles.first?.x == tileX && tiles.first?.y == tileY)
        #expect(tiles.first?.data == tileData)
    }
}

@Suite("Scope settings")
struct ScopeSettingsTests {
    @Test("Defaults match Windows and stored values are clamped on read")
    func defaultsAndClamping() throws {
        let suite = "ScopeSettingsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = SettingsService(defaults: defaults)
        #expect(settings.funkEchoScopeTtl == 45)
        #expect(settings.funkEchoScopeBrightness == 25)
        #expect(settings.funkEchoScopeRouters)

        settings.funkEchoScopeTtl = 55
        settings.funkEchoScopeBrightness = 70
        settings.funkEchoScopeRouters = false
        let reloaded = SettingsService(defaults: defaults)
        #expect(reloaded.funkEchoScopeTtl == 55)
        #expect(reloaded.funkEchoScopeBrightness == 70)
        #expect(!reloaded.funkEchoScopeRouters)

        defaults.set(5, forKey: "funkEchoScopeTtl")
        defaults.set(500, forKey: "funkEchoScopeBrightness")
        #expect(reloaded.funkEchoScopeTtl == 30)
        #expect(reloaded.funkEchoScopeBrightness == 100)
    }
}
