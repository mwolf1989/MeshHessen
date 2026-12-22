import Foundation
import SQLite3

// What the mesh observatory reads from the recordings.
extension TelemetryDatabaseService {
    /// Nodes heard and links recorded in the last `days` days, never from before the current
    /// analysis period: a changed preset is another mesh. Links that a NeighborInfo packet reported
    /// without an SNR are left out, because a neighbour table can carry nodes that were only heard
    /// over MQTT, and those come without a reading.
    func getObservatoryInputs(
        days: Int, now: Date? = nil
    ) -> (nodes: [MeshGraphNodeInput], links: [MeshGraphLinkInput]) {
        let now = (now ?? clock()).timeIntervalSince1970
        return readSync(default: ([], [])) { db in
            let window: [SQLiteBinding] = [.double(analysisStart(days, now)), .double(now)]
            return (
                heardNodes(window, on: db) + storedPositions(on: db) + storedIdentities(on: db),
                recordedLinks(window, on: db)
            )
        }
    }

    private func heardNodes(_ window: [SQLiteBinding], on db: OpaquePointer) -> [MeshGraphNodeInput] {
        var nodes: [MeshGraphNodeInput] = []
        rows(
            """
            SELECT node_id, MAX(timestamp),
                   MAX(COALESCE(rx_rssi, 0) != 0 AND COALESCE(via_mqtt, 0) = 0),
                   MAX(COALESCE(via_mqtt, 0) = 1)
            FROM packet_rx WHERE timestamp >= ? AND timestamp <= ? AND \(ownRx)
            GROUP BY node_id
            """,
            window, on: db
        ) { row in
            nodes.append(MeshGraphNodeInput(
                id: Self.nodeId(row, 0),
                lastHeard: Date(timeIntervalSince1970: sqlite3_column_double(row, 1)),
                heardOverRf: sqlite3_column_int(row, 2) != 0,
                heardViaMqtt: sqlite3_column_int(row, 3) != 0
            ))
        }
        return nodes
    }

    /// The last known position of each node, however old: a site rarely moves.
    private func storedPositions(on db: OpaquePointer) -> [MeshGraphNodeInput] {
        var nodes: [MeshGraphNodeInput] = []
        // SQLite returns the bare columns of the row holding MAX(timestamp).
        rows(
            """
            SELECT node_id, latitude, longitude, MAX(timestamp) FROM node_positions
            WHERE NOT (latitude = 0 AND longitude = 0) GROUP BY node_id
            """,
            [], on: db
        ) { row in
            nodes.append(MeshGraphNodeInput(
                id: Self.nodeId(row, 0),
                latitude: sqlite3_column_double(row, 1),
                longitude: sqlite3_column_double(row, 2)
            ))
        }
        return nodes
    }

    private func storedIdentities(on db: OpaquePointer) -> [MeshGraphNodeInput] {
        var nodes: [MeshGraphNodeInput] = []
        rows("SELECT node_id, long_name, short_name, role FROM node_identity", [], on: db) { row in
            func text(_ column: Int32) -> String {
                sqlite3_column_text(row, column).map { String(cString: $0) } ?? ""
            }
            nodes.append(MeshGraphNodeInput(
                id: Self.nodeId(row, 0), name: text(1).isEmpty ? text(2) : text(1), role: text(3)
            ))
        }
        return nodes
    }

    private func recordedLinks(_ window: [SQLiteBinding], on db: OpaquePointer) -> [MeshGraphLinkInput] {
        var links: [MeshGraphLinkInput] = []
        rows(
            "SELECT observer, neighbor, source, snr, last_seen FROM rf_links WHERE last_seen >= ? AND last_seen <= ?",
            window, on: db
        ) { row in
            guard let text = sqlite3_column_text(row, 2),
                  let source = RfLinkSource(rawValue: String(cString: text)) else { return }
            let snr = Self.optionalDouble(row, 3)
            guard source != .neighborInfo || snr != nil else { return }
            links.append(MeshGraphLinkInput(
                observer: Self.nodeId(row, 0), neighbor: Self.nodeId(row, 1), snr: snr,
                sources: MeshLinkSources(source),
                lastSeen: Date(timeIntervalSince1970: sqlite3_column_double(row, 4))
            ))
        }
        return links
    }

    /// The latest traceroute the connected node asked for towards each node since `cutoff`.
    func getRecentTraceroutes(since cutoff: Date, now: Date? = nil) -> [UInt32: TracerouteAttempt] {
        let closed = (now ?? clock()).timeIntervalSince1970 - MeshHealthThresholds.tracerouteAnswerTimeout
        return readSync(default: [:]) { db in
            var result: [UInt32: TracerouteAttempt] = [:]
            rows(
                """
                SELECT dest_node, timestamp, answered_at IS NOT NULL FROM traceroute_requests
                WHERE source_node = ? AND timestamp >= ? ORDER BY timestamp
                """,
                [.integer(Int64(analysis.ownNodeId)), .double(cutoff.timeIntervalSince1970)],
                on: db
            ) { row in
                let time = sqlite3_column_double(row, 1)
                let isAnswered = sqlite3_column_int(row, 2) != 0
                result[Self.nodeId(row, 0)] = TracerouteAttempt(
                    requestedAt: Date(timeIntervalSince1970: time),
                    outcome: isAnswered ? .answered : time > closed ? .pending : .unanswered
                )
            }
            return result
        }
    }
}
