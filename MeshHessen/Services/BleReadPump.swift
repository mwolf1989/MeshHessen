import Foundation

/// Result of one FROMRADIO read, free of CoreBluetooth types so the pump can be tested without a radio.
struct BleReadResult: Equatable, Sendable {
    let outcome: BleReadOutcome
    let data: Data?
    let detail: String?

    static let empty = BleReadResult(outcome: .empty, data: nil, detail: nil)
    static func of(_ data: Data) -> BleReadResult { BleReadResult(outcome: .data, data: data, detail: nil) }
    static func failed(_ detail: String) -> BleReadResult { BleReadResult(outcome: .failed, data: nil, detail: detail) }
    static func unreachable(_ detail: String) -> BleReadResult {
        BleReadResult(outcome: .unreachable, data: nil, detail: detail)
    }
}

/// The one and only FROMRADIO reader of a Bluetooth link.
///
/// It sleeps until something signals it (FROMNUM notification, a write, the connect), then reads
/// until the node returns an empty packet — the way Android and the Python CLI read. A slow safety
/// poll covers a lost notification. Repeated read failures mean the link is gone: the pump reports
/// that once through `onLinkLost` and stops; the owner disconnects, which starts the reconnect.
final class BleReadPump: @unchecked Sendable {
    static let defaultMaxConsecutiveFailures = 3
    /// Empty reads right after a write (or the initial drain) are retried a few times 100 ms apart:
    /// on nRF52 the request may not be processed yet when the first read arrives.
    static let emptyRetriesAfterWrite = 3
    static let emptyRetryDelay: Duration = .milliseconds(100)

    typealias ReadOnce = @Sendable () async throws -> BleReadResult
    typealias Delay = @Sendable (Duration) async throws -> Void

    private let readOnce: ReadOnce
    private let onData: @Sendable (Data) -> Void
    private let stats: BleLinkStats
    private let maxConsecutiveFailures: Int
    private let log: (@Sendable (String) -> Void)?
    private let delay: Delay

    private let lock = NSLock()
    private var currentPollInterval: Duration
    /// Strongest trigger signalled since the last wake-up; `.poll` means none.
    private var pendingTrigger: BleDrainTrigger = .poll
    /// A signal arrived while nobody was waiting (binary semaphore).
    private var signalPending = false
    private var waiter: CheckedContinuation<Bool, Never>?
    private var waiterGeneration: UInt64 = 0
    private var waiterTimer: Task<Void, Never>?
    private var consecutiveFailures = 0
    private var linkLostRaised = false
    private var linkLostHandler: (@Sendable (String) -> Void)?

    init(
        readOnce: @escaping ReadOnce,
        onData: @escaping @Sendable (Data) -> Void,
        stats: BleLinkStats,
        pollInterval: Duration,
        maxConsecutiveFailures: Int = BleReadPump.defaultMaxConsecutiveFailures,
        log: (@Sendable (String) -> Void)? = nil,
        delay: @escaping Delay = { try await Task.sleep(for: $0) }
    ) {
        self.readOnce = readOnce
        self.onData = onData
        self.stats = stats
        self.currentPollInterval = pollInterval
        self.maxConsecutiveFailures = max(1, maxConsecutiveFailures)
        self.log = log
        self.delay = delay
    }

    /// Called once when `maxConsecutiveFailures` reads in a row failed. The pump stops after it.
    var onLinkLost: (@Sendable (String) -> Void)? {
        get { lock.withLock { linkLostHandler } }
        set { lock.withLock { linkLostHandler = newValue } }
    }

    /// Safety-poll interval; may change while the pump runs (takes effect from the next wait).
    var pollInterval: Duration {
        get { lock.withLock { currentPollInterval } }
        set { lock.withLock { currentPollInterval = newValue } }
    }

    var consecutiveFailureCount: Int { lock.withLock { consecutiveFailures } }

    // MARK: - Signal

    /// Asks for a drain. Signals before the pump wakes collapse into one; the strongest trigger
    /// wins (write = initial > notify > poll) because it decides how patiently empty reads are retried.
    func signal(_ trigger: BleDrainTrigger) {
        let resumed: CheckedContinuation<Bool, Never>? = lock.withLock {
            let current = pendingTrigger
            if current == .poll || Self.rank(current) < Self.rank(trigger) {
                pendingTrigger = trigger
            }
            guard let waiting = waiter else {
                signalPending = true
                return nil
            }
            waiter = nil
            waiterTimer?.cancel()
            waiterTimer = nil
            return waiting
        }
        resumed?.resume(returning: true)
    }

