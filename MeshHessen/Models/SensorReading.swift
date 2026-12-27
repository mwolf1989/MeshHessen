import Foundation

/// One sensor metric of a node within a period: the newest value and the spread.
struct SensorReading: Equatable, Sendable {
    let metric: TelemetrySeriesMetric
    let latest: Double
    let latestAt: Date
    let minimum: Double
    let maximum: Double
    let average: Double
    let count: Int
}

/// The groups of the sensor values in a node's telemetry window, in display order.
enum SensorGroup: String, CaseIterable, Identifiable, Sendable {
    case environment, airQuality, soilWater, power, health, host, pax

    var id: String { rawValue }

    var title: String {
        switch self {
        case .environment: return String(localized: "Environment")
        case .airQuality: return String(localized: "Air Quality")
        case .soilWater: return String(localized: "Soil and Water")
        case .power: return String(localized: "Power Channels")
        case .health: return String(localized: "Health")
        case .host: return String(localized: "Host")
        case .pax: return String(localized: "Pax counter")
        }
    }

    /// The request that refreshes the group; nil where the firmware has none.
    var request: NodeInfoRequestType? {
        switch self {
        case .environment: return .environmentMetrics
        case .airQuality: return .airQualityMetrics
        case .power: return .powerMetrics
        case .host: return .hostMetrics
        case .pax: return .paxCounter
        case .soilWater, .health: return nil
        }
    }

    var metrics: [TelemetrySeriesMetric] {
        switch self {
        case .environment:
            return [
                .temperature, .relativeHumidity, .barometricPressure, .gasResistance, .iaq,
                .environmentVoltage, .environmentCurrent, .distance, .weight,
                .lux, .whiteLux, .irLux, .uvLux, .radiation,
                .windDirection, .windSpeed, .windGust, .windLull, .rainfall1Hour, .rainfall24Hours,
                .lightningStrikeCount1Hour, .lightningDistance,
            ]
        case .airQuality:
            return [
                .co2, .co2Temperature, .co2Humidity,
                .pm10Standard, .pm25Standard, .pm40Standard, .pm100Standard,
                .pm10Environmental, .pm25Environmental, .pm100Environmental,
                .particles03Um, .particles05Um, .particles10Um, .particles25Um, .particles40Um,
                .particles50Um, .particles100Um, .particlesTypicalSize,
                .pmTemperature, .pmHumidity, .pmVocIndex, .pmNoxIndex,
                .formaldehyde, .formaldehydeTemperature, .formaldehydeHumidity,
            ]
        case .soilWater:
            return [.soilMoisture, .soilTemperature] + SoilWaterTelemetrySample.metrics
        case .power:
            return [
                .powerChannel1Voltage, .powerChannel1Current, .powerChannel2Voltage, .powerChannel2Current,
                .powerChannel3Voltage, .powerChannel3Current, .powerChannel4Voltage, .powerChannel4Current,
                .powerChannel5Voltage, .powerChannel5Current, .powerChannel6Voltage, .powerChannel6Current,
                .powerChannel7Voltage, .powerChannel7Current, .powerChannel8Voltage, .powerChannel8Current,
            ]
        case .health:
            return [.healthHeartRate, .healthSpO2, .healthTemperature]
        case .host:
            return [
                .hostUptimeSeconds, .hostFreeMemoryBytes,
                .hostDisk1FreeBytes, .hostDisk2FreeBytes, .hostDisk3FreeBytes,
                .hostLoad1, .hostLoad5, .hostLoad15,
            ]
        case .pax:
            return [.paxWifiCount, .paxBLECount, .paxUptimeSeconds]
        }
    }
}

/// One line of the sensor table, ready to show.
struct SensorRow: Equatable, Identifiable {
    let id: String
    let label: String
    let latest: String
    let latestAt: Date
    /// Nil when there is only one value.
    var minimum: String?
    var maximum: String?
    var average: String?

    /// The lines of one group. The dew point follows the humidity.
    static func rows(
        for group: SensorGroup,
        readings: [TelemetrySeriesMetric: SensorReading],
        radiationInSievert: Bool = false,
        locale: Locale = .current
    ) -> [SensorRow] {
        group.metrics.flatMap { metric -> [SensorRow] in
            guard let reading = readings[metric] else { return [] }
            func text(_ value: Double) -> String {
                format(metric, value, radiationInSievert: radiationInSievert, locale: locale)
            }
            let hasSpread = reading.count > 1
            let row = SensorRow(
                id: metric.rawValue,
                label: metric.displayName,
                latest: text(reading.latest),
                latestAt: reading.latestAt,
                minimum: hasSpread ? text(reading.minimum) : nil,
                maximum: hasSpread ? text(reading.maximum) : nil,
                // The mean of compass directions means nothing (350° and 10° are not 180°).
                average: hasSpread && metric != .windDirection ? text(reading.average) : nil
            )
            guard metric == .relativeHumidity,
                  let dewPoint = dewPointRow(readings: readings, locale: locale) else { return [row] }
            return [row, dewPoint]
        }
    }

    /// Only when temperature and humidity were measured within an hour of each other.
    private static func dewPointRow(
        readings: [TelemetrySeriesMetric: SensorReading],
        locale: Locale
    ) -> SensorRow? {
        guard let temperature = readings[.temperature], let humidity = readings[.relativeHumidity],
              abs(temperature.latestAt.timeIntervalSince(humidity.latestAt)) <= 3_600,
              let dewPoint = dewPoint(temperature: temperature.latest, humidity: humidity.latest)
        else { return nil }
        return SensorRow(
            id: "dew_point",
            label: String(localized: "Dew Point (calculated)"),
            latest: format(.temperature, dewPoint, radiationInSievert: false, locale: locale),
            latestAt: min(temperature.latestAt, humidity.latestAt)
        )
    }

    /// Dew point in °C from air temperature (°C) and relative humidity (%), Magnus formula over water.
    /// Nil outside the formula's range.
    static func dewPoint(temperature: Double, humidity: Double) -> Double? {
        guard humidity > 0, humidity <= 100, (-45...60).contains(temperature) else { return nil }
        let a = 17.62, b = 243.12
        let gamma = log(humidity / 100) + a * temperature / (b + temperature)
        return b * gamma / (a - gamma)
    }

    private static func format(
        _ metric: TelemetrySeriesMetric,
        _ value: Double,
        radiationInSievert: Bool,
        locale: Locale
    ) -> String {
        if let known = EnvironmentMetricInfo.metric(forColumn: metric.rawValue) {
            return EnvironmentMetricInfo.format(
                known, storedValue: value, radiationInSievert: radiationInSievert, locale: locale
            )
        }
        switch metric.unit {
        case "Byte":
            return Int64(value).formatted(.byteCount(style: .memory).locale(locale))
        case "s":
            let hours = Int(value) / 3_600
            return hours >= 24 ? "\(hours / 24) d \(hours % 24) h" : "\(hours) h \(Int(value) % 3_600 / 60) min"
        default:
            let decimals = metric.unit == "A" ? 3 : 2
            let number = value.formatted(
                .number.precision(.fractionLength(0...decimals)).grouping(.never).locale(locale)
            )
            return metric.unit.isEmpty ? number : "\(number) \(metric.unit)"
        }
    }
}
