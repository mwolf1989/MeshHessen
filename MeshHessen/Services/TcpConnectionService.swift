import Foundation
import Network

/// TCP/WiFi connection to a Meshtastic node
/// Uses Network.framework (NWConnection) for async TCP
final class TcpConnectionService: ConnectionService {
    let type: ConnectionType = .tcp
    var onDataReceived: ((Data) -> Void)?
    var onConnectionStateChanged: ((Bool) -> Void)?

    private(set) var isConnected: Bool = false
    private var didNotifyDisconnected: Bool = false

    private var connection: NWConnection?

    /// Longest wait for the node before a connection attempt counts as failed.
    private static let connectTimeout: Duration = .seconds(10)

    /// One connection attempt. Main actor only, so that the state handler and the
    /// timeout cannot both resume the continuation.
    @MainActor
    private final class ConnectAttempt {
        private var continuation: CheckedContinuation<Void, Error>?
        /// Why Network.framework is still waiting, reported when the attempt times out.
        var waitingError: Error?
        private(set) var wasReady = false

        var isPending: Bool { continuation != nil }

        nonisolated init(_ continuation: CheckedContinuation<Void, Error>) {
            self.continuation = continuation
        }

        func succeed() {
            wasReady = true
            continuation?.resume()
            continuation = nil
        }

        func fail(_ error: Error) {
            continuation?.resume(throwing: error)
            continuation = nil
        }
    }

