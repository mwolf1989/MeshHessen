import Foundation
import SQLite3

extension Notification.Name {
    static let telemetryDatabaseDidClear = Notification.Name(
        "MeshHessen.telemetryDatabaseDidClear"
    )
    static let telemetrySampleDidInsert = Notification.Name(
        "MeshHessen.telemetrySampleDidInsert"
    )
    static let telemetryAlarmStateDidChange = Notification.Name(
        "MeshHessen.telemetryAlarmStateDidChange"
    )
}

enum TelemetryDatabaseError: LocalizedError, Sendable {
    case unavailable
    case clearFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return String(localized: "The telemetry database is unavailable.")
        case .clearFailed(let detail):
            return String(localized: "Telemetry data could not be deleted: \(detail)")
        }
    }
}

/// Persistent SQLite telemetry storage.
///
/// SQLite access is confined to a private serial queue. The type is marked
/// `@unchecked Sendable` only because SQLite's C pointer cannot express that
/// confinement to the compiler; callers never receive the pointer.
final class TelemetryDatabaseService: @unchecked Sendable {
    static let shared = TelemetryDatabaseService(
        databaseURL: TelemetryDatabaseService.defaultDatabaseURL(),
        retentionDays: SettingsService.shared.telemetryRetentionDays
    )

    enum SQLiteBinding {
        case integer(Int64)
        case double(Double)
        case text(String)
        case null

        static func optionalDouble(_ value: Double?) -> Self {
            value.map(Self.double) ?? .null
        }
    }

    private struct StoredPayload: Codable {
        let values: [String: Double]
        let text: [String: String]
    }

    static let telemetryTableNames = [
        "packet_rx",
        "device_telemetry",
        "environment_telemetry",
        "air_quality_telemetry",
        "power_telemetry",
        "local_stats_telemetry",
        "host_telemetry",
        "health_telemetry",
        "traffic_telemetry",
        "pax_telemetry",
        "soil_water_telemetry",
        "telemetry_samples",
        "traceroute_hops",
        "node_positions",
        "rf_link_obs",
    ]

    /// Funk-Echo journal. Kept out of `telemetryTableNames` because it has no
    /// `timestamp` column; retention and clearing handle it explicitly.
    static let requestEchoTableName = "request_echo"

    /// Traceroutes this client asked for and whether they were answered. Kept out of
    /// `telemetryTableNames` because it has no `node_id` column.
    static let tracerouteRequestsTableName = "traceroute_requests"

    /// Latest evidence per (observer, neighbor, source). Not subject to retention
    /// (one row per link); clearing telemetry empties it explicitly.
    static let rfLinksTableName = "rf_links"

    /// `meta` key holding the time of the first `rf_links` insert.
    private static let rfLinksStartedKey = "rf_links_started"

    /// `telemetrySampleDidInsert` userInfo key: `[String]` raw values of the inserted metrics.
    static let insertedMetricsUserInfoKey = "metrics"

    private struct StoredPosition {
        let latitude: Double
        let longitude: Double
        let altitude: Int?
        let timestamp: Double
    }

    private struct StoredHop: Sendable {
        let leg: Int
        let index: Int
        let nodeId: UInt32
        let towards: Float?
        let back: Float?
    }

    /// Identical positions within this window are not stored again.
    private static let duplicatePositionWindow: TimeInterval = 600

    private var db: OpaquePointer?
    /// Last position written per node; only accessed on `queue`.
    private var lastStoredPositions: [UInt32: StoredPosition] = [:]
    private let queue: DispatchQueue
    let clock: @Sendable () -> Date
    /// What is known about the connected node (`+MeshHealth`); only accessed on `queue`.
    var analysis = MeshAnalysisContext()
    private let databasePath: String

    init(
        databaseURL: URL,
        retentionDays: Int = 0,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.databasePath = databaseURL.path
        self.queue = DispatchQueue(
            label: "MeshHessen.telemetryDB.\(UUID().uuidString)",
            qos: .utility
        )
        self.clock = clock

        let directory = databaseURL.deletingLastPathComponent()
        if !directory.path.isEmpty {
            do {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true
                )
            } catch {
                AppLogger.shared.log("[TelemetryDB] Cannot create database directory: \(error)")
            }
        }

