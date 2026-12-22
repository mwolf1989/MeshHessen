import Foundation
import SQLite3
import Testing

@testable import MeshHessen

// MARK: - Waypoints

@Suite("Waypoint persistence")
struct WaypointPersistenceTests {
    private func waypoint(_ id: UInt32, name: String = "Point", expiration: Date? = nil) -> MeshWaypoint {
        MeshWaypoint(
            id: id, latitude: 50.1, longitude: 8.6, name: name, detail: "", icon: 0,
            expiration: expiration, lockedTo: 0, sourceNodeId: 1, channelIndex: 0,
            receivedAt: Date(timeIntervalSince1970: 1_000)
        )
    }

    @Test("Saving one waypoint keeps the others and drops expired ones")
    func upsert() async throws {
        let directory = try TemporaryDirectory()
        let service = WaypointPersistenceService(fileURL: directory.url.appendingPathComponent("waypoints.json"))
        try await service.replace(with: [
            1: waypoint(1),
            2: waypoint(2, expiration: Date(timeIntervalSinceNow: -60)),
        ])

        try await service.upsert(waypoint(3))

        let stored = try await service.loadAll(excludingExpired: false)
        #expect(Set(stored.keys) == [1, 3])
    }

    @Test("A file with a repeated id is read, the last entry wins")
    func duplicates() async throws {
        let directory = try TemporaryDirectory()
        let file = directory.url.appendingPathComponent("waypoints.json")
        try JSONEncoder().encode([waypoint(1, name: "Old"), waypoint(1, name: "New")]).write(to: file)

        let stored = try await WaypointPersistenceService(fileURL: file).loadAll()
        #expect(stored.count == 1)
        #expect(stored[1]?.name == "New")
    }

    @Test("An unreadable file is set aside and new waypoints can be saved")
    func corruptFile() async throws {
        let directory = try TemporaryDirectory()
        let file = directory.url.appendingPathComponent("waypoints.json")
        try Data("not json".utf8).write(to: file)
        let service = WaypointPersistenceService(fileURL: file)

        try await service.upsert(waypoint(7))

        #expect(try await service.loadAll().keys.sorted() == [7])
        let backup = try Data(contentsOf: file.appendingPathExtension("corrupt"))
        #expect(backup == Data("not json".utf8))
    }
}

// MARK: - Position log

@Suite("Position log")
struct LocationLogFormatTests {
    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    @Test("Separators and line breaks in a name do not move the columns")
    func sanitizedName() {
        #expect(LocationLogger.sanitizedName("A;B\nC") == "A,B C")
    }

    @Test("Lines with a separator in the name stay readable, damaged ones are skipped")
    func parse() {
        let log = """
            Timestamp;NodeId;Name;Latitude;Longitude;Altitude
            2026-12-01 10:00:00;00000001;Base;50.1000000;8.6000000;120
            2026-12-01 10:05:00;00000001;Base; mobile;50.2000000;8.7000000;121
            2026-12-01 10:06:00;00000001;Base;95.0000000;8.7000000;121
            no date;00000001;Base;50.2000000;8.7000000;121
            """
        let entries = LocationLogger.parse(log, dateFormatter: formatter)
        #expect(entries.map(\.name) == ["Base", "Base; mobile"])
        #expect(entries.last?.latitude == 50.2)
        #expect(entries.last?.altitude == 121)
    }
}

// MARK: - Telemetry migration

@Suite("Signal sample migration")
struct SignalSampleMigrationTests {
    @Test("Only values of direct packets are kept, and the clean-up runs once")
    func migration() throws {
        let directory = try TemporaryDirectory()
        let url = directory.url.appendingPathComponent("telemetry.sqlite")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func open() { TelemetryDatabaseService(databaseURL: url, retentionDays: 0, clock: { now }).waitForPendingWrites() }

        open()
        try execute(
            """
            DELETE FROM meta WHERE key = 'signal_samples_cleaned';
            INSERT INTO packet_rx (node_id, packet_id, timestamp, rx_snr, rx_rssi, hop_count, via_mqtt) VALUES
                (1, 10, 100, 5.5, -90, 0, 0),
                (2, 11, 100, 7.5, -80, 2, 0),
                (3, 12, 100, 9.5, -70, 0, 1),
                (4, 13, 100, 0, 0, 0, 0);
            INSERT INTO telemetry_samples (node_id, timestamp, variant, metric, value) VALUES
                (2, 100, 'packet', 'snr', 7.5),
                (3, 100, 'packet', 'rssi', -70),
                (2, 100, 'device', 'battery', 80);
            """,
            in: url
        )

        open()

        let samples = "SELECT node_id || ':' || metric FROM telemetry_samples ORDER BY 1"
        #expect(try strings(samples, in: url) == ["1:rssi", "1:snr", "2:battery"])

        // Values added later are not touched by the next launch.
        try execute(
            "INSERT INTO telemetry_samples (node_id, timestamp, variant, metric, value) VALUES (2, 100, 'packet', 'snr', 1)",
            in: url
        )
        open()
        #expect(try strings(samples, in: url).contains("2:snr"))
    }

    private struct SQLiteFailure: Error {}

    private func withDatabase<T>(_ url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        var database: OpaquePointer?
        guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else { throw SQLiteFailure() }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 5_000)
        return try body(database)
    }

    private func execute(_ sql: String, in url: URL) throws {
        try withDatabase(url) { database in
            guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw SQLiteFailure() }
        }
    }

    private func strings(_ sql: String, in url: URL) throws -> [String] {
        try withDatabase(url) { database in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw SQLiteFailure() }
            defer { sqlite3_finalize(statement) }
            var result: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                result.append(String(cString: sqlite3_column_text(statement, 0)))
            }
            return result
        }
    }
}

// MARK: - Dashboards

@Suite("Dashboard storage")
struct DashboardStorageTests {
    @Test("Unreadable layouts are copied before the first change replaces them")
    @MainActor
    func unreadableLayouts() throws {
        let suiteName = "DashboardStorageTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let damaged = Data("{\"schemaVersion\":99}".utf8)
        defaults.set(damaged, forKey: "layouts")

        let store = TelemetryDashboardStore(defaults: defaults, storageKey: "layouts")
        store.addDashboard(named: "New")

        #expect(defaults.data(forKey: "layouts") != damaged)
        #expect(defaults.data(forKey: TelemetryDashboardStore.unreadableBackupKey(for: "layouts")) == damaged)
    }
}

// MARK: - ZIP64

@Suite("Large map packages")
struct LargeMapArchiveTests {
    @Test("More than 65,535 files survive an export and import", .timeLimit(.minutes(5)))
    func manyFiles() throws {
        let directory = try TemporaryDirectory()
        let source = directory.url.appendingPathComponent("source", isDirectory: true)
        let count = 65_600
        for folder in 0..<(count / 1_000 + 1) {
            let folderURL = source.appendingPathComponent("\(folder)", isDirectory: true)
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            for file in (folder * 1_000)..<min(count, (folder + 1) * 1_000) {
                try Data("\(file)".utf8).write(to: folderURL.appendingPathComponent("\(file).png"))
            }
        }
        let archive = directory.url.appendingPathComponent("map.zip")
        try MapZIPArchive.create(from: source, at: archive)

        let entries = try MapZIPArchive.readEntries(from: Data(contentsOf: archive), maximumEntrySize: 100)
        #expect(entries.count == count)
        #expect(entries["65/65599.png"] == Data("65599".utf8))
    }
}

// MARK: - Helper

private final class TemporaryDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-Storage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}
