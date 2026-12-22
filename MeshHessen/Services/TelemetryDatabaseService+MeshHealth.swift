import Foundation
import SQLite3

// The mesh health score and what it rests on, ported from the Windows client (1.7.4.3).
// Everything here reads inside one `readSync` block, so a report describes one moment.
extension TelemetryDatabaseService {
    // MARK: - What is known about the connected node

    /// Our own node number. A client used with several devices keeps all of them in one database;
    /// the analyses only look at what the connected one received.
    func setAnalysisOwnNode(_ nodeId: UInt32) {
        enqueueWrite { service, db in
            guard service.analysis.ownNodeId != nodeId else { return }
            service.analysis.ownNodeId = nodeId
            service.analysis.epoch = service.lastRadioSettings(on: db)?.timestamp ?? 0
        }
    }

    /// Since when the client has been receiving in this session, nil when not connected.
    func setListeningSince(_ date: Date?) {
        enqueueWrite { service, _ in service.analysis.listeningSince = date }
    }

    func setAnalysisLocation(latitude: Double, longitude: Double) {
        enqueueWrite { service, _ in
            service.analysis.latitude = latitude
            service.analysis.longitude = longitude
        }
    }

    /// Takes over the radio settings of the connected node: decoding limit, duty cycle and the
    /// analysis period. After a change of region, modem or frequency the node is in another radio
    /// environment, so all analyses start anew there. The first sighting of a node is only
    /// remembered: nobody knows since when it has run these settings.
    func noteRadioSettings(_ config: Meshtastic_Config.LoRaConfig, at date: Date? = nil) {
        let limit = LoRaAirtime.snrLimitDb(for: config)
        let duty = LoRaAirtime.dutyCyclePercent(for: config)
        let signature = LoRaAirtime.radioSettingsSignature(for: config)
        let changedAt = (date ?? clock()).timeIntervalSince1970
        enqueueWrite { service, db in
            service.analysis.snrLimitDb = limit
            service.analysis.dutyCyclePercent = duty
            let own = service.analysis.ownNodeId
            guard own != 0 else { return }
            let last = service.lastRadioSettings(on: db)
            guard last?.signature != signature else { return }
            let epoch = last == nil ? 0 : changedAt
            let inserted = service.run(
                "INSERT INTO radio_settings_log (own_node, timestamp, signature) VALUES (?, ?, ?)",
                bindings: [.integer(Int64(own)), .double(epoch), .text(signature)],
                on: db
            )
            guard inserted else { return }
            service.analysis.epoch = epoch
            if last != nil {
                AppLogger.shared.log("[MeshHealth] Radio settings changed: new analysis period")
            }
        }
    }

    private func lastRadioSettings(on db: OpaquePointer) -> (timestamp: Double, signature: String)? {
        var result: (timestamp: Double, signature: String)?
        rows(
            "SELECT timestamp, signature FROM radio_settings_log WHERE own_node = ? ORDER BY id DESC LIMIT 1",
            [.integer(Int64(analysis.ownNodeId))],
            on: db
        ) { row in
            guard let text = sqlite3_column_text(row, 1) else { return }
            result = (sqlite3_column_double(row, 0), String(cString: text))
        }
        return result
    }

    // MARK: - Traceroute requests

    /// Remembers a traceroute this client asked for, so that unanswered ones count too.
    func noteTracerouteRequest(
        requestId: UInt32, sourceNodeId: UInt32, destNodeId: UInt32, rfOnly: Bool, at date: Date? = nil
    ) {
        guard requestId != 0, sourceNodeId != 0 else { return }
        let ts = (date ?? clock()).timeIntervalSince1970
        enqueueWrite { service, db in
            service.run(
                """
                INSERT OR IGNORE INTO traceroute_requests
                    (request_id, source_node, dest_node, timestamp, rf_only)
                VALUES (?, ?, ?, ?, ?)
                """,
                bindings: [
                    .integer(Int64(requestId)), .integer(Int64(sourceNodeId)),
                    .integer(Int64(destNodeId)), .double(ts), .integer(rfOnly ? 1 : 0),
                ],
                on: db
            )
        }
    }

