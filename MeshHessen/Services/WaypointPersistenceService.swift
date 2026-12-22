import Foundation

actor WaypointPersistenceService {
    static let shared = WaypointPersistenceService()

    private let fileManager: FileManager
    private let fileURL: URL

    init(fileURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let applicationSupport = fileManager.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? fileManager.temporaryDirectory
            self.fileURL = applicationSupport
                .appendingPathComponent("MeshHessen", isDirectory: true)
                .appendingPathComponent("waypoints.json")
        }
    }

    func loadAll(excludingExpired: Bool = true, now: Date = Date()) throws -> [UInt32: MeshWaypoint] {
        guard fileManager.fileExists(atPath: fileURL.path) else { return [:] }
        let data = try Data(contentsOf: fileURL)
        let waypoints: [MeshWaypoint]
        do {
            waypoints = try JSONDecoder().decode([MeshWaypoint].self, from: data)
        } catch {
            // Keep the unreadable file for a manual rescue; otherwise nothing could be saved again.
            let backupURL = fileURL.appendingPathExtension("corrupt")
            try? fileManager.removeItem(at: backupURL)
            try fileManager.moveItem(at: fileURL, to: backupURL)
            AppLogger.shared.log("[Waypoint] Unreadable waypoint file moved to \(backupURL.lastPathComponent): \(error)")
            return [:]
        }
        let filtered = excludingExpired
            ? waypoints.filter { $0.expiration.map { $0 > now } ?? true }
            : waypoints
        return Dictionary(filtered.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    func replace(with waypoints: [UInt32: MeshWaypoint]) throws {
        try fileManager.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let values = waypoints.values.sorted { $0.id < $1.id }
        let data = try JSONEncoder().encode(values)
        try data.write(to: fileURL, options: .atomic)
    }

    func upsert(_ waypoint: MeshWaypoint) throws {
        var waypoints = try loadAll()
        waypoints[waypoint.id] = waypoint
        try replace(with: waypoints)
    }

    /// A node moved to a new number (plan 037): waypoints it sent or that are locked
    /// to it follow. Returns the number of waypoints changed.
    @discardableResult
    func remapNode(from old: UInt32, to new: UInt32) throws -> Int {
        guard old != 0, new != 0, old != new else { return 0 }
        var waypoints = try loadAll(excludingExpired: false)
        var changed = 0
        for (id, var waypoint) in waypoints where waypoint.sourceNodeId == old || waypoint.lockedTo == old {
            if waypoint.sourceNodeId == old { waypoint.sourceNodeId = new }
            if waypoint.lockedTo == old { waypoint.lockedTo = new }
            waypoints[id] = waypoint
            changed += 1
        }
        if changed > 0 { try replace(with: waypoints) }
        return changed
    }

    func delete(id: UInt32) throws {
        var waypoints = try loadAll(excludingExpired: false)
        waypoints.removeValue(forKey: id)
        try replace(with: waypoints)
    }
}
