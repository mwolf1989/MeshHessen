import SwiftUI

/// Statistics overview for a single node, showing signal, power, airtime,
/// and routing metrics split by day and night.
struct TelemetryView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @Environment(\.appState) private var appState
    @Environment(AppCoordinator.self) private var coordinator

    let nodeId: UInt32
    let nodeName: String

    @State private var selectedDays: Int = 30
    @State private var signalStats = SignalStats()
    @State private var powerStats = PowerStats()
    @State private var airtimeStats = AirtimeStats()
    @State private var routingStats = RoutingStats()
    @State private var directContacts: [DirectNeighborContact] = []
    @State private var rfNeighbors: [RfNeighbor] = []
    @State private var rfCollectionStart: Date?
    @State private var traceroutes: [TracerouteResult] = []
    @State private var sensorReadings: [TelemetrySeriesMetric: SensorReading] = [:]
    @State private var requests = TelemetryRequestModel()
    @State private var loadGeneration = 0
    @State private var linkProfile: LinkProfileRequest?
    /// Easter egg: a triple-click on the analysis footer reveals the triangulation tool.
    @State private var showsTriangulateButton = false
    @State private var showTriangulation = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Telemetry — \(nodeName)")
                    .font(.title2)
                    .fontWeight(.bold)
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Time Range:")
                        .font(.headline)
                    Picker("", selection: $selectedDays) {
                        Text("7 Days").tag(7)
                        Text("14 Days").tag(14)
                        Text("30 Days").tag(30)
                        Text("90 Days").tag(90)
                        Text("All").tag(0)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 300)

                    Spacer()

                    Button(action: openTelemetryChart) {
                        Label("Charts", systemImage: "chart.xyaxis.line")
                    }
                }

                GroupBox("Signal (SNR / RSSI)") {
                    statsGrid {
                        statRow("Median SNR", day: fmt(signalStats.daySnrMedian, "dB"), night: fmt(signalStats.nightSnrMedian, "dB"))
                        statRow("Median RSSI", day: fmt(signalStats.dayRssiMedian, "dBm"), night: fmt(signalStats.nightRssiMedian, "dBm"))
                        statRow("SNR Range", value: "\(fmt(signalStats.snrMin, "")) … \(fmt(signalStats.snrMax, "")) dB")
                        statRow("RSSI Range", value: "\(fmt(signalStats.rssiMin, "")) … \(fmt(signalStats.rssiMax, "")) dBm")
                        statRow("SNR Variance", value: fmt(signalStats.snrVariance, ""))
                        statRow("Packets", value: "\(signalStats.packetCount)")
                    }
                    requestLine(.localStats)
                }

                GroupBox("Power (Battery / Voltage)") {
                    statsGrid {
                        statRow("Avg Battery", day: fmt(powerStats.dayBatteryAvg, "%"), night: fmt(powerStats.nightBatteryAvg, "%"))
                        statRow("Avg Voltage", day: fmt(powerStats.dayVoltageAvg, "V"), night: fmt(powerStats.nightVoltageAvg, "V"))
                        statRow("Night Battery Drop", value: fmt(powerStats.nightBatteryDrop, "%"))
                        statRow("Voltage Range", value: "\(fmt(powerStats.voltageMin, "")) … \(fmt(powerStats.voltageMax, "")) V")
                        statRow("Last Uptime", value: formatUptime(powerStats.lastUptime))
                    }
                    requestLine(.deviceMetrics)
                }

                GroupBox("Airtime (Channel Utilization)") {
                    statsGrid {
                        statRow("Avg Channel Util", day: fmt(airtimeStats.dayChannelUtilAvg, "%"), night: fmt(airtimeStats.nightChannelUtilAvg, "%"))
                        statRow("Avg Air TX Util", day: fmt(airtimeStats.dayAirTxUtilAvg, "%"), night: fmt(airtimeStats.nightAirTxUtilAvg, "%"))
                        statRow("Max Channel Util", value: fmt(airtimeStats.channelUtilMax, "%"))
                        statRow("Max Air TX Util", value: fmt(airtimeStats.airTxUtilMax, "%"))
                    }
                    requestLine(.deviceMetrics)
                }

                SensorReadingsBox(
                    readings: sensorReadings,
                    radiationInSievert: SettingsService.shared.radiationInSievert,
                    requestLine: requestLine
                )

                GroupBox("Routing (Hops / ACK)") {
                    statsGrid {
                        statRow("Avg Hops", value: fmt(routingStats.avgHops, ""))
                        statRow("Hop Range", value: "\(routingStats.minHops) … \(routingStats.maxHops)")
                        statRow("ACK Rate", value: "\(Int(routingStats.ackSuccessRate * 100))% (\(routingStats.ackReceived)/\(routingStats.ackRequested))")
                        statRow("Unique Neighbors", value: "\(routingStats.uniqueNeighbors)")
                    }

                    if !routingStats.hopDistribution.isEmpty {
                        Text("Hop Distribution")
                            .font(.subheadline).bold()
                            .padding(.top, 4)
                        HStack(spacing: 8) {
                            ForEach(routingStats.hopDistribution.keys.sorted(), id: \.self) { hop in
                                VStack {
                                    Text("\(routingStats.hopDistribution[hop] ?? 0)")
                                        .font(.caption)
                                    Rectangle()
                                        .fill(Color.accentColor.opacity(0.7))
                                        .frame(width: 24, height: CGFloat(routingStats.hopDistribution[hop] ?? 0) * 3)
                                    Text("\(hop)")
                                        .font(.caption2)
                                }
                            }
                        }
                    }
                    requestLine(.localStats)
                }

                GroupBox("Neighbors and Path Stability") {
                    statsGrid {
                        if showsRfNeighbors {
                            statRow("RF neighbors", value: "\(rfNeighbors.count)")
                        } else {
                            statRow("Direct RF contacts", value: "\(directContacts.count)")
                        }
                        statRow("Traceroutes", value: "\(traceroutes.count)")
                        statRow("Path changes", value: "\(pathChangeCount)")
                        statRow("Path stability", value: pathStabilityText)
                    }
                    requestLine(.neighborInfo)

                    if showsRfNeighbors {
                        Divider()
                        Text("RF Neighbors")
                            .font(.subheadline.bold())
                        Text("In: this node heard the neighbor · Out: the neighbor heard this node")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        ForEach(rfNeighbors.prefix(20)) { neighbor in
                            RfNeighborRow(neighbor: neighbor, name: neighborName(neighbor.neighborId))
                                .contentShape(.rect)
                                .contextMenu {
                                    LinkProfileMenuButton(
                                        request: linkProfileRequest(to: neighbor.neighborId),
                                        onOpen: { linkProfile = $0 }
                                    )
                                }
                        }
                    } else if !directContacts.isEmpty {
                        Divider()
                        Text("Latest Direct Neighbor Contacts")
                            .font(.subheadline.bold())
                        ForEach(directContacts.prefix(12)) { contact in
                            HStack {
                                Text(String(format: "!%08x", contact.nodeId))
                                    .font(.caption.monospaced())
                                Spacer()
                                if let snr = contact.snr {
                                    Text(String(format: "SNR %.1f dB", snr))
                                }
                                if let rssi = contact.rssi {
                                    Text("RSSI \(rssi) dBm")
                                }
                                Text(contact.timestamp, style: .relative)
                                    .foregroundStyle(.secondary)
                            }
                            .font(.caption)
                            .contentShape(.rect)
                            .contextMenu {
                                LinkProfileMenuButton(
                                    request: linkProfileRequest(to: contact.nodeId),
                                    onOpen: { linkProfile = $0 }
                                )
                            }
                        }
                    }
                }

                analysisFooter
            }
                .padding()
            }
        }
        .frame(minWidth: 620, minHeight: 400)
        .sheet(isPresented: $showTriangulation) {
            TriangulationSheet(initialTargetId: nodeId, onShownOnMap: { dismiss() })
        }
        .onAppear { loadStats() }
        .task { await followRequests() }
        .onChange(of: appState.lastRequestRefusal) { _, refusal in
            if let refusal, refusal.nodeId == nodeId { requests.noteRefusal(refusal) }
        }
        .onChange(of: selectedDays) { loadStats() }
        .sheet(item: $linkProfile) { request in
            LinkProfileSheet(request: request)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .telemetryDatabaseDidClear,
            object: TelemetryDatabaseService.shared
        )) { _ in
            loadStats()
        }
    }

    /// "Analysis of the last N days" — a triple-click reveals the hidden triangulation button.
    @ViewBuilder
    private var analysisFooter: some View {
        HStack {
            Text(selectedDays == 0
                 ? String(localized: "Analysis of all recorded data")
                 : String(localized: "Analysis of the last \(selectedDays) days"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
                .onTapGesture(count: 3) { showsTriangulateButton = true }
            Spacer()
            if showsTriangulateButton {
                Button("Triangulate Position", systemImage: "scope") { showTriangulation = true }
                    .help("Estimates this node's position from its RF neighbors and their signal strength. Rough estimate — terrain dominates LoRa links.")
            }
        }
    }

    private var effectiveDays: Int {
        selectedDays == 0 ? 3650 : selectedDays  // "All" = 10 years
    }

    private func openTelemetryChart() {
        openWindow(
            value: TelemetryChartWindowRequest(
                nodeId: nodeId,
                nodeName: nodeName,
                days: effectiveDays
            )
        )
    }

    // MARK: - Requests

    private func requestLine(_ type: NodeInfoRequestType) -> TelemetryRequestLine {
        TelemetryRequestLine(type: type, requests: requests, isConnected: appState.protocolReady) {
            Task { await request(type) }
        }
    }

    private func request(_ type: NodeInfoRequestType) async {
        let radio = coordinator.protocol_
        requests.updatePause(lastRequest: radio.lastTelemetryRequestAt)
        await requests.request(
            type,
            mark: { await TelemetryDatabaseService.shared.requestMark(for: type, nodeId: nodeId) },
            send: { await radio.requestNodeInfo(type, from: nodeId) }
        )
        requests.updatePause(lastRequest: radio.lastTelemetryRequestAt)
    }

    /// Counts the pause down and looks for answers as long as the window is open.
    private func followRequests() async {
        while !Task.isCancelled {
            requests.updatePause(lastRequest: coordinator.protocol_.lastTelemetryRequestAt)
            let arrived = await requests.checkAnswers { type, mark in
                await TelemetryDatabaseService.shared.hasAnswer(to: type, nodeId: nodeId, since: mark)
            }
            if arrived { loadStats() }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func loadStats() {
        loadGeneration &+= 1
        let generation = loadGeneration
        let days = effectiveDays
        Task.detached {
            let db = TelemetryDatabaseService.shared
            let signal = db.getSignalStats(nodeId: nodeId, days: days)
            let power = db.getPowerStats(nodeId: nodeId, days: days)
            let airtime = db.getAirtimeStats(nodeId: nodeId, days: days)
            let routing = db.getRoutingStats(nodeId: nodeId, days: days)
            let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
            let contacts = db.getDirectNeighborContacts(since: cutoff).filter { $0.nodeId == nodeId }
            let traces = TracerouteStore.shared.loadAll().filter {
                ($0.targetNodeId == nodeId || $0.sourceNodeId == nodeId)
                    && $0.receivedAt >= cutoff
            }
            let neighbors = await db.rfNeighbors(of: nodeId, since: cutoff)
            let collectionStart = await db.rfLinkCollectionStart()
            let sensors = await db.sensorReadings(nodeId: nodeId, since: cutoff)
            await MainActor.run {
                guard loadGeneration == generation else { return }
                signalStats = signal
                powerStats = power
                airtimeStats = airtime
                routingStats = routing
                directContacts = contacts
                rfNeighbors = neighbors
                rfCollectionStart = collectionStart
                sensorReadings = sensors
                traceroutes = traces.sorted { $0.receivedAt > $1.receivedAt }
            }
        }
    }

    private var showsRfNeighbors: Bool {
        RfNeighbor.shouldUseRfLinks(
            linkCount: rfNeighbors.count,
            collectionStart: rfCollectionStart,
            now: Date()
        )
    }

    private func neighborName(_ id: UInt32) -> String {
        appState.node(forId: id)?.name ?? String(format: "!%08x", id)
    }

    /// Link profile between the node shown here and one of its neighbours.
    private func linkProfileRequest(to neighborId: UInt32) -> LinkProfileRequest {
        LinkProfileRequest(
            startName: nodeName,
            start: LinkProfileRequest.position(of: nodeId, in: appState),
            endName: neighborName(neighborId),
            end: LinkProfileRequest.position(of: neighborId, in: appState)
        )
    }

    private var pathChangeCount: Int {
        guard traceroutes.count > 1 else { return 0 }
        let chronological = traceroutes.sorted { $0.receivedAt < $1.receivedAt }
        return zip(chronological, chronological.dropFirst()).reduce(0) { count, pair in
            let previousPath = pair.0.hops.map(\.nodeId)
            let nextPath = pair.1.hops.map(\.nodeId)
            return count + (previousPath == nextPath ? 0 : 1)
        }
    }

    private var pathStabilityText: String {
        guard traceroutes.count > 1 else { return String(localized: "No comparison") }
        let comparisons = traceroutes.count - 1
        let stable = max(0, comparisons - pathChangeCount)
        return "\(Int((Double(stable) / Double(comparisons) * 100).rounded()))%"
    }

    // MARK: - Formatting Helpers

    private func fmt(_ value: Double, _ unit: String) -> String {
        if value == 0 && unit.isEmpty { return "-" }
        let formatted = value.truncatingRemainder(dividingBy: 1) == 0
            ? String(format: "%.0f", value)
            : String(format: "%.1f", value)
        return unit.isEmpty ? formatted : "\(formatted) \(unit)"
    }

    private func formatUptime(_ seconds: Int) -> String {
        guard seconds > 0 else { return "-" }
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        if h > 24 {
            return "\(h / 24)d \(h % 24)h"
        }
        return "\(h)h \(m)m"
    }

    // MARK: - Grid Helpers

    @ViewBuilder
    private func statsGrid<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
            GridRow {
                Text("").frame(width: 140, alignment: .leading)
                Text("Day").font(.caption).bold().frame(width: 80, alignment: .trailing)
                Text("Night").font(.caption).bold().frame(width: 80, alignment: .trailing)
            }
            content()
        }
    }

    @ViewBuilder
    private func statRow(_ label: String, day: String, night: String) -> some View {
        GridRow {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(day).font(.system(.caption, design: .monospaced)).frame(width: 80, alignment: .trailing)
            Text(night).font(.system(.caption, design: .monospaced)).frame(width: 80, alignment: .trailing)
        }
    }

    @ViewBuilder
    private func statRow(_ label: String, value: String) -> some View {
        GridRow {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(.caption, design: .monospaced)).frame(width: 80, alignment: .trailing)
            Text("").frame(width: 80)
        }
    }
}

/// One RF neighbour: name, evidence badges, SNR in both directions, last seen.
private struct RfNeighborRow: View {
    let neighbor: RfNeighbor
    let name: String

    var body: some View {
        HStack(spacing: 6) {
            Text(name)
                .lineLimit(1)
                .truncationMode(.tail)
            ForEach(neighbor.sources, id: \.self) { source in
                Text(source.displayName)
                    .font(.caption2)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
            }
            Spacer()
            Text("In \(snrText(neighbor.snrIn))")
                .help("This node heard the neighbor at this SNR")
            Text("Out \(snrText(neighbor.snrOut))")
                .help("The neighbor heard this node at this SNR")
            Text(neighbor.lastSeen, style: .relative)
                .foregroundStyle(.secondary)
        }
        .font(.caption)
    }

    private func snrText(_ snr: Float?) -> String {
        snr.map { String(format: "%.1f dB", $0) } ?? "–"
    }
}
