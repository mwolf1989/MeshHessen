import Foundation

/// Great-circle helpers for "here → node" information.
enum GeoMath {
    /// Whether a position can exist. Received ones may be damaged, and the map renderers
    /// do not accept a latitude beyond the poles.
    nonisolated static func isValidCoordinate(latitude: Double, longitude: Double) -> Bool {
        (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }

    /// Initial great-circle bearing from `start` to `end` in degrees, 0 ..< 360 (0 = north).
    /// Windows `NodeInfoWindow.BearingDeg`.
    nonisolated static func bearingDegrees(
        from start: (latitude: Double, longitude: Double),
        to end: (latitude: Double, longitude: Double)
    ) -> Double {
        let deltaLongitude = (end.longitude - start.longitude) * .pi / 180
        let startLatitude = start.latitude * .pi / 180
        let endLatitude = end.latitude * .pi / 180
        let y = sin(deltaLongitude) * cos(endLatitude)
        let x = cos(startLatitude) * sin(endLatitude)
            - sin(startLatitude) * cos(endLatitude) * cos(deltaLongitude)
        let degrees = atan2(y, x) * 180 / .pi
        return (degrees + 360).truncatingRemainder(dividingBy: 360)
    }

    /// Haversine distance in metres.
    nonisolated static func distanceMeters(
        from start: (latitude: Double, longitude: Double),
        to end: (latitude: Double, longitude: Double)
    ) -> Double {
        let earthRadius = 6_371_000.0
        let deltaLatitude = (end.latitude - start.latitude) * .pi / 180
        let deltaLongitude = (end.longitude - start.longitude) * .pi / 180
        let a = sin(deltaLatitude / 2) * sin(deltaLatitude / 2)
            + cos(start.latitude * .pi / 180) * cos(end.latitude * .pi / 180)
            * sin(deltaLongitude / 2) * sin(deltaLongitude / 2)
        return earthRadius * 2 * atan2(sqrt(a), sqrt(1 - a))
    }

    /// "850 m" or "1.2 km".
    nonisolated static func formattedDistance(_ meters: Double) -> String {
        meters < 1_000 ? String(format: "%.0f m", meters) : String(format: "%.1f km", meters / 1_000)
    }

    /// "47° NE": rounded degrees plus one of eight compass points (German N, NO, O, SO, …).
    nonisolated static func formattedBearing(_ degrees: Double) -> String {
        var sector = Int((degrees / 45).rounded()) % 8
        if sector < 0 { sector += 8 }
        var shown = Int(degrees.rounded()) % 360
        if shown < 0 { shown += 360 }
        return "\(shown)° \(compassPoint(sector))"
    }

    private nonisolated static func compassPoint(_ sector: Int) -> String {
        switch sector {
        case 1: String(localized: "compass.ne", defaultValue: "NE")
        case 2: String(localized: "compass.e", defaultValue: "E")
        case 3: String(localized: "compass.se", defaultValue: "SE")
        case 4: String(localized: "compass.s", defaultValue: "S")
        case 5: String(localized: "compass.sw", defaultValue: "SW")
        case 6: String(localized: "compass.w", defaultValue: "W")
        case 7: String(localized: "compass.nw", defaultValue: "NW")
        default: String(localized: "compass.n", defaultValue: "N")
        }
    }
}
