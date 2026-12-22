import AppKit
import CoreBluetooth
import CoreData
import Foundation
import SwiftUI

/// Coordinates the connection lifecycle and wires together the app state
/// and protocol service with the active connection service.
@Observable
@MainActor
final class AppCoordinator {
    let appState: AppState
    let router: Router
    let protocol_: MeshtasticProtocolService
    /// Banner under the connection status: device notices, refused requests.
    let deviceNotices = DeviceNoticeCenter()
    let persistenceController: PersistenceController
    let coreDataStore: MeshCoreDataStore
    let backgroundContext: NSManagedObjectContext
    @ObservationIgnored let virtualNodeService = VirtualNodeService()
    @ObservationIgnored let mqttProxyService = MqttProxyService()
    /// Scheduled telemetry requests; runs only while the radio link is ready.
    @ObservationIgnored let telemetryPolling = TelemetryPollingService()
    private var activeConnection: (any ConnectionService)?

    private(set) var virtualNodeClients: [VirtualNodeService.ClientInfo] = []
    private(set) var virtualNodeError: String?
    private(set) var mqttProxyState: MqttProxyService.State = .stopped
    private var latestMqttConfiguration: Meshtastic_ModuleConfig.MQTTConfig?

    // Persistent BLE service for scanning + connecting
    private let bleService: BluetoothConnectionService = BluetoothConnectionService()
    /// BLE devices discovered during the last scan (updated on MainActor)
    private(set) var discoveredBLEDevices: [DiscoveredBLEDevice] = []

    // Exposed for the serial connection port refresh
    var availableSerialPorts: [String] = []

    // MARK: - Reconnection state

    /// Whether auto-reconnect is enabled (user-configurable)
    var autoReconnectEnabled: Bool = true

    /// The last connection target, stored so we can reconnect to the same device
    private var lastConnectionType: ConnectionType?
    private var lastConnectionParameters: ConnectionParameters?

    /// True when the user explicitly called disconnect — suppresses reconnect
    private var userRequestedDisconnect: Bool = false

    /// Current reconnect attempt count (reset on successful connect)
    private var reconnectAttempt: Int = 0

    /// Active reconnect task (cancelled on explicit disconnect or successful connect)
    private var reconnectTask: Task<Void, Never>?

    /// Active protocol initialization task (cancelled on disconnect/reconnect)
    private var protocolInitializationTask: Task<Void, Never>?

    /// Bumped on every connect attempt and unexpected disconnect, so work that awaited
    /// across a link change (e.g. the link-stale teardown) can tell it is outdated.
    private var connectionSession: UInt64 = 0
    /// The session whose transport was fully connected. A failed attempt is reported by
    /// `connect` throwing, so its "disconnected" callback must not start a reconnect as well.
    private var establishedSession: UInt64?
    /// Counts `connect` and `disconnect` calls, so that an outdated `connect` can stop.
    private var connectRequest: UInt64 = 0

    /// New numbers of renumbered device favourites; `set_favorite` is sent once the link
    /// is ready (a device write triggered by a passive packet must not run mid-handshake).
    private var pendingFavoriteNodes: Set<UInt32> = []

    /// When true, the next disconnect is expected (e.g. firmware TCP reset after channel write)
    /// and should trigger an immediate reconnect without error UI.
    private var expectingDisconnect: Bool = false
    private var expectedDisconnectTimeoutTask: Task<Void, Never>?
    private var pendingLocalNodeDatabaseReset: Bool = false
    /// Drops the link once our node has restarted (`reconnectAfterExpectedRestart`). Separate
    /// from `expectingDisconnect`: reading a config back can succeed before the node restarts.
    @ObservationIgnored private var expectedRestartTask: Task<Void, Never>?
    /// Extra wait after the announced restart, so that it has really begun.
    private static let restartGraceSeconds = 2
    /// Set by the first `autoConnectIfEnabled()` call of this app run.
    private var autoConnectAttempted = false

    /// True while the firmware assistant drives the device (OTA request, loader, bootloader drive).
    /// Suppresses auto-reconnect and the link watchdog; cleared by `endFirmwareUpdate()` or
    /// `reconnectAfterFirmwareUpdate(type:parameters:)`.
    private(set) var firmwareUpdateInProgress = false

    /// Receives every `ClientNotification` text while set (the firmware answers `ota_request` this way).
    @ObservationIgnored var firmwareClientNotificationHandler: ((String) -> Void)?

    /// Node of the session that dropped: the automatic reconnect asks this node for config only
    /// and keeps the node list. Nil = full download (user connect, after a reset or restore).
    private var reconnectExpectedNode: UInt32?
    /// Set before an admin action or restore that changes the device's NodeDB or config wholesale;
    /// the next automatic reconnect then downloads everything.
    private var nextReconnectNeedsFullDownload = false
    /// Unexpected Bluetooth drops inside `ReconnectBackoff.dropWindow` (lengthen the first wait).
    private var recentBleDrops: [Date] = []
    /// Link memory restored on connect, kept for nodes inserted later in the session.
    @ObservationIgnored private var linkEvidence: [UInt32: NodeLinkEvidence] = [:]
    private let coreDataMigrationVersionKey = "coreDataMigrationVersion"
    private let coreDataMigrationDateKey = "coreDataMigrationDate"
    private let currentCoreDataMigrationVersion = 2

    init(persistenceController: PersistenceController = .shared) {
        self.persistenceController = persistenceController
        self.coreDataStore = MeshCoreDataStore(
            persistenceController: persistenceController,
            isMessageHistoryEnabled: { SettingsService.shared.messageHistoryEnabled }
        )
        self.backgroundContext = persistenceController.newBackgroundContext()
        appState = AppState()
        router = Router()
        router.appState = appState
        protocol_ = MeshtasticProtocolService()
        protocol_.appState = appState
        protocol_.coreDataStore = coreDataStore
        let messageStore = coreDataStore
        appState.onMessageMutation = { message, context in
            messageStore.replaceReactions(for: message, context: context)
        }
        appState.onProtocolReadyChanged = { [weak self] isReady in
            // The reception rate only counts time in which the client was listening.
            TelemetryDatabaseService.shared.setListeningSince(isReady ? Date() : nil)
            guard isReady, let position = self?.appState.effectiveOwnCoordinate() else { return }
            TelemetryDatabaseService.shared.setAnalysisLocation(
                latitude: position.latitude, longitude: position.longitude
            )
        }
        appState.onNodeInserted = { [weak self] node in
            self?.applyLinkEvidence(to: node)
        }

        let virtualNodeService = self.virtualNodeService
        protocol_.onFromRadioPayloadReceived = { payload in
            Task {
                try? await virtualNodeService.ingestPhysicalPayload(payload)
            }
        }
        // Our own texts and reactions, so phones on the Virtual Node see them too.
        protocol_.onLocalPacketSent = { packet in
            Task {
                await virtualNodeService.broadcastLocalEcho(packet)
            }
        }
        let mqttProxyService = self.mqttProxyService
        protocol_.onMqttProxyMessageReceived = { message in
            Task { await mqttProxyService.ingestRadioMessage(message) }
        }
        protocol_.onMqttConfigurationReceived = { [weak self] configuration in
            Task { @MainActor in
                await self?.applyMqttConfiguration(configuration)
            }
        }
        protocol_.onLinkStale = { [weak self] in
            self?.handleLinkStale()
        }
        protocol_.onLocalRestartExpected = { [weak self] seconds in
            self?.reconnectAfterExpectedRestart(in: seconds)
        }
        protocol_.onClientNotification = { [weak self] note in
            guard let self else { return }
            // The key verification dialog takes its handshake steps first; the interceptor
            // below keeps them out of the banner, the firmware assistant still gets every text.
            self.routeKeyVerificationNotice(note)
            Self.fanOutClientNotification(
                note,
                firmware: self.firmwareClientNotificationHandler,
                notices: self.deviceNotices
            )
        }
        deviceNotices.interceptor = { note in
            MeshtasticProtocolService.isDeviceNoticeHandledByKeyVerification(note)
        }
        protocol_.onRequestRefused = { [weak self] destination, kind, error in
            self?.showRequestRefused(destination: destination, kind: kind, error: error)
        }
        protocol_.onNodeRenumbered = { [weak self] event in
            self?.handleNodeRenumbered(event)
        }
        protocol_.onWaypointReceived = { waypoint in
            Self.updateStoredWaypoints { try await $0.upsert(waypoint) }
        }
        protocol_.onWaypointRemoved = { id in
            Self.updateStoredWaypoints { try await $0.delete(id: id) }
        }
        protocol_.onChannelsChanged = { [weak self] in
            Task { @MainActor in
                guard let self, let configuration = self.latestMqttConfiguration else { return }
                await self.applyMqttConfiguration(configuration)
            }
        }
        protocol_.onRetiredFavorite = { [weak self] nodeId in
            self?.queueFavorite(nodeId)
        }

        Task { @MainActor [weak self] in
            await self?.configureAuxiliaryServiceHandlers()
        }

        AppLogger.shared.log("[Coordinator] Persistence initialized", debug: true)

        // Listen for debug log notifications (lives for app lifetime, no cleanup needed)
        NotificationCenter.default.addObserver(
            forName: .appLogLine, object: nil, queue: .main
        ) { [weak self] note in
            guard let line = note.userInfo?["line"] as? String else { return }
            // Capture 'self' as a let constant before crossing the Sendable boundary
            let coordinator = self
            Task { @MainActor in
                coordinator?.appState.appendDebugLine(line)
            }
        }

        refreshSerialPorts()

        // Run startup maintenance tasks
        Task.detached { [coreDataStore] in
            // Migrate node color/note from UserDefaults to CoreData
            coreDataStore.migrateNodeCustomizationsFromUserDefaults()
            // Clean up stale nodes
            coreDataStore.clearStaleNodes()
            // Trim old messages
            coreDataStore.trimOldMessages()
            if SettingsService.shared.messageHistoryEnabled {
                let retention = MessageHistoryRetention(
                    rawValue: SettingsService.shared.messageRetentionDays
                ) ?? .ninetyDays
                coreDataStore.enforceMessageRetention(retention)
            }
        }
    }