    /// A reply to one of our requests arrived. Replies to foreign requests match no row.
    func noteTracerouteAnswered(requestId: UInt32, sourceNodeId: UInt32, at date: Date? = nil) {
        let ts = (date ?? clock()).timeIntervalSince1970
        enqueueWrite { service, db in
            service.run(
                """
                UPDATE traceroute_requests SET answered_at = ?
                WHERE request_id = ? AND source_node = ? AND answered_at IS NULL
                """,
                bindings: [.double(ts), .integer(Int64(requestId)), .integer(Int64(sourceNodeId))],
                on: db
            )
        }
    }

    // MARK: - Reads

    /// The mesh health score from six parts. A part without data does not count as perfect: the
    /// score is formed from the parts that have data, and without any data there is no score.
    func getMeshHealth(days: Int, now: Date? = nil) -> MeshHealthReport {
        let now = (now ?? clock()).timeIntervalSince1970
        return readSync(default: MeshHealthReport()) { db in
            meshHealth(days: days, now: now, on: db)
        }
    }

    func getReceptionRate(days: Int, now: Date? = nil) -> MeshReceptionRate {
        let now = (now ?? clock()).timeIntervalSince1970
        return readSync(default: MeshReceptionRate()) { receptionRate(since: analysisStart(days, now), now: now, on: $0) }
    }

    func getRadioHealth(days: Int, now: Date? = nil) -> MeshRadioHealth {
        let now = (now ?? clock()).timeIntervalSince1970
        return readSync(default: MeshRadioHealth()) { radioHealth(since: analysisStart(days, now), now: now, on: $0) }
    }

    func getHopCost(days: Int, now: Date? = nil) -> MeshHopCost {
        let now = (now ?? clock()).timeIntervalSince1970
        return readSync(default: MeshHopCost()) { hopCost(since: analysisStart(days, now), on: $0) }
    }

    func getRouteChanges(days: Int, now: Date? = nil) -> (changes: Int, comparisons: Int) {
        let now = (now ?? clock()).timeIntervalSince1970
        return readSync(default: (0, 0)) { routeChanges(since: analysisStart(days, now), on: $0) }
    }

    /// Reserve above the decoding limit per node, for the nodes our radio heard directly.
    func getNodeReserves(nodeIds: [UInt32], days: Int, now: Date? = nil) -> [UInt32: MeshNodeReserve] {
        let now = (now ?? clock()).timeIntervalSince1970
        let wanted = Set(nodeIds)
        return readSync(default: [:]) { db in
            var readings: [UInt32: [Double]] = [:]
            rows(
                "SELECT node_id, rx_snr FROM packet_rx WHERE timestamp >= ? AND rx_snr IS NOT NULL AND \(directRx)",
                [.double(analysisStart(days, now))],
                on: db
            ) { row in
                let nodeId = Self.nodeId(row, 0)
                guard wanted.contains(nodeId) else { return }
                readings[nodeId, default: []].append(sqlite3_column_double(row, 1))
            }
            let limit = analysis.snrLimitDb
            return readings.mapValues { values in
                let median = Self.median(values)
                return MeshNodeReserve(medianSnr: median, reserveDb: median - limit, samples: values.count)
            }
        }
    }

    // MARK: - SQL building blocks

    /// Window start: never before the current analysis period. `days <= 0` means everything.
    private func analysisStart(_ days: Int, _ now: Double) -> Double {
        max(days <= 0 ? 0 : now - Double(days) * 86_400, analysis.epoch)
    }

    /// Received by the connected node. Older rows name no receiver and count for whichever node
    /// is connected.
    private var ownRx: String {
        analysis.ownNodeId == 0 ? "1 = 1" : "(rx_node IS NULL OR rx_node = \(analysis.ownNodeId))"
    }

    /// Measured by our own radio, not handed over by the MQTT broker: that never has an RSSI.
    private var radioRx: String {
        "COALESCE(rx_rssi, 0) != 0 AND COALESCE(via_mqtt, 0) = 0 AND \(ownRx)"
    }

    /// Heard without a relay in between. An unknown hop count is not direct.
    private var directRx: String { "hop_count = 0 AND \(radioRx)" }

    private var ownTrace: String {
        analysis.ownNodeId == 0 ? "1 = 1" : "source_node_id = \(analysis.ownNodeId)"
    }

    private func rows(
        _ sql: String, _ bindings: [SQLiteBinding], on db: OpaquePointer, row: (OpaquePointer) -> Void
    ) {
        forEachRow(sql, on: db, bind: { bind(bindings, to: $0) }, row: row)
    }

