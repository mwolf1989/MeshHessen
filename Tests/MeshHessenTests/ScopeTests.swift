import Foundation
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
