import Foundation

/// Fixed-scale situation map ("Lagebild"): our position in the centre, a circle of `radiusKm`
/// around it, no zoom. Web-Mercator world pixels are the common frame for raster tiles and
/// node markers; the tile zoom is chosen so tiles are drawn close to 1:1 (at most slightly
/// upscaled), which gives the coarse look on purpose. Port of the Windows `ScopeProjection`.
struct ScopeProjection: Equatable, Sendable {
    static let earthCircumferenceKm = 40_075.016686
    private static let maxLatitude = 85.05112878

    let centerLat: Double
    let centerLon: Double
    let radiusKm: Double
    let radiusPx: Double
    let centerX: Double
    let centerY: Double
    let zoom: Int
    /// Scale from tile pixels (world px at `zoom`) to scope pixels.
    let tileScale: Double
    var pxPerKm: Double { radiusPx / radiusKm }

    /// Centre in world px at `zoom`.
    private let worldCenterX: Double
    private let worldCenterY: Double

    init(
        centerLat: Double,
        centerLon: Double,
        radiusKm: Double,
        radiusPx: Double,
        centerX: Double,
        centerY: Double,
        minZoom: Int = 6,
        maxZoom: Int = 11,
        maxUpscale: Double = 1.5
    ) {
        self.centerLat = centerLat
        self.centerLon = centerLon
        self.radiusKm = radiusKm
        self.radiusPx = radiusPx
        self.centerX = centerX
        self.centerY = centerY
        let zoom = Self.chooseZoom(
            lat: centerLat, radiusKm: radiusKm, radiusPx: radiusPx,
            minZoom: minZoom, maxZoom: maxZoom, maxUpscale: maxUpscale
        )
        self.zoom = zoom
        tileScale = radiusPx / radiusKm * Self.kmPerWorldPixel(lat: centerLat, zoom: zoom)
        (worldCenterX, worldCenterY) = Self.worldPixel(lat: centerLat, lon: centerLon, zoom: zoom)
    }

    /// Ground size of one world pixel at `zoom` on the given latitude.
    nonisolated static func kmPerWorldPixel(lat: Double, zoom: Int) -> Double {
        earthCircumferenceKm * cos(lat * .pi / 180) / (256.0 * Double(1 << zoom))
    }

    /// Smallest zoom whose tiles need at most `maxUpscale`× enlargement to fill the scope —
    /// coarse tiles, drawn big, is the intended look.
    nonisolated static func chooseZoom(
        lat: Double,
        radiusKm: Double,
        radiusPx: Double,
        minZoom: Int,
        maxZoom: Int,
        maxUpscale: Double
    ) -> Int {
        let pxPerKm = radiusPx / radiusKm
        for zoom in minZoom...maxZoom where pxPerKm * kmPerWorldPixel(lat: lat, zoom: zoom) <= maxUpscale {
            return zoom
        }
        return maxZoom
    }

    /// Web-Mercator world pixel of a geographic point at `zoom` (256 px tiles).
    nonisolated static func worldPixel(lat: Double, lon: Double, zoom: Int) -> (x: Double, y: Double) {
        let n = 256.0 * Double(1 << zoom)
        let x = (lon + 180.0) / 360.0 * n
        let latRad = min(max(lat, -maxLatitude), maxLatitude) * .pi / 180
        let y = (1 - log(tan(latRad) + 1 / cos(latRad)) / .pi) / 2 * n
        return (x, y)
    }

    /// Scope pixel of a geographic point (may lie outside the circle).
    func toScope(lat: Double, lon: Double) -> (x: Double, y: Double) {
        let world = Self.worldPixel(lat: lat, lon: lon, zoom: zoom)
        return (centerX + (world.x - worldCenterX) * tileScale, centerY + (world.y - worldCenterY) * tileScale)
    }

    /// Top-left scope pixel of an OSM tile (x/y at `zoom`) and its drawn size.
    func tileRect(tileX: Int, tileY: Int) -> (x: Double, y: Double, size: Double) {
        let worldX = Double(tileX) * 256.0
        let worldY = Double(tileY) * 256.0
        return (
            centerX + (worldX - worldCenterX) * tileScale,
            centerY + (worldY - worldCenterY) * tileScale,
            256.0 * tileScale
        )
    }

    /// OSM tile range (inclusive) covering the scope circle at `zoom`.
    func tileRange() -> (x0: Int, x1: Int, y0: Int, y1: Int) {
        let half = radiusPx / tileScale   // scope radius in world px
        let maxIndex = (1 << zoom) - 1
        func tile(_ value: Double) -> Int { min(max(Int((value / 256.0).rounded(.down)), 0), maxIndex) }
        return (
            tile(worldCenterX - half), tile(worldCenterX + half),
            tile(worldCenterY - half), tile(worldCenterY + half)
        )
    }

    /// Great-circle distance (haversine).
    nonisolated static func distanceKm(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let earthRadius = 6_371.0
        let dLat = (lat2 - lat1) * .pi / 180
        let dLon = (lon2 - lon1) * .pi / 180
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1 * .pi / 180) * cos(lat2 * .pi / 180) * sin(dLon / 2) * sin(dLon / 2)
        return earthRadius * 2 * atan2(sqrt(a), sqrt(1 - a))
    }

    /// Keeps a scope point inside the circle: points beyond the rim move onto it (minus
    /// `margin`) so distant stations still show at their bearing.
    func clampToRim(x: Double, y: Double, margin: Double = 0) -> (x: Double, y: Double, outside: Bool) {
        let dx = x - centerX
        let dy = y - centerY
        let distance = sqrt(dx * dx + dy * dy)
        let radius = max(1, radiusPx - margin)
        guard distance > radius else { return (x, y, false) }
        return (centerX + dx / distance * radius, centerY + dy / distance * radius, true)
    }
}
