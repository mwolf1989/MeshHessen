@preconcurrency import CoreBluetooth
import Foundation

/// BLE connection to a Meshtastic node via CoreBluetooth.
/// One `BleReadPump` per link reads FROMRADIO after FROMNUM notifications and writes, with a
/// slow safety poll (fast when FROMNUM notifications are unavailable).
final class BluetoothConnectionService: NSObject, ConnectionService, @unchecked Sendable {
    let type: ConnectionType = .bluetooth

    private let callbackLock = NSLock()
    private var dataReceivedHandler: ((Data) -> Void)?
    private var connectionStateHandler: ((Bool) -> Void)?
    private var peripheralDiscoveredHandler: ((CBPeripheral, NSNumber) -> Void)?

    var onDataReceived: ((Data) -> Void)? {
        get { callbackLock.withLock { dataReceivedHandler } }
        set { callbackLock.withLock { dataReceivedHandler = newValue } }
    }

    var onConnectionStateChanged: ((Bool) -> Void)? {
        get { callbackLock.withLock { connectionStateHandler } }
        set { callbackLock.withLock { connectionStateHandler = newValue } }
    }

    private let stateLock = NSLock()
    private var connected = false
    var isConnected: Bool {
        stateLock.withLock { connected }
    }

    // Meshtastic BLE service / characteristic UUIDs
    static let serviceUUID   = CBUUID(string: "6ba1b218-15a8-461f-9fa8-5dcae273eafd")
    static let toRadioUUID   = CBUUID(string: "f75c76d2-129e-4dad-a1dd-7866124401e7")
    static let fromRadioUUID = CBUUID(string: "2c55e69e-4993-11ed-b878-0242ac120002")
    static let fromNumUUID   = CBUUID(string: "ed9da18c-a800-4f66-a670-aa7547e34453")
    /// The node's own log as `LogRecord` (firmware BluetoothCommon.h LOGRADIO_UUID); optional.
    static let logRadioUUID  = CBUUID(string: "5a3d6e49-06e6-4423-9944-e9de8cdf9547")
    /// LEGACY_LOGRADIO_UUID (firmware < 2.5); may carry plain text.
    static let legacyLogRadioUUID = CBUUID(string: "6c6fd238-78fa-436b-aacf-15c5be1ef2e2")
    /// After this long without a log record the "Debug log over API" hint is logged.
    static let nodeLogSilenceHint: Duration = .seconds(45)

    /// CoreBluetooth requires ordered delegate callbacks and works most reliably
    /// when every GATT operation is submitted on the same serial queue.
    private let bluetoothQueue = DispatchQueue(label: "dev.marcelwolf.MeshHessen.bluetooth", qos: .userInitiated)
    private var centralManager: CBCentralManager!
    private var peripheral: CBPeripheral?
    /// Peripherals `disconnect()` cancelled and whose callback is still due (bluetoothQueue).
    private var requestedDisconnects: Set<UUID> = []
    private var toRadioChar: CBCharacteristic?
    private var fromRadioChar: CBCharacteristic?
    private var fromNumChar: CBCharacteristic?
    /// LOGRADIO (current or legacy) when the firmware has it. Only touched on `bluetoothQueue`.
    private var logRadioChar: CBCharacteristic?
    /// Log records received since the subscription (bluetoothQueue).
    private var nodeLogRecords = 0
    private var nodeLogHintTask: Task<Void, Never>?
    /// Set once the missing Meshtastic service was re-discovered after a
    /// connect; a second miss fails with ``ConnectionError/serviceNotFound``.
    /// Only touched on `bluetoothQueue`.
    private var serviceDiscoveryRetried = false

    private var connectContinuation: CheckedContinuation<Void, Error>?
    /// Protects `connectContinuation` from simultaneous access by the BLE delegate queue and MainActor
    private let continuationLock = NSLock()
    private var connectTimeoutTask: Task<Void, Never>?
    private var targetDeviceName: String = ""
    private var targetDeviceAddress: String = ""
    /// Advertising RSSI of the target seen by a `didDiscover` during this connect (bluetoothQueue).
    private var connectDiscoveryRssi: Int?
    private var writeContinuation: CheckedContinuation<Void, Error>?
    private var readContinuation: CheckedContinuation<Data, Error>?
    /// Which write/read the stored continuations belong to. Guarded by `continuationLock`.
    private var writeOperation: UUID?
    private var readOperation: UUID?
    private let operationTurnLock = NSLock()
    private var operationTurnHeld = false
    private var operationTurnWaiters: [CheckedContinuation<Void, Error>] = []

