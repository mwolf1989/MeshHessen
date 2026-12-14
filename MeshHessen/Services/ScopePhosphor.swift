import CoreGraphics
import Foundation
import ImageIO
import MapKit

/// Phosphor-green mapping of the situation map's tile composite (port of the Windows client's
/// `MapToPhosphor`). Pure and allocation-light so it can run off the main actor; the raw
/// composite stays cached so the brightness slider only re-maps.
enum ScopePhosphor {
    /// 6-step phosphor ramp, dark → bright (R, G, B).
    static let ramp: [(r: UInt8, g: UInt8, b: UInt8)] = [
        (0x01, 0x05, 0x03), (0x06, 0x24, 0x18), (0x0C, 0x44, 0x2E),
        (0x14, 0x6E, 0x4B), (0x20, 0xA6, 0x72), (0x4A, 0xE8, 0xA8),
    ]

    /// Maps an RGBA buffer (byte 0 = R, premultiplied alpha, `width * 4` bytes per row) to the
    /// phosphor ramp. Luminance is stretched between its 3 % and 97 % percentiles inside the
    /// circle (median ± 60 for nearly flat input), light maps (median > 128) are inverted so land
    /// goes dark and lines glow, `pow(v, 1.5)` pushes area fills into the dark steps, and beyond
    /// 0.8 r a vignette dims by up to 60 %. Brightness (10…100 %) scales the whole ramp.
    /// Pixels outside the circle become fully transparent.
    nonisolated static func map(
        rgba: [UInt8],
        width: Int,
        height: Int,
        centerX: Double,
        centerY: Double,
        radius: Double,
        brightnessPercent: Int
    ) -> [UInt8] {
        let stride = width * 4
        guard width > 0, height > 0, rgba.count >= stride * height else { return rgba }
        let bright = Double(min(max(brightnessPercent, 10), 100)) / 100.0
        let radiusSquared = radius * radius

        func luminance(_ px: UnsafeBufferPointer<UInt8>, _ i: Int) -> Int {
            (299 * Int(px[i]) + 587 * Int(px[i + 1]) + 114 * Int(px[i + 2])) / 1000
        }

        // Luminance histogram inside the circle (every second pixel) → percentile stretch.
        var histogram = [Int](repeating: 0, count: 256)
        var total = 0
        rgba.withUnsafeBufferPointer { px in
            for y in Swift.stride(from: 0, to: height, by: 2) {
                let dy = Double(y) - centerY
                for x in Swift.stride(from: 0, to: width, by: 2) {
                    let dx = Double(x) - centerX
                    if dx * dx + dy * dy > radiusSquared { continue }
                    histogram[luminance(px, y * stride + x * 4)] += 1
                    total += 1
                }
            }
        }
        func percentile(_ q: Double) -> Int {
            if total == 0 { return q < 0.5 ? 0 : 255 }
            let target = Int(q * Double(total))
            var seen = 0
            for value in 0..<256 {
                seen += histogram[value]
                if seen >= target { return value }
            }
            return 255
        }
        var low = percentile(0.03)
        var high = percentile(0.97)
        let median = percentile(0.5)
        if high - low < 40 {   // nearly flat input
            low = max(0, median - 60)
            high = min(255, median + 60)
        }
        let invert = median > 128
        let span = Double(max(1, high - low))

        let levels = ramp.count - 1
        let scaled = ramp.map { (
            r: UInt8(Double($0.r) * bright),
            g: UInt8(Double($0.g) * bright),
            b: UInt8(Double($0.b) * bright)
        ) }

        var output = rgba
        rgba.withUnsafeBufferPointer { px in
            output.withUnsafeMutableBufferPointer { out in
                for y in 0..<height {
                    let dy = Double(y) - centerY
                    for x in 0..<width {
                        let i = y * stride + x * 4
                        let dx = Double(x) - centerX
                        let distance = (dx * dx + dy * dy).squareRoot()
                        if distance > radius {
                            out[i] = 0; out[i + 1] = 0; out[i + 2] = 0; out[i + 3] = 0
                            continue
                        }
                        var v = min(max((Double(luminance(px, i)) - Double(low)) / span, 0), 1)
                        if invert { v = 1 - v }
                        v = pow(v, 1.5)
                        let vignette = distance > radius * 0.8 ? 1 - (distance - radius * 0.8) / (radius * 0.2) * 0.6 : 1
                        let level = Int((min(max(v * vignette, 0), 1) * Double(levels)).rounded(.toNearestOrEven))
                        let colour = scaled[level]
                        out[i] = colour.r
                        out[i + 1] = colour.g
                        out[i + 2] = colour.b
                        out[i + 3] = 255
                    }
                }
            }
        }
        return output
    }
}

