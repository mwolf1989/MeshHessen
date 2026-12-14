import AppKit
import SwiftUI

/// Toolbar indicators next to the connection status: battery of the connected node and, on
/// Bluetooth, the link's signal strength with its live counters (Windows 1.7.3.5–1.7.4).
struct ConnectionHeaderIndicators: View {
    @Environment(\.appState) private var appState
    @Environment(AppCoordinator.self) private var coordinator

    /// Last reported battery: an update without device metrics must not blank the indicator.
    @State private var lastBattery: BatteryReading?
    @State private var showBleStats = false

    var body: some View {
        HStack(spacing: 6) {
            if appState.connectionState.isConnected {
                if let battery = currentBattery ?? lastBattery {
                    Text(verbatim: BatteryDisplay.headerText(battery))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(batteryColor(battery))
                        .help(BatteryDisplay.tooltip(battery))
                }
                if coordinator.activeTransport == .bluetooth {
                    bleSignal
                }
            }
        }
        .onChange(of: currentBattery, initial: true) { _, reading in
            if let reading { lastBattery = reading }
        }
        .onChange(of: appState.myNodeInfo?.nodeId) { _, _ in
            lastBattery = currentBattery
        }
    }

    // MARK: - Battery

    private var currentBattery: BatteryReading? {
        guard let myNodeId = appState.myNodeInfo?.nodeId,
              let node = appState.node(forId: myNodeId)
        else { return nil }
        return BatteryReading(node: node)
    }

    private func batteryColor(_ reading: BatteryReading) -> Color {
        switch BatteryDisplay.warning(level: reading.level) {
        case .critical: return .red
        case .low: return .orange
        case nil: return .secondary
        }
    }

    // MARK: - Bluetooth signal

    private var bleSignal: some View {
        TimelineView(.periodic(from: .now, by: 5)) { _ in
            let snapshot = coordinator.bleLinkSnapshot()
            let liveRssi = coordinator.bleLiveRssiDbm
            Button {
                showBleStats.toggle()
            } label: {
                Text(verbatim: BleLinkStatsText.headerText(snapshot, liveRssiDbm: liveRssi))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(BleLinkStatsText.text(snapshot, liveRssiDbm: liveRssi))
        }
        .popover(isPresented: $showBleStats, arrowEdge: .bottom) {
            BleLinkStatsPopover()
        }
    }
}

/// The Bluetooth link counters as text, refreshed every 2 s, with a Copy button.
private struct BleLinkStatsPopover: View {
    @Environment(AppCoordinator.self) private var coordinator

    var body: some View {
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            let snapshot = coordinator.bleLinkSnapshot()
            let text = BleLinkStatsText.text(snapshot, liveRssiDbm: coordinator.bleLiveRssiDbm)
            VStack(alignment: .leading, spacing: 10) {
                Text("Bluetooth Link")
                    .font(.headline)
                Text(verbatim: text)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Copy") {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(text + "\n\n" + snapshot.toLogLine(), forType: .string)
                    }
                }
            }
            .padding(14)
            .frame(width: 380)
        }
    }
}

/// Plain-language text of a `BleLinkStats` snapshot (Windows `BuildBleStatsText`).
enum BleLinkStatsText {
    /// "📶 -87 dBm": the live RSSI when read, else the advertising RSSI heard before connecting.
    static func headerText(_ snapshot: BleLinkStats.Snapshot, liveRssiDbm: Int?) -> String {
        guard let rssi = liveRssiDbm ?? snapshot.connectRssiDbm else { return "📶 ?" }
        return "📶 \(rssi) dBm"
    }

    static func text(_ snapshot: BleLinkStats.Snapshot, liveRssiDbm: Int?) -> String {
        var lines: [String] = []
        if let rssi = liveRssiDbm ?? snapshot.connectRssiDbm {
            let quality = BleSignalQuality(rssi: rssi).localizedName
            lines.append(String(localized: "Signal: \(rssi) dBm — \(quality)"))
            if liveRssiDbm != nil, let connectRssi = snapshot.connectRssiDbm {
                lines.append(String(localized: "Signal when connecting: \(connectRssi) dBm"))
            }
        } else {
            lines.append(String(localized: "Signal: unknown"))
        }
        lines.append(String(localized: "Connected for \(formatUptime(snapshot.uptime))"))
        let emptyShare = "\(snapshot.emptyReadPercent) %"
        lines.append(String(
            localized: "Reads: \(snapshot.readsTotal) (\(emptyShare) empty, \(snapshot.readsData) with data, \(snapshot.readFailures) failed)"
        ))
        let subscribed = snapshot.notifySubscribed ? String(localized: "yes") : String(localized: "no")
        lines.append(String(localized: "Notifications: \(snapshot.notifies) (subscribed: \(subscribed))"))
        let pollSeconds = formatSeconds(snapshot.pollInterval)
        lines.append(String(
            localized: "Drains: \(snapshot.drainsNotify) notify / \(snapshot.drainsWrite) write / \(snapshot.drainsPoll) poll (every \(pollSeconds) s) / \(snapshot.drainsInitial) initial"
        ))
        lines.append(String(localized: "Writes: \(snapshot.writes) (\(snapshot.writeFailures) failed)"))
        return lines.joined(separator: "\n")
    }

    /// "m:ss", or "h:mm:ss" from one hour on.
    static func formatUptime(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval))
        let hours = total / 3600, minutes = (total / 60) % 60, seconds = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%d:%02d", minutes, seconds)
    }

    private static func formatSeconds(_ duration: Duration) -> String {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return String(format: "%g", seconds)
    }
}