    /// Safety poll while FROMNUM notifications are subscribed: catches a lost notification.
    static let pollIntervalWithNotify: Duration = .milliseconds(1500)
    /// Poll cadence while FROMNUM notifications are missing or refused.
    static let pollIntervalWithoutNotify: Duration = .milliseconds(250)
    static let statsLogInterval: Duration = .seconds(600)
    /// How often the connected peripheral's RSSI is read for the connection header.
    static let rssiRefreshInterval: Duration = .seconds(10)

    /// Counters of the current link (reset per connection; the service instance is reused).
    let linkStats = BleLinkStats()
    private let pumpLock = NSLock()
    private var readPump: BleReadPump?
    private var pumpTask: Task<Void, Never>?
    private var statsLogTask: Task<Void, Never>?
    private var rssiTask: Task<Void, Never>?
    private let rssiLock = NSLock()
    private var liveRssi: Int?

    /// Signal strength of the live link, read every 10 s (nil until the first read succeeds).
    var liveRssiDbm: Int? {
        rssiLock.withLock { liveRssi }
    }

    // Discovered peripherals during scan (keyed by UUID for fast lookup)
    private var knownPeripherals: [UUID: CBPeripheral] = [:]
    private var discoveredPeripherals: [(peripheral: CBPeripheral, rssi: NSNumber)] = []
    var onPeripheralDiscovered: ((CBPeripheral, NSNumber) -> Void)? {
        get { callbackLock.withLock { peripheralDiscoveredHandler } }
        set { callbackLock.withLock { peripheralDiscoveredHandler = newValue } }
    }

    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: bluetoothQueue)
    }

    // MARK: - Thread-safe continuation helpers

    /// Atomically stores a new connect continuation under the lock.
    private func storeConnectContinuation(_ cont: CheckedContinuation<Void, Error>) {
        continuationLock.withLock { connectContinuation = cont }
    }

    /// Atomically extracts and nils the connect continuation so it can only be resumed once.
    private func takeConnectContinuation() -> CheckedContinuation<Void, Error>? {
        continuationLock.withLock {
            let c = connectContinuation
            connectContinuation = nil
            return c
        }
    }

    /// Thread-safe check whether a connect continuation is pending.
    private var hasConnectContinuation: Bool {
        continuationLock.withLock { connectContinuation != nil }
    }

    /// Atomically stores a new write continuation under the lock.
    private func storeWriteContinuation(_ cont: CheckedContinuation<Void, Error>, operation: UUID) {
        continuationLock.withLock {
            writeContinuation = cont
            writeOperation = operation
        }
    }

    /// Atomically extracts and nils the write continuation so it can only be resumed once.
    /// With `operation`, only the continuation of that write is taken, so the timeout of
    /// a finished write cannot end a later one.
    private func takeWriteContinuation(operation: UUID? = nil) -> CheckedContinuation<Void, Error>? {
        continuationLock.withLock {
            if let operation, operation != writeOperation { return nil }
            let c = writeContinuation
            writeContinuation = nil
            return c
        }
    }

    private func storeReadContinuation(_ cont: CheckedContinuation<Data, Error>, operation: UUID) {
        continuationLock.withLock {
            readContinuation = cont
            readOperation = operation
        }
    }

    /// With `operation`, only the continuation of that read is taken, so the timeout of
    /// a finished read cannot end a later one.
    private func takeReadContinuation(operation: UUID? = nil) -> CheckedContinuation<Data, Error>? {
        continuationLock.withLock {
            if let operation, operation != readOperation { return nil }
            let c = readContinuation
            readContinuation = nil
            return c
        }
    }

    /// Ensures only one GATT read or write is in flight at a time. Writes queued
    /// while a drain is active get the next turn after the current packet read.
    private func waitForOperationTurn() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var resumeNow = false
            operationTurnLock.withLock {
                if !operationTurnHeld {
                    operationTurnHeld = true
                    resumeNow = true
                } else {
                    operationTurnWaiters.append(cont)
                }
            }
            if resumeNow {
                cont.resume()
            }
        }
    }

    private func releaseOperationTurn() {
        var next: CheckedContinuation<Void, Error>?
        operationTurnLock.withLock {
            if operationTurnWaiters.isEmpty {
                operationTurnHeld = false
            } else {
                next = operationTurnWaiters.removeFirst()
            }
        }
        next?.resume()
    }

    private func cancelOperationWaiters() {
        let waiters = operationTurnLock.withLock {
            operationTurnHeld = false
            let pending = operationTurnWaiters
            operationTurnWaiters.removeAll()
            return pending
        }
        waiters.forEach { $0.resume(throwing: ConnectionError.cancelled) }
    }

    private func setConnected(_ value: Bool) {
        stateLock.withLock { connected = value }
    }

    // MARK: - Read pump

    /// Starts the link's single FROMRADIO reader, replacing any previous one (service re-discovery
    /// on a live link lands here again). Runs on `bluetoothQueue`.
    private func startReadPump(for peripheral: CBPeripheral) {
        stopReadPump(logStats: false)

        let rssi = discoveredPeripherals.first { $0.peripheral.identifier == peripheral.identifier }?.rssi.intValue
            ?? connectDiscoveryRssi
        linkStats.reset(connectedAt: Date(), pollInterval: Self.pollIntervalWithoutNotify, connectRssiDbm: rssi)
        rssiLock.withLock { liveRssi = nil }

        let pump = BleReadPump(
            readOnce: { [weak self] in
                guard let self else { return .failed("connection service released") }
                return await self.readFromRadioOnce()
            },
            onData: { [weak self] data in
                AppLogger.shared.log("[BLE] Received \(data.count) bytes", debug: SettingsService.shared.debugBluetooth)
                self?.onDataReceived?(data)
            },
            stats: linkStats,
            pollInterval: Self.pollIntervalWithoutNotify,
            log: { AppLogger.shared.log($0) }
        )
        pump.onLinkLost = { [weak self] reason in
            AppLogger.shared.log("[BLE] Link lost: \(reason) — disconnecting so the reconnect can take over")
            self?.disconnect()
        }
        let stats = linkStats
        pumpLock.withLock {
            readPump = pump
            pumpTask = Task { await pump.run() }
            statsLogTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.statsLogInterval)
                    guard !Task.isCancelled else { break }
                    AppLogger.shared.log(stats.snapshot().toLogLine())
                }
            }
            rssiTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.rssiRefreshInterval)
                    guard !Task.isCancelled, let self else { break }
                    // RSSI is a link-layer read, not a GATT operation: no operation turn needed.
                    self.bluetoothQueue.async {
                        guard self.isConnected, let peripheral = self.peripheral, peripheral.state == .connected else { return }
                        peripheral.readRSSI()
                    }
                }
            }
        }
        pump.signal(.initial)  // packets may already be queued
    }

    /// Stops the reader before any pending read is cancelled, so our own teardown never counts
    /// as a failed read. Safe to call twice; the stats line is logged once per link.
    private func stopReadPump(logStats: Bool) {
        let (pump, task, statsTask, signalTask) = pumpLock.withLock {
            let taken = (readPump, pumpTask, statsLogTask, rssiTask)
            readPump = nil
            pumpTask = nil
            statsLogTask = nil
            rssiTask = nil
            return taken
        }
        task?.cancel()
        statsTask?.cancel()
        signalTask?.cancel()
        if logStats, pump != nil {
            AppLogger.shared.log(linkStats.snapshot().toLogLine())
        }
    }

    private func signalReadPump(_ trigger: BleDrainTrigger) {
        pumpLock.withLock { readPump }?.signal(trigger)
    }

    private func setReadPumpNotifying(_ subscribed: Bool) {
        let interval = subscribed ? Self.pollIntervalWithNotify : Self.pollIntervalWithoutNotify
        pumpLock.withLock { readPump }?.pollInterval = interval
        linkStats.setNotifySubscribed(subscribed, pollInterval: interval)
    }

    /// One FROMRADIO read under the GATT operation turn. Never throws: every problem is a failed read.
    private func readFromRadioOnce() async -> BleReadResult {
        do {
            try await waitForOperationTurn()
        } catch {
            return .failed("GATT turn cancelled")
        }
        defer { releaseOperationTurn() }

        guard let peripheral, let fromRadioChar, isConnected else {
            return .failed("not connected")
        }
        do {
            let data = try await readWithResponse(from: fromRadioChar, on: peripheral)
            return data.isEmpty ? .empty : .of(data)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func writeWithResponse(_ data: Data, to characteristic: CBCharacteristic, on peripheral: CBPeripheral) async throws {
        let operation = UUID()
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !Task.isCancelled else { return }
            if let cont = self.takeWriteContinuation(operation: operation) {
                AppLogger.shared.log("[BLE] Write timed out after 10s", debug: true)
                cont.resume(throwing: ConnectionError.timeout)
            }
        }
        defer { timeoutTask.cancel() }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            bluetoothQueue.async { [weak self] in
                guard let self,
                      self.isConnected,
                      self.peripheral === peripheral,
                      self.toRadioChar === characteristic else {
                    cont.resume(throwing: ConnectionError.notConnected)
                    return
                }
                self.storeWriteContinuation(cont, operation: operation)
                peripheral.writeValue(data, for: characteristic, type: .withResponse)
            }
        }
    }

    private func readWithResponse(from characteristic: CBCharacteristic, on peripheral: CBPeripheral) async throws -> Data {
        let operation = UUID()
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled else { return }
            if let cont = self.takeReadContinuation(operation: operation) {
                AppLogger.shared.log("[BLE] Read timed out after 5s", debug: true)
                cont.resume(throwing: ConnectionError.timeout)
            }
        }
        defer { timeoutTask.cancel() }

        return try await withCheckedThrowingContinuation { cont in
            bluetoothQueue.async { [weak self] in
                guard let self,
                      self.isConnected,
                      self.peripheral === peripheral,
                      self.fromRadioChar === characteristic else {
                    cont.resume(throwing: ConnectionError.notConnected)
                    return
                }
                self.storeReadContinuation(cont, operation: operation)
                peripheral.readValue(for: characteristic)
            }
        }
    }

    func connect(parameters: ConnectionParameters) async throws {
        guard case .bluetooth(let address, let name) = parameters else {
            AppLogger.shared.log("[BLE] Invalid connection parameters", debug: true)
            throw ConnectionError.invalidParameters
        }
        AppLogger.shared.log("[BLE] Connecting to device: \(name) (address: \(address))", debug: SettingsService.shared.debugBluetooth)

        return try await withCheckedThrowingContinuation { cont in
            bluetoothQueue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: ConnectionError.cancelled)
                    return
                }

                self.targetDeviceAddress = address
                self.targetDeviceName = name
                self.connectDiscoveryRssi = nil
                self.storeConnectContinuation(cont)

                // If we already know this peripheral (e.g. from a prior scan), connect directly.
                if let uuid = UUID(uuidString: address), let known = self.knownPeripherals[uuid] {
                    AppLogger.shared.log("[BLE] Peripheral already known – connecting directly to \(known.name ?? uuid.uuidString)", debug: SettingsService.shared.debugBluetooth)
                    self.centralManager.stopScan()
                    self.peripheral = known
                    known.delegate = self
                    self.centralManager.connect(known, options: nil)
                } else {
                    AppLogger.shared.log("[BLE] Peripheral unknown – starting scan (20 s timeout)", debug: SettingsService.shared.debugBluetooth)
                    self.centralManager.scanForPeripherals(
                        withServices: [BluetoothConnectionService.serviceUUID],
                        options: nil
                    )
                    AppLogger.shared.log("[BLE] Scanning for peripherals...", debug: SettingsService.shared.debugBluetooth)
                }

                self.startConnectTimeout()
            }
        }
    }

    func disconnect() {
        AppLogger.shared.log("[BLE] Disconnecting...", debug: SettingsService.shared.debugBluetooth)
        stopReadPump(logStats: true)
        cancelOperationWaiters()
        setConnected(false)

        bluetoothQueue.async { [weak self] in
            guard let self else { return }
            // Cancel pending continuations on the delegate queue so they cannot
            // race with a late CoreBluetooth callback.
            self.connectTimeoutTask?.cancel()
            self.connectTimeoutTask = nil
            self.takeConnectContinuation()?.resume(throwing: ConnectionError.cancelled)
            self.takeWriteContinuation()?.resume(throwing: ConnectionError.cancelled)
            self.takeReadContinuation()?.resume(throwing: ConnectionError.cancelled)
            self.centralManager.stopScan()
            if let peripheral = self.peripheral {
                if peripheral.state != .disconnected {
                    self.requestedDisconnects.insert(peripheral.identifier)
                }
                self.centralManager.cancelPeripheralConnection(peripheral)
            }
            self.peripheral = nil
            self.toRadioChar = nil
            self.fromRadioChar = nil
            self.fromNumChar = nil
            self.logRadioChar = nil
            self.nodeLogHintTask?.cancel()
            self.nodeLogHintTask = nil
            self.onConnectionStateChanged?(false)
            AppLogger.shared.log("[BLE] Disconnected", debug: SettingsService.shared.debugBluetooth)
        }
    }

    func write(_ data: Data) async throws {
        try await waitForOperationTurn()
        defer { releaseOperationTurn() }

        guard let p = peripheral, let char = toRadioChar, isConnected else {
            AppLogger.shared.log("[BLE] Write failed: not connected", debug: SettingsService.shared.debugBluetooth)
            linkStats.countWrite(ok: false)
            throw ConnectionError.notConnected
        }

        let writeType: CBCharacteristicWriteType = char.properties.contains(.writeWithoutResponse)
            ? .withoutResponse : .withResponse

        AppLogger.shared.log("[BLE] Writing \(data.count) bytes (type: \(writeType == .withoutResponse ? "withoutResponse" : "withResponse"))", debug: SettingsService.shared.debugBluetooth)

        do {
            if writeType == .withoutResponse {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    bluetoothQueue.async { [weak self] in
                        guard let self,
                              self.isConnected,
                              self.peripheral === p,
                              self.toRadioChar === char else {
                            cont.resume(throwing: ConnectionError.notConnected)
                            return
                        }
                        p.writeValue(data, for: char, type: .withoutResponse)
                        cont.resume()
                    }
                }
            } else {
                try await writeWithResponse(data, to: char, on: p)
            }
        } catch {
            linkStats.countWrite(ok: false)
            throw error
        }
        linkStats.countWrite(ok: true)
        // The node answers config requests and admin messages on FROMRADIO.
        signalReadPump(.write)
    }

    func startScanning() {
        bluetoothQueue.async { [weak self] in
            guard let self else { return }
            self.discoveredPeripherals.removeAll()
            self.knownPeripherals.removeAll()
            AppLogger.shared.log("[BLE] Started scanning for peripherals", debug: SettingsService.shared.debugBluetooth)
            self.centralManager.scanForPeripherals(
                withServices: [BluetoothConnectionService.serviceUUID],
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
        }
    }

    func stopScanning() {
        bluetoothQueue.async { [weak self] in
            guard let self else { return }
            self.centralManager.stopScan()
            AppLogger.shared.log("[BLE] Stopped scanning. Found \(self.discoveredPeripherals.count) peripherals", debug: SettingsService.shared.debugBluetooth)
        }
    }

    // MARK: - Node log (LOGRADIO)

    /// Switches the node-log mirror on or off for the live link. A link that comes up later
    /// reads `SettingsService.bleNodeLogEnabled` itself.
    func setNodeLog(enabled: Bool) {
        bluetoothQueue.async { [weak self] in
            self?.applyNodeLog(enabled: enabled)
        }
    }

    /// Runs on `bluetoothQueue`.
    private func applyNodeLog(enabled: Bool) {
        guard isConnected, let peripheral else { return }
        guard let characteristic = logRadioChar else {
            if enabled {
                AppLogger.shared.log("[NODE] Node log requested, but the device has no LOGRADIO characteristic", debug: true)
            }
            return
        }
        guard characteristic.isNotifying != enabled else { return }
        peripheral.setNotifyValue(enabled, for: characteristic)
    }

    /// Runs on `bluetoothQueue`. Log records never reach `onDataReceived`.
    private func handleNodeLogValue(_ data: Data, legacy: Bool) {
        guard let line = NodeLogFormatter.line(from: data) ?? (legacy ? NodeLogFormatter.plainTextLine(from: data) : nil) else {
            AppLogger.shared.log("[NODE] Unparseable log record (\(data.count) bytes)", debug: SettingsService.shared.debugBluetooth)
            return
        }
        nodeLogRecords += 1
        AppLogger.shared.log(line, debug: true)
    }

    /// Runs on `bluetoothQueue`.
    private func nodeLogNotificationChanged(_ characteristic: CBCharacteristic, error: Error?) {
        nodeLogHintTask?.cancel()
        nodeLogHintTask = nil
        if let error {
            AppLogger.shared.log("[NODE] Could not subscribe to the node log: \(error.localizedDescription)", debug: true)
            return
        }
        guard characteristic.isNotifying else {
            AppLogger.shared.log("[NODE] Node log over Bluetooth disabled", debug: true)
            return
        }
        nodeLogRecords = 0
        AppLogger.shared.log(
            "[NODE] Node log over Bluetooth enabled — the node must have 'Debug log over API' (Security config) switched on, otherwise nothing arrives",
            debug: true
        )
        nodeLogHintTask = Task { [weak self] in
            try? await Task.sleep(for: Self.nodeLogSilenceHint)
            guard !Task.isCancelled, let self else { return }
            self.bluetoothQueue.async {
                guard self.isConnected, self.logRadioChar?.isNotifying == true, self.nodeLogRecords == 0 else { return }
                AppLogger.shared.log(
                    "[NODE] No log record in 45 s — check Security → 'Debug log over API' on the node "
                        + "(the firmware also pauses this log while it sends the config)",
                    debug: true
                )
            }
        }
    }

    /// True once the central is powered on, false after `timeout`. A scan started before that
    /// silently does nothing.
    func waitUntilPoweredOn(timeout: Duration) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while true {
            if await centralState() == .poweredOn { return true }
            if clock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private func centralState() async -> CBManagerState {
        await withCheckedContinuation { cont in
            bluetoothQueue.async { [weak self] in
                cont.resume(returning: self?.centralManager.state ?? .unknown)
            }
        }
    }

    // MARK: - Private

    private func startConnectTimeout() {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard let self, !Task.isCancelled else { return }
            self.bluetoothQueue.async {
                self.centralManager.stopScan()
                self.connectTimeoutTask = nil
                if let cont = self.takeConnectContinuation() {
                    AppLogger.shared.log("[BLE] Connect timed out", debug: true)
                    cont.resume(throwing: ConnectionError.timeout)
                }
            }
        }
    }

}