    // MARK: - Virtual Node / MQTT Proxy

    private static func updateStoredWaypoints(
        _ change: @escaping @Sendable (WaypointPersistenceService) async throws -> Void
    ) {
        Task {
            do {
                try await change(.shared)
            } catch {
                AppLogger.shared.log("[Waypoint] Saving failed: \(error.localizedDescription)")
            }
        }
    }

    private func configureAuxiliaryServiceHandlers() async {
        await virtualNodeService.setPhysicalFrameHandler { [weak self] frame in
            guard let self else { throw AuxiliaryServiceError.physicalNodeUnavailable }
            try await self.forwardVirtualNodeFrame(frame)
        }
        await virtualNodeService.setLocalPacketHandler { [weak self] payload in
            await self?.consumeVirtualNodePacket(payload)
        }
        await virtualNodeService.setEventHandler { [weak self] event in
            await self?.handleVirtualNodeEvent(event)
        }

        await mqttProxyService.setRadioMessageHandler { [weak self] message in
            guard let self else { return }
            _ = await self.protocol_.sendMqttProxyMessage(message)
        }
        await mqttProxyService.setStateHandler { [weak self] state in
            await self?.setMqttProxyState(state)
        }
    }

    func applyAuxiliaryServiceSettings() async {
        let settings = SettingsService.shared
        let configuration = VirtualNodeService.Configuration(
            port: UInt16(clamping: settings.virtualNodePort),
            blockAdminCommands: KioskState.shared.effectiveVirtualNodeBlockAdmin
        )
        await virtualNodeService.setBlockAdminCommands(configuration.blockAdminCommands)

        if settings.virtualNodeEnabled, activeConnection?.isConnected == true {
            let currentConfiguration = await virtualNodeService.currentConfiguration()
            if await virtualNodeService.isRunning, currentConfiguration != configuration {
                await virtualNodeService.stop()
            }
            do {
                try await virtualNodeService.start(configuration: configuration)
                virtualNodeError = nil
                virtualNodeClients = await virtualNodeService.connectedClients()
            } catch {
                virtualNodeError = error.localizedDescription
                AppLogger.shared.log("[VirtualNode] \(error.localizedDescription)")
            }
        } else {
            await virtualNodeService.stop()
            virtualNodeClients = []
            virtualNodeError = nil
        }

        if let latestMqttConfiguration {
            await applyMqttConfiguration(latestMqttConfiguration)
        } else if activeConnection?.isConnected != true {
            await mqttProxyService.stop()
        }
    }

    private func applyMqttConfiguration(_ configuration: Meshtastic_ModuleConfig.MQTTConfig) async {
        latestMqttConfiguration = configuration
        guard activeConnection?.isConnected == true, protocol_.currentNodeId != 0 else {
            await mqttProxyService.stop()
            return
        }
        // The topics depend on the channels; the handshake applies this again when it is done.
        guard let downlinkChannels = protocol_.mqttDownlinkChannelNames else { return }

        do {
            try await mqttProxyService.start(
                mqttConfig: configuration,
                myNodeID: protocol_.currentNodeId,
                downlinkChannels: downlinkChannels
            )
        } catch {
            AppLogger.shared.log("[MQTT Proxy] \(error.localizedDescription)")
        }
    }

    private func forwardVirtualNodeFrame(_ frame: Data) async throws {
        guard let connection = activeConnection, connection.isConnected else {
            throw AuxiliaryServiceError.physicalNodeUnavailable
        }
        let outgoing = connection.type == .bluetooth
            ? try MeshtasticStreamFrameCodec.payload(from: frame)
            : frame
        try await connection.write(outgoing)
    }

    private func consumeVirtualNodePacket(_ payload: Data) {
        protocol_.onVirtualFromRadioPayload(payload)
    }

    private func handleVirtualNodeEvent(_ event: VirtualNodeService.Event) async {
        switch event {
        case .clientConnected, .clientDisconnected:
            virtualNodeClients = await virtualNodeService.connectedClients()
        case .forwardingFailed(let message), .listenerFailed(let message):
            virtualNodeError = message
        case .started:
            virtualNodeError = nil
        case .stopped:
            virtualNodeClients = []
        case .adminCommandBlocked, .physicalQueueDroppedOldest:
            break
        }
    }

    private func setMqttProxyState(_ state: MqttProxyService.State) {
        mqttProxyState = state
    }

    // MARK: - Connect

    /// - Parameter statusMessage: shown in the toolbar while the transport connects
    ///   (e.g. "Connecting automatically to …").
    func connect(type: ConnectionType, parameters: ConnectionParameters, statusMessage: String? = nil) async {
        connectRequest &+= 1
        let request = connectRequest
        // Cancel any pending reconnect before starting a fresh connection
        cancelReconnect()
        clearExpectedSettingsWriteDisconnect()
        cancelProtocolInitialization()
        await teardownActiveConnection()
        // The user cancelled or chose another device during the teardown.
        guard connectRequest == request else { return }

        userRequestedDisconnect = false
        reconnectAttempt = 0
        reconnectExpectedNode = nil
        recentBleDrops.removeAll()
        lastConnectionType = type
        lastConnectionParameters = parameters

        await performConnect(type: type, parameters: parameters, isReconnect: false, statusMessage: statusMessage)
    }

    // MARK: - Auto-connect at launch

    /// What to connect to at launch, or nil when the setting is off or the last device is not
    /// usable: serial needs its port present, Bluetooth a stored peripheral identifier, TCP the last
    /// used address (not a favourite).
    nonisolated static func autoConnectTarget(
        settings: SettingsService,
        availablePorts: [String]
    ) -> (ConnectionType, ConnectionParameters)? {
        guard settings.autoConnectOnStart else { return nil }
        switch settings.lastConnectionType {
        case .serial:
            let port = settings.lastComPort
            guard !port.isEmpty, availablePorts.contains(port) else { return nil }
            return (.serial, .serial(portName: port))
        case .bluetooth:
            let identifier = settings.lastBluetoothDeviceIdentifier
            guard UUID(uuidString: identifier) != nil else { return nil }
            return (.bluetooth, .bluetooth(deviceAddress: identifier, deviceName: settings.lastBluetoothDeviceName))
        case .tcp:
            let host = settings.lastTcpHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard settings.hasStoredTcpHost, !host.isEmpty else { return nil }
            return (.tcp, .tcp(hostname: host, port: settings.lastTcpPort))
        }
    }

    /// Connects to the last used device once per app run when "Connect at launch" is on
    /// (Windows #99). Called from the main window's `.task`; a second window does not repeat it.
    func autoConnectIfEnabled() async {
        guard !autoConnectAttempted else { return }
        autoConnectAttempted = true
        let settings = SettingsService.shared
        guard settings.autoConnectOnStart else { return }
        guard isIdleForAutoConnect else {
            AppLogger.shared.log("[AutoConnect] already connected or connecting — skipped")
            return
        }

        refreshSerialPorts()
        guard let resolved = Self.autoConnectTarget(settings: settings, availablePorts: availableSerialPorts) else {
            switch settings.lastConnectionType {
            case .serial: AppLogger.shared.log("[AutoConnect] last serial port not present — not connecting")
            case .bluetooth: AppLogger.shared.log("[AutoConnect] no Bluetooth device stored — not connecting")
            case .tcp: AppLogger.shared.log("[AutoConnect] no TCP host stored — not connecting")
            }
            return
        }

        let (type, parameters) = resolved
        var connectParameters = parameters
        let target: String
        switch parameters {
        case .serial(let portName, _):
            target = portName
        case .tcp(let hostname, let port):
            target = TcpEndpoint(host: hostname, port: port).address
        case .bluetooth(let address, let storedName):
            let label = storedName.isEmpty ? address : storedName
            appState.protocolStatusMessage = String(localized: "Connecting automatically to \(label)…")
            guard let device = await findBluetoothDeviceForAutoConnect(address) else {
                if isIdleForAutoConnect { appState.protocolStatusMessage = nil }
                return
            }
            connectParameters = .bluetooth(deviceAddress: address, deviceName: device.name)
            target = device.name
        }

        guard isIdleForAutoConnect else { return }  // the user was faster
        AppLogger.shared.log("[AutoConnect] connecting to \(target) (\(type.rawValue))")
        await connect(
            type: type,
            parameters: connectParameters,
            statusMessage: String(localized: "Connecting automatically to \(target)…")
        )
    }

    private var isIdleForAutoConnect: Bool {
        guard activeConnection == nil else { return false }
        switch appState.connectionState {
        case .disconnected, .error: return true
        case .connecting, .connected, .reconnecting: return false
        }
    }

