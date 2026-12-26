import Foundation

enum ConnectionType: String, CaseIterable, Identifiable {
    // The raw values are stored in the settings.
    case serial = "Serial"
    case bluetooth = "Bluetooth"
    case tcp = "Tcp"

    var id: String { rawValue }

    var localizedName: String {
        switch self {
        case .serial: return String(localized: "Serial / USB")
        case .bluetooth: return String(localized: "Bluetooth")
        case .tcp: return String(localized: "TCP / WiFi")
        }
    }
}

enum ConnectionParameters {
    case serial(portName: String, baudRate: Int = 115200)
    /// deviceAddress: der UUID-String des CBPeripheral (.identifier.uuidString)
    case bluetooth(deviceAddress: String, deviceName: String)
    case tcp(hostname: String, port: Int = 4403)
}

struct DiscoveredBLEDevice: Identifiable, Sendable {
    let id: UUID
    let name: String
    var rssi: Int
}

enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case connected
    case reconnecting(attempt: Int, delaySeconds: Int)
    case error(String)

    var isConnected: Bool { self == .connected }
    var isConnecting: Bool {
        if case .connecting = self { return true }
        if case .reconnecting = self { return true }
        return false
    }

    var displayText: String {
        switch self {
        case .disconnected: return String(localized: "Disconnected")
        case .connecting:   return String(localized: "Connecting…")
        case .connected:    return String(localized: "Connected")
        case .reconnecting(let attempt, let delay):
            return String(localized: "Reconnecting in \(delay)s… (attempt \(attempt))")
        case .error(let e): return String(localized: "Error: \(e)")
        }
    }
}

protocol ConnectionService: AnyObject {
    var type: ConnectionType { get }
    var isConnected: Bool { get }
    var onDataReceived: ((Data) -> Void)? { get set }
    var onConnectionStateChanged: ((Bool) -> Void)? { get set }

    func connect(parameters: ConnectionParameters) async throws
    func disconnect()
    func write(_ data: Data) async throws
}

// MARK: - Bounded operations

/// Waits for an operation at most a fixed time without cancelling it.
///
/// Transport writes are continuation-based and ignore task cancellation (a BLE
/// write-with-response runs until its own 10 s timeout), so a task group would
/// block until the slowest child ends. Here the operation runs in an unstructured
/// task raced against a timer; whichever finishes first decides the outcome and
/// the operation is left to finish on its own.
enum BoundedOperation {
    enum Outcome: Equatable, Sendable {
        case finished
        case failed(String)
        case timedOut
    }

    @MainActor
    static func run(
        timeout: Duration,
        _ operation: @escaping @MainActor () async throws -> Void
    ) async -> Outcome {
        await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
            let gate = ResumeOnce(continuation)
            let timer = Task {
                try? await Task.sleep(for: timeout)
                gate.resume(.timedOut)
            }
            Task { @MainActor in
                do {
                    try await operation()
                    gate.resume(.finished)
                } catch {
                    gate.resume(.failed(error.localizedDescription))
                }
                timer.cancel()
            }
        }
    }

    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Outcome, Never>?

        init(_ continuation: CheckedContinuation<Outcome, Never>) {
            self.continuation = continuation
        }

        func resume(_ outcome: Outcome) {
            let pending = lock.withLock {
                let c = continuation
                continuation = nil
                return c
            }
            pending?.resume(returning: outcome)
        }
    }
}
