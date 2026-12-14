import Foundation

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