        openDatabase()
        createTables()
        migrateLegacyRows()
        if retentionDays > 0 {
            runRetentionCleanup(retentionDays: retentionDays, now: clock())
            waitForPendingWrites()
        }
    }

    deinit {
        if let db { sqlite3_close_v2(db) }
    }

    // MARK: - Database Setup

    private static func defaultDatabaseURL() -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("MeshHessen", isDirectory: true)
            .appendingPathComponent("telemetry.db")
    }

    private func openDatabase() {
        guard sqlite3_open_v2(
            databasePath,
            &db,
            SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            AppLogger.shared.log("[TelemetryDB] Failed to open database: \(message)")
            if let db { sqlite3_close_v2(db) }
            db = nil
            return
        }

        execute("PRAGMA journal_mode=WAL")
        execute("PRAGMA synchronous=NORMAL")
        execute("PRAGMA foreign_keys=ON")
        execute("PRAGMA busy_timeout=5000")
        AppLogger.shared.log("[TelemetryDB] Database opened at \(databasePath)", debug: true)
    }

    private func createTables() {
        guard let db else { return }
        let schema = """
            CREATE TABLE IF NOT EXISTS packet_rx (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                node_id INTEGER NOT NULL,
                packet_id INTEGER NOT NULL,
                timestamp REAL NOT NULL,
                rx_snr REAL,
                rx_rssi INTEGER,
                hop_count INTEGER,
                via_mqtt INTEGER DEFAULT 0,
                want_ack INTEGER DEFAULT 0,
                ack_received INTEGER DEFAULT 0,
                is_day INTEGER DEFAULT 1,
                rx_node INTEGER
            );
            CREATE INDEX IF NOT EXISTS idx_pkt_node_time ON packet_rx (node_id, timestamp);
            CREATE INDEX IF NOT EXISTS idx_pkt_time ON packet_rx (timestamp);
            CREATE INDEX IF NOT EXISTS idx_pkt_id ON packet_rx (packet_id);

            CREATE TABLE IF NOT EXISTS device_telemetry (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                node_id INTEGER NOT NULL,
                timestamp REAL NOT NULL,
                battery_percent REAL,
                voltage REAL,
                channel_utilization REAL,
                air_util_tx REAL,
                uptime_seconds INTEGER,
                is_day INTEGER DEFAULT 1
            );
            CREATE INDEX IF NOT EXISTS idx_devtel_node_time
                ON device_telemetry (node_id, timestamp);
            CREATE INDEX IF NOT EXISTS idx_devtel_time ON device_telemetry (timestamp);

            CREATE TABLE IF NOT EXISTS environment_telemetry (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                node_id INTEGER NOT NULL,
                timestamp REAL NOT NULL,
                temperature REAL,
                relative_humidity REAL,
                barometric_pressure REAL,
                gas_resistance REAL,
                voltage REAL,
                current REAL,
                iaq REAL,
                distance REAL,
                lux REAL,
                white_lux REAL,
                ir_lux REAL,
                uv_lux REAL,
                wind_direction REAL,
                wind_speed REAL,
                weight REAL,
                wind_gust REAL,
                wind_lull REAL,
                radiation REAL,
                rainfall_1h REAL,
                rainfall_24h REAL,
                soil_moisture REAL,
                soil_temperature REAL,
                lightning_strike_count_1h REAL,
                lightning_distance_km REAL,
                is_day INTEGER DEFAULT 1
            );
            CREATE INDEX IF NOT EXISTS idx_envtel_node_time
                ON environment_telemetry (node_id, timestamp);

            CREATE TABLE IF NOT EXISTS air_quality_telemetry (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                node_id INTEGER NOT NULL,
                timestamp REAL NOT NULL,
                payload_json TEXT NOT NULL,
                is_day INTEGER DEFAULT 1
            );
            CREATE INDEX IF NOT EXISTS idx_airtel_node_time
                ON air_quality_telemetry (node_id, timestamp);

            CREATE TABLE IF NOT EXISTS power_telemetry (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                node_id INTEGER NOT NULL,
                timestamp REAL NOT NULL,
                payload_json TEXT NOT NULL,
                is_day INTEGER DEFAULT 1
            );
            CREATE INDEX IF NOT EXISTS idx_powertel_node_time
                ON power_telemetry (node_id, timestamp);

            CREATE TABLE IF NOT EXISTS local_stats_telemetry (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                node_id INTEGER NOT NULL,
                timestamp REAL NOT NULL,
                payload_json TEXT NOT NULL,
                is_day INTEGER DEFAULT 1
            );
            CREATE INDEX IF NOT EXISTS idx_localtel_node_time
                ON local_stats_telemetry (node_id, timestamp);

            CREATE TABLE IF NOT EXISTS host_telemetry (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                node_id INTEGER NOT NULL,
                timestamp REAL NOT NULL,
                payload_json TEXT NOT NULL,
                is_day INTEGER DEFAULT 1
            );
            CREATE INDEX IF NOT EXISTS idx_hosttel_node_time
                ON host_telemetry (node_id, timestamp);

            CREATE TABLE IF NOT EXISTS health_telemetry (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                node_id INTEGER NOT NULL,
                timestamp REAL NOT NULL,
                payload_json TEXT NOT NULL,
                is_day INTEGER DEFAULT 1
            );
            CREATE INDEX IF NOT EXISTS idx_healthtel_node_time
                ON health_telemetry (node_id, timestamp);

            CREATE TABLE IF NOT EXISTS traffic_telemetry (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                node_id INTEGER NOT NULL,
                timestamp REAL NOT NULL,
                payload_json TEXT NOT NULL,
                is_day INTEGER DEFAULT 1
            );
            CREATE INDEX IF NOT EXISTS idx_traffictel_node_time
                ON traffic_telemetry (node_id, timestamp);

            CREATE TABLE IF NOT EXISTS pax_telemetry (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                node_id INTEGER NOT NULL,
                timestamp REAL NOT NULL,
                payload_json TEXT NOT NULL,
                is_day INTEGER DEFAULT 1
            );
            CREATE INDEX IF NOT EXISTS idx_paxtel_node_time
                ON pax_telemetry (node_id, timestamp);

            CREATE TABLE IF NOT EXISTS soil_water_telemetry (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                node_id INTEGER NOT NULL,
                timestamp REAL NOT NULL,
                soil_ph REAL,
                water_ph REAL,
                electrical_conductivity REAL,
                salinity REAL,
                nitrogen REAL,
                phosphorus REAL,
                potassium REAL,
                dissolved_oxygen REAL,
                orp REAL,
                chemical_oxygen_demand REAL,
                biochemical_oxygen_demand REAL,
                turbidity REAL,
                nitrate REAL,
                ammonium REAL,
                solar_irradiance REAL,
                is_day INTEGER DEFAULT 1
            );
            CREATE INDEX IF NOT EXISTS idx_soilwatertel_node_time
                ON soil_water_telemetry (node_id, timestamp);

            CREATE TABLE IF NOT EXISTS telemetry_samples (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                node_id INTEGER NOT NULL,
                timestamp REAL NOT NULL,
                variant TEXT NOT NULL,
                metric TEXT NOT NULL,
                value REAL NOT NULL,
                is_day INTEGER DEFAULT 1
            );
            CREATE UNIQUE INDEX IF NOT EXISTS idx_telsample_unique
                ON telemetry_samples (node_id, timestamp, variant, metric);
            CREATE INDEX IF NOT EXISTS idx_telsample_metric_node_time
                ON telemetry_samples (metric, node_id, timestamp);

            CREATE TABLE IF NOT EXISTS traceroute_hops (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                request_id INTEGER NOT NULL,
                source_node_id INTEGER NOT NULL,
                dest_node_id INTEGER NOT NULL,
                timestamp REAL NOT NULL,
                hop_index INTEGER NOT NULL,
                node_id INTEGER NOT NULL,
                snr_towards REAL,
                snr_back REAL,
                leg INTEGER
            );
            CREATE INDEX IF NOT EXISTS idx_trace_src_ts
                ON traceroute_hops (source_node_id, timestamp);
            CREATE INDEX IF NOT EXISTS idx_trace_dest_ts
                ON traceroute_hops (dest_node_id, timestamp);

            CREATE TABLE IF NOT EXISTS traceroute_requests (
                request_id INTEGER NOT NULL,
                source_node INTEGER NOT NULL,
                dest_node INTEGER NOT NULL,
                timestamp REAL NOT NULL,
                rf_only INTEGER NOT NULL DEFAULT 0,
                answered_at REAL,
                PRIMARY KEY (request_id, source_node)
            );

            CREATE TABLE IF NOT EXISTS radio_settings_log (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                own_node INTEGER NOT NULL,
                timestamp REAL NOT NULL,
                signature TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS node_positions (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                node_id INTEGER NOT NULL,
                latitude REAL NOT NULL,
                longitude REAL NOT NULL,
                altitude INTEGER,
                ground_speed INTEGER,
                ground_track INTEGER,
                timestamp REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_node_positions_node_ts
                ON node_positions (node_id, timestamp DESC);

            CREATE TABLE IF NOT EXISTS node_status (
                node_id INTEGER PRIMARY KEY,
                status TEXT NOT NULL,
                timestamp REAL NOT NULL
            );

            CREATE TABLE IF NOT EXISTS node_identity (
                node_id INTEGER PRIMARY KEY,
                short_name TEXT NOT NULL DEFAULT '',
                long_name TEXT NOT NULL DEFAULT '',
                hw_model TEXT NOT NULL DEFAULT '',
                role TEXT NOT NULL DEFAULT '',
                timestamp REAL NOT NULL
            );

            CREATE TABLE IF NOT EXISTS node_renumber (
                old_id INTEGER PRIMARY KEY,
                new_id INTEGER NOT NULL,
                key TEXT NOT NULL DEFAULT '',
                timestamp REAL NOT NULL
            );

            CREATE TABLE IF NOT EXISTS request_echo (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                node_id INTEGER NOT NULL,
                req_type TEXT NOT NULL,
                first_ts REAL NOT NULL,
                last_ts REAL NOT NULL,
                count INTEGER NOT NULL DEFAULT 1,
                hops INTEGER,
                via_mqtt INTEGER NOT NULL DEFAULT 0,
                route TEXT,
                detail TEXT,
                expected TEXT
            );
            CREATE INDEX IF NOT EXISTS idx_reqecho_ts ON request_echo (last_ts);
            CREATE INDEX IF NOT EXISTS idx_reqecho_node
                ON request_echo (node_id, req_type, last_ts);

            CREATE TABLE IF NOT EXISTS meta (
                key TEXT PRIMARY KEY,
                value TEXT
            );

            CREATE TABLE IF NOT EXISTS rf_links (
                observer INTEGER NOT NULL,
                neighbor INTEGER NOT NULL,
                snr REAL,
                source TEXT NOT NULL,
                last_seen REAL NOT NULL,
                PRIMARY KEY (observer, neighbor, source)
            );
            CREATE INDEX IF NOT EXISTS idx_rflinks_neighbor ON rf_links (neighbor);

            CREATE TABLE IF NOT EXISTS rf_link_obs (
                observer INTEGER NOT NULL,
                neighbor INTEGER NOT NULL,
                snr REAL NOT NULL,
                source TEXT NOT NULL,
                timestamp REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_rflinkobs_pair
                ON rf_link_obs (observer, neighbor, timestamp);
            """
        execute(schema, on: db)

        ensureColumns(
            table: "packet_rx",
            columns: ["via_mqtt": "INTEGER DEFAULT 0", "rx_node": "INTEGER"],
            on: db
        )
        ensureColumns(table: "traceroute_hops", columns: ["leg": "INTEGER"], on: db)

        // Existing installations may have the original compact environment table.
        ensureColumns(
            table: "environment_telemetry",
            columns: [
                "gas_resistance": "REAL", "voltage": "REAL", "current": "REAL",
                "distance": "REAL", "lux": "REAL", "white_lux": "REAL",
                "ir_lux": "REAL", "uv_lux": "REAL", "wind_direction": "REAL",
                "wind_speed": "REAL", "weight": "REAL", "wind_gust": "REAL",
                "wind_lull": "REAL", "radiation": "REAL", "rainfall_1h": "REAL",
                "rainfall_24h": "REAL", "soil_moisture": "REAL",
                "soil_temperature": "REAL",
                "lightning_strike_count_1h": "REAL", "lightning_distance_km": "REAL",
            ],
            on: db
        )
    }

    private func ensureColumns(
        table: String,
        columns: [String: String],
        on db: OpaquePointer
    ) {
        let existing = Set(tableColumns(table, on: db))
        for (name, type) in columns where !existing.contains(name) {
            execute("ALTER TABLE \(table) ADD COLUMN \(name) \(type)", on: db)
        }
    }

    private func migrateLegacyRows() {
        guard let db else { return }
        // Up to 1.3.0 this ran without the rule of `signalSamples` and copied the signal
        // values of relayed and MQTT packets on every launch. Remove them once.
        let cleanupKey = "signal_samples_cleaned"
        let isDirectPacket = "p.hop_count = 0 AND COALESCE(p.via_mqtt, 0) = 0"
        let samePacket = "p.node_id = telemetry_samples.node_id AND p.timestamp = telemetry_samples.timestamp"
        let migrations = [
            """
            DELETE FROM telemetry_samples
            WHERE NOT EXISTS (SELECT 1 FROM meta WHERE key = '\(cleanupKey)')
              AND variant = 'packet' AND metric IN ('snr', 'rssi')
              AND (value = 0
                   OR (EXISTS (SELECT 1 FROM packet_rx p WHERE \(samePacket))
                       AND NOT EXISTS (SELECT 1 FROM packet_rx p WHERE \(samePacket) AND \(isDirectPacket))))
            """,
            "INSERT OR IGNORE INTO meta (key, value) VALUES ('\(cleanupKey)', '1')",
            """
            INSERT OR IGNORE INTO telemetry_samples
                (node_id, timestamp, variant, metric, value, is_day)
            SELECT node_id, timestamp, 'packet', 'snr', rx_snr, is_day
            FROM packet_rx p WHERE rx_snr IS NOT NULL AND rx_snr != 0 AND \(isDirectPacket)
            """,
            """
            INSERT OR IGNORE INTO telemetry_samples
                (node_id, timestamp, variant, metric, value, is_day)
            SELECT node_id, timestamp, 'packet', 'rssi', rx_rssi, is_day
            FROM packet_rx p WHERE rx_rssi IS NOT NULL AND rx_rssi != 0 AND \(isDirectPacket)
            """,
            """
            INSERT OR IGNORE INTO telemetry_samples
                (node_id, timestamp, variant, metric, value, is_day)
            SELECT node_id, timestamp, 'device', 'battery', battery_percent, is_day
            FROM device_telemetry WHERE battery_percent IS NOT NULL
            """,
            """
            INSERT OR IGNORE INTO telemetry_samples
                (node_id, timestamp, variant, metric, value, is_day)
            SELECT node_id, timestamp, 'device', 'voltage', voltage, is_day
            FROM device_telemetry WHERE voltage IS NOT NULL
            """,
            """
            INSERT OR IGNORE INTO telemetry_samples
                (node_id, timestamp, variant, metric, value, is_day)
            SELECT node_id, timestamp, 'device', 'channel_utilization', channel_utilization, is_day
            FROM device_telemetry WHERE channel_utilization IS NOT NULL
            """,
            """
            INSERT OR IGNORE INTO telemetry_samples
                (node_id, timestamp, variant, metric, value, is_day)
            SELECT node_id, timestamp, 'device', 'air_util_tx', air_util_tx, is_day
            FROM device_telemetry WHERE air_util_tx IS NOT NULL
            """,
            """
            INSERT OR IGNORE INTO telemetry_samples
                (node_id, timestamp, variant, metric, value, is_day)
            SELECT node_id, timestamp, 'device', 'uptime_seconds', uptime_seconds, is_day
            FROM device_telemetry WHERE uptime_seconds IS NOT NULL
            """,
            """
            INSERT OR IGNORE INTO telemetry_samples
                (node_id, timestamp, variant, metric, value, is_day)
            SELECT node_id, timestamp, 'environment', 'temperature', temperature, is_day
            FROM environment_telemetry WHERE temperature IS NOT NULL
            """,
            """
            INSERT OR IGNORE INTO telemetry_samples
                (node_id, timestamp, variant, metric, value, is_day)
            SELECT node_id, timestamp, 'environment', 'relative_humidity', relative_humidity, is_day
            FROM environment_telemetry WHERE relative_humidity IS NOT NULL
            """,
            """
            INSERT OR IGNORE INTO telemetry_samples
                (node_id, timestamp, variant, metric, value, is_day)
            SELECT node_id, timestamp, 'environment', 'barometric_pressure', barometric_pressure, is_day
            FROM environment_telemetry WHERE barometric_pressure IS NOT NULL
            """,
            """
            INSERT OR IGNORE INTO telemetry_samples
                (node_id, timestamp, variant, metric, value, is_day)
            SELECT node_id, timestamp, 'environment', 'iaq', iaq, is_day
            FROM environment_telemetry WHERE iaq IS NOT NULL
            """,
        ]
        execute("BEGIN IMMEDIATE", on: db)
        var succeeded = true
        for sql in migrations where !execute(sql, on: db) { succeeded = false }
        execute(succeeded ? "COMMIT" : "ROLLBACK", on: db)
    }

    // MARK: - Packet and Device Inserts

    func insertPacketRx(
        nodeId: UInt32,
        packetId: UInt32,
        snr: Float,
        rssi: Int32,
        hopCount: Int?,
        viaMqtt: Bool = false,
        wantAck: Bool,
        latitude: Double = 0,
        longitude: Double = 0
    ) {
        insertPacketRx(
            nodeId: nodeId,
            packetId: packetId,
            timestamp: clock(),
            snr: snr,
            rssi: rssi,
            hopCount: hopCount,
            viaMqtt: viaMqtt,
            wantAck: wantAck,
            latitude: latitude,
            longitude: longitude
        )
    }

    func insertPacketRx(
        nodeId: UInt32,
        packetId: UInt32,
        timestamp: Date,
        snr: Float,
        rssi: Int32,
        hopCount: Int?,
        viaMqtt: Bool = false,
        wantAck: Bool,
        rxNode: UInt32 = 0,
        latitude: Double = 0,
        longitude: Double = 0
    ) {
        enqueueWrite { service, db in
            let isDay = service.dayFlag(timestamp, latitude: latitude, longitude: longitude)
            let ts = timestamp.timeIntervalSince1970
            let storedSamples = Self.signalSamples(snr: snr, rssi: rssi, hopCount: hopCount, viaMqtt: viaMqtt)
            var samples = storedSamples
            samples[.packetCount] = 1
            let succeeded = service.inTransaction(on: db) {
                let inserted = service.run(
                    """
                    INSERT INTO packet_rx
                        (node_id, packet_id, timestamp, rx_snr, rx_rssi, hop_count, via_mqtt, want_ack, is_day, rx_node)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    bindings: [
                        .integer(Int64(nodeId)), .integer(Int64(packetId)), .double(ts),
                        .double(Double(snr)), .integer(Int64(rssi)), hopCount.map { .integer(Int64($0)) } ?? .null,
                        .integer(viaMqtt ? 1 : 0), .integer(wantAck ? 1 : 0),
                        .integer(Int64(isDay)), rxNode != 0 ? .integer(Int64(rxNode)) : .null,
                    ],
                    on: db
                )
                // Called even without signal values: it also writes the packet_count sample.
                return inserted && service.insertSamples(
                    nodeId: nodeId,
                    timestamp: ts,
                    variant: "packet",
                    values: storedSamples,
                    isDay: isDay,
                    on: db
                )
            }
            if succeeded {
                service.publishFreshTelemetry(nodeID: nodeId, timestamp: timestamp, values: samples)
            }
        }
    }

    /// SNR/RSSI describe only the last radio hop, so they are recorded only for
    /// packets heard directly over RF (0 hops, not via MQTT). An unknown hop count
    /// (`nil`) is not direct. A value of 0 means "not measured" and is skipped.
    static func signalSamples(
        snr: Float,
        rssi: Int32,
        hopCount: Int?,
        viaMqtt: Bool
    ) -> [TelemetrySeriesMetric: Double] {
        guard hopCount == 0, !viaMqtt else { return [:] }
        var values: [TelemetrySeriesMetric: Double] = [:]
        if snr != 0 { values[.snr] = Double(snr) }
        if rssi != 0 { values[.rssi] = Double(rssi) }
        return values
    }

    /// Restores the latest true 0-hop RF contact per node for the permanent
    /// neighbor overlay: our radio heard it (real RSSI, not MQTT) with 0 hops, the
    /// same rule as `NodeLinkClass.direct`. MQTT packets are excluded even when
    /// their hop count is reported as zero.
    func getDirectNeighborContacts(since cutoff: Date? = nil) -> [DirectNeighborContact] {
        queue.sync { [weak self] in
            guard let self, let db = self.db else { return [] }
            let sql = """
                SELECT p.node_id, p.timestamp, p.rx_snr, p.rx_rssi
                FROM packet_rx p
                INNER JOIN (
                    SELECT node_id, MAX(timestamp) AS latest
                    FROM packet_rx
                    WHERE hop_count = 0 AND COALESCE(via_mqtt, 0) = 0
                      AND rx_rssi IS NOT NULL AND rx_rssi != 0 AND timestamp >= ?
                    GROUP BY node_id
                ) latest
                ON latest.node_id = p.node_id AND latest.latest = p.timestamp
                WHERE p.hop_count = 0 AND COALESCE(p.via_mqtt, 0) = 0
                  AND p.rx_rssi IS NOT NULL AND p.rx_rssi != 0
                ORDER BY p.timestamp DESC
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
                  let statement else { return [] }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_double(statement, 1, cutoff?.timeIntervalSince1970 ?? 0)

            var contacts: [DirectNeighborContact] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                let nodeID = UInt32(clamping: sqlite3_column_int64(statement, 0))
                let timestamp = Date(timeIntervalSince1970: sqlite3_column_double(statement, 1))
                let snr = sqlite3_column_type(statement, 2) == SQLITE_NULL
                    ? nil
                    : Float(sqlite3_column_double(statement, 2))
                let rssi = sqlite3_column_type(statement, 3) == SQLITE_NULL
                    ? nil
                    : Int32(clamping: sqlite3_column_int64(statement, 3))
                contacts.append(
                    DirectNeighborContact(
                        nodeId: nodeID,
                        timestamp: timestamp,
                        snr: snr,
                        rssi: rssi,
                        latitude: nil,
                        longitude: nil
                    )
                )
            }
            return contacts
        }
    }

    func markAckReceived(packetId: UInt32) {
        enqueueWrite { service, db in
            _ = service.run(
                "UPDATE packet_rx SET ack_received = 1 WHERE packet_id = ?",
                bindings: [.integer(Int64(packetId))],
                on: db
            )
        }
    }

    func insertDeviceTelemetry(
        nodeId: UInt32,
        batteryPercent: UInt32,
        voltage: Float,
        channelUtilization: Float,
        airUtilTx: Float,
        uptimeSeconds: UInt32,
        latitude: Double = 0,
        longitude: Double = 0
    ) {
        insertDeviceTelemetrySample(
            nodeId: nodeId,
            timestamp: clock(),
            batteryPercent: Double(batteryPercent),
            voltage: Double(voltage),
            channelUtilization: Double(channelUtilization),
            airUtilTx: Double(airUtilTx),
            uptimeSeconds: Double(uptimeSeconds),
            latitude: latitude,
            longitude: longitude
        )
    }

    func insertDeviceTelemetrySample(
        nodeId: UInt32,
        timestamp: Date = Date(),
        batteryPercent: Double? = nil,
        voltage: Double? = nil,
        channelUtilization: Double? = nil,
        airUtilTx: Double? = nil,
        uptimeSeconds: Double? = nil,
        latitude: Double = 0,
        longitude: Double = 0
    ) {
        enqueueWrite { service, db in
            let ts = timestamp.timeIntervalSince1970
            let isDay = service.dayFlag(timestamp, latitude: latitude, longitude: longitude)
            let values: [TelemetrySeriesMetric: Double?] = [
                .battery: batteryPercent,
                .voltage: voltage,
                .channelUtilization: channelUtilization,
                .airUtilTx: airUtilTx,
                .uptimeSeconds: uptimeSeconds,
            ]
            let succeeded = service.inTransaction(on: db) {
                let inserted = service.run(
                    """
                    INSERT INTO device_telemetry
                        (node_id, timestamp, battery_percent, voltage, channel_utilization,
                         air_util_tx, uptime_seconds, is_day)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    bindings: [
                        .integer(Int64(nodeId)), .double(ts), .optionalDouble(batteryPercent),
                        .optionalDouble(voltage), .optionalDouble(channelUtilization),
                        .optionalDouble(airUtilTx), .optionalDouble(uptimeSeconds),
                        .integer(Int64(isDay)),
                    ],
                    on: db
                )
                return inserted && service.insertSamples(
                    nodeId: nodeId,
                    timestamp: ts,
                    variant: "device",
                    values: values.compactMapValues { $0 },
                    isDay: isDay,
                    on: db
                )
            }
            if succeeded {
                service.publishFreshTelemetry(
                    nodeID: nodeId,
                    timestamp: timestamp,
                    values: values.compactMapValues { $0 }
                )
            }
        }
    }

    // MARK: - Telemetry Variant Inserts

    func insertEnvironmentTelemetry(
        nodeId: UInt32,
        temperature: Float,
        relativeHumidity: Float,
        barometricPressure: Float,
        iaq: UInt32,
        latitude: Double = 0,
        longitude: Double = 0
    ) {
        insertEnvironmentTelemetrySample(
            nodeId: nodeId,
            timestamp: clock(),
            sample: EnvironmentTelemetrySample(
                temperature: Double(temperature),
                relativeHumidity: Double(relativeHumidity),
                barometricPressure: Double(barometricPressure),
                iaq: Double(iaq)
            ),
            latitude: latitude,
            longitude: longitude
        )
    }

    func insertEnvironmentTelemetrySample(
        nodeId: UInt32,
        timestamp: Date = Date(),
        sample: EnvironmentTelemetrySample,
        latitude: Double = 0,
        longitude: Double = 0
    ) {
        enqueueWrite { service, db in
            let ts = timestamp.timeIntervalSince1970
            let isDay = service.dayFlag(timestamp, latitude: latitude, longitude: longitude)
            let values = service.environmentValues(sample)
            let succeeded = service.inTransaction(on: db) {
                let inserted = service.run(
                    """
                    INSERT INTO environment_telemetry
                        (node_id, timestamp, temperature, relative_humidity, barometric_pressure,
                         gas_resistance, voltage, current, iaq, distance, lux, white_lux, ir_lux,
                         uv_lux, wind_direction, wind_speed, weight, wind_gust, wind_lull,
                         radiation, rainfall_1h, rainfall_24h, soil_moisture, soil_temperature,
                         lightning_strike_count_1h, lightning_distance_km, is_day)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    bindings: [
                        .integer(Int64(nodeId)), .double(ts), .optionalDouble(sample.temperature),
                        .optionalDouble(sample.relativeHumidity), .optionalDouble(sample.barometricPressure),
                        .optionalDouble(sample.gasResistance), .optionalDouble(sample.voltage),
                        .optionalDouble(sample.current), .optionalDouble(sample.iaq),
                        .optionalDouble(sample.distance), .optionalDouble(sample.lux),
                        .optionalDouble(sample.whiteLux), .optionalDouble(sample.irLux),
                        .optionalDouble(sample.uvLux), .optionalDouble(sample.windDirection),
                        .optionalDouble(sample.windSpeed), .optionalDouble(sample.weight),
                        .optionalDouble(sample.windGust), .optionalDouble(sample.windLull),
                        .optionalDouble(sample.radiation), .optionalDouble(sample.rainfall1Hour),
                        .optionalDouble(sample.rainfall24Hours), .optionalDouble(sample.soilMoisture),
                        .optionalDouble(sample.soilTemperature),
                        .optionalDouble(sample.lightningStrikeCount1Hour),
                        .optionalDouble(sample.lightningDistance), .integer(Int64(isDay)),
                    ],
                    on: db
                )
                return inserted && service.insertSamples(
                    nodeId: nodeId,
                    timestamp: ts,
                    variant: "environment",
                    values: values,
                    isDay: isDay,
                    on: db
                )
            }
            if succeeded {
                service.publishFreshTelemetry(nodeID: nodeId, timestamp: timestamp, values: values)
            }
        }
    }

    func insertSoilWaterTelemetry(
        nodeId: UInt32,
        timestamp: Date = Date(),
        sample: SoilWaterTelemetrySample,
        latitude: Double = 0,
        longitude: Double = 0
    ) {
        let metrics = SoilWaterTelemetrySample.metrics
        let values = sample.values
        enqueueWrite { service, db in
            let ts = timestamp.timeIntervalSince1970
            let isDay = service.dayFlag(timestamp, latitude: latitude, longitude: longitude)
            let columns = metrics.map(\.rawValue).joined(separator: ", ")
            let placeholders = Array(repeating: "?", count: metrics.count + 3).joined(separator: ", ")
            let bindings: [SQLiteBinding] = [.integer(Int64(nodeId)), .double(ts)]
                + metrics.map { .optionalDouble(values[$0]) }
                + [.integer(Int64(isDay))]
            let succeeded = service.inTransaction(on: db) {
                let inserted = service.run(
                    """
                    INSERT INTO soil_water_telemetry (node_id, timestamp, \(columns), is_day)
                    VALUES (\(placeholders))
                    """,
                    bindings: bindings,
                    on: db
                )
                return inserted && service.insertSamples(
                    nodeId: nodeId,
                    timestamp: ts,
                    variant: "soil_water",
                    values: values,
                    isDay: isDay,
                    on: db
                )
            }
            if succeeded {
                service.publishFreshTelemetry(nodeID: nodeId, timestamp: timestamp, values: values)
            }
        }
    }

    func insertAirQualityTelemetry(
        nodeId: UInt32,
        timestamp: Date = Date(),
        sample: AirQualityTelemetrySample,
        latitude: Double = 0,
        longitude: Double = 0
    ) {
        insertVariant(
            table: "air_quality_telemetry",
            variant: "air_quality",
            nodeId: nodeId,
            timestamp: timestamp,
            values: sample.values,
            latitude: latitude,
            longitude: longitude
        )
    }

    func insertPowerTelemetry(
        nodeId: UInt32,
        timestamp: Date = Date(),
        channels: [PowerChannelTelemetrySample],
        latitude: Double = 0,
        longitude: Double = 0
    ) {
        var values: [TelemetrySeriesMetric: Double] = [:]
        for channel in channels {
            if let voltage = channel.voltage,
               let metric = Self.powerMetric(channel: channel.channel, voltage: true) {
                values[metric] = voltage
            }
            if let current = channel.current,
               let metric = Self.powerMetric(channel: channel.channel, voltage: false) {
                values[metric] = current
            }
        }
        insertVariant(
            table: "power_telemetry",
            variant: "power",
            nodeId: nodeId,
            timestamp: timestamp,
            values: values,
            latitude: latitude,
            longitude: longitude
        )
    }

    func insertLocalStatsTelemetry(
        nodeId: UInt32,
        timestamp: Date = Date(),
        sample: LocalTelemetrySample,
        latitude: Double = 0,
        longitude: Double = 0
    ) {
        let values: [TelemetrySeriesMetric: Double?] = [
            .uptimeSeconds: sample.uptimeSeconds,
            .channelUtilization: sample.channelUtilization,
            .airUtilTx: sample.airUtilTx,
            .localPacketsTx: sample.packetsTx,
            .localPacketsRx: sample.packetsRx,
            .localPacketsRxBad: sample.packetsRxBad,
            .localOnlineNodes: sample.onlineNodes,
            .localTotalNodes: sample.totalNodes,
            .localRxDuplicates: sample.rxDuplicates,
            .localTxRelays: sample.txRelays,
            .localCanceledRelays: sample.canceledRelays,
            .localHeapTotalBytes: sample.heapTotalBytes,
            .localHeapFreeBytes: sample.heapFreeBytes,
            .localTxDropped: sample.txDropped,
            .localNoiseFloor: sample.noiseFloor,
        ]
        insertVariant(
            table: "local_stats_telemetry",
            variant: "local",
            nodeId: nodeId,
            timestamp: timestamp,
            values: values.compactMapValues { $0 },
            latitude: latitude,
            longitude: longitude
        )
    }

    func insertHostTelemetry(
        nodeId: UInt32,
        timestamp: Date = Date(),
        sample: HostTelemetrySample,
        latitude: Double = 0,
        longitude: Double = 0
    ) {
        let values: [TelemetrySeriesMetric: Double?] = [
            .hostUptimeSeconds: sample.uptimeSeconds,
            .hostFreeMemoryBytes: sample.freeMemoryBytes,
            .hostDisk1FreeBytes: sample.disk1FreeBytes,
            .hostDisk2FreeBytes: sample.disk2FreeBytes,
            .hostDisk3FreeBytes: sample.disk3FreeBytes,
            .hostLoad1: sample.load1,
            .hostLoad5: sample.load5,
            .hostLoad15: sample.load15,
        ]
        let text = sample.userString.map { ["user_string": $0] } ?? [:]
        insertVariant(
            table: "host_telemetry",
            variant: "host",
            nodeId: nodeId,
            timestamp: timestamp,
            values: values.compactMapValues { $0 },
            text: text,
            latitude: latitude,
            longitude: longitude
        )
    }

    func insertHealthTelemetry(
        nodeId: UInt32,
        timestamp: Date = Date(),
        sample: HealthTelemetrySample,
        latitude: Double = 0,
        longitude: Double = 0
    ) {
        let values: [TelemetrySeriesMetric: Double?] = [
            .healthHeartRate: sample.heartRate,
            .healthSpO2: sample.spO2,
            .healthTemperature: sample.temperature,
        ]
        insertVariant(
            table: "health_telemetry",
            variant: "health",
            nodeId: nodeId,
            timestamp: timestamp,
            values: values.compactMapValues { $0 },
            latitude: latitude,
            longitude: longitude
        )
    }

    func insertTrafficTelemetry(
        nodeId: UInt32,
        timestamp: Date = Date(),
        sample: TrafficTelemetrySample,
        latitude: Double = 0,
        longitude: Double = 0
    ) {
        let values: [TelemetrySeriesMetric: Double?] = [
            .trafficPacketsInspected: sample.packetsInspected,
            .trafficPositionDedupDrops: sample.positionDedupDrops,
            .trafficNodeInfoCacheHits: sample.nodeInfoCacheHits,
            .trafficRateLimitDrops: sample.rateLimitDrops,
            .trafficUnknownPacketDrops: sample.unknownPacketDrops,
            .trafficHopExhaustedPackets: sample.hopExhaustedPackets,
            .trafficRouterHopsPreserved: sample.routerHopsPreserved,
        ]
        insertVariant(
            table: "traffic_telemetry",
            variant: "traffic",
            nodeId: nodeId,
            timestamp: timestamp,
            values: values.compactMapValues { $0 },
            latitude: latitude,
            longitude: longitude
        )
    }

    func insertPaxTelemetry(
        nodeId: UInt32,
        timestamp: Date = Date(),
        sample: PaxTelemetrySample,
        latitude: Double = 0,
        longitude: Double = 0
    ) {
        let values: [TelemetrySeriesMetric: Double?] = [
            .paxWifiCount: sample.wifiCount,
            .paxBLECount: sample.bleCount,
            .paxUptimeSeconds: sample.uptimeSeconds,
        ]
        insertVariant(
            table: "pax_telemetry",
            variant: "pax",
            nodeId: nodeId,
            timestamp: timestamp,
            values: values.compactMapValues { $0 },
            latitude: latitude,
            longitude: longitude
        )
    }

    private func insertVariant(
        table: String,
        variant: String,
        nodeId: UInt32,
        timestamp: Date,
        values: [TelemetrySeriesMetric: Double],
        text: [String: String] = [:],
        latitude: Double,
        longitude: Double
    ) {
        guard Self.telemetryTableNames.contains(table) else { return }
        let payload = encodePayload(values: values, text: text)
        enqueueWrite { service, db in
            let ts = timestamp.timeIntervalSince1970
            let isDay = service.dayFlag(timestamp, latitude: latitude, longitude: longitude)
            let succeeded = service.inTransaction(on: db) {
                let inserted = service.run(
                    "INSERT INTO \(table) (node_id, timestamp, payload_json, is_day) VALUES (?, ?, ?, ?)",
                    bindings: [
                        .integer(Int64(nodeId)), .double(ts), .text(payload), .integer(Int64(isDay)),
                    ],
                    on: db
                )
                return inserted && service.insertSamples(
                    nodeId: nodeId,
                    timestamp: ts,
                    variant: variant,
                    values: values,
                    isDay: isDay,
                    on: db
                )
            }
            if succeeded {
                service.publishFreshTelemetry(nodeID: nodeId, timestamp: timestamp, values: values)
            }
        }
    }

    // MARK: - Traceroute

    func insertTracerouteHops(
        requestId: UInt32,
        sourceNodeId: UInt32,
        destNodeId: UInt32,
        hops: [(nodeId: UInt32, snrTowards: Float?, snrBack: Float?)],
        returnHops: [(nodeId: UInt32, snr: Float?)] = [],
        timestamp: Date? = nil
    ) {
        let timestamp = (timestamp ?? clock()).timeIntervalSince1970
        // Leg 0 is the way there, leg 1 the way back, whose last row is the source itself.
        let forward = hops.enumerated().map { index, hop in
            StoredHop(leg: 0, index: index, nodeId: hop.nodeId, towards: hop.snrTowards, back: hop.snrBack)
        }
        let back = returnHops.enumerated().map { index, hop in
            StoredHop(leg: 1, index: index, nodeId: hop.nodeId, towards: nil, back: hop.snr)
        }
        let storedHops = forward + back
        enqueueWrite { service, db in
            service.inTransaction(on: db) {
                if storedHops.isEmpty {
                    return service.run(
                        """
                        INSERT INTO traceroute_hops
                            (request_id, source_node_id, dest_node_id, timestamp, hop_index,
                             node_id, snr_towards, snr_back)
                        VALUES (?, ?, ?, ?, -1, ?, NULL, NULL)
                        """,
                        bindings: [
                            .integer(Int64(requestId)), .integer(Int64(sourceNodeId)),
                            .integer(Int64(destNodeId)), .double(timestamp), .integer(Int64(destNodeId)),
                        ],
                        on: db
                    )
                }
                var succeeded = true
                for hop in storedHops {
                    let bindings: [SQLiteBinding] = [
                        .integer(Int64(requestId)),
                        .integer(Int64(sourceNodeId)),
                        .integer(Int64(destNodeId)),
                        .double(timestamp),
                        .integer(Int64(hop.index)),
                        .integer(Int64(hop.nodeId)),
                        .optionalDouble(hop.towards.map(Double.init)),
                        .optionalDouble(hop.back.map(Double.init)),
                        .integer(Int64(hop.leg)),
                    ]
                    let inserted = service.run(
                        """
                        INSERT INTO traceroute_hops
                            (request_id, source_node_id, dest_node_id, timestamp, hop_index,
                             node_id, snr_towards, snr_back, leg)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        bindings: bindings,
                        on: db
                    )
                    succeeded = inserted && succeeded
                }
                return succeeded
            }
        }
    }

    // MARK: - Node Positions

    /// Records a node position. Latitude and longitude both `0` ("no fix") are
    /// ignored, and an identical position of the same node younger than ten
    /// minutes is not stored again.
    func insertNodePosition(
        nodeId: UInt32,
        latitude: Double,
        longitude: Double,
        altitude: Int?,
        groundSpeed: UInt32,
        groundTrack: UInt32,
        timestamp: Date
    ) {
        guard latitude != 0 || longitude != 0 else { return }
        let ts = timestamp.timeIntervalSince1970
        enqueueWrite { service, db in
            if let last = service.lastStoredPositions[nodeId],
               last.latitude == latitude, last.longitude == longitude, last.altitude == altitude,
               abs(ts - last.timestamp) < Self.duplicatePositionWindow {
                return
            }
            let inserted = service.run(
                """
                INSERT INTO node_positions
                    (node_id, latitude, longitude, altitude, ground_speed, ground_track, timestamp)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                bindings: [
                    .integer(Int64(nodeId)), .double(latitude), .double(longitude),
                    altitude.map { .integer(Int64($0)) } ?? .null,
                    .integer(Int64(groundSpeed)), .integer(Int64(groundTrack)), .double(ts),
                ],
                on: db
            )
            if inserted {
                service.lastStoredPositions[nodeId] = StoredPosition(
                    latitude: latitude,
                    longitude: longitude,
                    altitude: altitude,
                    timestamp: ts
                )
            }
        }
    }

    /// Latest stored position per node, ignoring "no fix" rows and rows older
    /// than `maxAgeDays`. Used to restore positions the radio has forgotten.
    func latestNodePositions(
        maxAgeDays: Int = 30
    ) async -> [UInt32: (latitude: Double, longitude: Double, altitude: Int?)] {
        let cutoff = clock().addingTimeInterval(-Double(maxAgeDays) * 86_400).timeIntervalSince1970
        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, let db = self.db else {
                    continuation.resume(returning: [:])
                    return
                }
                // SQLite returns the bare columns of the row holding MAX(timestamp).
                let sql = """
                    SELECT node_id, latitude, longitude, altitude, MAX(timestamp)
                    FROM node_positions
                    WHERE NOT (latitude = 0 AND longitude = 0) AND timestamp >= ?
                    GROUP BY node_id
                    """
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
                      let statement else {
                    self.logPrepareError(sql: sql, on: db)
                    continuation.resume(returning: [:])
                    return
                }
                defer { sqlite3_finalize(statement) }
                sqlite3_bind_double(statement, 1, cutoff)

                var positions: [UInt32: (latitude: Double, longitude: Double, altitude: Int?)] = [:]
                while sqlite3_step(statement) == SQLITE_ROW {
                    let nodeID = UInt32(clamping: sqlite3_column_int64(statement, 0))
                    let altitude = sqlite3_column_type(statement, 3) == SQLITE_NULL
                        ? nil
                        : Int(sqlite3_column_int64(statement, 3))
                    positions[nodeID] = (
                        latitude: sqlite3_column_double(statement, 1),
                        longitude: sqlite3_column_double(statement, 2),
                        altitude: altitude
                    )
                }
                continuation.resume(returning: positions)
            }
        }
    }

    // MARK: - Node Status

    /// Remembers the latest status (port 36) of a node; an empty status
    /// removes the row. One row per node, so no retention is needed.
    func upsertNodeStatus(nodeId: UInt32, status: String, timestamp: Date) {
        let ts = timestamp.timeIntervalSince1970
        enqueueWrite { service, db in
            if status.isEmpty {
                service.run(
                    "DELETE FROM node_status WHERE node_id = ?",
                    bindings: [.integer(Int64(nodeId))],
                    on: db
                )
            } else {
                service.run(
                    "INSERT OR REPLACE INTO node_status (node_id, status, timestamp) VALUES (?, ?, ?)",
                    bindings: [.integer(Int64(nodeId)), .text(status), .double(ts)],
                    on: db
                )
            }
        }
    }

    /// Stored statuses not older than `maxAgeDays`.
    func nodeStatuses(maxAgeDays: Int = 7) async -> [UInt32: String] {
        let cutoff = clock().addingTimeInterval(-Double(maxAgeDays) * 86_400).timeIntervalSince1970
        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, let db = self.db else {
                    continuation.resume(returning: [:])
                    return
                }
                let sql = "SELECT node_id, status FROM node_status WHERE timestamp >= ?"
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
                      let statement else {
                    self.logPrepareError(sql: sql, on: db)
                    continuation.resume(returning: [:])
                    return
                }
                defer { sqlite3_finalize(statement) }
                sqlite3_bind_double(statement, 1, cutoff)

                var statuses: [UInt32: String] = [:]
                while sqlite3_step(statement) == SQLITE_ROW {
                    guard let text = sqlite3_column_text(statement, 1) else { continue }
                    let nodeID = UInt32(clamping: sqlite3_column_int64(statement, 0))
                    statuses[nodeID] = String(cString: text)
                }
                continuation.resume(returning: statuses)
            }
        }
    }

    // MARK: - Node Identity

    /// Last known names, hardware and role of a node (`node_identity`). The device
    /// NodeDB forgets them (eviction, reboot); without this a reconnect turns a
    /// known node back into a placeholder. Not subject to retention or clearing.
    struct NodeIdentity: Equatable, Sendable {
        var nodeId: UInt32
        var shortName: String
        var longName: String
        var hwModel: String
        var role: String

        var hasNames: Bool { !shortName.isEmpty || !longName.isEmpty }
    }

    func upsertNodeIdentity(_ identity: NodeIdentity) {
        upsertNodeIdentities([identity])
    }

    /// Remembers identities in one transaction. Rows without any name are skipped
    /// (they would replace a real name with nothing); an empty hardware model or
    /// role keeps the stored value.
    func upsertNodeIdentities(_ identities: [NodeIdentity]) {
        let rows = identities.filter(\.hasNames)
        guard !rows.isEmpty else { return }
        let ts = clock().timeIntervalSince1970
        enqueueWrite { service, db in
            service.inTransaction(on: db) {
                var succeeded = true
                for row in rows {
                    succeeded = service.run(
                        """
                        INSERT INTO node_identity (node_id, short_name, long_name, hw_model, role, timestamp)
                        VALUES (?, ?, ?, ?, ?, ?)
                        ON CONFLICT (node_id) DO UPDATE SET
                            short_name = excluded.short_name,
                            long_name = excluded.long_name,
                            hw_model = CASE WHEN excluded.hw_model = '' THEN hw_model ELSE excluded.hw_model END,
                            role = CASE WHEN excluded.role = '' THEN role ELSE excluded.role END,
                            timestamp = excluded.timestamp
                        """,
                        bindings: [
                            .integer(Int64(row.nodeId)), .text(row.shortName), .text(row.longName),
                            .text(row.hwModel), .text(row.role), .double(ts),
                        ],
                        on: db
                    ) && succeeded
                }
                return succeeded
            }
        }
    }

    /// Forgets a node's remembered names (plan 038 "remove from NodeDB": the node is also
    /// taken out of the local name store; it is learned again when heard).
    func deleteNodeIdentity(nodeId: UInt32) {
        enqueueWrite { service, db in
            service.run(
                "DELETE FROM node_identity WHERE node_id = ?",
                bindings: [.integer(Int64(nodeId))],
                on: db
            )
        }
    }

    /// All stored identities by node number (waits for queued writes).
    func nodeIdentities() -> [UInt32: NodeIdentity] {
        queue.sync { [weak self] in
            guard let self, let db = self.db else { return [:] }
            var result: [UInt32: NodeIdentity] = [:]
            self.forEachRow(
                "SELECT node_id, short_name, long_name, hw_model, role FROM node_identity",
                on: db,
                bind: { _ in },
                row: { statement in
                    let nodeId = UInt32(truncatingIfNeeded: sqlite3_column_int64(statement, 0))
                    func text(_ column: Int32) -> String {
                        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
                    }
                    result[nodeId] = NodeIdentity(
                        nodeId: nodeId, shortName: text(1), longName: text(2), hwModel: text(3), role: text(4)
                    )
                }
            )
            return result
        }
    }

    // MARK: - Node Renumbering

    /// A node number that moved (firmware 2.8: number = crc32(public key)). Its
    /// history was re-filed under `newId`; `keyBase64` is the key the move was
    /// recognised by ("" = our own device, followed without key proof).
    struct NodeRenumber: Equatable, Sendable {
        var oldId: UInt32
        var newId: UInt32
        var keyBase64: String
        var timestamp: Date
    }

    /// `meta` key prefix: node number a device (by factory `device_id`, hex) had at the last connection.
    private static let deviceNodeKeyPrefix = "device_node:"

    /// History tables re-keyed with a plain `UPDATE … SET node_id`.
    private static var plainNodeIdTables: [String] {
        let special: Set<String> = ["telemetry_samples", "traceroute_hops", "rf_link_obs"]
        return telemetryTableNames.filter { !special.contains($0) } + [requestEchoTableName]
    }

    /// Re-files everything stored under `old` under `new` and remembers the move, in
    /// one transaction (waits for queued writes). History rows are re-keyed; the
    /// per-node singletons (status, identity, RF links) keep whichever row is newer,
    /// and a link a node would get to itself is dropped. Returns the rows changed.
    @discardableResult
    func migrateNodeId(old: UInt32, new: UInt32, keyBase64: String) -> Int {
        guard old != 0, new != 0, old != new else { return 0 }
        let now = clock().timeIntervalSince1970
        return queue.sync { [weak self] () -> Int in
            guard let self, let db = self.db else { return 0 }
            var changed = 0
            let ids: [SQLiteBinding] = [.integer(Int64(old)), .integer(Int64(new))]
            let committed = self.inTransaction(on: db) {
                // ?1 = old, ?2 = new
                func exec(_ sql: String, count: Bool = true, extra: [SQLiteBinding] = []) -> Bool {
                    guard self.run(sql, bindings: ids + extra, on: db) else { return false }
                    if count { changed += Int(sqlite3_changes(db)) }
                    return true
                }
                var ok = true
                for table in Self.plainNodeIdTables {
                    ok = ok && exec("UPDATE \(table) SET node_id = ?2 WHERE node_id = ?1")
                }
                // Unique (node_id, timestamp, variant, metric): a sample the new number
                // already has for the same instant wins.
                ok = ok && exec("UPDATE OR IGNORE telemetry_samples SET node_id = ?2 WHERE node_id = ?1")
                ok = ok && exec("DELETE FROM telemetry_samples WHERE node_id = ?1", count: false)
                for column in ["source_node_id", "dest_node_id", "node_id"] {
                    ok = ok && exec("UPDATE traceroute_hops SET \(column) = ?2 WHERE \(column) = ?1")
                }
                ok = ok && exec("UPDATE packet_rx SET rx_node = ?2 WHERE rx_node = ?1", count: false)
                for column in ["source_node", "dest_node"] {
                    ok = ok && exec(
                        "UPDATE OR REPLACE \(Self.tracerouteRequestsTableName) SET \(column) = ?2 WHERE \(column) = ?1",
                        count: false
                    )
                }
                ok = ok && exec("UPDATE radio_settings_log SET own_node = ?2 WHERE own_node = ?1", count: false)
                for column in ["observer", "neighbor"] {
                    ok = ok && exec("UPDATE rf_link_obs SET \(column) = ?2 WHERE \(column) = ?1")
                }
                // RF links (PK observer + neighbor + source): where the new number already
                // has the link, the fresher row wins.
                for (column, other) in [("observer", "neighbor"), ("neighbor", "observer")] {
                    ok = ok && exec(
                        """
                        DELETE FROM rf_links WHERE \(column) = ?1 AND EXISTS (
                            SELECT 1 FROM rf_links n WHERE n.\(column) = ?2 AND n.\(other) = rf_links.\(other)
                              AND n.source = rf_links.source AND n.last_seen >= rf_links.last_seen)
                        """,
                        count: false
                    )
                    ok = ok && exec("UPDATE OR REPLACE rf_links SET \(column) = ?2 WHERE \(column) = ?1")
                }
                ok = ok && exec("DELETE FROM rf_links WHERE observer = neighbor", count: false)
                ok = ok && exec("DELETE FROM rf_link_obs WHERE observer = neighbor", count: false)
                // One row per node: keep the newer one.
                for table in ["node_status", "node_identity"] {
                    ok = ok && exec(
                        """
                        DELETE FROM \(table) WHERE node_id = ?2 AND EXISTS (
                            SELECT 1 FROM \(table) o WHERE o.node_id = ?1 AND o.timestamp > \(table).timestamp)
                        """,
                        count: false
                    )
                    ok = ok && exec("UPDATE OR IGNORE \(table) SET node_id = ?2 WHERE node_id = ?1")
                    ok = ok && exec("DELETE FROM \(table) WHERE node_id = ?1", count: false)
                }
                // A chain (A → B earlier, now B → C) keeps pointing at the newest number;
                // the number a node moved TO is alive by definition.
                ok = ok && exec("UPDATE node_renumber SET new_id = ?2 WHERE new_id = ?1", count: false)
                ok = ok && exec(
                    "INSERT OR REPLACE INTO node_renumber (old_id, new_id, key, timestamp) VALUES (?1, ?2, ?3, ?4)",
                    count: false,
                    extra: [.text(keyBase64), .double(now)]
                )
                ok = ok && exec("DELETE FROM node_renumber WHERE old_id = ?2", count: false)
                return ok
            }
            guard committed else {
                AppLogger.shared.log(
                    "[TelemetryDB] Re-filing \(String(format: "!%08x", old)) → \(String(format: "!%08x", new)) failed; rolled back"
                )
                return 0
            }
            return changed
        }
    }

    /// All retired node numbers (old → where they went).
    func retiredNodes() -> [UInt32: NodeRenumber] {
        queue.sync { [weak self] in
            guard let self, let db = self.db else { return [:] }
            var result: [UInt32: NodeRenumber] = [:]
            self.forEachRow(
                "SELECT old_id, new_id, key, timestamp FROM node_renumber",
                on: db,
                bind: { _ in },
                row: { statement in
                    let oldId = UInt32(truncatingIfNeeded: sqlite3_column_int64(statement, 0))
                    result[oldId] = NodeRenumber(
                        oldId: oldId,
                        newId: UInt32(truncatingIfNeeded: sqlite3_column_int64(statement, 1)),
                        keyBase64: sqlite3_column_text(statement, 2).map { String(cString: $0) } ?? "",
                        timestamp: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3))
                    )
                }
            )
            return result
        }
    }

    /// A retired number is in use again by a different node — stop suppressing it.
    func unretireNode(_ oldId: UInt32) {
        enqueueWrite { service, db in
            service.run(
                "DELETE FROM node_renumber WHERE old_id = ?",
                bindings: [.integer(Int64(oldId))],
                on: db
            )
        }
    }

    /// Node number the device with this factory id (hex) had at the last connection;
    /// 0 = never seen. Follows our OWN device across a new key.
    func deviceNodeNum(_ deviceIdHex: String) -> UInt32 {
        guard !deviceIdHex.isEmpty else { return 0 }
        return queue.sync { [weak self] in
            guard let self, let db = self.db else { return 0 }
            var value: UInt32 = 0
            self.forEachRow(
                "SELECT value FROM meta WHERE key = ?",
                on: db,
                bind: { sqlite3_bind_text($0, 1, Self.deviceNodeKeyPrefix + deviceIdHex, -1, Self.transientDestructor) },
                row: { statement in
                    value = sqlite3_column_text(statement, 0).flatMap { UInt32(String(cString: $0)) } ?? 0
                }
            )
            return value
        }
    }

    func setDeviceNodeNum(_ deviceIdHex: String, _ nodeNum: UInt32) {
        guard !deviceIdHex.isEmpty, nodeNum != 0 else { return }
        enqueueWrite { service, db in
            service.run(
                "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)",
                bindings: [.text(Self.deviceNodeKeyPrefix + deviceIdHex), .text(String(nodeNum))],
                on: db
            )
        }
    }

    // MARK: - RF Links

    /// Records that `observer` heard `neighbor` directly over RF. One row per
    /// (observer, neighbor, source); repeats refresh `last_seen` and the SNR.
    /// Links are stamped with the heard time: an older backlog observation never
    /// moves `last_seen` back or replaces the SNR of a newer one.
    /// SNR 0 means "not measured" (proto default / rx_snr of a non-RF reception):
    /// the link is kept, the value is not and never overwrites a real one.
    /// Traceroute and NeighborInfo measurements are also appended to `rf_link_obs`;
    /// the history of own receptions (`rx`) already lives in `packet_rx`.
    func upsertRfLink(
        observer: UInt32,
        neighbor: UInt32,
        snr: Float?,
        source: RfLinkSource,
        timestamp: Date
    ) {
        guard observer != 0, neighbor != 0, observer != neighbor,
              observer != TracerouteHop.unknownNodeId, neighbor != TracerouteHop.unknownNodeId else { return }
        let snr = snr == 0 ? nil : snr
        let ts = timestamp.timeIntervalSince1970
        enqueueWrite { service, db in
            service.inTransaction(on: db) {
                var succeeded = service.run(
                    "INSERT OR IGNORE INTO meta (key, value) VALUES (?, ?)",
                    bindings: [.text(Self.rfLinksStartedKey), .text(String(ts))],
                    on: db
                )
                succeeded = service.run(
                    """
                    INSERT INTO rf_links (observer, neighbor, snr, source, last_seen)
                    VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT (observer, neighbor, source)
                    DO UPDATE SET
                        snr = CASE WHEN excluded.last_seen >= last_seen THEN COALESCE(excluded.snr, snr) ELSE snr END,
                        last_seen = MAX(last_seen, excluded.last_seen)
                    """,
                    bindings: [
                        .integer(Int64(observer)), .integer(Int64(neighbor)),
                        .optionalDouble(snr.map(Double.init)), .text(source.rawValue), .double(ts),
                    ],
                    on: db
                ) && succeeded
                if let snr, source != .rx {
                    succeeded = service.run(
                        """
                        INSERT INTO rf_link_obs (observer, neighbor, snr, source, timestamp)
                        VALUES (?, ?, ?, ?, ?)
                        """,
                        bindings: [
                            .integer(Int64(observer)), .integer(Int64(neighbor)),
                            .double(Double(snr)), .text(source.rawValue), .double(ts),
                        ],
                        on: db
                    ) && succeeded
                }
                return succeeded
            }
        }
    }

    /// All direct-RF partners of `nodeId` in both directions, newest first.
    /// `observer == nodeId` means the node heard the partner (`snrIn`), otherwise
    /// the partner heard the node (`snrOut`). The newest row wins each SNR column.
    func rfNeighbors(of nodeId: UInt32, since cutoff: Date? = nil) async -> [RfNeighbor] {
        await read(default: []) { service, db in
            let sql = """
                SELECT observer, neighbor, snr, source, last_seen
                FROM rf_links
                WHERE (observer = ? OR neighbor = ?) AND last_seen >= ?
                ORDER BY last_seen ASC
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
                  let statement else {
                service.logPrepareError(sql: sql, on: db)
                return []
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, Int64(nodeId))
            sqlite3_bind_int64(statement, 2, Int64(nodeId))
            sqlite3_bind_double(statement, 3, cutoff?.timeIntervalSince1970 ?? 0)

            var byPartner: [UInt32: RfNeighbor] = [:]
            while sqlite3_step(statement) == SQLITE_ROW {
                let observer = UInt32(truncatingIfNeeded: sqlite3_column_int64(statement, 0))
                let neighbor = UInt32(truncatingIfNeeded: sqlite3_column_int64(statement, 1))
                let snr = sqlite3_column_type(statement, 2) == SQLITE_NULL
                    ? nil
                    : Float(sqlite3_column_double(statement, 2))
                guard let text = sqlite3_column_text(statement, 3),
                      let source = RfLinkSource(rawValue: String(cString: text)) else { continue }
                let lastSeen = Date(timeIntervalSince1970: sqlite3_column_double(statement, 4))

                let partner = observer == nodeId ? neighbor : observer
                var row = byPartner[partner] ?? RfNeighbor(neighborId: partner)
                if let snr {
                    if observer == nodeId { row.snrIn = snr } else { row.snrOut = snr }
                }
                if !row.sources.contains(source) { row.sources.append(source) }
                row.lastSeen = max(row.lastSeen, lastSeen)
                byPartner[partner] = row
            }
            return byPartner.values.sorted {
                $0.lastSeen != $1.lastSeen ? $0.lastSeen > $1.lastSeen : $0.neighborId < $1.neighborId
            }
        }
    }

    /// Raw `rf_links` rows with a known SNR confirmed since `cutoff` (path-loss
    /// self-calibration against links whose both ends have positions). Windows
    /// `GetRfLinkSnrRows`.
    func rfLinkSnrRows(since cutoff: Date) async -> [RfLinkSnrRow] {
        await read(default: []) { service, db in
            var rows: [RfLinkSnrRow] = []
            service.forEachRow(
                "SELECT observer, neighbor, snr FROM rf_links WHERE snr IS NOT NULL AND last_seen >= ?",
                on: db,
                bind: { sqlite3_bind_double($0, 1, cutoff.timeIntervalSince1970) },
                row: { statement in
                    rows.append(RfLinkSnrRow(
                        observer: UInt32(truncatingIfNeeded: sqlite3_column_int64(statement, 0)),
                        neighbor: UInt32(truncatingIfNeeded: sqlite3_column_int64(statement, 1)),
                        snr: sqlite3_column_double(statement, 2)
                    ))
                }
            )
            return rows
        }
    }

    /// The same rows as `rfLinkSnrRows`, newest first, so the first row of a node pair is
    /// its latest observation (map layer "All RF links"; Windows relies on an unordered read).
    func meshRfLinkRows(since cutoff: Date) async -> [RfLinkSnrRow] {
        await read(default: []) { service, db in
            var rows: [RfLinkSnrRow] = []
            service.forEachRow(
                """
                SELECT observer, neighbor, snr FROM rf_links
                WHERE snr IS NOT NULL AND last_seen >= ?
                ORDER BY last_seen DESC
                """,
                on: db,
                bind: { sqlite3_bind_double($0, 1, cutoff.timeIntervalSince1970) },
                row: { statement in
                    rows.append(RfLinkSnrRow(
                        observer: UInt32(truncatingIfNeeded: sqlite3_column_int64(statement, 0)),
                        neighbor: UInt32(truncatingIfNeeded: sqlite3_column_int64(statement, 1)),
                        snr: sqlite3_column_double(statement, 2)
                    ))
                }
            )
            return rows
        }
    }

    /// Every SNR measurement of the direction "`observer` heard `neighbor`" since `cutoff`:
    /// traceroute/NeighborInfo history from `rf_link_obs`, plus — when the own node is the
    /// observer — every direct RF reception (0 hops, not MQTT, SNR measured) from
    /// `packet_rx`. Windows `GetRfLinkSnrSamples`.
    func rfLinkSnrSamples(
        observer: UInt32,
        neighbor: UInt32,
        myNodeId: UInt32,
        since cutoff: Date
    ) async -> [Double] {
        await read(default: []) { service, db in
            var samples: [Double] = []
            service.forEachRow(
                "SELECT snr FROM rf_link_obs WHERE observer = ? AND neighbor = ? AND timestamp >= ?",
                on: db,
                bind: { statement in
                    sqlite3_bind_int64(statement, 1, Int64(observer))
                    sqlite3_bind_int64(statement, 2, Int64(neighbor))
                    sqlite3_bind_double(statement, 3, cutoff.timeIntervalSince1970)
                },
                row: { samples.append(sqlite3_column_double($0, 0)) }
            )
            if observer == myNodeId, myNodeId != 0 {
                service.forEachRow(
                    """
                    SELECT rx_snr FROM packet_rx
                    WHERE node_id = ? AND timestamp >= ? AND rx_snr IS NOT NULL AND rx_snr != 0
                      AND hop_count = 0 AND COALESCE(via_mqtt, 0) = 0
                    """,
                    on: db,
                    bind: { statement in
                        sqlite3_bind_int64(statement, 1, Int64(neighbor))
                        sqlite3_bind_double(statement, 2, cutoff.timeIntervalSince1970)
                    },
                    row: { samples.append(sqlite3_column_double($0, 0)) }
                )
            }
            return samples
        }
    }

    /// Every direct RF reception RSSI (0 hops, not MQTT, measured) of a node since
    /// `cutoff`. Windows `GetDirectRssiSamples`.
    func directRssiSamples(nodeId: UInt32, since cutoff: Date) async -> [Double] {
        await read(default: []) { service, db in
            var samples: [Double] = []
            service.forEachRow(
                """
                SELECT rx_rssi FROM packet_rx
                WHERE node_id = ? AND timestamp >= ? AND rx_rssi IS NOT NULL AND rx_rssi != 0
                  AND hop_count = 0 AND COALESCE(via_mqtt, 0) = 0
                """,
                on: db,
                bind: { statement in
                    sqlite3_bind_int64(statement, 1, Int64(nodeId))
                    sqlite3_bind_double(statement, 2, cutoff.timeIntervalSince1970)
                },
                row: { samples.append(Double(sqlite3_column_int64($0, 0))) }
            )
            return samples
        }
    }

    /// What our own records say about how each node reached us — the basis of
    /// `NodeLinkClass`, independent of the device NodeDB whose rows rotate out
    /// (Windows `GetLinkEvidence`). Radio = a real RSSI and not MQTT; direct adds
    /// `hop_count = 0`; MQTT = `via_mqtt = 1`; `rf_links` rows we observed are
    /// direct evidence without a time limit, rows where we are the neighbour are
    /// the observer's report of hearing us. SNR 0 means "not measured" (`nil`).
    /// Rows written before plan 031 stored unknown hops as `hop_count = 0`; they
    /// age out of the 48 h window on their own.
    func linkEvidence(myNodeId: UInt32) async -> [UInt32: NodeLinkEvidence] {
        await read(default: [:]) { service, db in
            var result: [UInt32: NodeLinkEvidence] = [:]
            let radio = "rx_rssi IS NOT NULL AND rx_rssi != 0 AND COALESCE(via_mqtt, 0) = 0"

            func nodeId(_ statement: OpaquePointer, _ column: Int32) -> UInt32 {
                UInt32(truncatingIfNeeded: sqlite3_column_int64(statement, column))
            }
            func date(_ statement: OpaquePointer, _ column: Int32) -> Date {
                Date(timeIntervalSince1970: sqlite3_column_double(statement, column))
            }
            func snr(_ statement: OpaquePointer, _ column: Int32) -> Float? {
                guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
                let value = Float(sqlite3_column_double(statement, column))
                return value == 0 ? nil : value
            }

            // SQLite: the bare columns of a MAX() query come from the row holding the maximum.
            service.forEachRow(
                "SELECT node_id, MAX(timestamp), hop_count FROM packet_rx WHERE \(radio) GROUP BY node_id",
                on: db,
                bind: { _ in },
                row: { statement in
                    let id = nodeId(statement, 0)
                    result[id, default: NodeLinkEvidence()].lastRfAt = date(statement, 1)
                    result[id, default: NodeLinkEvidence()].lastRfHops =
                        sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, 2))
                }
            )
            service.forEachRow(
                """
                SELECT node_id, MAX(timestamp), rx_snr, rx_rssi FROM packet_rx
                WHERE \(radio) AND hop_count = 0 GROUP BY node_id
                """,
                on: db,
                bind: { _ in },
                row: { statement in
                    let id = nodeId(statement, 0)
                    var evidence = result[id] ?? NodeLinkEvidence()
                    evidence.lastDirectAt = date(statement, 1)
                    evidence.directSnr = snr(statement, 2)
                    let rssi = Int32(clamping: sqlite3_column_int64(statement, 3))
                    evidence.directRssi = rssi == 0 ? nil : rssi
                    result[id] = evidence
                }
            )
            service.forEachRow(
                "SELECT node_id, MAX(timestamp) FROM packet_rx WHERE via_mqtt = 1 GROUP BY node_id",
                on: db,
                bind: { _ in },
                row: { statement in
                    result[nodeId(statement, 0), default: NodeLinkEvidence()].lastMqttAt = date(statement, 1)
                }
            )
            guard myNodeId != 0 else { return result }

            // One row per (observer, neighbor, source): the newest SNR is taken from
            // the newest row that has one, an `rx` row without SNR keeps it.
            service.forEachRow(
                """
                SELECT neighbor, MAX(last_seen),
                    (SELECT snr FROM rf_links s WHERE s.observer = r.observer AND s.neighbor = r.neighbor
                        AND s.snr IS NOT NULL ORDER BY s.last_seen DESC LIMIT 1)
                FROM rf_links r WHERE observer = ? GROUP BY neighbor
                """,
                on: db,
                bind: { sqlite3_bind_int64($0, 1, Int64(myNodeId)) },
                row: { statement in
                    let id = nodeId(statement, 0)
                    let at = date(statement, 1)
                    var evidence = result[id] ?? NodeLinkEvidence()
                    if let known = evidence.lastDirectAt, known >= at { return }
                    evidence.lastDirectAt = at
                    evidence.directSnr = snr(statement, 2) ?? evidence.directSnr
                    result[id] = evidence
                }
            )
            service.forEachRow(
                """
                SELECT observer, MAX(last_seen),
                    (SELECT snr FROM rf_links s WHERE s.observer = r.observer AND s.neighbor = r.neighbor
                        AND s.snr IS NOT NULL ORDER BY s.last_seen DESC LIMIT 1)
                FROM rf_links r WHERE neighbor = ? GROUP BY observer
                """,
                on: db,
                bind: { sqlite3_bind_int64($0, 1, Int64(myNodeId)) },
                row: { statement in
                    let id = nodeId(statement, 0)
                    var evidence = result[id] ?? NodeLinkEvidence()
                    evidence.heardUsAt = date(statement, 1)
                    evidence.heardUsSnr = snr(statement, 2)
                    result[id] = evidence
                }
            )
            return result
        }
    }

    /// Latest LocalStats noise floor (dBm) per node. 0 is the protobuf default for
    /// "not reported" and is skipped.
    func latestNoiseFloors() async -> [UInt32: Double] {
        await read(default: [:]) { service, db in
            var floors: [UInt32: Double] = [:]
            // SQLite returns the bare columns of the row holding MAX(timestamp).
            service.forEachRow(
                """
                SELECT node_id, value, MAX(timestamp) FROM telemetry_samples
                WHERE metric = ? AND value != 0
                GROUP BY node_id
                """,
                on: db,
                bind: { sqlite3_bind_text($0, 1, TelemetrySeriesMetric.localNoiseFloor.rawValue, -1, Self.transientDestructor) },
                row: { statement in
                    floors[UInt32(truncatingIfNeeded: sqlite3_column_int64(statement, 0))] =
                        sqlite3_column_double(statement, 1)
                }
            )
            return floors
        }
    }

    /// When RF-link collection began (first ever `rf_links` insert), or nil.
    func rfLinkCollectionStart() async -> Date? {
        await read(default: nil) { _, db in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(
                db, "SELECT value FROM meta WHERE key = ?", -1, &statement, nil
            ) == SQLITE_OK, let statement else { return nil }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, Self.rfLinksStartedKey, -1, Self.transientDestructor)
            guard sqlite3_step(statement) == SQLITE_ROW,
                  let text = sqlite3_column_text(statement, 0),
                  let seconds = Double(String(cString: text)) else { return nil }
            return Date(timeIntervalSince1970: seconds)
        }
    }

    /// Earliest packet ever recorded from this node (survives restarts, unlike
    /// the in-memory node list), or nil.
    func firstSeen(nodeId: UInt32) async -> Date? {
        await read(default: nil) { _, db in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(
                db, "SELECT MIN(timestamp) FROM packet_rx WHERE node_id = ?", -1, &statement, nil
            ) == SQLITE_OK, let statement else { return nil }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, Int64(nodeId))
            guard sqlite3_step(statement) == SQLITE_ROW,
                  sqlite3_column_type(statement, 0) != SQLITE_NULL else { return nil }
            let seconds = sqlite3_column_double(statement, 0)
            return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
        }
    }

    // MARK: - Environment Map Overlay

    /// Recent environment data per node for the map overlay (Windows `GetLatestEnvironmentPerNode`).
    ///
    /// Every node with a sample of a known overlay metric (`EnvironmentMetricInfo.all`) newer than
    /// `maxAgeHours` is returned with the newest value of each metric. When `metricColumn` names a
    /// known metric, that metric's samples in the window are returned as well (oldest first) for
    /// the heatmap. Metric names are taken from the metric table only, never from user input.
    func latestEnvironmentPerNode(
        metricColumn: String?,
        maxAgeHours: Double
    ) async -> [EnvironmentNodeSamples] {
        let cutoff = clock().addingTimeInterval(-maxAgeHours * 3_600).timeIntervalSince1970
        let columns = EnvironmentMetricInfo.all.map(\.column)
        let selectedColumn = metricColumn.flatMap { EnvironmentMetricInfo.metric(forColumn: $0)?.column }
        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, let db = self.db else {
                    continuation.resume(returning: [])
                    return
                }
                var nodes: [UInt32: EnvironmentNodeSamples] = [:]

                // Newest value per node and metric (SQLite returns the bare columns of the MAX row).
                let placeholders = Array(repeating: "?", count: columns.count).joined(separator: ", ")
                let latestSQL = """
                    SELECT node_id, metric, value, MAX(timestamp)
                    FROM telemetry_samples
                    WHERE timestamp >= ? AND metric IN (\(placeholders))
                    GROUP BY node_id, metric
                    """
                self.forEachRow(latestSQL, on: db, bind: { statement in
                    sqlite3_bind_double(statement, 1, cutoff)
                    for (index, column) in columns.enumerated() {
                        sqlite3_bind_text(statement, Int32(index + 2), column, -1, Self.transientDestructor)
                    }
                }, row: { statement in
                    guard let text = sqlite3_column_text(statement, 1),
                          let metric = EnvironmentMetricInfo.metric(forColumn: String(cString: text)) else { return }
                    let nodeID = UInt32(truncatingIfNeeded: sqlite3_column_int64(statement, 0))
                    let timestamp = Date(timeIntervalSince1970: sqlite3_column_double(statement, 3))
                    var entry = nodes[nodeID] ?? EnvironmentNodeSamples(nodeId: nodeID)
                    entry.latestValues[metric.key] = sqlite3_column_double(statement, 2)
                    if !metric.isVirtual {
                        entry.latestTimestamp = max(entry.latestTimestamp ?? .distantPast, timestamp)
                    }
                    nodes[nodeID] = entry
                })

                if let selectedColumn {
                    let samplesSQL = """
                        SELECT node_id, timestamp, value
                        FROM telemetry_samples
                        WHERE metric = ? AND timestamp >= ?
                        ORDER BY node_id, timestamp
                        """
                    self.forEachRow(samplesSQL, on: db, bind: { statement in
                        sqlite3_bind_text(statement, 1, selectedColumn, -1, Self.transientDestructor)
                        sqlite3_bind_double(statement, 2, cutoff)
                    }, row: { statement in
                        let nodeID = UInt32(truncatingIfNeeded: sqlite3_column_int64(statement, 0))
                        var entry = nodes[nodeID] ?? EnvironmentNodeSamples(nodeId: nodeID)
                        entry.samples.append(EnvironmentSample(
                            timestamp: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                            value: sqlite3_column_double(statement, 2)
                        ))
                        nodes[nodeID] = entry
                    })
                }

                continuation.resume(returning: nodes.values.sorted { $0.nodeId < $1.nodeId })
            }
        }
    }

    func forEachRow(
        _ sql: String,
        on db: OpaquePointer,
        bind: (OpaquePointer) -> Void,
        row: (OpaquePointer) -> Void
    ) {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            logPrepareError(sql: sql, on: db)
            return
        }
        defer { sqlite3_finalize(statement) }
        bind(statement)
        while sqlite3_step(statement) == SQLITE_ROW { row(statement) }
    }

    // MARK: - Funk-Echo

    /// Requests from the same node with the same type and detail within this window
    /// of the burst's last activity count up instead of creating a new journal row.
    static let requestEchoBurstWindow: TimeInterval = 600

    /// Inserts a request or bumps an existing burst of the same (node, type, detail).
    func upsertRequestEcho(_ event: RequestEchoEvent, expected: String?) {
        enqueueWrite { service, db in
            let ts = event.timestamp.timeIntervalSince1970
            // Backlog requests (plan 046) can arrive older than a stored burst: match a
            // burst within the window on either side, so an old request never joins a
            // newer row that it is not close to.
            let windowStart = ts - Self.requestEchoBurstWindow
            let windowEnd = ts + Self.requestEchoBurstWindow
            let detail = event.detail.map(SQLiteBinding.text) ?? .null
            let route = event.routeText.map(SQLiteBinding.text) ?? .null
            let expectedBinding = expected.map(SQLiteBinding.text) ?? .null
            let hops = event.hops.map { SQLiteBinding.integer(Int64($0)) } ?? .null
            let existing = service.latestRequestEchoBurst(
                nodeId: event.fromId,
                type: event.type.rawValue,
                detail: event.detail,
                windowStart: windowStart,
                windowEnd: windowEnd,
                on: db
            )
            if let existing {
                service.run(
                    """
                    UPDATE request_echo
                    SET hops = CASE WHEN ? >= last_ts THEN ? ELSE hops END,
                        via_mqtt = CASE WHEN ? >= last_ts THEN ? ELSE via_mqtt END,
                        first_ts = MIN(first_ts, ?), last_ts = MAX(last_ts, ?), count = count + 1,
                        route = COALESCE(?, route), expected = COALESCE(?, expected)
                    WHERE id = ?
                    """,
                    bindings: [
                        .double(ts), hops, .double(ts), .integer(event.viaMqtt ? 1 : 0),
                        .double(ts), .double(ts),
                        route, expectedBinding, .integer(existing),
                    ],
                    on: db
                )
            } else {
                service.run(
                    """
                    INSERT INTO request_echo
                        (node_id, req_type, first_ts, last_ts, count, hops, via_mqtt, route, detail, expected)
                    VALUES (?, ?, ?, ?, 1, ?, ?, ?, ?, ?)
                    """,
                    bindings: [
                        .integer(Int64(event.fromId)), .text(event.type.rawValue), .double(ts), .double(ts),
                        hops, .integer(event.viaMqtt ? 1 : 0), route, detail, expectedBinding,
                    ],
                    on: db
                )
            }
        }
    }

    private func latestRequestEchoBurst(
        nodeId: UInt32,
        type: String,
        detail: String?,
        windowStart: Double,
        windowEnd: Double,
        on db: OpaquePointer
    ) -> Int64? {
        let sql = """
            SELECT id FROM request_echo
            WHERE node_id = ? AND req_type = ? AND COALESCE(detail, '') = ?
                AND last_ts >= ? AND first_ts <= ?
            ORDER BY last_ts DESC LIMIT 1
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            logPrepareError(sql: sql, on: db)
            return nil
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(nodeId))
        sqlite3_bind_text(statement, 2, type, -1, Self.transientDestructor)
        sqlite3_bind_text(statement, 3, detail ?? "", -1, Self.transientDestructor)
        sqlite3_bind_double(statement, 4, windowStart)
        sqlite3_bind_double(statement, 5, windowEnd)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(statement, 0)
    }

    /// Journal rows whose last activity is at or after `since`, newest first.
    func requestEchoJournal(since: Date, limit: Int = 500) -> [RequestEchoRecord] {
        queue.sync { [weak self] in
            guard let self, let db = self.db else { return [] }
            let sql = """
                SELECT id, node_id, req_type, first_ts, last_ts, count, hops, via_mqtt, route, detail, expected
                FROM request_echo WHERE last_ts >= ? ORDER BY last_ts DESC, id DESC LIMIT ?
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                self.logPrepareError(sql: sql, on: db)
                return []
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_double(statement, 1, since.timeIntervalSince1970)
            sqlite3_bind_int64(statement, 2, Int64(max(0, limit)))

            func optionalText(_ column: Int32) -> String? {
                guard let text = sqlite3_column_text(statement, column) else { return nil }
                return String(cString: text)
            }

            var rows: [RequestEchoRecord] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                rows.append(RequestEchoRecord(
                    id: sqlite3_column_int64(statement, 0),
                    nodeId: UInt32(truncatingIfNeeded: sqlite3_column_int64(statement, 1)),
                    typeRaw: optionalText(2) ?? "",
                    firstSeen: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3)),
                    lastSeen: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4)),
                    count: Int(sqlite3_column_int64(statement, 5)),
                    hops: sqlite3_column_type(statement, 6) == SQLITE_NULL
                        ? nil : Int(sqlite3_column_int64(statement, 6)),
                    viaMqtt: sqlite3_column_int(statement, 7) != 0,
                    route: optionalText(8),
                    detail: optionalText(9),
                    expected: optionalText(10)
                ))
            }
            return rows
        }
    }

    /// Totals per type and telemetry detail, top-5 nodes and distinct stations for the
    /// last `days` days (0 = everything).
    func requestEchoStats(days: Int) -> RequestEchoStats {
        let cutoff = cutoffTimestamp(days: days)
        return queue.sync { [weak self] in
            guard let self, let db = self.db else { return RequestEchoStats() }
            var stats = RequestEchoStats()

            func query(_ sql: String, row: (OpaquePointer) -> Void) {
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                    self.logPrepareError(sql: sql, on: db)
                    return
                }
                defer { sqlite3_finalize(statement) }
                sqlite3_bind_double(statement, 1, cutoff)
                while sqlite3_step(statement) == SQLITE_ROW { row(statement) }
            }

            func text(_ statement: OpaquePointer, _ column: Int32) -> String {
                sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
            }

            query("SELECT req_type, SUM(count) FROM request_echo WHERE last_ts >= ? GROUP BY req_type") {
                let count = Int(sqlite3_column_int64($0, 1))
                stats.perType[text($0, 0)] = count
                stats.totalRequests += count
            }
            query("""
                SELECT COALESCE(detail, ''), SUM(count) FROM request_echo
                WHERE last_ts >= ? AND req_type = '\(RequestEchoType.telemetry.rawValue)'
                GROUP BY COALESCE(detail, '')
                """) {
                stats.telemetryDetails[text($0, 0)] = Int(sqlite3_column_int64($0, 1))
            }
            query("""
                SELECT node_id, SUM(count) AS c FROM request_echo
                WHERE last_ts >= ? GROUP BY node_id ORDER BY c DESC, node_id LIMIT 5
                """) {
                stats.topNodes.append(RequestEchoTopNode(
                    nodeId: UInt32(truncatingIfNeeded: sqlite3_column_int64($0, 0)),
                    count: Int(sqlite3_column_int64($0, 1))
                ))
            }
            query("SELECT COUNT(DISTINCT node_id) FROM request_echo WHERE last_ts >= ?") {
                stats.stations = Int(sqlite3_column_int64($0, 0))
            }
            return stats
        }
    }

    // MARK: - Compatibility Statistics

    func getSignalStats(nodeId: UInt32, days: Int) -> SignalStats {
        let snr = getTimeSeries(nodeIds: [nodeId], metric: .snr, days: days)
        let rssi = getTimeSeries(nodeIds: [nodeId], metric: .rssi, days: days)
        let daySnr = snr.filter(\.isDay).map(\.value)
        let nightSnr = snr.filter { !$0.isDay }.map(\.value)
        let dayRssi = rssi.filter(\.isDay).map(\.value)
        let nightRssi = rssi.filter { !$0.isDay }.map(\.value)
        let mean = snr.isEmpty ? 0 : snr.map(\.value).reduce(0, +) / Double(snr.count)

        return SignalStats(
            daySnrMedian: Self.median(daySnr),
            nightSnrMedian: Self.median(nightSnr),
            dayRssiMedian: Self.median(dayRssi),
            nightRssiMedian: Self.median(nightRssi),
            snrMin: snr.map(\.value).min() ?? 0,
            snrMax: snr.map(\.value).max() ?? 0,
            rssiMin: rssi.map(\.value).min() ?? 0,
            rssiMax: rssi.map(\.value).max() ?? 0,
            snrVariance: snr.isEmpty ? 0 : snr.map(\.value).reduce(0) {
                $0 + ($1 - mean) * ($1 - mean)
            } / Double(snr.count),
            packetCount: snr.count
        )
    }

    func getPowerStats(nodeId: UInt32, days: Int) -> PowerStats {
        let battery = getTimeSeries(nodeIds: [nodeId], metric: .battery, days: days)
        let voltage = getTimeSeries(nodeIds: [nodeId], metric: .voltage, days: days)
        let uptime = getTimeSeries(nodeIds: [nodeId], metric: .uptimeSeconds, days: days)
        let dayBattery = battery.filter(\.isDay).map(\.value)
        let nightBattery = battery.filter { !$0.isDay }.map(\.value)
        let dayVoltage = voltage.filter(\.isDay).map(\.value)
        let nightVoltage = voltage.filter { !$0.isDay }.map(\.value)
        let dayBatteryAverage = Self.average(dayBattery)
        let nightBatteryAverage = Self.average(nightBattery)

        return PowerStats(
            dayBatteryAvg: dayBatteryAverage,
            nightBatteryAvg: nightBatteryAverage,
            dayVoltageAvg: Self.average(dayVoltage),
            nightVoltageAvg: Self.average(nightVoltage),
            nightBatteryDrop: dayBatteryAverage - nightBatteryAverage,
            voltageMin: voltage.map(\.value).min() ?? 0,
            voltageMax: voltage.map(\.value).max() ?? 0,
            lastUptime: Int(uptime.last?.value ?? 0)
        )
    }

    func getAirtimeStats(nodeId: UInt32, days: Int) -> AirtimeStats {
        let channel = getTimeSeries(nodeIds: [nodeId], metric: .channelUtilization, days: days)
        let air = getTimeSeries(nodeIds: [nodeId], metric: .airUtilTx, days: days)
        return AirtimeStats(
            dayChannelUtilAvg: Self.average(channel.filter(\.isDay).map(\.value)),
            nightChannelUtilAvg: Self.average(channel.filter { !$0.isDay }.map(\.value)),
            dayAirTxUtilAvg: Self.average(air.filter(\.isDay).map(\.value)),
            nightAirTxUtilAvg: Self.average(air.filter { !$0.isDay }.map(\.value)),
            channelUtilMax: channel.map(\.value).max() ?? 0,
            airTxUtilMax: air.map(\.value).max() ?? 0
        )
    }

    func getRoutingStats(nodeId: UInt32, days: Int) -> RoutingStats {
        var result = RoutingStats()
        let cutoff = cutoffTimestamp(days: days)
        queue.sync { [weak self] in
            guard let self, let db = self.db else { return }
            var statement: OpaquePointer?
            let sql = """
                SELECT hop_count, want_ack, ack_received
                FROM packet_rx
                WHERE node_id = ? AND timestamp >= ?
                """
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, Int64(nodeId))
            sqlite3_bind_double(statement, 2, cutoff)
            var hops: [Int] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                if sqlite3_column_type(statement, 0) != SQLITE_NULL {
                    hops.append(Int(sqlite3_column_int64(statement, 0)))
                }
                if sqlite3_column_int(statement, 1) == 1 { result.ackRequested += 1 }
                if sqlite3_column_int(statement, 2) == 1 { result.ackReceived += 1 }
            }
            result.avgHops = hops.isEmpty ? 0 : Double(hops.reduce(0, +)) / Double(hops.count)
            result.minHops = hops.min() ?? 0
            result.maxHops = hops.max() ?? 0
            result.ackSuccessRate = result.ackRequested > 0
                ? Double(result.ackReceived) / Double(result.ackRequested)
                : 0
            result.uniqueNeighbors = hops.isEmpty ? 0 : 1
            for hop in hops { result.hopDistribution[hop, default: 0] += 1 }
        }
        return result
    }

    func getTimeSeries(nodeId: UInt32, metric: TelemetryMetric, days: Int) -> [TimeSeriesPoint] {
        getTimeSeries(nodeIds: [nodeId], metric: metric.seriesMetric, days: days).map {
            TimeSeriesPoint(timestamp: $0.timestamp, value: $0.value, isDay: $0.isDay)
        }
    }

    // MARK: - Dashboard Queries

    func getTimeSeries(
        nodeIds: [UInt32],
        metric: TelemetrySeriesMetric,
        days: Int
    ) -> [TelemetrySeriesPoint] {
        let uniqueNodeIds = Array(Set(nodeIds)).sorted()
        guard !uniqueNodeIds.isEmpty else { return [] }
        if let counter = metric.counterMetric {
            return counterRateSeries(nodeIds: uniqueNodeIds, counter: counter, days: days)
        }
        let cutoff = cutoffTimestamp(days: days)
        return queue.sync { [weak self] in
            guard let self, let db = self.db else { return [] }
            let placeholders = Array(repeating: "?", count: uniqueNodeIds.count).joined(separator: ",")
            let isPacketCount = metric == .packetCount
            let isFunkEcho = metric == .funkEcho
            let sql: String
            if isFunkEcho {
                // Bursts span at most the aggregation window, so attributing a burst
                // to the hour of its last activity is accurate enough.
                sql = """
                    SELECT node_id, CAST(last_ts / 3600 AS INTEGER) * 3600 AS hour,
                           SUM(count), 1
                    FROM request_echo
                    WHERE node_id IN (\(placeholders)) AND last_ts >= ?
                    GROUP BY node_id, hour
                    ORDER BY hour, node_id
                    """
            } else if isPacketCount {
                sql = """
                    SELECT node_id, CAST(timestamp / 3600 AS INTEGER) * 3600 AS hour,
                           SUM(value), MAX(is_day)
                    FROM telemetry_samples
                    WHERE metric = 'packet_count' AND node_id IN (\(placeholders))
                          AND timestamp >= ?
                    GROUP BY node_id, hour
                    ORDER BY hour, node_id
                    """
            } else {
                sql = """
                    SELECT node_id, timestamp, value, is_day
                    FROM telemetry_samples
                    WHERE metric = ? AND node_id IN (\(placeholders)) AND timestamp >= ?
                    ORDER BY timestamp, node_id
                    """
            }

            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                self.logPrepareError(sql: sql, on: db)
                return []
            }
            defer { sqlite3_finalize(statement) }
            var bindIndex: Int32 = 1
            if !isPacketCount && !isFunkEcho {
                sqlite3_bind_text(statement, bindIndex, metric.rawValue, -1, Self.transientDestructor)
                bindIndex += 1
            }
            for nodeId in uniqueNodeIds {
                sqlite3_bind_int64(statement, bindIndex, Int64(nodeId))
                bindIndex += 1
            }
            sqlite3_bind_double(statement, bindIndex, cutoff)

            var result: [TelemetrySeriesPoint] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard sqlite3_column_type(statement, 2) != SQLITE_NULL else { continue }
                result.append(TelemetrySeriesPoint(
                    nodeId: UInt32(truncatingIfNeeded: sqlite3_column_int64(statement, 0)),
                    timestamp: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                    value: sqlite3_column_double(statement, 2),
                    isDay: sqlite3_column_int(statement, 3) == 1
                ))
            }
            return result
        }
    }

    /// Per-hour rate series of a cumulative counter, computed per node between
    /// consecutive samples and stamped at the later sample.
    private func counterRateSeries(
        nodeIds: [UInt32],
        counter: TelemetrySeriesMetric,
        days: Int
    ) -> [TelemetrySeriesPoint] {
        let counterPoints = getTimeSeries(nodeIds: nodeIds, metric: counter, days: days)
        var result: [TelemetrySeriesPoint] = []
        for (nodeId, points) in Dictionary(grouping: counterPoints, by: \.nodeId) {
            let isDay = Dictionary(points.map { ($0.timestamp, $0.isDay) }, uniquingKeysWith: { first, _ in first })
            for (timestamp, rate) in Self.counterRates(points.map { ($0.timestamp, $0.value) }) {
                result.append(TelemetrySeriesPoint(
                    nodeId: nodeId,
                    timestamp: timestamp,
                    value: rate,
                    isDay: isDay[timestamp] ?? true
                ))
            }
        }
        return result.sorted {
            $0.timestamp != $1.timestamp ? $0.timestamp < $1.timestamp : $0.nodeId < $1.nodeId
        }
    }

    /// Converts cumulative counter readings into per-hour rates: Δcounter / Δhours
    /// between consecutive readings, stamped at the later one. Intervals shorter than
    /// a minute or longer than 24 h are skipped, as are negative deltas (a reboot
    /// resets the counters).
    static func counterRates(_ samples: [(Date, Double)]) -> [(Date, Double)] {
        let ordered = samples.sorted { $0.0 < $1.0 }
        var rates: [(Date, Double)] = []
        for (previous, current) in zip(ordered, ordered.dropFirst()) {
            let hours = current.0.timeIntervalSince(previous.0) / 3_600
            let delta = current.1 - previous.1
            guard hours >= 1.0 / 60, hours <= 24, delta >= 0 else { continue }
            rates.append((current.0, delta / hours))
        }
        return rates
    }

    func getLatestValues(
        nodeIds: [UInt32],
        metric: TelemetrySeriesMetric,
        days: Int
    ) -> [UInt32: TelemetrySeriesPoint] {
        Dictionary(
            grouping: getTimeSeries(nodeIds: nodeIds, metric: metric, days: days),
            by: \.nodeId
        ).compactMapValues { $0.max(by: { $0.timestamp < $1.timestamp }) }
    }

    func getHeatmapData(
        nodeId: UInt32,
        metric: TelemetrySeriesMetric,
        days: Int
    ) -> [TelemetryHeatmapCell] {
        let effectiveDays = days > 0 ? days : 14
        let points = getTimeSeries(nodeIds: [nodeId], metric: metric, days: effectiveDays)
        guard !points.isEmpty else { return [] }
        let calendar = Calendar(identifier: .gregorian)
        let start = calendar.startOfDay(
            for: clock().addingTimeInterval(-Double(max(0, effectiveDays - 1)) * 86_400)
        )
        let grouped = Dictionary(grouping: points) { point -> String in
            let day = calendar.dateComponents([.day], from: start, to: point.timestamp).day ?? 0
            let hour = calendar.component(.hour, from: point.timestamp)
            return "\(day)-\(hour)"
        }
        return grouped.compactMap { key, values in
            let parts = key.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 2 else { return nil }
            return TelemetryHeatmapCell(
                dayIndex: parts[0],
                hour: parts[1],
                value: Self.average(values.map(\.value))
            )
        }.sorted { ($0.dayIndex, $0.hour) < ($1.dayIndex, $1.hour) }
    }

    func getNodeActivityGrid(nodeId: UInt32, days: Int) -> [TelemetryHeatmapCell] {
        let effectiveDays = days > 0 ? days : 14
        let active = getHeatmapData(nodeId: nodeId, metric: .packetCount, days: effectiveDays)
        let activeKeys = Set(active.map { "\($0.dayIndex)-\($0.hour)" })
        return (0..<effectiveDays).flatMap { day in
            (0..<24).map { hour in
                TelemetryHeatmapCell(
                    dayIndex: day,
                    hour: hour,
                    value: activeKeys.contains("\(day)-\(hour)") ? 1 : 0
                )
            }
        }
    }

    func getCandlestickData(
        nodeId: UInt32,
        metric: TelemetrySeriesMetric,
        days: Int
    ) -> [TelemetryCandlePoint] {
        let calendar = Calendar(identifier: .gregorian)
        let points = getTimeSeries(nodeIds: [nodeId], metric: metric, days: days)
        return Dictionary(grouping: points) { calendar.startOfDay(for: $0.timestamp) }
            .map { date, dayPoints in
                let sorted = dayPoints.sorted { $0.timestamp < $1.timestamp }
                let values = sorted.map(\.value)
                return TelemetryCandlePoint(
                    date: date,
                    open: values.first ?? 0,
                    high: values.max() ?? 0,
                    low: values.min() ?? 0,
                    close: values.last ?? 0
                )
            }
            .sorted { $0.date < $1.date }
    }

    func getHistogram(
        nodeId: UInt32,
        metric: TelemetrySeriesMetric,
        days: Int,
        binCount requestedBinCount: Int = 12
    ) -> [TelemetryHistogramBin] {
        let values = getTimeSeries(nodeIds: [nodeId], metric: metric, days: days).map(\.value)
        guard let minimum = values.min(), let maximum = values.max() else { return [] }
        let binCount = max(1, min(50, requestedBinCount))
        if minimum == maximum {
            return [TelemetryHistogramBin(lowerBound: minimum, upperBound: maximum, count: values.count)]
        }
        let width = (maximum - minimum) / Double(binCount)
        var counts = Array(repeating: 0, count: binCount)
        for value in values {
            let rawIndex = Int((value - minimum) / width)
            counts[min(binCount - 1, max(0, rawIndex))] += 1
        }
        return counts.enumerated().map { index, count in
            let lower = minimum + Double(index) * width
            return TelemetryHistogramBin(lowerBound: lower, upperBound: lower + width, count: count)
        }
    }

    func getKnownNodeIds() -> [UInt32] {
        queue.sync { [weak self] in
            guard let self, let db = self.db else { return [] }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                """
                SELECT node_id FROM packet_rx
                UNION SELECT node_id FROM device_telemetry
                UNION SELECT node_id FROM environment_telemetry
                UNION SELECT node_id FROM air_quality_telemetry
                UNION SELECT node_id FROM power_telemetry
                UNION SELECT node_id FROM local_stats_telemetry
                UNION SELECT node_id FROM host_telemetry
                UNION SELECT node_id FROM health_telemetry
                UNION SELECT node_id FROM traffic_telemetry
                UNION SELECT node_id FROM pax_telemetry
                UNION SELECT node_id FROM soil_water_telemetry
                UNION SELECT node_id FROM telemetry_samples
                UNION SELECT source_node_id FROM traceroute_hops
                UNION SELECT dest_node_id FROM traceroute_hops
                UNION SELECT node_id FROM traceroute_hops
                ORDER BY 1
                """,
                -1,
                &statement,
                nil
            ) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(statement) }
            var result: [UInt32] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                result.append(UInt32(truncatingIfNeeded: sqlite3_column_int64(statement, 0)))
            }
            return result
        }
    }

    static func rollingAverage(
        _ points: [TelemetrySeriesPoint],
        window: TimeInterval
    ) -> [TelemetrySeriesPoint] {
        guard window > 0 else { return points }
        return Dictionary(grouping: points, by: \.nodeId).values.flatMap { nodePoints in
            let sorted = nodePoints.sorted { $0.timestamp < $1.timestamp }
            var start = 0
            var sum = 0.0
            return sorted.enumerated().map { index, point in
                sum += point.value
                while start < index,
                      point.timestamp.timeIntervalSince(sorted[start].timestamp) > window {
                    sum -= sorted[start].value
                    start += 1
                }
                return TelemetrySeriesPoint(
                    nodeId: point.nodeId,
                    timestamp: point.timestamp,
                    value: sum / Double(index - start + 1),
                    isDay: point.isDay
                )
            }
        }.sorted { $0.timestamp < $1.timestamp }
    }

    // MARK: - Retention and Diagnostics

    func runRetentionCleanup(retentionDays: Int, now: Date = Date()) {
        guard retentionDays > 0 else { return }
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86_400).timeIntervalSince1970
        enqueueWrite { service, db in
            service.inTransaction(on: db) {
                var succeeded = true
                for table in Self.telemetryTableNames {
                    let deleted = service.run(
                        "DELETE FROM \(table) WHERE timestamp < ?",
                        bindings: [.double(cutoff)],
                        on: db
                    )
                    succeeded = deleted && succeeded
                }
                // Funk-Echo bursts are keyed by their last activity, not `timestamp`.
                let deletedEchoes = service.run(
                    "DELETE FROM \(Self.requestEchoTableName) WHERE last_ts < ?",
                    bindings: [.double(cutoff)],
                    on: db
                )
                let deletedRequests = service.run(
                    "DELETE FROM \(Self.tracerouteRequestsTableName) WHERE timestamp < ?",
                    bindings: [.double(cutoff)],
                    on: db
                )
                return deletedEchoes && deletedRequests && succeeded
            }
        }
    }

    /// Deletes all persisted telemetry in one transaction after previously
    /// queued writes have completed. Database tables and indexes remain intact.
    func clearAllTelemetry() async throws -> Int {
        let deletedRows: Int = try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self, let db = self.db else {
                    continuation.resume(throwing: TelemetryDatabaseError.unavailable)
                    return
                }

                guard self.execute("BEGIN IMMEDIATE", on: db) else {
                    continuation.resume(throwing: TelemetryDatabaseError.clearFailed(
                        String(cString: sqlite3_errmsg(db))
                    ))
                    return
                }

                var deletedRows = 0
                let otherTables = [
                    Self.requestEchoTableName, Self.rfLinksTableName, Self.tracerouteRequestsTableName,
                ]
                for table in Self.telemetryTableNames + otherTables {
                    guard self.run("DELETE FROM \(table)", bindings: [], on: db) else {
                        let detail = String(cString: sqlite3_errmsg(db))
                        _ = self.execute("ROLLBACK", on: db)
                        continuation.resume(
                            throwing: TelemetryDatabaseError.clearFailed(detail)
                        )
                        return
                    }
                    deletedRows += Int(sqlite3_changes(db))
                }
                // RF-link collection restarts with the next link (bookkeeping, not counted).
                guard self.run(
                    "DELETE FROM meta WHERE key = ?",
                    bindings: [.text(Self.rfLinksStartedKey)],
                    on: db
                ) else {
                    let detail = String(cString: sqlite3_errmsg(db))
                    _ = self.execute("ROLLBACK", on: db)
                    continuation.resume(throwing: TelemetryDatabaseError.clearFailed(detail))
                    return
                }

                guard self.execute("COMMIT", on: db) else {
                    let detail = String(cString: sqlite3_errmsg(db))
                    _ = self.execute("ROLLBACK", on: db)
                    continuation.resume(throwing: TelemetryDatabaseError.clearFailed(detail))
                    return
                }
                self.lastStoredPositions.removeAll()
                AppLogger.shared.log(
                    "[TelemetryDB] Deleted \(deletedRows) telemetry records",
                    debug: true
                )
                continuation.resume(returning: deletedRows)
            }
        }

        await MainActor.run {
            NotificationCenter.default.post(
                name: .telemetryDatabaseDidClear,
                object: self,
                userInfo: ["deletedRowCount": deletedRows]
            )
        }
        return deletedRows
    }

    /// Blocks until all queued writes have completed. Intended for orderly shutdown and tests.
    func waitForPendingWrites() {
        queue.sync {}
    }

    func schemaTableNames() -> Set<String> {
        queue.sync { [weak self] in
            guard let self, let db = self.db else { return [] }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "SELECT name FROM sqlite_master WHERE type = 'table'",
                -1,
                &statement,
                nil
            ) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(statement) }
            var names = Set<String>()
            while sqlite3_step(statement) == SQLITE_ROW,
                  let text = sqlite3_column_text(statement, 0) {
                names.insert(String(cString: text))
            }
            return names
        }
    }

    func rowCount(in table: String) -> Int {
        guard Self.telemetryTableNames.contains(table) || table == Self.rfLinksTableName else { return 0 }
        return queue.sync { [weak self] in
            guard let self, let db = self.db else { return 0 }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \(table)", -1, &statement, nil)
                    == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
            return Int(sqlite3_column_int64(statement, 0))
        }
    }

    // MARK: - SQLite Helpers

    /// Runs a read on the database queue without blocking the caller.
    private func read<T: Sendable>(
        default fallback: T,
        _ operation: @escaping @Sendable (TelemetryDatabaseService, OpaquePointer) -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, let db = self.db else {
                    continuation.resume(returning: fallback)
                    return
                }
                continuation.resume(returning: operation(self, db))
            }
        }
    }

    func enqueueWrite(
        _ operation: @escaping @Sendable (TelemetryDatabaseService, OpaquePointer) -> Void
    ) {
        queue.async { [weak self] in
            guard let self, let db = self.db else { return }
            operation(self, db)
        }
    }

    @discardableResult
    private func inTransaction(on db: OpaquePointer, operation: () -> Bool) -> Bool {
        guard execute("BEGIN IMMEDIATE", on: db) else { return false }
        let succeeded = operation()
        _ = execute(succeeded ? "COMMIT" : "ROLLBACK", on: db)
        return succeeded
    }

    private func insertSamples(
        nodeId: UInt32,
        timestamp: Double,
        variant: String,
        values: [TelemetrySeriesMetric: Double],
        isDay: Int,
        on db: OpaquePointer
    ) -> Bool {
        var succeeded = true
        for (metric, value) in values where value.isFinite {
            let inserted = run(
                """
                INSERT OR REPLACE INTO telemetry_samples
                    (node_id, timestamp, variant, metric, value, is_day)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                bindings: [
                    .integer(Int64(nodeId)), .double(timestamp), .text(variant),
                    .text(metric.rawValue), .double(value), .integer(Int64(isDay)),
                ],
                on: db
            )
            succeeded = inserted && succeeded
        }

        // Packet count is a derived series but persisted as a unit sample for fast grouping.
        // Packets stamped with the same whole-second rx_time add up instead of replacing.
        if variant == "packet" {
            let inserted = run(
                """
                INSERT INTO telemetry_samples
                    (node_id, timestamp, variant, metric, value, is_day)
                VALUES (?, ?, 'packet', 'packet_count', 1, ?)
                ON CONFLICT (node_id, timestamp, variant, metric) DO UPDATE SET value = value + 1
                """,
                bindings: [.integer(Int64(nodeId)), .double(timestamp), .integer(Int64(isDay))],
                on: db
            )
            succeeded = inserted && succeeded
        }
        return succeeded
    }

    private func publishFreshTelemetry(
        nodeID: UInt32,
        timestamp: Date,
        values: [TelemetrySeriesMetric: Double]
    ) {
        let finiteValues = values.filter { $0.value.isFinite }
        guard !finiteValues.isEmpty else { return }
        let batch = TelemetrySampleBatch(
            nodeID: nodeID,
            timestamp: timestamp,
            values: finiteValues
        )
        let metrics = finiteValues.keys.map(\.rawValue)
        Task { @MainActor in
            NotificationCenter.default.post(
                name: .telemetrySampleDidInsert,
                object: self,
                userInfo: [Self.insertedMetricsUserInfoKey: metrics]
            )
            await TelemetryAlarmService.shared.process(batch)
        }
    }

    @discardableResult
    func run(
        _ sql: String,
        bindings: [SQLiteBinding],
        on db: OpaquePointer
    ) -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            logPrepareError(sql: sql, on: db)
            return false
        }
        defer { sqlite3_finalize(statement) }

        bind(bindings, to: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            AppLogger.shared.log("[TelemetryDB] SQL step failed: \(String(cString: sqlite3_errmsg(db)))")
            return false
        }
        return true
    }

    func bind(_ bindings: [SQLiteBinding], to statement: OpaquePointer?) {
        for (offset, binding) in bindings.enumerated() {
            let index = Int32(offset + 1)
            switch binding {
            case .integer(let value): sqlite3_bind_int64(statement, index, value)
            case .double(let value): sqlite3_bind_double(statement, index, value)
            case .text(let value):
                sqlite3_bind_text(statement, index, value, -1, Self.transientDestructor)
            case .null: sqlite3_bind_null(statement, index)
            }
        }
    }

    /// Runs a read on the database queue and waits for it; `fallback` without a database.
    func readSync<T>(default fallback: T, _ operation: (OpaquePointer) -> T) -> T {
        queue.sync {
            guard let db else { return fallback }
            return operation(db)
        }
    }

    @discardableResult
    private func execute(_ sql: String) -> Bool {
        guard let db else { return false }
        return execute(sql, on: db)
    }

    @discardableResult
    private func execute(_ sql: String, on db: OpaquePointer) -> Bool {
        var errorPointer: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &errorPointer) == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? "unknown"
            AppLogger.shared.log("[TelemetryDB] SQL error: \(message)")
            sqlite3_free(errorPointer)
            return false
        }
        return true
    }

    private func logPrepareError(sql: String, on db: OpaquePointer) {
        AppLogger.shared.log(
            "[TelemetryDB] SQL prepare failed (\(sql.prefix(80))): \(String(cString: sqlite3_errmsg(db)))"
        )
    }

    private func tableColumns(_ table: String, on db: OpaquePointer) -> [String] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &statement, nil)
                == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        var columns: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW,
              let text = sqlite3_column_text(statement, 1) {
            columns.append(String(cString: text))
        }
        return columns
    }

    private func cutoffTimestamp(days: Int) -> Double {
        guard days > 0 else { return 0 }
        return clock().addingTimeInterval(-Double(days) * 86_400).timeIntervalSince1970
    }

    private func dayFlag(_ date: Date, latitude: Double, longitude: Double) -> Int {
        SunriseSunsetService.isDay(
            date: date,
            latitude: latitude,
            longitude: longitude
        ) ? 1 : 0
    }

    private func environmentValues(
        _ sample: EnvironmentTelemetrySample
    ) -> [TelemetrySeriesMetric: Double] {
        let values: [TelemetrySeriesMetric: Double?] = [
            .temperature: sample.temperature,
            .relativeHumidity: sample.relativeHumidity,
            .barometricPressure: sample.barometricPressure,
            .gasResistance: sample.gasResistance,
            .environmentVoltage: sample.voltage,
            .environmentCurrent: sample.current,
            .iaq: sample.iaq,
            .distance: sample.distance,
            .lux: sample.lux,
            .whiteLux: sample.whiteLux,
            .irLux: sample.irLux,
            .uvLux: sample.uvLux,
            .windDirection: sample.windDirection,
            .windSpeed: sample.windSpeed,
            .weight: sample.weight,
            .windGust: sample.windGust,
            .windLull: sample.windLull,
            .radiation: sample.radiation,
            .rainfall1Hour: sample.rainfall1Hour,
            .rainfall24Hours: sample.rainfall24Hours,
            .soilMoisture: sample.soilMoisture,
            .soilTemperature: sample.soilTemperature,
            .lightningStrikeCount1Hour: sample.lightningStrikeCount1Hour,
            .lightningDistance: sample.lightningDistance,
        ]
        return values.compactMapValues { $0 }
    }

    private func encodePayload(
        values: [TelemetrySeriesMetric: Double],
        text: [String: String]
    ) -> String {
        let payload = StoredPayload(
            values: Dictionary(uniqueKeysWithValues: values.map { ($0.key.rawValue, $0.value) }),
            text: text
        )
        guard let data = try? JSONEncoder().encode(payload),
              let string = String(data: data, encoding: .utf8) else { return "{}" }
        return string
    }

    private static func powerMetric(channel: Int, voltage: Bool) -> TelemetrySeriesMetric? {
        switch (channel, voltage) {
        case (1, true): return .powerChannel1Voltage
        case (1, false): return .powerChannel1Current
        case (2, true): return .powerChannel2Voltage
        case (2, false): return .powerChannel2Current
        case (3, true): return .powerChannel3Voltage
        case (3, false): return .powerChannel3Current
        case (4, true): return .powerChannel4Voltage
        case (4, false): return .powerChannel4Current
        case (5, true): return .powerChannel5Voltage
        case (5, false): return .powerChannel5Current
        case (6, true): return .powerChannel6Voltage
        case (6, false): return .powerChannel6Current
        case (7, true): return .powerChannel7Voltage
        case (7, false): return .powerChannel7Current
        case (8, true): return .powerChannel8Voltage
        case (8, false): return .powerChannel8Current
        default: return nil
        }
    }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2)
            ? (sorted[middle - 1] + sorted[middle]) / 2
            : sorted[middle]
    }

    private static func average(_ values: [Double]) -> Double {
        values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }

    private static let transientDestructor = unsafeBitCast(
        -1,
        to: sqlite3_destructor_type.self
    )
}

private extension TelemetryMetric {
    var seriesMetric: TelemetrySeriesMetric {
        switch self {
        case .snr: return .snr
        case .rssi: return .rssi
        case .battery: return .battery
        case .voltage: return .voltage
        case .temperature: return .temperature
        case .humidity: return .relativeHumidity
        case .channelUtil: return .channelUtilization
        case .airTxUtil: return .airUtilTx
        }
    }
}
