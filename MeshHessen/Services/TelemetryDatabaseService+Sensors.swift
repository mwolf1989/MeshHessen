import Foundation
import SQLite3

/// Sensor values of one node and the check whether it answered a request.
extension TelemetryDatabaseService {
    /// Every metric of the sensor groups the node reported since `cutoff`. Each telemetry variant
    /// arrives on its own, so the newest value is looked up per metric.
    func sensorReadings(nodeId: UInt32, since cutoff: Date) async -> [TelemetrySeriesMetric: SensorReading] {
        let metrics = SensorGroup.allCases.flatMap(\.metrics)
        return await read(default: [:]) { service, db in
            let placeholders = Array(repeating: "?", count: metrics.count).joined(separator: ", ")
            let filter = "node_id = ? AND timestamp >= ? AND metric IN (\(placeholders)) GROUP BY metric"
            let bind: (OpaquePointer) -> Void = { statement in
                sqlite3_bind_int64(statement, 1, Int64(nodeId))
                sqlite3_bind_double(statement, 2, cutoff.timeIntervalSince1970)
                for (index, metric) in metrics.enumerated() {
                    sqlite3_bind_text(statement, Int32(index + 3), metric.rawValue, -1, Self.transientDestructor)
                }
            }
            func metric(_ statement: OpaquePointer) -> TelemetrySeriesMetric? {
                sqlite3_column_text(statement, 0).flatMap { TelemetrySeriesMetric(rawValue: String(cString: $0)) }
            }

            // SQLite returns the bare column of the MAX row, but only with a single MIN or MAX in the query.
            var latest: [TelemetrySeriesMetric: (value: Double, at: Date)] = [:]
            service.forEachRow(
                "SELECT metric, value, MAX(timestamp) FROM telemetry_samples WHERE \(filter)", on: db, bind: bind
            ) { statement in
                guard let metric = metric(statement) else { return }
                latest[metric] = (
                    sqlite3_column_double(statement, 1),
                    Date(timeIntervalSince1970: sqlite3_column_double(statement, 2))
                )
            }

            var readings: [TelemetrySeriesMetric: SensorReading] = [:]
            service.forEachRow(
                "SELECT metric, MIN(value), MAX(value), AVG(value), COUNT(*) FROM telemetry_samples WHERE \(filter)",
                on: db, bind: bind
            ) { statement in
                guard let metric = metric(statement), let newest = latest[metric] else { return }
                readings[metric] = SensorReading(
                    metric: metric,
                    latest: newest.value,
                    latestAt: newest.at,
                    minimum: sqlite3_column_double(statement, 1),
                    maximum: sqlite3_column_double(statement, 2),
                    average: sqlite3_column_double(statement, 3),
                    count: Int(sqlite3_column_int64(statement, 4))
                )
            }
            return readings
        }
    }

    /// Mark to take before a request; `hasAnswer` tells whether the node sent something since.
    /// The row number and not the time of a sample, because a node may send its own, wrong time.
    func requestMark(for type: NodeInfoRequestType, nodeId: UInt32) async -> Double {
        await read(default: 0) { service, db in
            var mark = 0.0
            if type == .neighborInfo {
                service.forEachRow(
                    "SELECT MAX(last_seen) FROM rf_links WHERE observer = ? AND source = ?", on: db,
                    bind: { Self.bindNeighborInfo($0, nodeId: nodeId) },
                    row: { mark = sqlite3_column_double($0, 0) }
                )
            } else {
                service.forEachRow(
                    "SELECT MAX(id) FROM telemetry_samples", on: db,
                    bind: { _ in }, row: { mark = sqlite3_column_double($0, 0) }
                )
            }
            return mark
        }
    }

    func hasAnswer(to type: NodeInfoRequestType, nodeId: UInt32, since mark: Double) async -> Bool {
        if type == .neighborInfo {
            return await requestMark(for: type, nodeId: nodeId) > mark
        }
        guard let variant = type.storedVariant else { return false }
        return await read(default: false) { service, db in
            var found = false
            service.forEachRow(
                "SELECT 1 FROM telemetry_samples WHERE id > ? AND node_id = ? AND variant = ? LIMIT 1", on: db,
                bind: { statement in
                    sqlite3_bind_double(statement, 1, mark)
                    sqlite3_bind_int64(statement, 2, Int64(nodeId))
                    sqlite3_bind_text(statement, 3, variant, -1, Self.transientDestructor)
                },
                row: { _ in found = true }
            )
            return found
        }
    }

    private static func bindNeighborInfo(_ statement: OpaquePointer, nodeId: UInt32) {
        sqlite3_bind_int64(statement, 1, Int64(nodeId))
        sqlite3_bind_text(statement, 2, RfLinkSource.neighborInfo.rawValue, -1, transientDestructor)
    }
}