    private static func rank(_ trigger: BleDrainTrigger) -> Int {
        switch trigger {
        case .write, .initial: return 3
        case .notify: return 2
        case .poll: return 1
        }
    }

    // MARK: - Run

    /// Runs until the surrounding task is cancelled or the link is declared lost.
    func run() async {
        while !Task.isCancelled {
            let signaled = await waitForSignal(timeout: pollInterval)
            if Task.isCancelled { return }
            let trigger: BleDrainTrigger = signaled
                ? lock.withLock {
                    let pending = pendingTrigger
                    pendingTrigger = .poll
                    return pending
                }
                : .poll
            if !(await drain(trigger)) { return }
        }
    }

    /// Reads until the node returns an empty packet. False when the link was declared lost.
    @discardableResult
    func drain(_ trigger: BleDrainTrigger) async -> Bool {
        if lock.withLock({ linkLostRaised }) { return false }  // declared dead — no more reads on this link
        stats.countDrain(trigger)
        var emptyRetries = (trigger == .write || trigger == .initial) ? Self.emptyRetriesAfterWrite : 0

        while !Task.isCancelled {
            let result: BleReadResult
            do {
                result = try await readOnce()
            } catch is CancellationError {
                return true
            } catch {
                result = .failed("\(type(of: error)): \(error.localizedDescription)")
            }
            // A read cut short by our own teardown says nothing about the link.
            if Task.isCancelled { return true }

            switch result.outcome {
            case .data where !(result.data?.isEmpty ?? true):
                let data = result.data ?? Data()
                lock.withLock { consecutiveFailures = 0 }
                stats.countRead(.data, bytes: data.count)
                emptyRetries = 0  // data arrived — the next empty read is a real end of queue
                onData(data)

            case .data, .empty:
                lock.withLock { consecutiveFailures = 0 }
                stats.countRead(.empty, bytes: 0)
                guard emptyRetries > 0 else { return true }
                emptyRetries -= 1
                do {
                    try await delay(Self.emptyRetryDelay)
                } catch {
                    return true
                }

            case .failed, .unreachable:
                stats.countRead(result.outcome, bytes: 0)
                let limit = maxConsecutiveFailures
                let (failures, raise): (Int, Bool) = lock.withLock {
                    consecutiveFailures += 1
                    guard consecutiveFailures >= limit, !linkLostRaised else { return (consecutiveFailures, false) }
                    linkLostRaised = true
                    return (consecutiveFailures, true)
                }
                let detail = result.detail.map { " — \($0)" } ?? ""
                log?("[BLE] Read failed (\(failures)/\(limit)): \(result.outcome.rawValue)\(detail)")
                guard failures >= limit else {
                    return true  // wait for the next trigger or poll instead of hammering a dying link
                }
                if raise {
                    let last = result.detail.map { " (\($0))" } ?? ""
                    onLinkLost?("\(failures) consecutive read failures, last: \(result.outcome.rawValue)\(last)")
                }
                return false
            }
        }
        return true
    }

    // MARK: - Waiting

    /// True when signalled, false after `timeout` or on cancellation. The poll wait uses the real
    /// clock; the injected `delay` only paces empty-read retries.
    private func waitForSignal(timeout: Duration) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let generation: UInt64? = lock.withLock {
                    if signalPending {
                        signalPending = false
                        return nil
                    }
                    waiterGeneration &+= 1
                    waiter = continuation
                    let generation = waiterGeneration
                    waiterTimer = Task { [weak self] in
                        try? await Task.sleep(for: timeout)
                        self?.expireWaiter(generation)
                    }
                    return generation
                }
                guard let generation else {
                    continuation.resume(returning: true)
                    return
                }
                if Task.isCancelled { expireWaiter(generation) }
            }
        } onCancel: {
            let pending = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                let pending = waiter
                waiter = nil
                waiterTimer?.cancel()
                waiterTimer = nil
                return pending
            }
            pending?.resume(returning: false)
        }
    }

    private func expireWaiter(_ generation: UInt64) {
        let pending = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            guard waiterGeneration == generation, let pending = waiter else { return nil }
            waiter = nil
            waiterTimer = nil
            return pending
        }
        pending?.resume(returning: false)
    }
}