    /// First column of the first row, nil for no row and for NULL.
    private func scalar(_ sql: String, _ bindings: [SQLiteBinding], on db: OpaquePointer) -> Double? {
        var result: Double?
        rows(sql, bindings, on: db) { row in
            if result == nil { result = Self.optionalDouble(row, 0) }
        }
        return result
    }

    private static func optionalDouble(_ row: OpaquePointer, _ column: Int32) -> Double? {
        sqlite3_column_type(row, column) == SQLITE_NULL ? nil : sqlite3_column_double(row, column)
    }

    private static func nodeId(_ row: OpaquePointer, _ column: Int32) -> UInt32 {
        UInt32(truncatingIfNeeded: sqlite3_column_int64(row, column))
    }

    // MARK: - Paths

    /// 70 % of the cost is how close the median SNR sits to the decoding limit, 30 % how much the
    /// SNR of one and the same link scatters between traceroutes. Different links having different
    /// SNRs is no unsteadiness.
    private func hopCost(since: Double, on db: OpaquePointer) -> MeshHopCost {
        struct Link: Hashable { let observer: UInt32; let neighbor: UInt32 }
        // A link reading carries the time of its traceroute, and that names its source.
        let ownOnly = analysis.ownNodeId == 0 ? "" : """
             AND EXISTS (SELECT 1 FROM traceroute_hops h
                         WHERE h.source_node_id = \(analysis.ownNodeId) AND h.timestamp = rf_link_obs.timestamp)
            """
        var byLink: [Link: [Double]] = [:]
        rows(
            "SELECT observer, neighbor, snr FROM rf_link_obs WHERE source = ? AND timestamp >= ?\(ownOnly)",
            [.text(RfLinkSource.traceroute.rawValue), .double(since)],
            on: db
        ) { row in
            let link = Link(observer: Self.nodeId(row, 0), neighbor: Self.nodeId(row, 1))
            byLink[link, default: []].append(sqlite3_column_double(row, 2))
        }
        let all = byLink.values.flatMap { $0 }.sorted()
        guard !all.isEmpty else { return MeshHopCost() }

        let limit = analysis.snrLimitDb
        let median = Self.median(all)
        let variances = byLink.values.filter { $0.count >= 3 }.map(Self.variance)
        let scatter = variances.isEmpty ? 0 : variances.reduce(0, +) / Double(variances.count)
        let level = min(1, max(0, 1 - (median - limit) / MeshHealthThresholds.fullMarginDb))
        let unsteady = min(1, scatter / MeshHealthThresholds.fullLinkVariance)

        // A path is as good as its weakest link, and a median over many good links hides a bad one.
        let weakest = byLink.map { (link: $0.key, median: Self.median($0.value)) }
            .min { $0.median < $1.median }
        return MeshHopCost(
            cost: 0.7 * level + 0.3 * unsteady,
            samples: all.count,
            medianSnr: median,
            marginDb: median - limit,
            p10MarginDb: all[(all.count - 1) / 10] - limit,
            weakestLink: weakest.map {
                MeshHopCost.WeakestLink(
                    observer: $0.link.observer, neighbor: $0.link.neighbor, marginDb: $0.median - limit
                )
            }
        )
    }

    private static func variance(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let mean = values.reduce(0, +) / Double(values.count)
        return values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
    }

    /// How often two consecutive traceroutes to the same node took a different way back. Rows of
    /// earlier versions name no leg and only hold the way there, so they are left out.
    private func routeChanges(since: Double, on db: OpaquePointer) -> (changes: Int, comparisons: Int) {
        struct Pair: Hashable { let source: UInt32; let destination: UInt32 }
        struct Route { let requestId: Int64; let time: Double; var relays: [UInt32] }
        var routes: [Pair: [Route]] = [:]
        rows(
            """
            SELECT request_id, source_node_id, dest_node_id, node_id, timestamp FROM traceroute_hops
            WHERE timestamp >= ? AND leg = 1 AND \(ownTrace)
            ORDER BY source_node_id, dest_node_id, timestamp, request_id, hop_index
            """,
            [.double(since)],
            on: db
        ) { row in
            let requestId = sqlite3_column_int64(row, 0)
            let pair = Pair(source: Self.nodeId(row, 1), destination: Self.nodeId(row, 2))
            let node = Self.nodeId(row, 3)
            let time = sqlite3_column_double(row, 4)
            var known = routes[pair] ?? []
            if known.last?.requestId != requestId || known.last?.time != time {
                known.append(Route(requestId: requestId, time: time, relays: []))
            }
            // The last row is our own node receiving the reply, no relay.
            if node != pair.source { known[known.count - 1].relays.append(node) }
            routes[pair] = known
        }
        var changes = 0
        var comparisons = 0
        for known in routes.values {
            for (earlier, later) in zip(known, known.dropFirst()) {
                comparisons += 1
                if !Self.isSameRoute(earlier.relays, later.relays) { changes += 1 }
            }
        }
        return (changes, comparisons)
    }