    func connect(parameters: ConnectionParameters) async throws {
        guard case .tcp(let hostname, let port) = parameters,
              let portValue = UInt16(exactly: port),
              let endpointPort = NWEndpoint.Port(rawValue: portValue) else {
            AppLogger.shared.log("[TCP] Invalid connection parameters", debug: true)
            throw ConnectionError.invalidParameters
        }

        AppLogger.shared.log("[TCP] Connecting to \(hostname):\(port)...", debug: true)
        let conn = NWConnection(host: NWEndpoint.Host(hostname), port: endpointPort, using: .tcp)
        self.connection = conn

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let attempt = ConnectAttempt(continuation)
            conn.stateUpdateHandler = { state in
                Task { @MainActor in
                    self.handleState(state, of: conn, attempt: attempt)
                }
            }
            conn.start(queue: .global(qos: .userInitiated))

            Task { @MainActor in
                try? await Task.sleep(for: Self.connectTimeout)
                guard attempt.isPending else { return }
                AppLogger.shared.log("[TCP] No connection to \(hostname):\(port) in time", debug: true)
                self.abandon(conn, attempt: attempt, error: attempt.waitingError ?? ConnectionError.timeout)
            }
        }
    }

    @MainActor
    private func handleState(_ state: NWConnection.State, of conn: NWConnection, attempt: ConnectAttempt) {
        AppLogger.shared.log("[TCP] Connection state: \(nwStateName(state))", debug: true)
        switch state {
        case .ready:
            // A late "ready" after disconnect() or the timeout must not revive the connection.
            guard connection === conn, attempt.isPending else { return }
            isConnected = true
            didNotifyDisconnected = false
            onConnectionStateChanged?(true)
            attempt.succeed()
            startReceiving()
        case .waiting(let error):
            AppLogger.shared.log("[TCP] Waiting: \(error.localizedDescription)", debug: true)
            guard attempt.isPending else { return }
            attempt.waitingError = error
            // Network.framework would wait without limit. "Refused" is a final answer; other
            // reasons (network just coming up, local network prompt) get until the timeout.
            if case .posix(.ECONNREFUSED) = error {
                abandon(conn, attempt: attempt, error: error)
            }
        case .failed(let error):
            AppLogger.shared.log("[TCP] Connection failed: \(error.localizedDescription)", debug: true)
            connectionEnded(conn, attempt: attempt)
            attempt.fail(error)
            conn.cancel()
        case .cancelled:
            connectionEnded(conn, attempt: attempt)
            attempt.fail(ConnectionError.cancelled)
            // Break the retain cycle connection → handler → connection.
            conn.stateUpdateHandler = nil
        case .setup, .preparing:
            break
        @unknown default:
            break
        }
    }

    /// Gives up an attempt that never got ready; the caller of `connect` gets the error.
    @MainActor
    private func abandon(_ conn: NWConnection, attempt: ConnectAttempt, error: Error) {
        if connection === conn { connection = nil }
        attempt.fail(error)
        conn.cancel()
    }

    /// Clears the state of `conn` unless `disconnect()` or a newer connection did already.
    @MainActor
    private func connectionEnded(_ conn: NWConnection, attempt: ConnectAttempt) {
        guard connection === conn else { return }
        isConnected = false
        connection = nil
        // A connection that never got ready is reported by `connect` throwing.
        if attempt.wasReady { notifyDisconnectedOnce() }
    }

    func disconnect() {
        if connection == nil, !isConnected { return }
        AppLogger.shared.log("[TCP] Disconnecting...", debug: true)
        isConnected = false
        connection?.cancel()
        connection = nil
        notifyDisconnectedOnce()
        AppLogger.shared.log("[TCP] Disconnected", debug: true)
    }

    func write(_ data: Data) async throws {
        guard let conn = connection else {
            AppLogger.shared.log("[TCP] Write failed: not connected", debug: true)
            throw ConnectionError.notConnected
        }
        AppLogger.shared.log("[TCP] Writing \(data.count) bytes...", debug: true)
        return try await withCheckedThrowingContinuation { continuation in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error {
                    AppLogger.shared.log("[TCP] Write error: \(error.localizedDescription)", debug: true)
                    continuation.resume(throwing: error)
                } else {
                    AppLogger.shared.log("[TCP] Write completed (\(data.count) bytes)", debug: true)
                    continuation.resume()
                }
            })
        }
    }

    private func startReceiving() {
        guard let conn = connection else {
            AppLogger.shared.log("[TCP] Cannot start receiving: no connection", debug: true)
            return
        }
        AppLogger.shared.log("[TCP] Started receiving data...", debug: true)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let data, !data.isEmpty {
                    AppLogger.shared.log("[TCP] Received \(data.count) bytes", debug: true)
                    self.onDataReceived?(data)
                }
                if let error {
                    AppLogger.shared.log("[TCP] Receive error: \(error.localizedDescription)", debug: true)
                    self.disconnect()
                    return
                }
                if isComplete {
                    AppLogger.shared.log("[TCP] Connection closed by remote host", debug: true)
                    self.disconnect()
                    return
                }
                // Keep receiving
                guard self.isConnected, self.connection === conn else { return }
                self.startReceiving()
            }
        }
    }

    private func notifyDisconnectedOnce() {
        guard !didNotifyDisconnected else { return }
        didNotifyDisconnected = true
        onConnectionStateChanged?(false)
    }

    private func nwStateName(_ state: NWConnection.State) -> String {
        switch state {
        case .setup: return "setup"
        case .waiting(_): return "waiting"
        case .preparing: return "preparing"
        case .ready: return "ready"
        case .failed(_): return "failed"
        case .cancelled: return "cancelled"
        @unknown default: return "unknown(\(state))"
        }
    }
}

enum ConnectionError: LocalizedError {
    case invalidParameters
    case notConnected
    case cancelled
    case timeout
    /// Permanent OS-level denial (e.g. sandbox EPERM on serial port). Retrying is pointless.
    case notPermitted
    /// The Meshtastic GATT service is missing on the BLE peripheral (often a stale
    /// pairing after a firmware update). Retrying without user action is pointless.
    case serviceNotFound

    var errorDescription: String? {
        switch self {
        case .invalidParameters: return String(localized: "Invalid connection parameters")
        case .notConnected:      return String(localized: "Not connected")
        case .cancelled:         return String(localized: "Connection cancelled")
        case .timeout:           return String(localized: "Connection timed out")
        case .notPermitted:      return String(localized: "Serial port access denied. Please re-plug the device and grant access in System Settings → Privacy & Security.")
        case .serviceNotFound:
            return String(localized: "The Meshtastic Bluetooth service was not found on this device. If the node's firmware was updated, remove it under System Settings → Bluetooth (Forget This Device) and connect again.")
        }
    }

    /// True for errors that are permanent and should not trigger auto-reconnect.
    var isPermanent: Bool {
        switch self {
        case .notPermitted, .invalidParameters, .serviceNotFound: return true
        case .notConnected, .cancelled, .timeout: return false
        }
    }
}
