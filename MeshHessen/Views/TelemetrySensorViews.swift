import SwiftUI

/// The sensor values of a node, one table per group. Groups without values only show up
/// when they can be asked for.
struct SensorReadingsBox<RequestLine: View>: View {
    let readings: [TelemetrySeriesMetric: SensorReading]
    let radiationInSievert: Bool
    @ViewBuilder let requestLine: (NodeInfoRequestType) -> RequestLine

    var body: some View {
        GroupBox("Sensor Values") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(SensorGroup.allCases) { group in
                    let rows = SensorRow.rows(for: group, readings: readings, radiationInSievert: radiationInSievert)
                    if !rows.isEmpty || group.request != nil {
                        section(group, rows: rows)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func section(_ group: SensorGroup, rows: [SensorRow]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(group.title)
                .font(.subheadline.bold())
            if rows.isEmpty {
                Text("No values in this period")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                table(rows)
            }
            if let request = group.request {
                requestLine(request)
            }
        }
    }

    private func table(_ rows: [SensorRow]) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 12, verticalSpacing: 4) {
            GridRow {
                Text("").gridColumnAlignment(.leading)
                Text("Latest")
                Text("Time")
                Text("Minimum")
                Text("Maximum")
                Text("Average")
            }
            .font(.caption.bold())
            ForEach(rows) { row in
                GridRow {
                    Text(row.label).foregroundStyle(.secondary)
                    Text(row.latest).monospacedDigit()
                    Text(row.latestAt, format: .dateTime.day(.twoDigits).month(.twoDigits).hour().minute())
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Text(row.minimum ?? "–").monospacedDigit()
                    Text(row.maximum ?? "–").monospacedDigit()
                    Text(row.average ?? "–").monospacedDigit()
                }
                .font(.caption)
            }
        }
    }
}

/// "Request Now" and what became of the last request.
struct TelemetryRequestLine: View {
    let type: NodeInfoRequestType
    let requests: TelemetryRequestModel
    let isConnected: Bool
    let action: () -> Void

    private var pause: Int { type.sharesTelemetryLimit ? requests.pause : 0 }

    var body: some View {
        HStack(spacing: 8) {
            Button("Request Now", systemImage: "arrow.clockwise", action: action)
                .controlSize(.small)
                .disabled(!isConnected || pause > 0 || requests.isWaiting(for: type))
                .help("Asks the node for new values. The radio takes one telemetry request every ten seconds.")
            if requests.isWaiting(for: type) {
                ProgressView().controlSize(.mini)
            }
            if let status = statusText {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.top, 4)
    }

    private var statusText: String? {
        switch requests.statuses[type] {
        case .waiting(let since):
            return String(localized: "Asked at \(time(since)), waiting for an answer…")
        case .answered(let date):
            return String(localized: "Answered at \(time(date))")
        case .unanswered:
            return String(localized: "No answer within 90 seconds")
        case .refused(let reason):
            return String(localized: "Refused: \(reason)")
        case .notSent:
            return String(localized: "The request could not be sent")
        case nil:
            return pause > 0 ? String(localized: "Next request in \(pause) s") : nil
        }
    }

    private func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .standard)
    }
}