    /// An unknown hop matches any node: it is missing knowledge, not a different path.
    static func isSameRoute(_ a: [UInt32], _ b: [UInt32]) -> Bool {
        let unknown = TracerouteHop.unknownNodeId
        return a.count == b.count && zip(a, b).allSatisfy { $0 == $1 || $0 == unknown || $1 == unknown }
    }

    /// Requests old enough to have been answered, and how many were. No answer does not prove that
    /// the request never reached its target.
    private func tracerouteSuccess(since: Double, now: Double, on db: OpaquePointer) -> (requests: Int, answered: Int) {
        guard analysis.ownNodeId != 0 else { return (0, 0) }
        var result = (requests: 0, answered: 0)
        rows(
            """
            SELECT COUNT(*), COUNT(answered_at) FROM traceroute_requests
            WHERE source_node = ? AND timestamp >= ? AND timestamp <= ?
              AND (answered_at IS NOT NULL OR timestamp <= ?)
            """,
            [
                .integer(Int64(analysis.ownNodeId)), .double(since), .double(now),
                .double(now - MeshHealthThresholds.tracerouteAnswerTimeout),
            ],
            on: db
        ) { row in
            result = (Int(sqlite3_column_int64(row, 0)), Int(sqlite3_column_int64(row, 1)))
        }
        return result
    }

    // MARK: - Own radio

    /// The counters count since the node booted; what matters is their increase between two reports.
    /// A pair with a reboot or a long gap in between is skipped, so neither produces a negative or
    /// an inflated rate.
    private func radioHealth(since: Double, now: Double, on db: OpaquePointer) -> MeshRadioHealth {
        var radio = MeshRadioHealth(dutyCyclePercent: analysis.dutyCyclePercent)
        guard analysis.ownNodeId != 0 else { return radio }
        let own = SQLiteBinding.integer(Int64(analysis.ownNodeId))
        let windowStart = now - MeshHealthThresholds.radioWindow

        let reports = localStatsReports(since: since, now: now, on: db)
        radio.lastReport = reports.last.map { Date(timeIntervalSince1970: $0.time) }
        addCounters(from: reports, windowStart: windowStart, now: now, to: &radio)

        // The noise floor is compared with the node's own usual level: what is normal differs from
        // site to site. 0 means the firmware does not report one.
        let noise = reports.compactMap { report -> (time: Double, value: Double)? in
            guard let value = report.values[.localNoiseFloor], value != 0 else { return nil }
            return (report.time, value)
        }
        let current = noise.filter { $0.time >= windowStart }.suffix(3).map(\.value)
        let baseline = noise.filter { $0.time < windowStart }.map(\.value)
        if !current.isEmpty { radio.noiseFloorNow = Self.median(current) }
        if baseline.count >= MeshHealthThresholds.noiseMinBaseline {
            radio.noiseFloorBaseline = Self.median(baseline)
        }

        radio.airUtilTx = scalar(
            """
            SELECT air_util_tx FROM device_telemetry
            WHERE node_id = ? AND air_util_tx IS NOT NULL AND timestamp >= ? AND timestamp <= ?
            ORDER BY timestamp DESC LIMIT 1
            """,
            [own, .double(windowStart), .double(now)],
            on: db
        )
        radio.state = Self.radioState(radio)
        return radio
    }

    private struct LocalStatsReport {
        let time: Double
        var values: [TelemetrySeriesMetric: Double]
    }