// MARK: - CBCentralManagerDelegate
extension BluetoothConnectionService: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let stateName = centralStateName(central.state)
        AppLogger.shared.log("[BLE] Central manager state: \(stateName)", debug: SettingsService.shared.debugBluetooth)
        if central.state != .poweredOn {
            setConnected(false)
            takeConnectContinuation()?.resume(throwing: ConnectionError.cancelled)
            takeWriteContinuation()?.resume(throwing: ConnectionError.cancelled)
            takeReadContinuation()?.resume(throwing: ConnectionError.cancelled)
            cancelOperationWaiters()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = peripheral.name ?? "Unknown"
        let uuid = peripheral.identifier

        // Update known peripherals map (used for direct UUID-connect)
        knownPeripherals[uuid] = peripheral

        // Notify observers (e.g. AppCoordinator's scan UI)
        onPeripheralDiscovered?(peripheral, RSSI)

        // Check if this is our connection target:
        // 1. Match by UUID (stable across sessions)
        // 2. Only without a UUID: match by the exact name (legacy)
        let targetUUID = UUID(uuidString: targetDeviceAddress)
        let isUUIDMatch = targetUUID != nil && targetUUID == uuid
        let isNameMatch = targetUUID == nil && !targetDeviceName.isEmpty
            && name.lowercased() == targetDeviceName.lowercased()

        if hasConnectContinuation && (isUUIDMatch || isNameMatch) {
            AppLogger.shared.log("[BLE] Found target device: \(name) (RSSI: \(RSSI))", debug: SettingsService.shared.debugBluetooth)
            connectDiscoveryRssi = RSSI.intValue
            centralManager.stopScan()
            self.peripheral = peripheral
            peripheral.delegate = self
            centralManager.connect(peripheral, options: nil)
        }

        // Collect for scan list (avoid duplicates)
        if !discoveredPeripherals.contains(where: { $0.peripheral.identifier == uuid }) {
            discoveredPeripherals.append((peripheral, RSSI))
            AppLogger.shared.log("[BLE] Discovered: \(name) (RSSI: \(RSSI))", debug: SettingsService.shared.debugBluetooth)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let name = peripheral.name ?? "Unknown"
        AppLogger.shared.log("[BLE] Connected to: \(name)", debug: SettingsService.shared.debugBluetooth)
        requestedDisconnects.remove(peripheral.identifier)
        guard self.peripheral === peripheral, hasConnectContinuation else {
            // Nobody waits for this connection any more (timeout or cancel).
            central.cancelPeripheralConnection(peripheral)
            return
        }
        serviceDiscoveryRetried = false
        peripheral.discoverServices([BluetoothConnectionService.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let name = peripheral.name ?? "Unknown"
        AppLogger.shared.log("[BLE] Failed to connect to \(name): \(error?.localizedDescription ?? "unknown error")", debug: true)
        takeConnectContinuation()?.resume(throwing: error ?? ConnectionError.cancelled)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let name = peripheral.name ?? "Unknown"
        if let error {
            AppLogger.shared.log("[BLE] Disconnected from \(name) with error: \(error.localizedDescription)", debug: true)
        } else {
            AppLogger.shared.log("[BLE] Disconnected from \(name)", debug: SettingsService.shared.debugBluetooth)
        }
        // The answer to our own `disconnect()` may arrive after the next attempt has started.
        guard requestedDisconnects.remove(peripheral.identifier) == nil,
              self.peripheral === peripheral else { return }
        stopReadPump(logStats: true)
        setConnected(false)
        takeConnectContinuation()?.resume(throwing: error ?? ConnectionError.notConnected)
        takeWriteContinuation()?.resume(throwing: ConnectionError.cancelled)
        takeReadContinuation()?.resume(throwing: ConnectionError.cancelled)
        cancelOperationWaiters()
        onConnectionStateChanged?(false)
    }

    private func centralStateName(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return "poweredOn"
        case .poweredOff: return "poweredOff"
        case .resetting: return "resetting"
        case .unauthorized: return "unauthorized"
        case .unsupported: return "unsupported"
        case .unknown: return "unknown"
        @unknown default: return "unknown(\(state.rawValue))"
        }
    }
}

// MARK: - CBPeripheralDelegate
extension BluetoothConnectionService: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            AppLogger.shared.log("[BLE] Service discovery failed: \(error.localizedDescription)", debug: true)
            takeConnectContinuation()?.resume(throwing: error)
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == BluetoothConnectionService.serviceUUID })
        else {
            // A stale GATT cache (e.g. after a firmware update) can hide the
            // service on the first pass — ask once more before giving up.
            if !serviceDiscoveryRetried {
                serviceDiscoveryRetried = true
                AppLogger.shared.log("[BLE] Meshtastic service not found — retrying discovery", debug: true)
                peripheral.discoverServices([BluetoothConnectionService.serviceUUID])
                return
            }
            AppLogger.shared.log("[BLE] Meshtastic service not found after retry")
            takeConnectContinuation()?.resume(throwing: ConnectionError.serviceNotFound)
            return
        }
        AppLogger.shared.log("[BLE] Discovered service, discovering characteristics...", debug: SettingsService.shared.debugBluetooth)
        peripheral.discoverCharacteristics([
            BluetoothConnectionService.toRadioUUID,
            BluetoothConnectionService.fromRadioUUID,
            BluetoothConnectionService.fromNumUUID,
            BluetoothConnectionService.logRadioUUID,
            BluetoothConnectionService.legacyLogRadioUUID
        ], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        let ids = invalidatedServices.map(\.uuid.uuidString).joined(separator: ", ")
        AppLogger.shared.log("[BLE] Services modified (invalidated: \(ids)) — re-discovering", debug: true)
        peripheral.discoverServices([BluetoothConnectionService.serviceUUID])
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            AppLogger.shared.log("[BLE] Characteristic discovery failed: \(error.localizedDescription)", debug: true)
            takeConnectContinuation()?.resume(throwing: error)
            return
        }

        var foundChars: [String] = []
        var logRadio: CBCharacteristic?
        var legacyLogRadio: CBCharacteristic?
        for char in service.characteristics ?? [] {
            switch char.uuid {
            case BluetoothConnectionService.toRadioUUID:
                toRadioChar = char
                foundChars.append("toRadio")
            case BluetoothConnectionService.fromRadioUUID:
                fromRadioChar = char
                foundChars.append("fromRadio")
            case BluetoothConnectionService.fromNumUUID:
                fromNumChar = char
                foundChars.append("fromNum")
            case BluetoothConnectionService.logRadioUUID:
                logRadio = char
                foundChars.append("logRadio")
            case BluetoothConnectionService.legacyLogRadioUUID:
                legacyLogRadio = char
                foundChars.append("logRadio (legacy)")
            default: break
            }
        }
        // Optional: firmware without it connects as before.
        logRadioChar = logRadio ?? legacyLogRadio
        AppLogger.shared.log("[BLE] Found characteristics: \(foundChars.joined(separator: ", "))", debug: SettingsService.shared.debugBluetooth)

        // Subscribe to FromNum notifications; the result arrives in didUpdateNotificationStateFor.
        if let fn = fromNumChar {
            peripheral.setNotifyValue(true, for: fn)
            AppLogger.shared.log("[BLE] Subscribing to fromNum notifications", debug: SettingsService.shared.debugBluetooth)
        }

        guard toRadioChar != nil, fromRadioChar != nil else {
            AppLogger.shared.log("[BLE] Missing required characteristics (toRadio/fromRadio)", debug: true)
            takeConnectContinuation()?.resume(throwing: ConnectionError.cancelled)
            return
        }

        setConnected(true)
        onConnectionStateChanged?(true)
        // Polls every 250 ms until the FROMNUM subscription is confirmed.
        startReadPump(for: peripheral)
        if fromNumChar == nil {
            AppLogger.shared.log("[BLE] FROMNUM characteristic missing — polling every 250 ms")
        }
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        takeConnectContinuation()?.resume()
        if SettingsService.shared.bleNodeLogEnabled {
            applyNodeLog(enabled: true)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            AppLogger.shared.log("[BLE] Characteristic update error: \(error.localizedDescription)", debug: true)
            if characteristic.uuid == BluetoothConnectionService.fromRadioUUID {
                takeReadContinuation()?.resume(throwing: error)
            }
            return
        }

        if characteristic.uuid == BluetoothConnectionService.logRadioUUID
            || characteristic.uuid == BluetoothConnectionService.legacyLogRadioUUID {
            handleNodeLogValue(
                characteristic.value ?? Data(),
                legacy: characteristic.uuid == BluetoothConnectionService.legacyLogRadioUUID
            )
            return
        }

        if characteristic.uuid == BluetoothConnectionService.fromNumUUID {
            // fromNum notification: new data is available
            linkStats.countNotify()
            signalReadPump(.notify)
            return
        }

        guard characteristic.uuid == BluetoothConnectionService.fromRadioUUID else { return }
        let data = characteristic.value ?? Data()

        if let cont = takeReadContinuation() {
            cont.resume(returning: data)
        } else if !data.isEmpty {
            // Defensive fallback for unsolicited FromRadio notifications.
            AppLogger.shared.log("[BLE] Received unsolicited \(data.count)-byte packet", debug: SettingsService.shared.debugBluetooth)
            onDataReceived?(data)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil, peripheral === self.peripheral else { return }
        let value = RSSI.intValue
        guard value < 0 else { return }  // 127 = not available
        rssiLock.withLock { liveRssi = value }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == BluetoothConnectionService.toRadioUUID else { return }
        if let cont = takeWriteContinuation() {
            if let error {
                AppLogger.shared.log("[BLE] Write error: \(error.localizedDescription)", debug: true)
                cont.resume(throwing: error)
            } else {
                AppLogger.shared.log("[BLE] Write completed successfully", debug: SettingsService.shared.debugBluetooth)
                cont.resume()
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            AppLogger.shared.log("[BLE] Notification state update error: \(error.localizedDescription)", debug: true)
        } else {
            let state = characteristic.isNotifying ? "enabled" : "disabled"
            AppLogger.shared.log("[BLE] Notifications \(state) for \(characteristic.uuid.uuidString)", debug: SettingsService.shared.debugBluetooth)
        }

        if characteristic.uuid == BluetoothConnectionService.logRadioUUID
            || characteristic.uuid == BluetoothConnectionService.legacyLogRadioUUID {
            nodeLogNotificationChanged(characteristic, error: error)
            return
        }
        guard characteristic.uuid == BluetoothConnectionService.fromNumUUID else { return }
        if error == nil, characteristic.isNotifying {
            setReadPumpNotifying(true)
            AppLogger.shared.log("[BLE] FROMNUM notifications on — safety poll every 1.5 s")
        } else {
            setReadPumpNotifying(false)
            let reason = error?.localizedDescription ?? "not notifying"
            AppLogger.shared.log("[BLE] FROMNUM subscription failed (\(reason)) — falling back to polling every 250 ms")
        }
    }
}