    /// Waits for Bluetooth to power on (a scan before that silently finds nothing), then scans up
    /// to 8 s for the stored peripheral — the plain connect path would scan 20 s and end in an error.
    private func findBluetoothDeviceForAutoConnect(_ address: String) async -> DiscoveredBLEDevice? {
        guard let identifier = UUID(uuidString: address) else { return nil }
        guard await bleService.waitUntilPoweredOn(timeout: .seconds(5)) else {
            AppLogger.shared.log("[AutoConnect] Bluetooth is not powered on — not connecting")
            return nil
        }
        guard isIdleForAutoConnect else { return nil }
        startBLEScanning()
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(8)
        var found: DiscoveredBLEDevice?
        while clock.now < deadline, isIdleForAutoConnect {
            if let device = discoveredBLEDevices.first(where: { $0.id == identifier }) {
                found = device
                break
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard isIdleForAutoConnect else { return nil }  // the user took over; leave the scan alone
        stopBLEScanning()
        if found == nil {
            AppLogger.shared.log("[AutoConnect] last Bluetooth device not found — not connecting")
        }
        return found
    }

    // MARK: - Disconnect

    func disconnect() async {
        AppLogger.shared.log("[Coordinator] User requested disconnect", debug: true)
        connectRequest &+= 1
        connectionSession &+= 1
        dropLinkEvidence()
        userRequestedDisconnect = true
        cancelReconnect()
        clearExpectedSettingsWriteDisconnect()
        cancelProtocolInitialization()
        telemetryPolling.stop()
        deviceNotices.dismiss()

        await protocol_.closeSession()
        protocol_.disconnect()
        await virtualNodeService.stop()
        await mqttProxyService.stop()
        virtualNodeClients = []
        mqttProxyState = .stopped
        activeConnection?.disconnect()
        activeConnection = nil
        protocol_.connectionService = nil
        appState.connectionState = .disconnected
        appState.protocolReady = false
        appState.protocolStatusMessage = nil
        appState.resetForDisconnect()
        pendingFavoriteNodes.removeAll()

        lastConnectionType = nil
        lastConnectionParameters = nil
        AppLogger.shared.log("[Coordinator] Disconnect complete", debug: true)
    }

    /// Firmware consumer first (unchanged behaviour), then the UI.
    static func fanOutClientNotification(
        _ note: Meshtastic_ClientNotification,
        firmware: ((String) -> Void)?,
        notices: DeviceNoticeCenter
    ) {
        firmware?(note.message)
        notices.receive(note)
    }

    // MARK: - Firmware update hooks

    /// Enters firmware-update mode before anything is sent to the device: no auto-reconnect,
    /// no heartbeat / link watchdog. Every caller must end with `endFirmwareUpdate()` or
    /// `reconnectAfterFirmwareUpdate(type:parameters:)`.
    func beginFirmwareUpdate() {
        firmwareUpdateInProgress = true
        cancelReconnect()
        protocol_.suspendLinkSupervision()
        AppLogger.shared.log("[FW] Firmware update started — auto-reconnect and link watchdog suspended")
    }

    /// Leaves firmware-update mode without reconnecting. When the link survived (OTA refused,
    /// cancelled before the link was released) heartbeat and watchdog are restarted.
    func endFirmwareUpdate() {
        firmwareClientNotificationHandler = nil
        guard firmwareUpdateInProgress else { return }
        firmwareUpdateInProgress = false
        protocol_.resumeLinkSupervision()
        AppLogger.shared.log("[FW] Firmware update ended — normal link supervision restored")
    }

    /// Like `disconnect()`, but keeps the last connection target for the reconnect afterwards and
    /// stays in firmware-update mode (no auto-reconnect while the loader / bootloader is driven).
    func disconnectForFirmwareUpdate() async -> (type: ConnectionType, parameters: ConnectionParameters)? {
        firmwareUpdateInProgress = true
        let type = lastConnectionType
        let parameters = lastConnectionParameters
        await disconnect()
        lastConnectionType = type
        lastConnectionParameters = parameters
        guard let type, let parameters else { return nil }
        return (type, parameters)
    }

    /// Clears firmware-update mode and connects again through the normal connect path.
    func reconnectAfterFirmwareUpdate(type: ConnectionType, parameters: ConnectionParameters) async {
        firmwareUpdateInProgress = false
        firmwareClientNotificationHandler = nil
        await connect(type: type, parameters: parameters)
    }

    /// Last connection target, for the firmware assistant (Wi-Fi OTA host fallback, reconnect).
    var firmwareUpdateConnectionTarget: (type: ConnectionType, parameters: ConnectionParameters)? {
        guard let lastConnectionType, let lastConnectionParameters else { return nil }
        return (lastConnectionType, lastConnectionParameters)
    }

    // MARK: - Direct message routing

    /// Single entry point for "Send DM" / opening a conversation. Inline style:
    /// switches to the Messages tab and selects the conversation in its sidebar;
    /// window style: opens the DM window on that conversation.
    func openDirectMessage(nodeId: UInt32, openWindow: OpenWindowAction) {
        // Opening a chat on purpose shows it again (Windows `UnhideDmSidebar`).
        SettingsService.shared.unhideDirectMessageChat(nodeId)
        appState.ensureDMConversation(for: nodeId)
        if SettingsService.shared.dmStyleIsInline {
            appState.selectedTab = .messages
            appState.messagesSidebarRequest = .directMessage(nodeId)
        } else {
            appState.dmTargetNodeId = nodeId
            openWindow(id: "dm")
        }
    }

    /// Opens the channel or conversation holding a quoted message and asks its list to
    /// scroll there. A request no list picks up expires after a few seconds.
    func showQuotedMessage(_ target: QuoteJump.Target, openWindow: OpenWindowAction) {
        let messageId: UUID
        switch target {
        case .sameList:
            return
        case .channel(let index, let id):
            messageId = id
            appState.messageJumpRequest = id
            appState.selectedTab = .messages
            appState.selectedChannelIndex = index
            appState.messagesSidebarRequest = .channel(index)
        case .allChannels(let id):
            messageId = id
            appState.messageJumpRequest = id
            appState.selectedTab = .messages
            appState.messagesSidebarRequest = .allChannels
        case .directMessage(let partner, let id):
            messageId = id
            appState.messageJumpRequest = id
            openDirectMessage(nodeId: partner, openWindow: openWindow)
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if self?.appState.messageJumpRequest == messageId { self?.appState.messageJumpRequest = nil }
        }
    }

    // MARK: - Send messages

    func sendMessage(_ text: String, toChannelIndex: Int = 0, replyToPacketId: UInt32? = nil) async {
        await protocol_.sendTextMessage(
            text,
            channelIndex: toChannelIndex,
            replyToPacketId: replyToPacketId
        )
    }

    func sendDirectMessage(_ text: String, toNodeId: UInt32, replyToPacketId: UInt32? = nil) async {
        await protocol_.sendTextMessage(
            text,
            toNodeId: toNodeId,
            channelIndex: 0,
            replyToPacketId: replyToPacketId
        )
    }

    func sendSOSAlert(customText: String? = nil) async {
        await protocol_.sendSOSAlert(customText)
    }

    func sendEmojiReaction(_ emoji: String, toPacketId: UInt32, toNodeId: UInt32 = 0xFFFFFFFF, channelIndex: Int = 0) async {
        await protocol_.sendEmojiReaction(emoji, toPacketId: toPacketId, toNodeId: toNodeId, channelIndex: channelIndex)
    }

    func sendTraceroute(to nodeId: UInt32, rfOnly: Bool = false) async -> Bool {
        await protocol_.sendTraceroute(to: nodeId, rfOnly: rfOnly)
    }

    var tracerouteResults: [TracerouteResult] {
        protocol_.tracerouteResults
    }

    func updateOwner(shortName: String, longName: String) async {
        await protocol_.setOwner(shortName: shortName, longName: longName)
    }

    @discardableResult
    func setFavorite(
        _ isFavorite: Bool,
        nodeId: UInt32,
        on target: AdminTarget
    ) async throws -> AdminWriteOutcome {
        try await protocol_.setFavorite(
            isFavorite,
            nodeId: nodeId,
            on: target,
            timeout: .seconds(SettingsService.shared.remoteAdminTimeoutSeconds)
        )
    }

    // MARK: - Node management

    /// Node waiting for the "Delete from Node DB" confirmation (dialog in `MainView`).
    var pendingNodeRemoval: NodeInfo?

    /// Deletes `node` from the radio's NodeDB and reports the result as a notice.
    func removeNode(_ node: NodeInfo) async {
        let name = node.name
        let removed = await protocol_.removeNodeFromDevice(node.id)
        deviceNotices.show(
            severity: removed ? .info : .warning,
            title: String(localized: "Node DB"),
            text: removed
                ? String(localized: "\(name) deleted from the node DB")
                : String(localized: "\(name) could not be deleted from the node DB")
        )
    }

    /// Ignores `node` on the radio, or stops ignoring it, and reports the result as a notice.
    func setNodeIgnored(_ node: NodeInfo, ignored: Bool) async {
        let name = node.name
        let changed = await protocol_.setNodeIgnored(ignored, nodeId: node.id)
        let text: String
        if !changed {
            text = String(localized: "Sending to the device failed.")
        } else if ignored {
            text = String(localized: "\(name) is now ignored")
        } else {
            text = String(localized: "\(name) is no longer ignored")
        }
        deviceNotices.show(severity: changed ? .info : .warning, title: String(localized: "Node DB"), text: text)
    }

    /// Runs a node-management action from a context menu (lists and maps).
    func performNodeManagement(_ action: NodeManagementMenuAction, on node: NodeInfo) {
        switch action {
        case .remove:
            pendingNodeRemoval = node
        case .toggleIgnore:
            Task { await setNodeIgnored(node, ignored: !node.isIgnored) }
        case .verifyKey:
            startKeyVerification(for: node)
        }
    }

    // MARK: - Key verification

    /// The single key verification (the device has one session slot); shown in the
    /// "Verify Key" window. A finished session stays until the next one replaces it.
    private(set) var keyVerification: KeyVerificationSession?
    /// Bumped whenever the "Verify Key" window has to be opened or brought to the front.
    private(set) var keyVerificationWindowRequest = 0

    /// "Verify Key…" on a node: starts a verification, or brings an open one to the front.
    func startKeyVerification(for node: NodeInfo) {
        guard appState.protocolReady else {
            deviceNotices.show(
                severity: .warning,
                title: String(localized: "Verify Key"),
                text: String(localized: "Not connected – key verification needs a device connection")
            )
            return
        }
        guard !node.isOwnNode, node.id != protocol_.currentNodeId else { return }
        if let open = keyVerification, !open.isFinished {
            keyVerificationWindowRequest &+= 1
            return
        }
        let session = makeKeyVerificationSession(remoteId: node.id, remoteName: node.name)
        keyVerification = session
        keyVerificationWindowRequest &+= 1
        Task { await session.start() }
    }

    /// Hands a handshake notice to the open session, or opens a responder session when
    /// another node (or the user on the device) started one. Other notices pass untouched.
    func routeKeyVerificationNotice(_ note: Meshtastic_ClientNotification) {
        guard let event = MeshtasticProtocolService.keyVerificationEvent(from: note) else { return }
        if keyVerification?.isFinished ?? true {
            // Nothing waits for "unavailable": it stays an ordinary device notice.
            guard event.step != .unavailable else { return }
            let name = event.remoteName.trimmingCharacters(in: .whitespacesAndNewlines)
            keyVerification = makeKeyVerificationSession(remoteId: 0, remoteName: name.isEmpty ? "?" : event.remoteName)
            keyVerificationWindowRequest &+= 1
            if NSApp?.isActive == false {
                NSApp?.requestUserAttention(.informationalRequest)
            }
        }
        keyVerification?.handle(event)
    }

    private func makeKeyVerificationSession(remoteId: UInt32, remoteName: String) -> KeyVerificationSession {
        let session = KeyVerificationSession(driver: protocol_, remoteId: remoteId, remoteName: remoteName)
        session.onVerified = { [weak self] nodeId, name in
            self?.markKeyVerified(nodeId: nodeId, longName: name)
        }
        return session
    }

    /// Shows the node as verified right away; the device delivers the flag with its next
    /// NodeDB. Without a node number (another node started it) the long name decides, and
    /// only when exactly one node carries it.
    func markKeyVerified(nodeId: UInt32, longName: String) {
        let node: NodeInfo?
        if nodeId != 0 {
            node = appState.node(forId: nodeId)
        } else {
            let matches = appState.nodes.values.filter { $0.longName == longName }
            node = matches.count == 1 ? matches.first : nil
        }
        node?.isKeyManuallyVerified = true
    }

    // MARK: - Device Configuration

    func requestDeviceConfig() async throws -> MeshtasticProtocolService.DeviceConfigSnapshot {
        try await protocol_.requestAllDeviceConfigs()
    }

    func saveDeviceConfig(
        _ snapshot: MeshtasticProtocolService.DeviceConfigSnapshot,
        replacing original: MeshtasticProtocolService.DeviceConfigSnapshot
    ) async throws -> Bool {
        guard snapshot != original else { return false }

        expectSettingsWriteDisconnect()
        do {
            let didWrite = try await protocol_.saveDeviceConfigs(snapshot, replacing: original)
            guard didWrite else {
                clearExpectedSettingsWriteDisconnect()
                return false
            }

            let changedCategories = MeshtasticProtocolService.changedDeviceConfigCategories(
                snapshot,
                replacing: original
            )
            try await verifyDeviceConfig(snapshot, categories: changedCategories)
            clearExpectedSettingsWriteDisconnect()
            return true
        } catch {
            clearExpectedSettingsWriteDisconnect()
            throw error
        }
    }

    /// Full-schema configuration entry point used by the native local and
    /// remote administration views.
    func requestCompleteConfiguration(
        from target: AdminTarget = .local,
        selection: MeshConfigurationRequestSelection = .all,
        knownFirmwareVersion: String? = nil,
        progress: ((AdminConfigurationLoadProgress) -> Void)? = nil
    ) async throws -> MeshConfigurationSnapshot {
        let timeout = Duration.seconds(SettingsService.shared.remoteAdminTimeoutSeconds)
        return try await protocol_.requestCompleteConfiguration(
            from: target,
            selection: selection,
            knownFirmwareVersion: knownFirmwareVersion,
            timeout: timeout,
            progress: progress
        )
    }

    /// What the target answered to the sections of the last remote save (nil after a local save).
    var lastRemoteWriteReport: AdminWriteReport? {
        protocol_.lastRemoteWriteReport
    }

    @discardableResult
    func saveCompleteConfiguration(
        _ snapshot: MeshConfigurationSnapshot,
        replacing original: MeshConfigurationSnapshot,
        to target: AdminTarget = .local
    ) async throws -> MeshConfigurationDiff {
        let expectedDiff = MeshConfigurationDiff.between(snapshot, and: original)
        guard !expectedDiff.isEmpty else { return expectedDiff }

        if !target.isRemote { expectSettingsWriteDisconnect() }
        do {
            let timeout = Duration.seconds(SettingsService.shared.remoteAdminTimeoutSeconds)
            let writtenDiff = try await protocol_.saveCompleteConfiguration(
                snapshot,
                replacing: original,
                to: target,
                timeout: timeout
            )
            try await verifyCompleteConfiguration(
                snapshot,
                changedLabels: Set(writtenDiff.labels),
                target: target
            )
            if !target.isRemote { clearExpectedSettingsWriteDisconnect() }
            return writtenDiff
        } catch {
            if !target.isRemote { clearExpectedSettingsWriteDisconnect() }
            throw error
        }
    }

    // MARK: - Configuration backup

    func exportConfigurationBackup(
        progress: ((AdminConfigurationLoadProgress) -> Void)? = nil
    ) async throws -> ConfigBackupFile {
        let timeout = Duration.seconds(SettingsService.shared.remoteAdminTimeoutSeconds)
        return try await protocol_.exportConfigurationBackup(timeout: timeout, progress: progress)
    }

    /// Restores a backup onto the local node. The commit usually reboots the
    /// device, so the resulting disconnect is expected (cleared by its timer).
    @discardableResult
    func restoreConfigurationBackup(
        _ file: ConfigBackupFile,
        progress: ((AdminConfigurationLoadProgress) -> Void)? = nil
    ) async throws -> MeshConfigurationDiff {
        do {
            let timeout = Duration.seconds(SettingsService.shared.remoteAdminTimeoutSeconds)
            return try await protocol_.restoreConfigurationBackup(
                file,
                timeout: timeout,
                progress: progress,
                willWrite: { [weak self] in
                    self?.expectSettingsWriteDisconnect()
                    self?.nextReconnectNeedsFullDownload = true
                }
            )
        } catch {
            clearExpectedSettingsWriteDisconnect()
            throw error
        }
    }

    @discardableResult
    func performAdminAction(_ action: AdminNodeAction, on target: AdminTarget) async throws -> AdminWriteOutcome {
        let timeout = Duration.seconds(SettingsService.shared.remoteAdminTimeoutSeconds)
        let resetsLocalNodeDatabase = !target.isRemote && action.resetsNodeDatabase
        if !target.isRemote, action.expectsLocalDisconnect {
            expectSettingsWriteDisconnect()
        }
        if resetsLocalNodeDatabase {
            pendingLocalNodeDatabaseReset = true
        }
        // NodeDB, config or both are replaced on the device: the next reconnect downloads everything.
        let needsFullDownload: Bool
        switch action {
        case .resetNodeDatabase, .resetConfiguration, .factoryResetDevice:
            needsFullDownload = !target.isRemote
        case .reboot, .shutdown, .synchronizeTime, .removeFixedPosition:
            needsFullDownload = false
        }
        if needsFullDownload {
            nextReconnectNeedsFullDownload = true
        }

        do {
            let outcome = try await protocol_.performAdminAction(action, on: target, timeout: timeout)
            if resetsLocalNodeDatabase {
                resetLocalNodeDatabaseMirror()
            }
            return outcome
        } catch {
            if resetsLocalNodeDatabase {
                clearExpectedSettingsWriteDisconnect()
            }
            if needsFullDownload {
                nextReconnectNeedsFullDownload = false
            }
            throw error
        }
    }

    @discardableResult
    func applyMeshHessenQuickConfiguration(to target: AdminTarget) async throws -> MeshConfigurationDiff {
        if !target.isRemote { expectSettingsWriteDisconnect() }
        do {
            let timeout = Duration.seconds(SettingsService.shared.remoteAdminTimeoutSeconds)
            let diff = try await protocol_.applyMeshHessenQuickConfiguration(to: target, timeout: timeout)
            if !target.isRemote { clearExpectedSettingsWriteDisconnect() }
            return diff
        } catch {
            if !target.isRemote { clearExpectedSettingsWriteDisconnect() }
            throw error
        }
    }

    // MARK: - Channel management

    @discardableResult
    func addChannel(
        name: String,
        pskBase64: String,
        uplinkEnabled: Bool,
        downlinkEnabled: Bool
    ) async throws -> Bool {
        let validatedPSK = try ChannelPSKValidator.validate(pskBase64)
        guard let idx = ChannelSlotAllocator.firstFreeSecondarySlot(
            usedIndices: appState.channels.map(\.id)
        ) else {
            throw ChannelManagementError.noFreeSecondarySlot
        }
        AppLogger.shared.log("[Coordinator] Adding channel '\(name)' (index: \(idx))", debug: true)
        expectSettingsWriteDisconnect()
        let sent = await protocol_.setChannel(
            index: idx, name: name, psk: validatedPSK.data,
            isSecondary: idx > 0,
            uplinkEnabled: uplinkEnabled,
            downlinkEnabled: downlinkEnabled
        )
        guard sent else {
            clearExpectedSettingsWriteDisconnect()
            throw MeshtasticProtocolService.DeviceConfigError.writeFailed(String(localized: "Channel"))
        }
        return true
    }

    func deleteChannel(at index: Int) async {
        AppLogger.shared.log("[Coordinator] Deleting channel at index \(index)", debug: true)
        expectSettingsWriteDisconnect()
        await protocol_.deleteChannel(index: index)
    }

    func addMeshHessenChannel() async {
        AppLogger.shared.log("[Coordinator] Adding Mesh Hessen channel...", debug: true)
        expectSettingsWriteDisconnect()
        await protocol_.addMeshHessenChannel()
    }

    func cleanupDuplicateChannels() async {
        AppLogger.shared.log("[Coordinator] Cleaning up duplicate channels...", debug: true)
        expectSettingsWriteDisconnect()
        await protocol_.cleanupDuplicateChannels()
    }

    // MARK: - Connection header

    /// Transport of the current link (nil while there is none).
    var activeTransport: ConnectionType? { activeConnection?.type }

    /// Counters of the current Bluetooth link, for the header's link details.
    func bleLinkSnapshot() -> BleLinkStats.Snapshot {
        bleService.linkStats.snapshot()
    }

    /// Signal strength of the live Bluetooth link (refreshed every 10 s), nil until read.
    var bleLiveRssiDbm: Int? { bleService.liveRssiDbm }

    /// Switches the node-log mirror of a live Bluetooth link on or off; a new link reads the setting.
    func setBleNodeLog(enabled: Bool) {
        bleService.setNodeLog(enabled: enabled)
    }

    // MARK: - Serial ports

    func refreshSerialPorts() {
        availableSerialPorts = SerialConnectionService.availablePorts
        AppLogger.shared.log("[Coordinator] Refreshed serial ports: \(availableSerialPorts.count) available", debug: true)
    }

    // MARK: - Bluetooth scanning

    /// Starts a BLE device scan; results appear in `discoveredBLEDevices`.
    func startBLEScanning() {
        discoveredBLEDevices.removeAll()
        bleService.onPeripheralDiscovered = { [weak self] peripheral, rssi in
            // Capture only Sendable values before crossing the concurrency boundary
            let id   = peripheral.identifier
            let name = peripheral.name ?? String(localized: "Unknown Device")
            let rssiInt = rssi.intValue
            Task { @MainActor [weak self] in
                guard let self else { return }
                let dev = DiscoveredBLEDevice(id: id, name: name, rssi: rssiInt)
                if let idx = self.discoveredBLEDevices.firstIndex(where: { $0.id == id }) {
                    self.discoveredBLEDevices[idx].rssi = rssiInt
                } else {
                    self.discoveredBLEDevices.append(dev)
                }
            }
        }
        bleService.startScanning()
        AppLogger.shared.log("[Coordinator] BLE scan started", debug: true)
    }

    /// Stops any ongoing BLE device scan.
    func stopBLEScanning() {
        bleService.stopScanning()
        bleService.onPeripheralDiscovered = nil
        AppLogger.shared.log("[Coordinator] BLE scan stopped", debug: true)
    }

    // MARK: - Message history

    /// Loads the next older persisted page for a channel and prepends it to
    /// the live message collection without creating duplicates.
    @discardableResult
    func loadOlderChannelMessages(_ channelIndex: Int, limit: Int = 50) -> MessagePage {
        let context = MessageStorageContext.channel(channelIndex)
        let cursor = appState.channelMessages[channelIndex]?.first.map {
            MessagePageCursor(
                createdAt: $0.createdAt,
                persistenceKey: $0.persistenceKey(in: context)
            )
        }
        let page = coreDataStore.fetchChannelMessagePage(
            channelIndex: channelIndex,
            limit: limit,
            before: cursor
        )
        appState.prependChannelMessages(page.messages, channelIndex: channelIndex)
        return page
    }

    /// Loads the next older persisted page for a direct conversation.
    @discardableResult
    func loadOlderDirectMessages(for nodeId: UInt32, limit: Int = 50) -> MessagePage {
        let context = MessageStorageContext.directMessage(partnerNodeId: nodeId)
        let cursor = appState.dmConversations[nodeId]?.messages.first.map {
            MessagePageCursor(
                createdAt: $0.createdAt,
                persistenceKey: $0.persistenceKey(in: context)
            )
        }
        let page = coreDataStore.fetchDirectMessagePage(
            partnerNodeId: nodeId,
            limit: limit,
            before: cursor
        )
        appState.prependDirectMessages(page.messages, partnerNodeId: nodeId)
        return page
    }

    func searchChannelMessages(
        _ query: String,
        scope: ChannelMessageSearchScope
    ) async -> [MessageItem] {
        await coreDataStore.searchChannelMessages(query: query, scope: scope)
    }

    /// Deletes channel history from every persistence layer before returning.
    @discardableResult
    func clearChannelMessages(
        _ channelIndex: Int,
        scope: MessageHistoryDeletionScope = .all
    ) -> Int {
        let referenceDate = Date()
        if let cutoff = scope.cutoffDate(relativeTo: referenceDate) {
            appState.clearChannelMessages(channelIndex, olderThan: cutoff)
        } else {
            appState.clearChannelMessages(channelIndex)
        }
        let deleted = coreDataStore.deleteChannelMessages(
            channelIndex: channelIndex,
            scope: scope,
            relativeTo: referenceDate
        )
        let deletedLogs = scope == .all
            ? MessageLogger.shared.deleteChannelMessages(channelIndex: channelIndex)
            : 0
        AppLogger.shared.log(
            "[History] Deleted \(deleted) channel \(channelIndex) messages and \(deletedLogs) legacy log file(s)",
            debug: true
        )
        return deleted
    }

    /// Deletes direct-message history from every persistence layer before returning.
    @discardableResult
    func clearDirectMessages(
        for nodeId: UInt32,
        scope: MessageHistoryDeletionScope = .all
    ) -> Int {
        let referenceDate = Date()
        if let cutoff = scope.cutoffDate(relativeTo: referenceDate) {
            appState.clearDMMessages(for: nodeId, olderThan: cutoff)
        } else {
            appState.clearDMMessages(for: nodeId)
        }
        let deleted = coreDataStore.deleteConversationMessages(
            partnerNodeId: nodeId,
            scope: scope,
            relativeTo: referenceDate
        )
        let deletedLogs = scope == .all
            ? MessageLogger.shared.deleteDirectMessages(partnerNodeId: nodeId)
            : 0
        let formattedNodeId = String(format: "!%08x", nodeId)
        AppLogger.shared.log(
            "[History] Deleted \(deleted) direct messages for \(formattedNodeId) and \(deletedLogs) legacy log file(s)",
            debug: true
        )
        return deleted
    }

    // MARK: - Hide / delete chat

    /// Removes a DM chat from the lists only; its messages stay. A message the radio
    /// hears after now brings it back.
    func hideDirectMessageChat(_ nodeId: UInt32) {
        Self.hideDirectMessageChat(nodeId, appState: appState, store: coreDataStore, settings: SettingsService.shared)
        AppLogger.shared.log("[History] DM chat \(String(format: "!%08x", nodeId)) hidden", debug: true)
    }

    /// Testable core of `hideDirectMessageChat(_:)`. A hidden chat counts as read, so the
    /// unread badge does not point at a conversation the lists no longer show.
    static func hideDirectMessageChat(
        _ nodeId: UInt32,
        appState: AppState,
        store: MeshCoreDataStore,
        settings: SettingsService,
        now: Date = Date()
    ) {
        settings.hideDirectMessageChat(nodeId, at: now)
        if let conversation = appState.dmConversations[nodeId], conversation.hasUnread {
            conversation.hasUnread = false
            store.setConversationUnread(partnerNodeId: nodeId, hasUnread: false)
        }
        appState.dmUnreadCounts[nodeId] = nil
        appState.freshDirectMessageIds[nodeId] = nil
        if appState.activeInlineDMNodeId == nodeId { appState.activeInlineDMNodeId = nil }
    }

    /// Deletes a DM chat on this Mac (history, legacy logs, the conversation) and sets the
    /// hide gate, so a reconnect replay of the old packets cannot recreate it. The node
    /// keeps its own copy. Other conversations are left alone.
    func deleteDirectMessageChat(_ nodeId: UInt32) {
        let deleted = Self.deleteDirectMessageChat(
            nodeId,
            appState: appState,
            store: coreDataStore,
            settings: SettingsService.shared,
            logger: MessageLogger.shared
        )
        AppLogger.shared.log(
            "[History] DM chat \(String(format: "!%08x", nodeId)) deleted (\(deleted) messages)",
            debug: true
        )
    }

    /// Testable core of `deleteDirectMessageChat(_:)`; returns the number of stored messages deleted.
    @discardableResult
    static func deleteDirectMessageChat(
        _ nodeId: UInt32,
        appState: AppState,
        store: MeshCoreDataStore,
        settings: SettingsService,
        logger: MessageLogger,
        now: Date = Date()
    ) -> Int {
        let deleted = store.deleteConversationMessages(partnerNodeId: nodeId, scope: .all, relativeTo: now)
        logger.deleteDirectMessages(partnerNodeId: nodeId)
        appState.dmConversations[nodeId] = nil
        appState.dmUnreadCounts[nodeId] = nil
        appState.freshDirectMessageIds[nodeId] = nil
        if appState.activeInlineDMNodeId == nodeId { appState.activeInlineDMNodeId = nil }
        settings.hideDirectMessageChat(nodeId, at: now)
        return deleted
    }

    /// Loads previous messages from CoreData into app state.
    /// Falls back to legacy log files only when CoreData is empty.
    /// Called after protocol initialization completes so channel info is available.
    func loadMessageHistory() {
        let logger = MessageLogger.shared

        // Rotate oversized log files on launch
        logger.rotateIfNeeded()

        // One-time import of legacy file-based history into CoreData
        migrateLegacyHistoryIfNeeded(using: logger)

        // Primary: hydrate from CoreData
        let hydration = coreDataStore.hydrate(appState: appState)
        let totalHydrated = hydration.nodes + hydration.channels + hydration.channelMessages + hydration.directMessages
        if totalHydrated > 0 {
            AppLogger.shared.log("[History] CoreData hydration: nodes=\(hydration.nodes), channels=\(hydration.channels), channelMessages=\(hydration.channelMessages), dms=\(hydration.directMessages), unread=\(hydration.conversationsWithUnread)", debug: true)
        }

        // Fallback: load from log files only for channels that still have no messages
        for channel in appState.channels {
            let existing = appState.channelMessages[channel.id]?.count ?? 0
            if existing > 0 { continue }
            let history = logger.loadChannelMessages(channelIndex: channel.id, channelName: channel.name)
            if !history.isEmpty {
                for msg in history {
                    appState.appendMessage(msg)
                }
                AppLogger.shared.log("[History] Fallback: loaded \(history.count) log messages for channel \(channel.name)", debug: true)
            }
        }

        // Fallback: load DM history from log files for conversations without messages
        for dmLog in logger.discoverDMLogFiles() {
            let existing = appState.dmConversations[dmLog.nodeId]?.messages.count ?? 0
            if existing > 0 { continue }
            let history = logger.loadDirectMessages(partnerNodeId: dmLog.nodeId, partnerName: dmLog.name)
            if !history.isEmpty {
                let nodeName = appState.nodes[dmLog.nodeId]?.name ?? dmLog.name
                let colorHex = appState.nodes[dmLog.nodeId]?.colorHex ?? ""
                if appState.dmConversations[dmLog.nodeId] == nil {
                    appState.dmConversations[dmLog.nodeId] = DirectMessageConversation(
                        nodeId: dmLog.nodeId, nodeName: nodeName, colorHex: colorHex
                    )
                }
                for msg in history {
                    appState.dmConversations[dmLog.nodeId]?.messages.append(msg)
                }
                AppLogger.shared.log("[History] Fallback: loaded \(history.count) log DMs for \(nodeName)", debug: true)
            }
        }

        // Persist stale-node cleanup with own node ID now known
        if let myNodeId = appState.myNodeInfo?.nodeId {
            Task.detached { [coreDataStore] in
                coreDataStore.clearStaleNodes(ownNodeId: myNodeId)
            }
        }
    }

    private func migrateLegacyHistoryIfNeeded(using logger: MessageLogger) {
        let defaults = UserDefaults.standard
        let migratedVersion = defaults.integer(forKey: coreDataMigrationVersionKey)
        guard migratedVersion < currentCoreDataMigrationVersion else { return }

        // Version 1: Import legacy log files into CoreData
        if migratedVersion < 1 {
            var importedChannelMessages = 0
            var importedDirectMessages = 0

            for channelLog in logger.discoverChannelLogFiles() {
                let history = logger.loadChannelMessages(
                    channelIndex: channelLog.index,
                    channelName: channelLog.name,
                    limit: 5_000
                )

                for (index, message) in history.enumerated() {
                    var migrated = message
                    migrated.packetId = legacyPacketID(
                        namespace: "channel:\(channelLog.fileName):\(index)",
                        message: message
                    )
                    migrated.channelIndex = channelLog.index
                    migrated.channelName = channelLog.name
                    coreDataStore.upsertMessage(migrated, isDirect: false, partnerNodeId: nil)
                    importedChannelMessages += 1
                }
            }

            for dmLog in logger.discoverDMLogFiles() {
                let history = logger.loadDirectMessages(
                    partnerNodeId: dmLog.nodeId,
                    partnerName: dmLog.name,
                    limit: 5_000
                )

                for (index, message) in history.enumerated() {
                    var migrated = message
                    migrated.packetId = legacyPacketID(
                        namespace: "dm:\(dmLog.fileName):\(index)",
                        message: message
                    )
                    if migrated.toId == 0 {
                        migrated.toId = dmLog.nodeId
                    }
                    coreDataStore.upsertMessage(
                        migrated,
                        isDirect: true,
                        partnerNodeId: dmLog.nodeId,
                        partnerName: dmLog.name
                    )
                    importedDirectMessages += 1
                }
            }

            AppLogger.shared.log(
                "[Migration] v1: Legacy history imported: channels=\(importedChannelMessages), dms=\(importedDirectMessages)",
                debug: true
            )
        }

        // Version 2: Migrate nodeColor_* / nodeNote_* from UserDefaults → CoreData
        if migratedVersion < 2 {
            coreDataStore.migrateNodeCustomizationsFromUserDefaults()
            AppLogger.shared.log("[Migration] v2: UserDefaults node customizations migrated", debug: true)
        }

        defaults.set(currentCoreDataMigrationVersion, forKey: coreDataMigrationVersionKey)
        defaults.set(Date(), forKey: coreDataMigrationDateKey)

        AppLogger.shared.log(
            "[Migration] Completed migration to version \(currentCoreDataMigrationVersion)",
            debug: true
        )
    }

    private func legacyPacketID(namespace: String, message: MessageItem) -> UInt32 {
        let seed = "\(namespace)|\(message.time)|\(message.from)|\(message.message)|\(message.channelIndex)|\(message.channelName)"
        var hash: UInt32 = 2166136261
        for byte in seed.utf8 {
            hash ^= UInt32(byte)
            hash &*= 16777619
        }
        return hash == 0 ? 1 : hash
    }

    // MARK: - Internal: Connection with reconnect support

    /// Performs the actual connection attempt. Shared by initial connect and reconnect.
    private func performConnect(
        type: ConnectionType,
        parameters: ConnectionParameters,
        isReconnect: Bool,
        statusMessage: String? = nil
    ) async {
        connectionSession &+= 1
        let session = connectionSession
        if !isReconnect {
            appState.connectionState = .connecting
        }
        appState.protocolReady = false
        appState.protocolStatusMessage = statusMessage

        let service: any ConnectionService
        switch type {
        case .serial:
            service = SerialConnectionService()
        case .bluetooth:
            // Reuse the persistent BLE service so the already-scanned peripherals are available
            stopBLEScanning()
            service = bleService
        case .tcp:
            service = TcpConnectionService()
        }

        // Guard callbacks against stale services: after reconnect, an old service
        // could fire late and overwrite the new connection's state (race condition).
        let serviceID = ObjectIdentifier(service)

        service.onDataReceived = { [weak self] data in
            Task { @MainActor in
                guard let self, self.activeConnection.map({ ObjectIdentifier($0) }) == serviceID else { return }
                self.protocol_.onDataReceived(data)
            }
        }
        service.onConnectionStateChanged = { [weak self] connected in
            Task { @MainActor in
                guard let self, self.connectionSession == session,
                      self.activeConnection.map({ ObjectIdentifier($0) }) == serviceID else { return }
                if connected {
                    self.appState.connectionState = .connected
                    self.reconnectAttempt = 0
                } else if self.establishedSession == session {
                    // Connection dropped — trigger reconnect if appropriate
                    self.handleUnexpectedDisconnect()
                }
            }
        }

        activeConnection = service
        protocol_.connectionService = service
        let expectedNode = isReconnect ? reconnectExpectedNode : nil

        do {
            try await service.connect(parameters: parameters)
            guard connectionSession == session else {
                // Cancelled or replaced meanwhile. The shared BLE service may already be in use again.
                if activeConnection !== service, service !== bleService { service.disconnect() }
                return
            }
            guard service.isConnected else { throw ConnectionError.notConnected }
            establishedSession = session
            appState.connectionState = .connected
            appState.protocolReady = false
            appState.protocolStatusMessage = String(localized: "Initializing mesh…")
            reconnectAttempt = 0
            cancelReconnect()
            cancelProtocolInitialization()
            AppLogger.shared.log("[Coordinator] Connected via \(type.rawValue)", debug: true)
            if !isReconnect, case .tcp(let host, let port) = parameters {
                SettingsService.shared.rememberTcpHost(host, port: port)
            }

            protocolInitializationTask = Task { @MainActor [weak self] in
                guard let self else { return }

                let ready = await self.protocol_.initialize(expectingNode: expectedNode)

                // The Bluetooth service object is reused, so the session decides.
                guard self.connectionSession == session,
                      self.appState.connectionState.isConnected
                else { return }

                self.appState.protocolReady = ready
                if ready { self.flushPendingFavorites() }
                if case .tcp(let host, let port) = parameters, let own = self.appState.myNodeInfo {
                    SettingsService.shared.noteTcpNodeName(own.longName, host: host, port: port)
                }
                self.appState.protocolStatusMessage = ready
                    ? nil
                    : (self.appState.protocolStatusMessage ?? String(localized: "Connected, still syncing mesh data…"))

                if !ready {
                    AppLogger.shared.log("[Coordinator] Protocol initialization incomplete; connection stays active")
                }

                self.loadMessageHistory()
                await self.reloadLinkEvidence()
                guard self.connectionSession == session,
                      self.appState.connectionState.isConnected
                else { return }
                self.telemetryPolling.start { [weak self] type, nodeId in
                    // Background polling: a refusing or unreachable node must not raise a notice every cycle.
                    await self?.protocol_.requestNodeInfo(type, from: nodeId, reportRefusal: false) ?? false
                }
                await self.applyAuxiliaryServiceSettings()
                if SettingsService.shared.autoTimeSyncOnConnect {
                    _ = await self.protocol_.synchronizeDeviceTime()
                }
                guard self.connectionSession == session else { return }
                self.protocolInitializationTask = nil
            }
        } catch {
            // A cancelled or replaced attempt must not touch the newer connection.
            guard connectionSession == session else { return }
            // Also ends an attempt the system would keep alive (Bluetooth).
            service.disconnect()
            activeConnection = nil
            protocol_.connectionService = nil
            cancelProtocolInitialization()

            let isPermanent = (error as? ConnectionError)?.isPermanent == true

            if isPermanent {
                // Permanent failure (e.g. permission denied) — never retry, surface the error
                appState.connectionState = .error(error.localizedDescription)
                AppLogger.shared.log("[Coordinator] Permanent connection error (no retry): \(error.localizedDescription)")
            } else if isReconnect {
                // Transient reconnect attempt failed — schedule next attempt
                AppLogger.shared.log("[Coordinator] Reconnect attempt \(reconnectAttempt) failed: \(error.localizedDescription)", debug: true)
                scheduleReconnect()
            } else {
                appState.connectionState = .error(error.localizedDescription)
                AppLogger.shared.log("[Coordinator] Connection error: \(error.localizedDescription)", debug: true)
            }
        }
    }

    // MARK: - Link memory

    /// Loads what telemetry.db remembers about how each node reached us (48 h link
    /// memory, see `NodeLinkClass`) for the current own node and merges it into every
    /// known node, forward-only. Called after the message history on connect; call it
    /// again after the own node number changed (renumber, plan 037). Nodes inserted
    /// later in the session get the cached evidence through `AppState.onNodeInserted`.
    func reloadLinkEvidence() async {
        let myNodeId = appState.myNodeInfo?.nodeId ?? 0
        let session = connectionSession
        let evidence = await TelemetryDatabaseService.shared.linkEvidence(myNodeId: myNodeId)
        // The link can drop or the own node change while the query runs.
        guard connectionSession == session,
              appState.connectionState.isConnected,
              (appState.myNodeInfo?.nodeId ?? 0) == myNodeId
        else { return }
        linkEvidence = evidence
        let now = Date()
        for node in appState.nodes.values {
            evidence[node.id]?.apply(to: node, now: now)
        }
        AppLogger.shared.log("[Links] link memory loaded for \(evidence.count) node(s)", debug: true)
    }

    private func applyLinkEvidence(to node: NodeInfo) {
        linkEvidence[node.id]?.apply(to: node, now: Date())
    }

    private func dropLinkEvidence() {
        linkEvidence.removeAll()
    }

    // MARK: - Reconnection logic

    /// Called by the protocol's link watchdog when the device stopped answering
    /// although the port/socket still looks open. Tears the link down without
    /// marking it user-requested, then takes the regular auto-reconnect path.
    /// One of our own requests came back with a NAK (e.g. RATE_LIMIT_EXCEEDED
    /// for a too-early traceroute on firmware 2.8.3).
    private func showRequestRefused(destination: UInt32, kind: String, error: RoutingError) {
        let name = appState.node(forId: destination)?.name ?? String(format: "!%08x", destination)
        deviceNotices.showRequestRefused(nodeName: name, kind: kind, error: error)
    }

    // MARK: - Node renumbering

    /// A node moved to a new number (firmware 2.8). The protocol service already re-filed
    /// telemetry.db, the key store, Core Data and the node list; this moves what the
    /// coordinator side owns. Synchronous on purpose: a move recognised during the
    /// handshake is filed before `loadMessageHistory` reads the DM logs.
    private func handleNodeRenumbered(_ event: NodeRenumbered) {
        let old = event.oldId, new = event.newId
        let settings = SettingsService.shared
        settings.moveNodeSettings(from: old, to: new)
        if let node = appState.node(forId: new) {
            let colorHex = settings.colorHex(for: new)
            if !colorHex.isEmpty { node.colorHex = colorHex }
            let note = settings.note(for: new)
            if !note.isEmpty { node.note = note }
        }
        TelemetryDashboardStore.shared.remapNode(from: old, to: new)
        TelemetryAlarmService.shared.dropZoneStates(for: old)
        telemetryPolling.remapNode(from: old, to: new)
        let logFiles = MessageLogger.shared.remapDirectMessageLogs(from: old, to: new)
        Task {
            do {
                try await WaypointPersistenceService.shared.remapNode(from: old, to: new)
            } catch {
                AppLogger.shared.log("[Identity] waypoint re-filing \(old) → \(new) failed: \(error)")
            }
        }
        if event.wasFavorite, !event.isOwnNode { queueFavorite(new) }
        // Plan 040: the link memory cache was keyed by the old number.
        Task { await self.reloadLinkEvidence() }
        AppLogger.shared.log("[Identity] \(String(format: "!%08x", old)) → \(String(format: "!%08x", new)): settings, dashboards, polling, \(logFiles) DM log files re-filed")

        deviceNotices.show(
            severity: .info,
            title: String(localized: "Node renumbered"),
            text: String(localized: "\(event.name) moved from \(String(format: "!%08x", old)) to \(String(format: "!%08x", new)) (firmware 2.8 key-based number). Its history moved along.")
        )
    }

    private func queueFavorite(_ nodeId: UInt32) {
        pendingFavoriteNodes.insert(nodeId)
        if appState.protocolReady { flushPendingFavorites() }
    }

    /// Re-marks renumbered favourites on the device, once the link is ready.
    private func flushPendingFavorites() {
        guard appState.protocolReady, !pendingFavoriteNodes.isEmpty else { return }
        let nodes = pendingFavoriteNodes
        pendingFavoriteNodes.removeAll()
        Task { @MainActor [weak self] in
            guard let self else { return }
            for nodeId in nodes.sorted() where self.appState.node(forId: nodeId)?.isFavorite != true {
                let sent = await self.protocol_.setFavorite(true, nodeId: nodeId)
                AppLogger.shared.log("[Identity] favourite moved to \(String(format: "!%08x", nodeId)): \(sent ? "sent" : "not sent")")
            }
        }
    }

    private func handleLinkStale() {
        guard !userRequestedDisconnect, !firmwareUpdateInProgress, let connection = activeConnection else { return }
        let session = connectionSession
        AppLogger.shared.log("[Coordinator] Link stale on \(connection.type.rawValue) — reconnecting")
        cancelProtocolInitialization()
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Best effort (≤ 1.5 s): the device may still listen although it stopped answering.
            await self.protocol_.closeSession()
            // The transport can drop, or the user disconnect or connect again, during that wait.
            // `bleService` is shared, so the session counter tells a new BLE link from this one.
            guard !self.userRequestedDisconnect, !self.firmwareUpdateInProgress,
                  self.connectionSession == session,
                  let current = self.activeConnection, current === connection
            else { return }
            // Same teardown order as `teardownActiveConnection`. The transport's own
            // disconnect callback arrives asynchronously and is then dropped by the
            // stale-service guard in `performConnect`, because
            // `handleUnexpectedDisconnect` detaches `activeConnection` first.
            self.protocol_.disconnect()
            connection.disconnect()
            self.handleUnexpectedDisconnect()
        }
    }

    /// Our node restarts in `seconds`. Over TCP (and some USB serial chips) nobody tells us:
    /// the old link just stays silent until the watchdog gives up on it. So drop it ourselves
    /// and reconnect at once. Bluetooth reports the loss on its own.
    private func reconnectAfterExpectedRestart(in seconds: Int) {
        expectedRestartTask?.cancel()
        guard let connection = activeConnection, connection.type != .bluetooth else { return }
        let session = connectionSession
        expectedRestartTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(max(0, seconds) + Self.restartGraceSeconds))
            } catch {
                return
            }
            // A changed session means the transport noticed by itself or the user reconnected.
            guard let self, self.connectionSession == session,
                  let current = self.activeConnection, current === connection,
                  !self.userRequestedDisconnect, !self.firmwareUpdateInProgress, self.autoReconnectEnabled
            else { return }
            AppLogger.shared.log("[Coordinator] Node restarts after an admin write — reconnecting on \(connection.type.rawValue)")
            // Same teardown order as `handleLinkStale`.
            self.expectingDisconnect = true
            self.protocol_.disconnect()
            connection.disconnect()
            self.handleUnexpectedDisconnect()
        }
    }

    /// Called when the connection service reports an unexpected disconnect.
    private func handleUnexpectedDisconnect() {
        connectionSession &+= 1
        cancelProtocolInitialization()
        dropLinkEvidence()
        telemetryPolling.stop()
        guard !userRequestedDisconnect else {
            appState.connectionState = .disconnected
            appState.protocolReady = false
            appState.protocolStatusMessage = nil
            appState.resetForDisconnect()
            deviceNotices.dismiss()
            return
        }

        // Before any teardown below: which node should the reconnect find?
        if nextReconnectNeedsFullDownload || pendingLocalNodeDatabaseReset {
            reconnectExpectedNode = nil
        } else {
            reconnectExpectedNode = appState.myNodeInfo.map(\.nodeId).flatMap { $0 == 0 ? nil : $0 }
        }
        nextReconnectNeedsFullDownload = false

        // Clean up the dead connection
        activeConnection = nil
        protocol_.connectionService = nil
        Task { [virtualNodeService, mqttProxyService] in
            await virtualNodeService.stop()
            await mqttProxyService.stop()
        }
        virtualNodeClients = []
        mqttProxyState = .stopped

        if pendingLocalNodeDatabaseReset {
            resetLocalNodeDatabaseMirror()
            pendingLocalNodeDatabaseReset = false
        }

        // During a firmware update the device reboots on purpose; reconnecting would grab the
        // loader or bootloader. The assistant reconnects itself afterwards.
        guard autoReconnectEnabled,
              !firmwareUpdateInProgress,
              lastConnectionType != nil,
              lastConnectionParameters != nil
        else {
            appState.connectionState = .disconnected
            appState.protocolReady = false
            appState.protocolStatusMessage = nil
            appState.resetForDisconnect()
            return
        }

        // Settings writes can reboot the firmware — reconnect immediately.
        if expectingDisconnect {
            clearExpectedSettingsWriteDisconnect()
            AppLogger.shared.log("[Coordinator] Expected disconnect after settings write — reconnecting", debug: true)
            reconnectAttempt = 0
            scheduleReconnect(recentDrops: 0)
            return
        }

        AppLogger.shared.log("[Coordinator] Unexpected disconnect — will auto-reconnect", debug: true)
        let recentDrops = lastConnectionType == .bluetooth ? recordBleDrop() : 0
        // Don't reset nodes/channels/messages — we want to preserve state across reconnects
        scheduleReconnect(recentDrops: recentDrops)
    }

    /// Records an unexpected Bluetooth drop; returns the drops inside the window, this one included.
    private func recordBleDrop(now: Date = Date()) -> Int {
        recentBleDrops.append(now)
        recentBleDrops.removeAll { now.timeIntervalSince($0) > ReconnectBackoff.dropWindow }
        return recentBleDrops.count
    }

    private func expectSettingsWriteDisconnect() {
        expectedDisconnectTimeoutTask?.cancel()
        expectingDisconnect = true
        expectedDisconnectTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                return
            }
            guard let self, self.expectingDisconnect else { return }
            self.expectingDisconnect = false
            self.expectedDisconnectTimeoutTask = nil
            self.pendingLocalNodeDatabaseReset = false
            self.nextReconnectNeedsFullDownload = false
            AppLogger.shared.log("[Coordinator] Expected settings-write disconnect did not occur", debug: true)
        }
    }

    private func clearExpectedSettingsWriteDisconnect() {
        expectingDisconnect = false
        expectedDisconnectTimeoutTask?.cancel()
        expectedDisconnectTimeoutTask = nil
        pendingLocalNodeDatabaseReset = false
    }

    private func resetLocalNodeDatabaseMirror() {
        let resetCount = coreDataStore.resetNodeDatabaseMirror()
        appState.resetNodeDatabaseMirror()
        AppLogger.shared.log(
            "[Coordinator] Cleared local NodeDB mirror after device reset (\(resetCount) persisted nodes hidden)"
        )
    }

    private func verifyDeviceConfig(
        _ expected: MeshtasticProtocolService.DeviceConfigSnapshot,
        categories: [String]
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(60))
        var lastMismatches: [String] = []

        // Give the firmware time to apply the commit or begin its reboot.
        try await Task.sleep(for: .seconds(1))

        while clock.now < deadline {
            try Task.checkCancellation()

            guard appState.protocolReady, protocol_.connectionService?.isConnected == true else {
                try await Task.sleep(for: .milliseconds(250))
                continue
            }

            do {
                let actual = try await protocol_.requestAllDeviceConfigs(timeout: .seconds(10))
                let mismatches = MeshtasticProtocolService.mismatchedDeviceConfigCategories(
                    actual: actual,
                    expected: expected,
                    categories: categories
                )
                if mismatches.isEmpty { return }
                lastMismatches = mismatches
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A reboot can interrupt the readback. Wait for reconnection and retry.
            }

            try await Task.sleep(for: .milliseconds(500))
        }

        if !lastMismatches.isEmpty {
            throw MeshtasticProtocolService.DeviceConfigError.verificationFailed(lastMismatches)
        }
        throw MeshtasticProtocolService.DeviceConfigError.verificationTimedOut
    }

    private func verifyCompleteConfiguration(
        _ expected: MeshConfigurationSnapshot,
        changedLabels: Set<String>,
        target: AdminTarget
    ) async throws {
        guard !changedLabels.isEmpty else { return }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(60))
        var lastMismatches = changedLabels

        // A commit normally restarts the target. For remote nodes the local
        // transport remains ready; for local nodes this loop naturally waits for
        // AppCoordinator's reconnect sequence to finish.
        try await Task.sleep(for: .seconds(1))
        while clock.now < deadline {
            try Task.checkCancellation()
            guard appState.protocolReady, protocol_.connectionService?.isConnected == true else {
                try await Task.sleep(for: .milliseconds(250))
                continue
            }

            do {
                let timeout = Duration.seconds(SettingsService.shared.remoteAdminTimeoutSeconds)
                let actual = try await protocol_.requestCompleteConfiguration(from: target, timeout: timeout)
                let readbackDiff = MeshConfigurationDiff.between(actual, and: expected)
                let mismatches = Set(readbackDiff.labels).intersection(changedLabels)
                if mismatches.isEmpty { return }
                lastMismatches = mismatches
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A reboot or a renewed remote session can temporarily interrupt
                // readback. Retry until the overall verification deadline.
            }
            try await Task.sleep(for: .milliseconds(500))
        }

        if !lastMismatches.isEmpty {
            throw MeshtasticProtocolService.DeviceConfigError.verificationFailed(lastMismatches.sorted())
        }
        throw MeshtasticProtocolService.DeviceConfigError.verificationTimedOut
    }

    /// Schedules the next reconnect attempt (`ReconnectBackoff`, same pacing as Windows) and gives
    /// up after `ReconnectBackoff.maxAttempts`. `recentDrops` only affects the first attempt.
    private func scheduleReconnect(recentDrops: Int = 0) {
        guard !userRequestedDisconnect,
              autoReconnectEnabled,
              let type = lastConnectionType,
              let params = lastConnectionParameters
        else { return }
        // Never run two loops (a transport drop can arrive while a link-stale teardown waits).
        reconnectTask?.cancel()

        reconnectAttempt += 1
        guard reconnectAttempt <= ReconnectBackoff.maxAttempts else {
            giveUpReconnect()
            return
        }
        let delay = ReconnectBackoff.delay(forAttempt: reconnectAttempt, recentDrops: recentDrops)
        if reconnectAttempt == 1, delay > ReconnectBackoff.baseInitialDelay {
            AppLogger.shared.log(
                "[RECONNECT] \(recentDrops) Bluetooth drops in the last 10 min — waiting \(delay) s before the first attempt"
            )
        }

        appState.connectionState = .reconnecting(attempt: reconnectAttempt, delaySeconds: delay)
        AppLogger.shared.log(
            "[Coordinator] Reconnect attempt \(reconnectAttempt)/\(ReconnectBackoff.maxAttempts) in \(delay)s"
                + (reconnectExpectedNode != nil ? " (config only)" : ""),
            debug: true
        )

        reconnectTask = Task { [weak self, attempt = reconnectAttempt] in
            // Countdown: update the status bar every second
            for remaining in stride(from: delay, through: 1, by: -1) {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self?.appState.connectionState = .reconnecting(attempt: attempt, delaySeconds: remaining)
                }
                try? await Task.sleep(for: .seconds(1))
            }

            guard !Task.isCancelled else { return }

            await MainActor.run {
                self?.appState.connectionState = .connecting
            }

            await self?.performConnect(type: type, parameters: params, isReconnect: true)
        }
    }

    /// Ends the reconnect loop after the last attempt failed (Windows gives up the same way).
    private func giveUpReconnect() {
        AppLogger.shared.log("[RECONNECT] All reconnect attempts failed")
        reconnectTask = nil
        reconnectAttempt = 0
        reconnectExpectedNode = nil
        appState.protocolReady = false
        appState.protocolStatusMessage = nil
        appState.resetForDisconnect()
        appState.connectionState = .error(String(localized: "Reconnect failed after 15 attempts"))
    }

    /// Cancels any pending reconnect attempt.
    private func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    private func cancelProtocolInitialization() {
        protocolInitializationTask?.cancel()
        protocolInitializationTask = nil
    }

    /// Tears down the active connection without triggering reconnect.
    private func teardownActiveConnection() async {
        connectionSession &+= 1
        dropLinkEvidence()
        let wasAutoReconnect = userRequestedDisconnect
        userRequestedDisconnect = true  // Suppress reconnect during teardown
        cancelProtocolInitialization()
        telemetryPolling.stop()
        await virtualNodeService.stop()
        await mqttProxyService.stop()
        virtualNodeClients = []
        mqttProxyState = .stopped
        await protocol_.closeSession()
        protocol_.disconnect()
        activeConnection?.disconnect()
        activeConnection = nil
        protocol_.connectionService = nil
        userRequestedDisconnect = wasAutoReconnect
    }
}

private enum AuxiliaryServiceError: LocalizedError {
    case physicalNodeUnavailable

    var errorDescription: String? {
        String(localized: "No physical Meshtastic node is connected.")
    }
}