    private static let radioCounters: [TelemetrySeriesMetric] = [
        .localPacketsRx, .localPacketsRxBad, .localRxDuplicates,
        .localTxRelays, .localCanceledRelays, .localTxDropped,
    ]

    private func localStatsReports(since: Double, now: Double, on db: OpaquePointer) -> [LocalStatsReport] {
        let names = (Self.radioCounters + [.localNoiseFloor, .uptimeSeconds])
            .map { "'\($0.rawValue)'" }.joined(separator: ", ")
        var reports: [LocalStatsReport] = []
        rows(
            """
            SELECT timestamp, metric, value FROM telemetry_samples
            WHERE node_id = ? AND variant = 'local' AND timestamp >= ? AND timestamp <= ?
              AND metric IN (\(names))
            ORDER BY timestamp
            """,
            [.integer(Int64(analysis.ownNodeId)), .double(since), .double(now)],
            on: db
        ) { row in
            guard let text = sqlite3_column_text(row, 1),
                  let metric = TelemetrySeriesMetric(rawValue: String(cString: text)) else { return }
            let time = sqlite3_column_double(row, 0)
            if reports.last?.time != time { reports.append(LocalStatsReport(time: time, values: [:])) }
            reports[reports.count - 1].values[metric] = sqlite3_column_double(row, 2)
        }
        return reports
    }

    private func addCounters(
        from reports: [LocalStatsReport], windowStart: Double, now: Double, to radio: inout MeshRadioHealth
    ) {
        var added: [TelemetrySeriesMetric: Double] = [:]
        var covered = 0.0
        for (earlier, later) in zip(reports, reports.dropFirst()) {
            let rebooted = (Self.radioCounters + [.uptimeSeconds]).contains { metric in
                (later.values[metric] ?? 0) < (earlier.values[metric] ?? 0)
            }
            if rebooted, later.time >= now - 86_400 { radio.reboots24h += 1 }
            guard !rebooted, later.time >= windowStart,
                  later.time - earlier.time <= MeshHealthThresholds.radioMaxReportGap else { continue }
            for metric in Self.radioCounters {
                added[metric, default: 0] += (later.values[metric] ?? 0) - (earlier.values[metric] ?? 0)
            }
            covered += later.time - earlier.time
        }
        radio.coveredHours = covered / 3_600
        // Judged from the first one on: a full transmit queue on a quiet channel is still full.
        radio.txDropped = Int(added[.localTxDropped] ?? 0)

        let received = added[.localPacketsRx] ?? 0
        guard received >= MeshHealthThresholds.radioMinPackets else { return }
        radio.packetsRx = Int(received)
        radio.badSharePercent = 100 * (added[.localPacketsRxBad] ?? 0) / received
        // A counter that stays at zero for ever is "not reported", not "none".
        if reports.contains(where: { ($0.values[.localRxDuplicates] ?? 0) > 0 }) {
            radio.duplicateSharePercent = 100 * (added[.localRxDuplicates] ?? 0) / received
        }
        let canceled = added[.localCanceledRelays] ?? 0
        let relays = (added[.localTxRelays] ?? 0) + canceled
        if relays > 0 { radio.canceledRelaySharePercent = 100 * canceled / relays }
    }

    /// The worst of the parts that have data.
    private static func radioState(_ radio: MeshRadioHealth) -> TelemetryHealthState {
        func state(_ value: Double?, warning: (Double) -> Bool, alert: (Double) -> Bool) -> TelemetryHealthState {
            guard let value else { return .noData }
            if alert(value) { return .alert }
            return warning(value) ? .warning : .good
        }
        typealias Limits = MeshHealthThresholds
        let states = [
            state(radio.badSharePercent,
                  warning: { $0 > Limits.badShareWarning }, alert: { $0 > Limits.badShareAlert }),
            state(radio.noiseRiseDb,
                  warning: { $0 >= Limits.noiseRiseWarning }, alert: { $0 >= Limits.noiseRiseAlert }),
            state(radio.dutyShare,
                  warning: { $0 >= Limits.dutyPoliteShare }, alert: { $0 >= Limits.dutyAlertShare }),
            radio.txDropped > 0 ? .warning : .noData,
        ]
        return states.max() ?? .noData
    }

    // MARK: - Reception rate

    /// The current window needs at least this much listening time before it is compared.
    private static let minCurrentWindow: TimeInterval = 900
    private static let currentWindow: TimeInterval = 2 * 3_600
    /// A session continues the one before when that one's last reception is no older than this.
    private static let reconnectGap: TimeInterval = 600