// MARK: - Base map pipeline

/// Tile composite of the scope before the phosphor mapping (kept for the brightness slider).
struct ScopeRawMap: Sendable {
    let generation: UUID
    /// RGBA, premultiplied, row 0 = top.
    let rgba: [UInt8]
    let width: Int
    let height: Int
    let centerX: Double
    let centerY: Double
    let radius: Double
}

extension ScopePhosphor {
    /// Phosphor image of a raw composite at the given brightness.
    nonisolated static func image(from raw: ScopeRawMap, brightnessPercent: Int) -> CGImage? {
        let mapped = map(
            rgba: raw.rgba, width: raw.width, height: raw.height,
            centerX: raw.centerX, centerY: raw.centerY, radius: raw.radius,
            brightnessPercent: brightnessPercent
        )
        return cgImage(rgba: mapped, width: raw.width, height: raw.height)
    }

    nonisolated static func cgImage(rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

/// One fetched OSM tile (XYZ, y = 0 at the north edge).
struct ScopeTile: Sendable {
    let x: Int
    let y: Int
    let data: Data
}

/// Fetches the tiles covering the scope through `CachingTileOverlay` — offline packages, then
/// the tile cache, then the network — so the scope never bypasses the map's cache.
enum ScopeTileFetcher {
    nonisolated static func fetch(
        configuration: MapTileOverlayConfiguration,
        projection: ScopeProjection
    ) async -> [ScopeTile] {
        let overlay = CachingTileOverlay(configuration: configuration)
        let range = projection.tileRange()
        let zoom = projection.zoom
        return await withTaskGroup(of: ScopeTile?.self) { group in
            for x in range.x0...range.x1 {
                for y in range.y0...range.y1 {
                    group.addTask {
                        guard !Task.isCancelled,
                              let data = await loadTile(overlay, x: x, y: y, zoom: zoom),
                              !data.isEmpty
                        else { return nil }
                        return ScopeTile(x: x, y: y, data: data)
                    }
                }
            }
            var tiles: [ScopeTile] = []
            for await tile in group {
                if let tile { tiles.append(tile) }
            }
            return tiles
        }
    }

    /// One tile; nil when it is not available (offline, missing or failed).
    nonisolated static func loadTile(_ overlay: CachingTileOverlay, x: Int, y: Int, zoom: Int) async -> Data? {
        await withCheckedContinuation { continuation in
            let path = MKTileOverlayPath(x: x, y: y, z: zoom, contentScaleFactor: 1)
            overlay.loadTile(at: path) { data, _ in
                // The overlay's network callback holds it only weakly: keep it alive until here.
                withExtendedLifetime(overlay) {
                    continuation.resume(returning: data)
                }
            }
        }
    }
}

/// Draws fetched tiles at scope scale into an RGBA composite (nearest-neighbour, black background).
enum ScopeTileCompositor {
    nonisolated static func composite(
        tiles: [ScopeTile],
        projection: ScopeProjection,
        width: Int,
        height: Int
    ) -> ScopeRawMap? {
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .none   // blocky enlargement = the pixel look
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            for tile in tiles {
                guard let source = CGImageSourceCreateWithData(tile.data as CFData, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
                else { continue }
                let rect = projection.tileRect(tileX: tile.x, tileY: tile.y)
                let side = rect.size + 0.5
                // CGContext is y-up while the scope is y-down: row 0 of the buffer is the top.
                context.draw(
                    image,
                    in: CGRect(x: rect.x, y: Double(height) - rect.y - side, width: side, height: side)
                )
            }
            return true
        }
        guard drawn else { return nil }
        return ScopeRawMap(
            generation: UUID(),
            rgba: pixels,
            width: width,
            height: height,
            centerX: projection.centerX,
            centerY: projection.centerY,
            radius: projection.radiusPx
        )
    }
}
