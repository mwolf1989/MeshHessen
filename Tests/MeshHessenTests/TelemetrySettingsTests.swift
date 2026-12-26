import Foundation
import Testing

@testable import MeshHessen

@Suite("Telemetry Settings")
struct TelemetrySettingsTests {
    private let metricsKey = "telemetryChartMetrics"

    @Test("Chart metrics default to SNR")
    func defaultMetrics() throws {
        let store = try IsolatedDefaults()
        defer { store.cleanUp() }

        let settings = SettingsService(defaults: store.defaults)

        #expect(settings.telemetryChartMetrics == [.snr])
    }

    @Test("Chart metrics persist across settings instances")
    func metricsPersist() throws {
        let store = try IsolatedDefaults()
        defer { store.cleanUp() }

        let settings = SettingsService(defaults: store.defaults)
        settings.telemetryChartMetrics = [.battery, .voltage]

        #expect(
            Set(store.defaults.stringArray(forKey: metricsKey) ?? [])
                == Set([TelemetryMetric.battery.rawValue, TelemetryMetric.voltage.rawValue])
        )
        #expect(SettingsService(defaults: store.defaults).telemetryChartMetrics == [.battery, .voltage])
    }

    @Test("Unknown chart metrics are ignored and invalid selections fall back to SNR")
    func invalidMetrics() throws {
        let store = try IsolatedDefaults()
        defer { store.cleanUp() }

        store.defaults.set(["Unknown", TelemetryMetric.rssi.rawValue], forKey: metricsKey)
        #expect(SettingsService(defaults: store.defaults).telemetryChartMetrics == [.rssi])

        store.defaults.set(["Unknown"], forKey: metricsKey)
        #expect(SettingsService(defaults: store.defaults).telemetryChartMetrics == [.snr])
    }

    @Test("An intentionally empty chart selection persists")
    func emptyMetricsPersist() throws {
        let store = try IsolatedDefaults()
        defer { store.cleanUp() }

        let settings = SettingsService(defaults: store.defaults)
        settings.telemetryChartMetrics = []

        #expect(SettingsService(defaults: store.defaults).telemetryChartMetrics.isEmpty)
    }
}