    /// The usual level is the median over the hours in which the client recorded anything: an hour
    /// without a row is an hour it was not listening, not an hour of silence. The current window
    /// never reaches across sunrise or sunset and only covers time in which the client listened.
    private func receptionRate(since: Double, now: Double, on db: OpaquePointer) -> MeshReceptionRate {
        let windowStart = now - Self.currentWindow
        var rate = MeshReceptionRate(isDay: isDay(now))

        var day: [Double] = []
        var night: [Double] = []
        let partialHour = Int64(windowStart / 3_600)
        for (hour, count) in hourlyCounts(where: radioRx, from: since, to: windowStart, on: db)
        where hour != partialHour {
            if isDay(Double(hour) * 3_600 + 1_800) { day.append(count) } else { night.append(count) }
        }
        rate.dayPerHour = Self.median(day)
        rate.nightPerHour = Self.median(night)

        guard let listening = analysis.listeningSince?.timeIntervalSince1970 else { return rate }
        var start = windowStart
        for time in stride(from: now - 300, through: windowStart, by: -300) where isDay(time) != rate.isDay {
            start = time + 300
            break
        }
        if listening > start { start = sessionStart(windowStart: start, listening: listening, on: db) }

        guard now - start >= Self.minCurrentWindow else { return rate }
        let count = scalar(
            "SELECT COUNT(*) FROM packet_rx WHERE timestamp >= ? AND timestamp <= ? AND \(radioRx)",
            [.double(start), .double(now)],
            on: db
        )
        rate.currentPerHour = (count ?? 0) / ((now - start) / 3_600)
        rate.hasCurrent = true
        return rate
    }

    /// Start of the time that counts when this session began inside the window. The time before it
    /// only counts when the session before ended a reconnect ago; a longer break is not silence.
    private func sessionStart(windowStart: Double, listening: Double, on db: OpaquePointer) -> Double {
        let between = "FROM packet_rx WHERE timestamp >= ? AND timestamp < ? AND \(radioRx)"
        let window: [SQLiteBinding] = [.double(windowStart), .double(listening)]
        guard let last = scalar("SELECT MAX(timestamp) \(between)", window, on: db),
              listening - last <= Self.reconnectGap else { return listening }
        // Was the session before already recording when the window began?
        let hourBefore = scalar(
            "SELECT COUNT(*) \(between)", [.double(windowStart - 3_600), .double(windowStart)], on: db
        )
        if (hourBefore ?? 0) > 0 { return windowStart }
        return scalar("SELECT MIN(timestamp) \(between)", window, on: db) ?? windowStart
    }

    private func hourlyCounts(
        where condition: String, from start: Double, to end: Double, on db: OpaquePointer
    ) -> [(hour: Int64, count: Double)] {
        var result: [(hour: Int64, count: Double)] = []
        rows(
            """
            SELECT CAST(timestamp / 3600 AS INTEGER), COUNT(*) FROM packet_rx
            WHERE timestamp >= ? AND timestamp < ? AND \(condition) GROUP BY 1
            """,
            [.double(start), .double(end)],
            on: db
        ) { row in
            result.append((sqlite3_column_int64(row, 0), sqlite3_column_double(row, 1)))
        }
        return result
    }

    private func isDay(_ time: Double) -> Bool {
        SunriseSunsetService.isDay(
            date: Date(timeIntervalSince1970: time),
            latitude: analysis.latitude,
            longitude: analysis.longitude
        )
    }

    /// MQTT packets per hour now against their usual hourly count, nil without a usual level.
    private func mqttRateRatio(since: Double, now: Double, on db: OpaquePointer) -> Double? {
        let windowStart = now - Self.currentWindow
        let condition = "via_mqtt = 1 AND \(ownRx)"
        let usual = Self.median(
            hourlyCounts(where: condition, from: since, to: windowStart, on: db).map(\.count)
        )
        guard usual >= 5 else { return nil }
        let current = scalar(
            "SELECT COUNT(*) FROM packet_rx WHERE timestamp >= ? AND timestamp <= ? AND \(condition)",
            [.double(windowStart), .double(now)],
            on: db
        )
        return (current ?? 0) / (Self.currentWindow / 3_600) / usual
    }

