import Foundation

/// What one FROMRADIO read returned.
enum BleReadOutcome: String, Sendable {
    /// A FromRadio packet.
    case data
    /// Zero bytes: the node has nothing queued.
    case empty
    /// GATT error, timeout or no link.
    case failed
    /// The device is reported unreachable — the link is probably gone.
    case unreachable
}

/// Why a drain (read-until-empty run) was started.
enum BleDrainTrigger: Sendable {
    /// Right after connecting, in case packets are already queued.
    case initial
    /// FROMNUM notification from the node.
    case notify
    /// We just wrote to TORADIO; the node answers config requests and admin messages on FROMRADIO.
    case write
    /// Safety poll — nothing announced, we look anyway.
    case poll
}

/// Counters for one Bluetooth session. Always kept (not only with BLE debug logging on),
/// logged every 10 minutes and on disconnect, and the data source of the connection
/// header's link details. Thread-safe; the owning connection resets it per link.
final class BleLinkStats: @unchecked Sendable {
    struct Snapshot: Equatable, Sendable {
        var uptime: TimeInterval
        var notifySubscribed: Bool
        var pollInterval: Duration
        /// Advertising signal strength heard before connecting (nil when unknown).
        var connectRssiDbm: Int?
        var readsTotal: Int
        var readsEmpty: Int
        var readsData: Int
        var bytesIn: Int
        var readFailures: Int
        var notifies: Int
        var drainsNotify: Int
        var drainsWrite: Int
        var drainsPoll: Int
        var drainsInitial: Int
        var writes: Int
        var writeFailures: Int

        /// Share of reads that came back empty, 0–100. 0 when nothing was read yet.
        var emptyReadPercent: Int {
            readsTotal == 0 ? 0 : Int((100.0 * Double(readsEmpty) / Double(readsTotal)).rounded())
        }

        /// One English log line — the shape a bug report can be grepped for.
        func toLogLine() -> String {
            let rssi = connectRssiDbm.map { "\($0) dBm" } ?? "n/a"
            return "[BLE] Link stats: up \(Self.formatUptime(uptime)), connect RSSI \(rssi), "
                + "reads \(readsTotal) (\(emptyReadPercent) % empty, \(readsData) with data, "
                + "\(readFailures) failed, \(bytesIn) bytes), "
                + "notifies \(notifies) (subscribed: \(notifySubscribed ? "yes" : "no")), "
                + "drains \(drainsNotify) notify / \(drainsWrite) write / "
                + "\(drainsPoll) poll@\(Self.formatSeconds(pollInterval))s / \(drainsInitial) initial, "
                + "writes \(writes) (\(writeFailures) failed)"
        }

        private static func formatUptime(_ interval: TimeInterval) -> String {
            let total = max(0, Int(interval))
            return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
        }

        /// "1.5", "0.25", "2" — no trailing zeros.
        private static func formatSeconds(_ duration: Duration) -> String {
            let millis = duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000
            return String(format: "%g", Double(millis) / 1000)
        }
    }

    private let lock = NSLock()
    private var connectedAt: Date?
    private var notifySubscribed = false
    private var pollInterval: Duration = .zero
    private var connectRssiDbm: Int?
    private var readsTotal = 0, readsEmpty = 0, readsData = 0, bytesIn = 0, readFailures = 0
    private var notifies = 0, drainsNotify = 0, drainsWrite = 0, drainsPoll = 0, drainsInitial = 0
    private var writes = 0, writeFailures = 0

    /// Starts a new link: clears every counter and records its start values.
    func reset(connectedAt: Date?, pollInterval: Duration, connectRssiDbm: Int?) {
        lock.withLock {
            self.connectedAt = connectedAt
            self.pollInterval = pollInterval
            self.connectRssiDbm = connectRssiDbm
            notifySubscribed = false
            readsTotal = 0; readsEmpty = 0; readsData = 0; bytesIn = 0; readFailures = 0
            notifies = 0; drainsNotify = 0; drainsWrite = 0; drainsPoll = 0; drainsInitial = 0
            writes = 0; writeFailures = 0
        }
    }

    func setNotifySubscribed(_ value: Bool, pollInterval: Duration) {
        lock.withLock {
            notifySubscribed = value
            self.pollInterval = pollInterval
        }
    }

    func setConnectRssi(_ dbm: Int?) {
        lock.withLock { connectRssiDbm = dbm }
    }

    func countRead(_ outcome: BleReadOutcome, bytes: Int) {
        lock.withLock {
            readsTotal += 1
            switch outcome {
            case .data:
                readsData += 1
                bytesIn += bytes
            case .empty:
                readsEmpty += 1
            case .failed, .unreachable:
                readFailures += 1
            }
        }
    }

    func countNotify() {
        lock.withLock { notifies += 1 }
    }

    func countDrain(_ trigger: BleDrainTrigger) {
        lock.withLock {
            switch trigger {
            case .notify: drainsNotify += 1
            case .write: drainsWrite += 1
            case .poll: drainsPoll += 1
            case .initial: drainsInitial += 1
            }
        }
    }

    func countWrite(ok: Bool) {
        lock.withLock {
            writes += 1
            if !ok { writeFailures += 1 }
        }
    }

    func snapshot(now: Date = Date()) -> Snapshot {
        lock.withLock {
            Snapshot(
                uptime: connectedAt.map { now.timeIntervalSince($0) } ?? 0,
                notifySubscribed: notifySubscribed,
                pollInterval: pollInterval,
                connectRssiDbm: connectRssiDbm,
                readsTotal: readsTotal,
                readsEmpty: readsEmpty,
                readsData: readsData,
                bytesIn: bytesIn,
                readFailures: readFailures,
                notifies: notifies,
                drainsNotify: drainsNotify,
                drainsWrite: drainsWrite,
                drainsPoll: drainsPoll,
                drainsInitial: drainsInitial,
                writes: writes,
                writeFailures: writeFailures
            )
        }
    }
}
