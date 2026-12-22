import SwiftUI

/// Compact live health indicators equivalent to the Windows status LEDs.
struct MeshStatusIndicatorsView: View {
    @Environment(\.appState) private var appState
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.openWindow) private var openWindow
    @State private var meshHealth: MeshHealthReport?
    @State private var refreshGeneration = 0
    @State private var settings = SettingsService.shared
    @State private var kioskState = KioskState.shared

    /// Window for the usual reception rate, the noise floor and the traceroutes.
    private nonisolated static let meshHealthDays = 7

    var body: some View {
        HStack(spacing: 8) {
            statusIndicator(
                symbol: "waveform.path.ecg",
                color: signalColor,
                title: String(localized: "Signal"),
                detail: signalDetail
            )
            statusIndicator(
                symbol: "person.2.fill",
                color: neighborColor,
                title: String(localized: "Direct Neighbors"),
                detail: neighborDetail
            )
            statusIndicator(
                symbol: "point.topleft.down.to.point.bottomright.curvepath",
                color: pathColor,
                title: String(localized: "Path Stability"),
                detail: pathDetail
            )
            Button { openWindow(id: "observatory") } label: {
                statusIndicator(
                    symbol: "network",
                    color: meshColor,
                    title: String(localized: "Mesh Health"),
                    detail: meshDetail + "\n" + String(localized: "Click opens the Mesh Observatory.")
                )
            }
            .buttonStyle(.plain)
            .disabled(kioskState.isFeatureLocked(.dashboard))
            if settings.funkEchoEnabled, !kioskState.isFeatureLocked(.funkEcho) {
                RequestEchoIndicator()
            }
            statusIndicator(
                symbol: "cloud.sun.fill",
                color: weatherColor,
                title: String(localized: "Weather Sensors"),
                detail: weatherDetail
            )
        }
        // The first symbol is narrower than its frame, so it needs less padding.
        .padding(.leading, 6)
        .padding(.trailing, 10)
        .task {
            while !Task.isCancelled {
                await refreshMeshHealth()
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .telemetryDatabaseDidClear,
            object: TelemetryDatabaseService.shared
        )) { _ in
            refreshGeneration &+= 1
            let generation = refreshGeneration
            meshHealth = nil
            Task { await refreshMeshHealth(generation: generation) }
        }
    }

    private func statusIndicator(
        symbol: String,
        color: Color?,
        title: String,
        detail: String
    ) -> some View {
        StatusIndicatorIcon(symbol: symbol, statusColor: color)
            .help("\(title): \(detail)")
            .accessibilityLabel(Text(title))
            .accessibilityValue(detail)
    }

    /// Direct neighbours by our own 48 h link memory (`NodeLinkClass`).
    private var recentDirectNodes: [NodeInfo] {
        let now = Date()
        return appState.nodes.values.filter {
            NodeLinkClass.classify($0, now: now) == .direct
        }
    }

    private var averageDirectSnr: Double? {
        let values = recentDirectNodes.compactMap(\.directSnr).map(Double.init)
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    private var signalColor: Color? {
        guard let averageDirectSnr else { return nil }
        if averageDirectSnr >= 0 { return .green }
        if averageDirectSnr >= -10 { return .yellow }
        return .red
    }

    private var signalDetail: String {
        guard let averageDirectSnr else { return String(localized: "No direct RF data") }
        return String(format: String(localized: "Average %.1f dB"), averageDirectSnr)
    }

    private var neighborColor: Color? {
        switch recentDirectNodes.count {
        case 3...: return .green
        case 1...2: return .yellow
        default: return nil
        }
    }

    private var neighborDetail: String {
        String(localized: "\(recentDirectNodes.count) direct RF node(s) in 48 hours")
    }

    private var recentTraceroutes: [TracerouteResult] {
        let cutoff = Date().addingTimeInterval(-7 * 86_400)
        return coordinator.tracerouteResults.filter { ($0.responseTime ?? .distantPast) >= cutoff }
    }

    private var pathColor: Color? {
        guard !recentTraceroutes.isEmpty else { return nil }
        let grouped = Dictionary(grouping: recentTraceroutes, by: \.targetNodeId)
        let stableTargets = grouped.values.filter { results in
            Set(results.map { $0.hops.count }).count <= 1
        }.count
        let ratio = Double(stableTargets) / Double(max(1, grouped.count))
        if ratio >= 0.75 { return .green }
        if ratio >= 0.4 { return .yellow }
        return .red
    }

    private var pathDetail: String {
        guard !recentTraceroutes.isEmpty else { return String(localized: "No recent traceroutes") }
        return String(localized: "\(recentTraceroutes.count) route(s) in 7 days")
    }

    private var meshColor: Color? {
        switch meshHealth?.state ?? .noData {
        case .good: return .green
        case .warning: return .yellow
        case .alert: return .red
        case .noData: return nil
        }
    }

    private var meshDetail: String {
        guard let meshHealth else { return String(localized: "No telemetry data") }
        return MeshHealthText.summary(meshHealth) { appState.nodes[$0]?.name }
    }

    private var weatherNodes: [NodeInfo] {
        appState.nodes.values.filter {
            $0.temperature != nil || $0.relativeHumidity != nil || $0.barometricPressure != nil
        }
    }

    private var weatherColor: Color? {
        weatherNodes.isEmpty ? nil : .green
    }

    private var weatherDetail: String {
        String(localized: "\(weatherNodes.count) node(s) with environmental telemetry")
    }

    private func refreshMeshHealth() async {
        refreshGeneration &+= 1
        await refreshMeshHealth(generation: refreshGeneration)
    }

    private func refreshMeshHealth(generation: Int) async {
        let position = appState.effectiveOwnCoordinate()
        let report = await Task.detached {
            let database = TelemetryDatabaseService.shared
            if let position {
                database.setAnalysisLocation(latitude: position.latitude, longitude: position.longitude)
            }
            return database.getMeshHealth(days: Self.meshHealthDays)
        }.value
        guard !Task.isCancelled, refreshGeneration == generation else { return }
        meshHealth = report
    }
}

/// Status symbol in the style of the toolbar buttons next to it. The state is a small
/// dot below the symbol; without data there is no dot and the symbol steps back.
struct StatusIndicatorIcon: View {
    let symbol: String
    let statusColor: Color?

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 13))
            .foregroundStyle(statusColor == nil ? .tertiary : .secondary)
            .frame(width: 20, height: 22)
            .overlay(alignment: .bottom) {
                if let statusColor {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 4, height: 4)
                        .offset(y: 2)
                }
            }
    }
}