    // MARK: - Channel utilization

    /// Our own node and the nodes our radio hears directly: a node that reached us over MQTT
    /// measures a different channel. A reading covers about a minute, so each node counts with the
    /// median of its readings; otherwise one busy minute would stand for three hours.
    private func channelNodes(
        relevant: Set<UInt32>, now: Double, on db: OpaquePointer
    ) -> [MeshChannelUtilization] {
        var readings: [UInt32: (values: [Double], last: Double)] = [:]
        rows(
            """
            SELECT node_id, timestamp, channel_utilization FROM device_telemetry
            WHERE channel_utilization IS NOT NULL AND timestamp >= ? AND timestamp <= ?
            ORDER BY timestamp
            """,
            [.double(now - MeshHealthThresholds.channelUtilizationMaxAge), .double(now)],
            on: db
        ) { row in
            let nodeId = Self.nodeId(row, 0)
            guard relevant.contains(nodeId) else { return }
            let value = min(100, max(0, sqlite3_column_double(row, 2)))
            readings[nodeId, default: ([], 0)].values.append(value)
            readings[nodeId]?.last = sqlite3_column_double(row, 1)
        }
        return readings.map { nodeId, reading in
            MeshChannelUtilization(
                nodeId: nodeId,
                median: Self.median(reading.values),
                peak: reading.values.max() ?? 0,
                count: reading.values.count,
                ageMinutes: Int((now - reading.last) / 60)
            )
        }
        .sorted { ($0.median, $1.nodeId) > ($1.median, $0.nodeId) }
    }

    // MARK: - Score

    private func meshHealth(days: Int, now: Double, on db: OpaquePointer) -> MeshHealthReport {
        let since = analysisStart(days, now)
        var report = MeshHealthReport()
        report.snrLimitDb = analysis.snrLimitDb
        report.reception = receptionRate(since: since, now: now, on: db)
        report.radio = radioHealth(since: since, now: now, on: db)

        var direct = Set<UInt32>()
        rows("SELECT DISTINCT node_id FROM packet_rx WHERE timestamp >= ? AND \(directRx)", [.double(since)], on: db) {
            direct.insert(Self.nodeId($0, 0))
        }
        direct.remove(analysis.ownNodeId)
        report.directNeighbors = direct.count
        let relevant = analysis.ownNodeId == 0 ? direct : direct.union([analysis.ownNodeId])
        report.channelNodes = channelNodes(relevant: relevant, now: now, on: db)

        report.hopCost = hopCost(since: since, on: db)
        (report.routeChanges, report.routeComparisons) = routeChanges(since: since, on: db)
        (report.traceRequests, report.traceAnswered) = tracerouteSuccess(since: since, now: now, on: db)
        report.hasTraceroutes = report.hopCost.samples > 0 || scalar(
            "SELECT 1 FROM traceroute_hops WHERE timestamp >= ? AND \(ownTrace) LIMIT 1",
            [.double(since)],
            on: db
        ) != nil

        let first = scalar(
            "SELECT timestamp FROM packet_rx WHERE timestamp >= ? AND \(radioRx) ORDER BY timestamp LIMIT 1",
            [.double(analysis.epoch)],
            on: db
        )
        if let first, first < now { report.observedDays = (now - first) / 86_400 }
        if analysis.epoch > 0, analysis.epoch >= since {
            report.analysisSince = Date(timeIntervalSince1970: analysis.epoch)
        }

        // While the radio transmits it hears nothing (half duplex).
        if report.reception.hasCurrent, let airtime = report.radio.airUtilTx,
           airtime >= MeshHealthThresholds.txCorrectionMinPercent, airtime < 100 {
            report.receptionPerListeningHour = report.reception.currentPerHour / (1 - airtime / 100)
        }

        Self.addScore(to: &report)
        report.issues = Self.issues(in: report)
        report.state = max(report.scoreState, report.issues.map(\.severity).max() ?? .noData)
        report.hints = Self.hints(in: report)
        if report.reception.isKnown, report.reception.ratio < MeshHealthThresholds.rxLow,
           let mqtt = mqttRateRatio(since: since, now: now, on: db),
           mqtt >= MeshHealthThresholds.mqttMasksRatio {
            report.hints.append(.mqttMasksRadio(
                radioPercent: report.reception.ratio * 100, mqttPercent: mqtt * 100
            ))
        }
        return report
    }

    private static func penalty(of part: MeshHealthPart, in report: MeshHealthReport) -> Double? {
        switch part {
        case .pathCost:
            return report.hopCost.samples > 0 ? report.hopCost.cost : nil
        case .pathChange:
            guard report.routeComparisons >= MeshHealthThresholds.pathChangeMinComparisons else { return nil }
            return Double(report.routeChanges) / Double(report.routeComparisons)
        case .reception:
            return report.reception.isKnown ? MeshHealthThresholds.rxPenalty(report.reception.ratio) : nil
        case .channel:
            return report.channelUtilization.map { min(1, $0 / MeshHealthThresholds.channelUtilizationFull) }
        case .radio:
            return report.radio.penalty
        case .dutyCycle:
            return report.radio.dutyShare.map { min(1, max(0, $0)) }
        }
    }

    private static func addScore(to report: inout MeshHealthReport) {
        var weights = 0.0
        var deducted = 0.0
        for part in MeshHealthPart.allCases {
            guard let deduction = penalty(of: part, in: report) else {
                report.missingParts.append(part)
                continue
            }
            weights += part.weight
            deducted += part.weight * deduction
        }
        guard weights > 0 else { return }
        report.coverage = min(1, weights / MeshHealthThresholds.weightTotal)
        report.score = min(100, max(0, 100 * (1 - deducted / weights)))
        if report.score > MeshHealthThresholds.scoreGood {
            report.scoreState = .good
        } else {
            report.scoreState = report.score > MeshHealthThresholds.scoreWarning ? .warning : .alert
        }
    }

    /// The score is a weighted mean. A radio that hears nothing has an idle channel and no bad
    /// packets, so the mean stays friendly. Such a condition is named on its own instead.
    private static func issues(in report: MeshHealthReport) -> [MeshHealthIssue] {
        var issues: [MeshHealthIssue] = []
        let reception = report.reception
        if reception.isKnown, reception.ratio <= MeshHealthThresholds.rxCritical {
            issues.append(.receptionLost(
                currentPerHour: reception.currentPerHour, usualPerHour: reception.expectedPerHour
            ))
        }
        let radio = report.radio
        if let share = radio.dutyShare, let airtime = radio.airUtilTx, share >= MeshHealthThresholds.dutyAlertShare {
            issues.append(.dutyCycleLimit(airtimePercent: airtime, allowedPercent: radio.dutyCyclePercent))
        }
        if radio.txDropped > 0 {
            issues.append(.transmitQueueOverflow(dropped: radio.txDropped, hours: radio.coveredHours))
        }
        return issues
    }

    private static func hints(in report: MeshHealthReport) -> [MeshHealthHint] {
        var hints: [MeshHealthHint] = []
        let radio = report.radio
        if let bad = radio.badSharePercent, bad > MeshHealthThresholds.badShareWarning,
           let channel = report.channelUtilization {
            hints.append(channel >= MeshHealthThresholds.collisionChannelUtilization
                ? .collisions(badPercent: bad, channelUtilization: channel)
                : .badPacketsWithoutLoad(badPercent: bad, channelUtilization: channel))
        }
        let airtime = radio.airUtilTx ?? 0
        let isBusy = (radio.dutyShare ?? 0) >= MeshHealthThresholds.dutyPoliteShare
            || airtime >= MeshHealthThresholds.relayOverloadAirtime
        if radio.txDropped > 0, isBusy {
            hints.append(.relayOverload(dropped: radio.txDropped, airtimePercent: airtime))
        }
        let fewAnswers = report.traceRequests >= MeshHealthThresholds.tracerouteMinRequests
            && Double(report.traceAnswered)
                < Double(report.traceRequests) * MeshHealthThresholds.tracerouteSuccessWarning
        let ownSideFine = report.reception.ratio >= MeshHealthThresholds.rxTolerance
            && report.hopCost.cost <= MeshHealthThresholds.pathWarning
        if fewAnswers, ownSideFine {
            hints.append(.remoteMesh(answered: report.traceAnswered, requests: report.traceRequests))
        }
        if radio.reboots24h >= MeshHealthThresholds.rebootHintCount {
            hints.append(.reboots(radio.reboots24h))
        }
        return hints
    }
}
