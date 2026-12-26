import Foundation
import SwiftProtobuf

// NOTE: This file uses hand-written protobuf decoding since SwiftProtobuf generated files
// will be added when protoc-gen-swift is run against the .proto files.
// The generated files go in MeshHessen/Generated/
// Until then, manual decode stubs are provided that match the proto structure exactly.

/// Coordinates the Meshtastic framing protocol on top of any transport
/// Handles packet framing (Serial/TCP), raw protobuf (BLE), init sequence,
/// channel requests, and all incoming packet dispatch
@Observable
@MainActor
final class MeshtasticProtocolService {
    struct DeviceConfigSnapshot: Equatable {
        var device: Meshtastic_Config.DeviceConfig
        var position: Meshtastic_Config.PositionConfig
        var lora: Meshtastic_Config.LoRaConfig
        var bluetooth: Meshtastic_Config.BluetoothConfig
        var network: Meshtastic_Config.NetworkConfig
        var display: Meshtastic_Config.DisplayConfig
        var power: Meshtastic_Config.PowerConfig
        var mqtt: Meshtastic_ModuleConfig.MQTTConfig
    }

    enum DeviceConfigError: LocalizedError {
        case notConnected
        case missingSessionKey
        case requestFailed
        case invalidTarget
        case routingFailed(RoutingError)
        case adminTimedOut(String)
        case incompleteResponse([String])
        case writeFailed(String)
        case verificationFailed([String])
        case verificationTimedOut
        /// A remote write the target refused; nothing after it was sent.
        case writeRefused(section: String, error: RoutingError)
        /// Remote save: the target refused these sections; the others may have been applied.
        case writesRefused([(section: String, error: RoutingError)])

        var errorDescription: String? {
            switch self {
            case .notConnected:
                return String(localized: "The device is not connected.")
            case .missingSessionKey:
                return String(localized: "The device did not provide an admin session key.")
            case .requestFailed:
                return String(localized: "The configuration request could not be sent.")
            case .invalidTarget:
                return String(localized: "The administration target is invalid.")
            case .routingFailed(let error):
                let message = String(localized: "The node refused: \(error.describe)")
                guard let hint = error.adminHint else { return message }
                return message + "\n\n" + hint
            case .adminTimedOut(let operation):
                return String(localized: "The node did not answer the administration request: \(operation).")
            case .incompleteResponse(let categories):
                return String(
                    localized: "The device returned an incomplete configuration: \(categories.joined(separator: ", "))."
                )
            case .writeFailed(let category):
                return String(localized: "The configuration for \(category) could not be sent.")
            case .verificationFailed(let categories):
                return String(
                    localized: "The device did not retain the configuration for: \(categories.joined(separator: ", "))."
                )
            case .verificationTimedOut:
                return String(localized: "The saved configuration could not be verified after reconnecting.")
            case .writeRefused(let section, let error):
                return String(localized: "The node refused: \(section)") + "\n\n" + Self.refusalText(error)
            case .writesRefused(let refused):
                let lines = refused.map { "• \($0.section): \(Self.refusalText($0.error))" }
                return String(localized: "The node refused parts of the configuration:")
                    + "\n\n" + lines.joined(separator: "\n") + "\n\n"
                    + String(localized: "The remaining parts may have been applied – reload the values and check.")
            }
        }

        /// Plain-language reason plus the remediation that fits it (Windows `RefusalText`).
        private static func refusalText(_ error: RoutingError) -> String {
            guard let hint = error.adminHint else { return error.describe }
            return error.describe + "\n" + hint
        }
    }

    // MARK: - Singleton / State
    weak var appState: AppState?
    var coreDataStore: MeshCoreDataStore?
    private let telemetryDatabase: TelemetryDatabaseService

    var connectionService: (any ConnectionService)?
    /// Key store for the contact pushed before a DM; tests inject a temporary one.
    var nodeKeyService: NodeKeyService = .shared
    /// Per-conversation chat log files; tests inject one in a temporary directory.
    var messageLogger: MessageLogger = .shared
    /// Holds the hidden-chat gate (`hiddenDirectMessagePartners`); tests inject a separate suite.
    var chatSettings: SettingsService = .shared
    var onFromRadioPayloadReceived: ((Data) -> Void)?
    /// A stamped copy (`localEcho`) of each text or reaction we sent, after it reached
    /// the radio. The Virtual Node replays it to its clients: the firmware only echoes a
    /// client's packet to other phones when it is addressed to the node itself.
    var onLocalPacketSent: ((Meshtastic_MeshPacket) -> Void)?
    var onMqttProxyMessageReceived: ((Meshtastic_MqttClientProxyMessage) -> Void)?
    var onMqttConfigurationReceived: ((Meshtastic_ModuleConfig.MQTTConfig) -> Void)?
    /// Called once per silence period when the link watchdog declares the device link dead.
    var onLinkStale: (@MainActor () -> Void)?
    /// Called with the seconds until our own node restarts, after it accepted a write that
    /// makes it do so (`restartDelaySeconds`).
    var onLocalRestartExpected: (@MainActor (Int) -> Void)?
    /// Firmware-originated notices (`FromRadio.clientNotification`), e.g. rejected
    /// sends, duty-cycle limits or key-verification prompts.
    var onClientNotification: ((Meshtastic_ClientNotification) -> Void)?
    /// One of our own requests (traceroute, info request) was refused with a
    /// routing NAK: destination, kind, reason. Since firmware 2.8.3 a too-early
    /// request comes back as RATE_LIMIT_EXCEEDED instead of being dropped.
    var onRequestRefused: ((UInt32, String, RoutingError) -> Void)?
    /// Raw display-mirror chunks (firmware 2.8); reassembly lives in `DisplayMirrorAssembler`.
    var onDisplayFrame: ((Meshtastic_DisplayFrame) -> Void)?
    var onDisplayPalette: ((Meshtastic_DisplayPalette) -> Void)?
    /// Every decoded packet from another node after the handshake (Funk-Echo situation map).
    /// Single owner: the open scope tab. A callback, not observable state, so bursts never coalesce.
    var onPacketObserved: ((PacketObservation) -> Void)?
    /// A node moved to a new number (firmware 2.8). Raised synchronously after
    /// telemetry.db, the key store, Core Data and the node list were re-filed (may
    /// fire during the handshake); the coordinator moves what it owns.
    var onNodeRenumbered: ((NodeRenumbered) -> Void)?
    /// The device still lists a retired number as favourite (its stale row arrived after
    /// the move, e.g. on the first connection after an upgrade): the favourite belongs to
    /// the given new number.
    var onRetiredFavorite: ((UInt32) -> Void)?

    /// A waypoint arrived from the mesh; the coordinator stores it, also without an open map.
    var onWaypointReceived: ((MeshWaypoint) -> Void)?
    /// The sender deleted a waypoint (or it arrived already expired).
    var onWaypointRemoved: ((UInt32) -> Void)?
    /// The device's channel list changed outside the handshake.
    var onChannelsChanged: (() -> Void)?

    /// Waypoints and direct contacts are observable protocol state so map views can
    /// consume them without performing I/O themselves.
    private(set) var waypoints: [UInt32: MeshWaypoint] = [:]
    private(set) var directNeighborContacts: [DirectNeighborContact] = []

    /// Text packets already delivered in this session, by sender and packet id.
    @ObservationIgnored private var seenTexts = SeenTextKeys()

    var currentNodeId: UInt32 { myNodeId }

    /// Last `DeviceMetadata` of the local device in this session (nil until received).
    var deviceMetadata: Meshtastic_DeviceMetadata? { lastDeviceMetadata }

    /// The local device's display, or nil when it reports none (display-less build
    /// or firmware before 2.8). Gates the display-mirror tool.
    var displayInfo: Meshtastic_DisplayInfo? {
        guard let meta = lastDeviceMetadata, meta.hasDisplay else { return nil }
        return meta.display
    }

    /// Read-only view of the link watchdog (diagnostics and tests).
    var linkWatchdogState: LinkWatchdog { linkWatchdog }

    // MARK: - Protocol state (non-isolated mutable, protected by dataLock)
    private let dataLock = NSLock()
    private var receiveBuffer = Data()

    private var myNodeId: UInt32 = 0
    private var isInitializing = false
    /// Numbers the handshakes, so that an old one can tell it was replaced.
    @ObservationIgnored private var initializationID: UInt64 = 0
    /// Funk-Echo requests heard during the handshake, journaled when it ends.
    private var pendingRequestEchoes = RequestEchoBacklog()
    private var isDisconnecting = false
    /// `ToRadio.disconnect` already sent in this session (reset by `initialize()`).
    private var sessionCloseSent = false
    private var configComplete = false
    private var sessionPasskey = Data()
    /// When each DM recipient's contact was last pushed to our node (at most once per 10 min).
    private var localContactPushed: [UInt32: Date] = [:]
    private static let localContactPushInterval: TimeInterval = 600

    private var tempChannels = ChannelSnapshotAccumulator()
    private var isCollectingChannelSnapshot = false

    // `set_channel` / `set_owner` replace the whole object on the device, so
    // writes must start from the device's own protos (local node only).
    private var rawChannels: [Int: Meshtastic_Channel] = [:]
    /// Slots the local node has reported on this connection, disabled ones included.
    private var reportedChannelSlots: Set<Int> = []
    private var rawOwner: Meshtastic_User?

    // Positions can arrive before the sender's NodeInfo. They are buffered and
    // applied once the node becomes known instead of being dropped.
    private struct PendingPosition {
        let latitude: Double
        let longitude: Double
        let altitude: Int
        let receivedAt: Date
    }
    private static let maxPendingPositions = 500
    private static let pendingPositionLifetime: TimeInterval = 6 * 3_600
    private var pendingPositions: [UInt32: PendingPosition] = [:]

    // Late PKI decryption (plan 016): undecryptable DMs to us wait here for the
    // sender's public key; automatic NodeInfo requests are rate-limited.
    private var pendingPki = PendingPkiMessageBuffer()
    private var nodeInfoRequestThrottle = NodeInfoRequestThrottle()
    private var recentInfoRequests = RecentInfoRequestTracker()
    /// Last valid channel index (0–7) a packet from each node was decoded on.
    private var lastGoodChannel: [UInt32: UInt32] = [:]
    /// Our public key from SecurityConfig, sent in NodeInfo requests.
    private var ownSecurityPublicKey: Data?

    // Node identity (plan 037): last known names/hardware/role per node from
    // telemetry.db, so a NodeDB row without user is named again.
    private var identityCache: [UInt32: TelemetryDatabaseService.NodeIdentity] = [:]
    /// Identities learned during the handshake, written in one transaction afterwards.
    private var pendingIdentityWrites: [UInt32: TelemetryDatabaseService.NodeIdentity] = [:]
    /// Old number → where its node went (telemetry.db `node_renumber`).
    private var retiredNodes: [UInt32: TelemetryDatabaseService.NodeRenumber] = [:]

    // Device identity details that may arrive before the own NodeInfo; re-applied
    // whenever `appState.myNodeInfo` is (re)created.
    private var lastDeviceMetadata: Meshtastic_DeviceMetadata?
    private var lastPioEnv = ""
    /// Raw `MyNodeInfo` of this session, written into configuration backups.
    private var lastMyInfo: Meshtastic_MyNodeInfo?

    // Device config storage (populated by admin getConfigResponse / getModuleConfigResponse)
    enum ConfigCategory: String {
        case device, position, power, network, display, lora, bluetooth, security, session, deviceUI
    }
    var receivedConfigs: [ConfigCategory: Meshtastic_Config] = [:]
    var receivedModuleConfigs: [String: Meshtastic_ModuleConfig] = [:]

    /// Modem preset of the local node; nil before the LoRa config arrived or when the
    /// node uses custom modem parameters instead of a preset.
    var currentModemPreset: Meshtastic_Config.LoRaConfig.ModemPreset? {
        guard let lora = receivedConfigs[.lora]?.lora, lora.usePreset else { return nil }
        return lora.modemPreset
    }

    private struct AdminResponseRecord {
        let sequence: UInt64
        let sourceNodeID: UInt32
        let requestID: UInt32
        let message: Meshtastic_AdminMessage
    }

    private var adminResponseSequence: UInt64 = 0
    private var adminResponses: [AdminResponseRecord] = []
    private var adminRoutingTracker = AdminRoutingFailureTracker()
    private var remoteSessionPasskeys: [UInt32: Data] = [:]
    private var remoteSessionPasskeyDates: [UInt32: Date] = [:]
    private var localSessionPasskeyDate: Date?

    /// What the target answered to the sections of the last remote save; nil
    /// after a local save. The read-back check stays the authority on values.
    private(set) var lastRemoteWriteReport: AdminWriteReport?

    /// Own requests whose NAK is reported through `onRequestRefused`
    /// (Windows `TrackRequest`); entries live five minutes.
    private var trackedRequests: [UInt32: (dest: UInt32, kind: String, at: Date)] = [:]
    private static let trackedRequestLifetime: TimeInterval = 5 * 60

    struct AdminRoutingFailureTracker {
        private var pendingDestinations: [UInt32: UInt32] = [:]
        private var zeroSourceRequestIDs: Set<UInt32> = []
        private var failures: [UInt32: RoutingError] = [:]
        private var acknowledgements: Set<UInt32> = []
        /// Requests a relay already repeated (ACK from a node other than the target).
        private var relayed: Set<UInt32> = []
        /// First decisive answer per request for confirmed writes (Windows
        /// `WaitForAckOutcomeAsync`): the target's ACK, or any error except a
        /// MAX_RETRANSMIT after a relay ACK — the packet is already travelling then.
        private var outcomes: [UInt32: AdminWriteOutcome] = [:]

        mutating func register(
            requestID: UInt32,
            destination: UInt32,
            acceptsZeroSource: Bool = false
        ) {
            pendingDestinations[requestID] = destination
            if acceptsZeroSource {
                zeroSourceRequestIDs.insert(requestID)
            } else {
                zeroSourceRequestIDs.remove(requestID)
            }
            failures.removeValue(forKey: requestID)
            acknowledgements.remove(requestID)
            relayed.remove(requestID)
            outcomes.removeValue(forKey: requestID)
        }

        @discardableResult
        mutating func record(
            requestID: UInt32,
            sourceNodeID: UInt32,
            error: RoutingError
        ) -> Bool {
            guard let destination = pendingDestinations[requestID] else { return false }
            if error != .none {
                failures[requestID] = error
                if outcomes[requestID] == nil,
                   !(error == .maxRetransmit && relayed.contains(requestID)) {
                    outcomes[requestID] = .rejected(error)
                }
                return true
            }
            if sourceNodeID == destination
                || (sourceNodeID == 0 && zeroSourceRequestIDs.contains(requestID)) {
                acknowledgements.insert(requestID)
                if outcomes[requestID] == nil {
                    outcomes[requestID] = .acknowledged
                }
                return true
            }
            relayed.insert(requestID)
            return false
        }

        /// The confirmed-write answer so far; nil while still pending.
        func outcome(for requestID: UInt32) -> AdminWriteOutcome? {
            outcomes[requestID]
        }

        mutating func takeFailure(for requestID: UInt32) -> RoutingError? {
            failures.removeValue(forKey: requestID)
        }

        func isAcknowledged(_ requestID: UInt32) -> Bool {
            acknowledgements.contains(requestID)
        }

        mutating func finish(_ requestID: UInt32) {
            pendingDestinations.removeValue(forKey: requestID)
            zeroSourceRequestIDs.remove(requestID)
            failures.removeValue(forKey: requestID)
            acknowledgements.remove(requestID)
            relayed.remove(requestID)
            outcomes.removeValue(forKey: requestID)
        }
    }

    // Heartbeat keepalive + link liveness (all transports)
    private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var linkWatchdog = LinkWatchdog()

    // Text-mode recovery
    private var lastValidPacketTime = Date()
    private var consecutiveTextChunks = 0
    private var recoveryInProgress = false
    private var textLineBuffer = ""
    private var bufferWaitingSince: Date?

    // Protocol constants
    private let packetStart1: UInt8 = 0x94
    private let packetStart2: UInt8 = 0xC3
    private let maxPacketLength = 512

    // Hardcoded Mesh Hessen PSK (for decryption hint — actual decrypt not implemented)
    nonisolated static let meshHessenPSK = "+uTMEaOR7hkqaXv+DROOEd5BhvAIQY/CZ/Hr4soZcOU="
    nonisolated static let meshHessenChannelName = "Mesh Hessen"

    init(telemetryDatabase: TelemetryDatabaseService = .shared) {
        self.telemetryDatabase = telemetryDatabase
    }

    // MARK: - Initialize & Connect

    /// Runs the handshake. With `expectedNode` (automatic reconnect to the node of the previous
    /// session) only config and channels are requested (`want_config_id` 69420) and the node list
    /// is kept; if a different node answers, the full config is requested instead. Older firmware
    /// treats 69420 as an ordinary nonce and sends everything, which is harmless.
    func initialize(expectingNode expectedNode: UInt32? = nil) async -> Bool {
        guard let conn = connectionService else { return false }
        initializationID &+= 1
        let initialization = initializationID

        AppLogger.shared.log("[Protocol] Initializing connection type: \(conn.type.rawValue)", debug: true)
        if let expectedNode {
            AppLogger.shared.log(
                "[Protocol] Config-only reconnect: expecting node \(String(format: "!%08x", expectedNode)), node list kept"
            )
        }
        isDisconnecting = false
        sessionCloseSent = false
        isInitializing = true
        pendingRequestEchoes.removeAll()
        configComplete = false
        sessionPasskey = Data()
        localSessionPasskeyDate = nil
        localContactPushed.removeAll()
        remoteSessionPasskeys.removeAll()
        remoteSessionPasskeyDates.removeAll()
        adminResponses.removeAll()
        adminResponseSequence = 0
        tempChannels.begin(targetNodeID: 0, requestedIndices: Set(0..<8))
        isCollectingChannelSnapshot = true
        rawChannels.removeAll()
        reportedChannelSlots.removeAll()
        rawOwner = nil
        clearDeviceInfoCache()
        lastGoodChannel.removeAll()
        loadIdentityState()
        receiveBuffer = Data()
        myNodeId = 0
        consecutiveTextChunks = 0
        recoveryInProgress = false
        textLineBuffer = ""
        bufferWaitingSince = nil
        lastValidPacketTime = .distantPast

        // 1. Small settle delay
        try? await Task.sleep(for: .seconds(1))
        guard isCurrentInitialization(initialization) else { return abandonInitialization(initialization) }

        // 2. Wakeup sequence for Serial/TCP (64 × 0xC3)
        if conn.type != .bluetooth {
            let wakeup = Data(repeating: 0xC3, count: 64)
            try? await conn.write(wakeup)
            AppLogger.shared.log("[Protocol] Wakeup sent", debug: SettingsService.shared.debugSerial)
            try? await Task.sleep(for: .milliseconds(500))
            guard isCurrentInitialization(initialization) else { return abandonInitialization(initialization) }
        }

        // 3. Send WantConfigId
        appState?.protocolStatusMessage = String(localized: "Syncing mesh config…")
        await sendWantConfig(configOnly: expectedNode != nil)

        // 4./5. Wait for configComplete (received, inferred or forced)
        await waitForConfigComplete()
        guard isCurrentInitialization(initialization) else { return abandonInitialization(initialization) }

        // Config-only reconnect: the node must still be the one whose list we kept. A different
        // node on the same port/address (device swapped) gets the full download instead.
        var keptNodeList = false
        if let expectedNode, myNodeId != 0 {
            switch Self.configOnlyVerdict(expected: expectedNode, answered: myNodeId) {
            case .keep:
                keptNodeList = true
            case .fullDownload:
                AppLogger.shared.log(
                    "[Protocol] Node changed on reconnect (expected \(String(format: "!%08x", expectedNode)), "
                        + "got \(String(format: "!%08x", myNodeId))) — requesting the full config"
                )
                configComplete = false
                myNodeId = 0
                lastValidPacketTime = .distantPast  // a stale timestamp would infer "complete" at once
                await sendWantConfig()
                await waitForConfigComplete()
                guard isCurrentInitialization(initialization) else {
                    return abandonInitialization(initialization)
                }
            }
        }
        let gotBasicInfo = myNodeId != 0

        // 6. Wait for data stream stability — node count stable for 3s (max 30s).
        //    Matches Windows client behavior: ensures all node info has arrived.
        //    Not needed when the node list was kept (no node infos are sent).
        if gotBasicInfo && !keptNodeList {
            appState?.protocolStatusMessage = String(localized: "Loading nodes…")
            var lastNodeCount = appState?.nodes.count ?? 0
            var stableIterations = 0
            for _ in 0..<60 {
                try? await Task.sleep(for: .milliseconds(500))
                guard isCurrentInitialization(initialization) else {
                    return abandonInitialization(initialization)
                }
                let currentNodeCount = appState?.nodes.count ?? 0
                if currentNodeCount == lastNodeCount {
                    stableIterations += 1
                    if stableIterations >= 6 { // 3 seconds stable
                        AppLogger.shared.log("[Protocol] Data stream stable (\(currentNodeCount) nodes)", debug: true)
                        break
                    }
                } else {
                    stableIterations = 0
                    lastNodeCount = currentNodeCount
                }
            }
        }

        // 7. Request DeviceMetadata and SecurityConfig
        if gotBasicInfo {
            try? await Task.sleep(for: .milliseconds(200))
            await requestDeviceMetadata()
            try? await Task.sleep(for: .milliseconds(200))
            await requestSecurityConfig()
            guard isCurrentInitialization(initialization) else { return abandonInitialization(initialization) }
        }

        // 8. Request channels if we have node identity
        if gotBasicInfo {
            appState?.protocolStatusMessage = String(localized: "Loading channels…")
            await requestAllChannels()
            guard isCurrentInitialization(initialization) else { return abandonInitialization(initialization) }
            finishChannelSnapshot()
            appState?.protocolStatusMessage = String(localized: "Finalizing sync…")
        } else {
            cancelChannelSnapshot()
            AppLogger.shared.log("[Protocol] Skipping channel request (no myNodeId received)", debug: true)
            appState?.protocolStatusMessage = String(localized: "Connected, waiting for mesh data…")
        }

        // 9. Finish init; data continues to stream in live
        isInitializing = false
        flushPendingRequestEchoes()
        finishIdentityHandshake()
        Task { await self.backfillStoredPositions() }
        Task { await self.backfillStoredNodeStatuses() }
        if gotBasicInfo { restorePendingPkiFromHistory() }

        // 10. Start the heartbeat: keeps the firmware's client API open and
        //     lets the link watchdog detect a silently dead link.
        if gotBasicInfo {
            startHeartbeat()
            Task { await self.requestOwnLocalStats() }
        }

        let channelCount = appState?.channels.count ?? 0
        AppLogger.shared.log("[Protocol] Initialization complete. Nodes: \(appState?.nodes.count ?? 0), Channels: \(channelCount)", debug: true)

        return gotBasicInfo
    }

    /// False once the connection was given up or a newer handshake started.
    private func isCurrentInitialization(_ id: UInt64) -> Bool {
        !Task.isCancelled && id == initializationID
    }

    /// Ends a handshake that is no longer wanted without touching a newer one.
    private func abandonInitialization(_ id: UInt64) -> Bool {
        if id == initializationID {
            isInitializing = false
            cancelChannelSnapshot()
        }
        AppLogger.shared.log("[Protocol] Initialization abandoned", debug: true)
        return false
    }

    /// Waits up to 15 s for `configComplete`. Infers it after 2 s without data once `my_info`
    /// is known (some firmware sends no `configCompleteID` over TCP) and forces it at the end
    /// when `my_info` arrived — like the Windows client, `configCompleteID` is optional.
    private func waitForConfigComplete() async {
        let configDeadline = Date().addingTimeInterval(15)
        while !configComplete && Date() < configDeadline {
            // A cancelled sleep returns at once: without this check the loop would spin.
            guard !Task.isCancelled else { break }
            try? await Task.sleep(for: .milliseconds(100))
            if !configComplete, myNodeId != 0,
               lastValidPacketTime > .distantPast,
               Date().timeIntervalSince(lastValidPacketTime) > 2.0 {
                configComplete = true
                AppLogger.shared.log("[Protocol] ConfigComplete inferred (idle timeout after valid data)", debug: true)
            }
        }
        // The next connection's handshake uses the same state.
        guard !Task.isCancelled else { return }
        AppLogger.shared.log("[Protocol] configComplete=\(configComplete), myNodeId=\(String(format: "!%08x", myNodeId))", debug: true)

        if !configComplete && myNodeId != 0 {
            configComplete = true
            AppLogger.shared.log("[Protocol] ConfigComplete forced (myNodeId received, configCompleteID absent)", debug: true)
        }
    }

    // MARK: - Config-only reconnect

    /// Firmware `SPECIAL_NONCE_ONLY_CONFIG` (since 2.6.8): my_info, own node, metadata, config,
    /// module config and channels — but no other nodes.
    nonisolated static let wantConfigOnlyNonce: UInt32 = VirtualNodeReplayCache.configOnlyNonce

    enum ConfigOnlyVerdict: Equatable, Sendable {
        /// The expected node answered: keep the node list.
        case keep
        /// A different node answered: request everything.
        case fullDownload
    }

    nonisolated static func configOnlyVerdict(expected: UInt32, answered: UInt32) -> ConfigOnlyVerdict {
        answered == expected ? .keep : .fullDownload
    }

    /// A random `want_config_id` that never hits the firmware's special nonces (69420 config only,
    /// 69421 nodes only).
    nonisolated static func randomWantConfigNonce<G: RandomNumberGenerator>(using generator: inout G) -> UInt32 {
        while true {
            let nonce = UInt32.random(in: 1..<UInt32.max, using: &generator)
            if nonce != VirtualNodeReplayCache.configOnlyNonce, nonce != VirtualNodeReplayCache.nodesOnlyNonce {
                return nonce
            }
        }
    }

    // MARK: - Data Received (called from connection service)

    func onDataReceived(_ data: Data) {
        if connectionService?.type == .bluetooth {
            // BLE: raw protobuf, no framing
            processPacket(data)
        } else {
            // Serial/TCP: framed
            dataLock.lock()
            receiveBuffer.append(data)
            dataLock.unlock()
            processBuffer()
        }
    }

    /// Processes a raw FromRadio protobuf emitted locally by a Virtual Node
    /// client, independently of the active physical transport's framing.
    func onVirtualFromRadioPayload(_ data: Data) {
        processPacket(data, forwardToVirtualNode: false)
    }

    // MARK: - Buffer Processing (Serial/TCP framing)

    private func processBuffer() {
        dataLock.lock()
        var buf = receiveBuffer
        dataLock.unlock()

        while buf.count >= 4 {
            if buf.startIndex != 0 {
                buf = Data(buf)
            }

            // Find magic header 0x94 0xC3
            guard let startIdx = findPacketStart(in: buf) else {
                var bytesToProcess = buf.count
                if buf.last == packetStart1 {
                    bytesToProcess -= 1
                }

                if bytesToProcess > 0 {
                    extractAndLogAsciiText(buf.prefix(bytesToProcess))
                    buf.removeFirst(bytesToProcess)
                }

                bufferWaitingSince = nil
                break
            }

            if startIdx > 0 {
                // Skip bytes before header (could be ASCII device output)
                extractAndLogAsciiText(buf.prefix(startIdx))
                buf.removeFirst(startIdx)
            }

            guard buf.count >= 4 else { break }

            // `removeFirst` above can leave `buf` with a non-zero startIndex, so every
            // access below is relative to it.
            let base = buf.startIndex

            // Read length (bytes 2-3, big-endian)
            let lenHi = buf[base + 2]
            let lenLo = buf[base + 3]
            let length = Int(lenHi) << 8 | Int(lenLo)

            if length == 0 || length > maxPacketLength {
                // Invalid length — skip this header
                buf.removeFirst(2)
                bufferWaitingSince = nil
                AppLogger.shared.log("[Protocol] Invalid packet length \(length); skipping false start", debug: SettingsService.shared.debugSerial)
                continue
            }

            let totalSize = 4 + length
            guard buf.count >= totalSize else {
                // Incomplete — wait for more data
                if let waitingSince = bufferWaitingSince {
                    if Date().timeIntervalSince(waitingSince) > 5 {
                        AppLogger.shared.log("[Protocol] Incomplete packet timed out (need \(totalSize), have \(buf.count)); skipping false start", debug: true)
                        buf.removeFirst(2)
                        bufferWaitingSince = nil
                        continue
                    }
                } else {
                    bufferWaitingSince = Date()
                }
                break
            }

            bufferWaitingSince = nil

            let payload = buf.subdata(in: (base + 4)..<(base + totalSize))
            buf.removeFirst(totalSize)
            processPacket(payload)
            consecutiveTextChunks = 0
            lastValidPacketTime = Date()
        }

        dataLock.lock()
        receiveBuffer = buf
        dataLock.unlock()
    }

    private func findPacketStart(in data: Data) -> Int? {
        guard data.count >= 2 else { return nil }
        let lastComparableIndex = data.index(before: data.endIndex)
        var currentIndex = data.startIndex

        while currentIndex < lastComparableIndex {
            let nextIndex = data.index(after: currentIndex)
            if data[currentIndex] == packetStart1 && data[nextIndex] == packetStart2 {
                return data.distance(from: data.startIndex, to: currentIndex)
            }
            currentIndex = nextIndex
        }

        return nil
    }

    // MARK: - Packet Processing

    private func processPacket(_ data: Data, forwardToVirtualNode: Bool = true) {
        do {
            let fromRadio = try Meshtastic_FromRadio(serializedBytes: data)
            if forwardToVirtualNode {
                onFromRadioPayloadReceived?(data)
            }
            handleFromRadio(fromRadio, fromDevice: forwardToVirtualNode)
        } catch {
            AppLogger.shared.log("[Protocol] Parse error: \(error.localizedDescription) (bytes: \(data.count))", debug: true)
        }
    }

    private func extractAndLogAsciiText(_ bytes: Data) {
        guard !bytes.isEmpty else { return }

        let printableCount = bytes.reduce(0) { partial, byte in
            let isPrintableAscii = (byte >= 0x20 && byte <= 0x7E)
            let isWhitespace = (byte == 0x0A || byte == 0x0D || byte == 0x09)
            let isAnsiEsc = (byte == 0x1B)
            return partial + ((isPrintableAscii || isWhitespace || isAnsiEsc) ? 1 : 0)
        }

        let printableRatio = Double(printableCount) / Double(bytes.count)
        guard printableRatio >= 0.8 else {
            if SettingsService.shared.debugSerial {
                AppLogger.shared.log("[Serial] Discarding \(bytes.count) non-protobuf bytes", debug: true)
            }
            return
        }

        textLineBuffer += String(decoding: bytes, as: UTF8.self)

        while let newlineIndex = textLineBuffer.firstIndex(of: "\n") {
            let line = String(textLineBuffer[..<newlineIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            textLineBuffer.removeSubrange(...newlineIndex)

            guard !line.isEmpty else { continue }
            let cleanedLine = stripANSICodes(from: line)
            guard !cleanedLine.isEmpty else { continue }

            checkForCriticalDeviceErrors(cleanedLine)
            if SettingsService.shared.debugDevice {
                AppLogger.shared.log("[DEVICE] \(cleanedLine)", debug: true)
            }
        }

        consecutiveTextChunks += 1
        let hadValidPacket = lastValidPacketTime != .distantPast
        let noProtobufForTooLong = hadValidPacket && Date().timeIntervalSince(lastValidPacketTime) > 60

        if !recoveryInProgress && !isInitializing && noProtobufForTooLong {
            AppLogger.shared.log("[Protocol] No protobuf packets for >60s while receiving device text; attempting recovery", debug: true)
            recoveryInProgress = true
            Task { @MainActor in
                await recoverProtobufMode()
            }
        }
    }

    private func stripANSICodes(from value: String) -> String {
        value.replacingOccurrences(
            of: "\\u{001B}\\[[0-9;]*[A-Za-z]",
            with: "",
            options: .regularExpression
        )
    }

    private func checkForCriticalDeviceErrors(_ line: String) {
        let upper = line.uppercased()
        if upper.contains("PANIC") || upper.contains("ASSERT") || upper.contains("FATAL") || upper.contains("ERROR") {
            AppLogger.shared.log("[DEVICE-CRITICAL] \(line)")
        }
    }

    private func recoverProtobufMode() async {
        defer { recoveryInProgress = false }
        guard let conn = connectionService, conn.type != .bluetooth, !isDisconnecting else { return }

        do {
            AppLogger.shared.log("[RECOVERY] Sending wakeup sequence...", debug: true)
            let wakeup = Data(repeating: packetStart2, count: 32)
            try await conn.write(wakeup)
            try? await Task.sleep(for: .milliseconds(500))

            guard !isDisconnecting else { return }

            AppLogger.shared.log("[RECOVERY] Sending WantConfigId to force protobuf mode...", debug: true)
            await sendWantConfig()
            try? await Task.sleep(for: .seconds(3))

            if consecutiveTextChunks == 0 {
                AppLogger.shared.log("[RECOVERY] Success - protobuf mode restored", debug: true)
            } else {
                AppLogger.shared.log("[RECOVERY] Warning - still receiving text after recovery attempt", debug: true)
            }
        } catch {
            AppLogger.shared.log("[RECOVERY] Error: \(error.localizedDescription)")
        }
    }

    // MARK: - FromRadio Dispatch

    /// `fromDevice` is false for frames synthesised locally for Virtual Node
    /// clients; those must not count as proof that the physical link is alive.
    private func handleFromRadio(_ fromRadio: Meshtastic_FromRadio, fromDevice: Bool = true) {
        if fromDevice {
            var isQueueStatus = false
            if case .queueStatus = fromRadio.payloadVariant { isQueueStatus = true }
            linkWatchdog.onFrameReceived(isQueueStatus: isQueueStatus, now: Date())
        }

        let variant: String
        switch fromRadio.payloadVariant {
        case .packet: variant = "packet"
        case .myInfo: variant = "myInfo"
        case .nodeInfo: variant = "nodeInfo"
        case .channel: variant = "channel"
        case .config: variant = "config"
        case .configCompleteID(let id): variant = "configCompleteID(\(id))"
        case .logRecord: variant = "logRecord"
        case .rebooted: variant = "rebooted"
        case .moduleConfig: variant = "moduleConfig"
        case .queueStatus: variant = "queueStatus"
        case .metadata: variant = "metadata"
        case .xmodemPacket: variant = "xmodemPacket"
        case .mqttClientProxyMessage: variant = "mqttClientProxyMessage"
        case .fileInfo: variant = "fileInfo"
        case .clientNotification: variant = "clientNotification"
        case .deviceuiConfig: variant = "deviceuiConfig"
        case .lockdownStatus: variant = "lockdownStatus"
        case .regionPresets: variant = "regionPresets"
        case .displayFrame: variant = "displayFrame"
        case .displayPalette: variant = "displayPalette"
        case .none: variant = "none"
        }
        AppLogger.shared.log("[Protocol] FromRadio: \(variant)", debug: true)

        switch fromRadio.payloadVariant {
        case .packet(let packet):
            handleMeshPacket(packet)
        case .myInfo(let info):
            // A second my_info with another number within one session is the firmware
            // telling us that OUR node moved (FW 2.8.2+: number follows the public key).
            let numberBeforeMyInfo = myNodeId
            myNodeId = info.myNodeNum
            telemetryDatabase.setAnalysisOwnNode(myNodeId)
            noteOwnIdentity(previous: numberBeforeMyInfo, current: myNodeId, deviceId: info.deviceID)
            lastPioEnv = info.pioEnv
            lastMyInfo = info
            if !info.pioEnv.isEmpty, appState?.myNodeInfo?.nodeId == myNodeId {
                appState?.myNodeInfo?.pioEnv = info.pioEnv
            }
            if isCollectingChannelSnapshot {
                tempChannels.adoptTargetNodeID(myNodeId)
            }
            AppLogger.shared.log("[Protocol] MyNodeId: \(String(format: "!%08x", myNodeId))", debug: SettingsService.shared.debugDevice)
        case .nodeInfo(let info):
            handleNodeInfo(info)
        case .channel(let channel):
            handleChannel(channel, sourceNodeID: myNodeId)
        case .config(let config):
            handleConfig(config)
        case .moduleConfig(let moduleConfig):
            handleModuleConfig(moduleConfig)
        case .configCompleteID:
            configComplete = true
            AppLogger.shared.log("[Protocol] ConfigComplete received", debug: true)
        case .metadata(let meta):
            handleDeviceMetadata(meta)
        case .mqttClientProxyMessage(let message):
            onMqttProxyMessageReceived?(message)
        case .clientNotification(let note):
            AppLogger.shared.log("[Protocol] ClientNotification \(note.level) \(note.type): \(note.message)")
            onClientNotification?(note)
        case .displayFrame(let frame):
            onDisplayFrame?(frame)
        case .displayPalette(let palette):
            onDisplayPalette?(palette)
        default:
            break
        }
    }

    // MARK: - Mesh Packet

    private func handleMeshPacket(_ packet: Meshtastic_MeshPacket) {
        let hopCount = Self.hopCount(hopStart: packet.hopStart, hopLimit: packet.hopLimit)
        // Heard over OUR radio: not an MQTT copy and it carries an RSSI (a packet the
        // firmware replays from its store has none). Direct = that with exactly 0 hops.
        let heardOnRadio = Self.heardOnRadio(viaMqtt: packet.viaMqtt, rxRssi: packet.rxRssi)
        let isDirectRF = heardOnRadio && Self.isDirectRF(hopCount: hopCount, viaMqtt: packet.viaMqtt)
        // The radio's receive time: a backlog replayed after connecting must not
        // land as one burst at the connect time.
        let heardAt = PacketTime.heardAt(rxTime: packet.rxTime, now: Date())

        // Signal values represent direct RF quality. A relayed or MQTT packet must
        // never replace a previously measured direct link with a misleading value.
        if packet.from != 0 && packet.from != myNodeId, let senderNode = appState?.node(forId: packet.from) {
            senderNode.hopsAway = hopCount
            senderNode.viaMqtt = packet.viaMqtt
            // Verified by the radio (firmware 2.8); a signer stays one.
            if packet.xeddsaSigned { senderNode.signsPackets = true }
            markHeard(senderNode, at: heardAt)
            noteLinkEvidence(senderNode, heardOnRadio: heardOnRadio, viaMqtt: packet.viaMqtt,
                             hopCount: hopCount, at: heardAt)

            if isDirectRF {
                let timestamp = Int32(clamping: Int(heardAt.timeIntervalSince1970))
                // An older backlog packet must not replace the signal of a newer contact.
                let isNewest = timestamp >= senderNode.lastDirectHeard
                senderNode.lastDirectHeard = max(senderNode.lastDirectHeard, timestamp)

                if isNewest, packet.rxSnr != 0 {
                    senderNode.directSnr = packet.rxSnr
                    senderNode.snrFloat = packet.rxSnr
                    senderNode.snr = String(format: "%.1f dB", packet.rxSnr)
                }
                if isNewest, packet.rxRssi != 0 {
                    senderNode.directRssi = packet.rxRssi
                    senderNode.rssiInt = packet.rxRssi
                    senderNode.rssi = "\(packet.rxRssi) dBm"
                }

                directNeighborContacts.insert(
                    DirectNeighborContact(
                        nodeId: packet.from,
                        timestamp: heardAt,
                        snr: packet.rxSnr == 0 ? nil : packet.rxSnr,
                        rssi: packet.rxRssi == 0 ? nil : packet.rxRssi,
                        latitude: senderNode.latitude,
                        longitude: senderNode.longitude
                    ),
                    at: 0
                )
                if directNeighborContacts.count > 2_000 {
                    directNeighborContacts.removeLast(directNeighborContacts.count - 2_000)
                }
            }
        }

        // Record every received packet in the telemetry database
        if packet.from != 0 && packet.from != myNodeId {
            let senderNode = appState?.node(forId: packet.from)
            telemetryDatabase.insertPacketRx(
                nodeId: packet.from,
                packetId: packet.id,
                timestamp: heardAt,
                snr: packet.rxSnr,
                rssi: packet.rxRssi,
                hopCount: hopCount,
                viaMqtt: packet.viaMqtt,
                wantAck: packet.wantAck,
                rxNode: myNodeId,
                latitude: senderNode?.latitude ?? 0,
                longitude: senderNode?.longitude ?? 0
            )
            // RF-link evidence: we heard this node directly (0 hops, not MQTT).
            if isDirectRF && myNodeId != 0 {
                telemetryDatabase.upsertRfLink(
                    observer: myNodeId,
                    neighbor: packet.from,
                    snr: packet.rxSnr,
                    source: .rx,
                    timestamp: heardAt
                )
            }
        }

        switch packet.payloadVariant {
        case .decoded(let data):
            noteGoodChannel(for: packet)
            recordRequestEcho(packet)
            notifyPacketObserved(packet)
            dispatchDecoded(data, packet: packet)
        case .encrypted(let ciphertext):
            // TCP echoes our own sent packets back. For PKI-encrypted DMs the node
            // can't decrypt them, so they arrive as .encrypted. Silently ignore
            // these echoes to avoid false "PSK required" errors.
            if myNodeId != 0 && packet.from == myNodeId { break }

            // Attempt client-side PKI decryption for every encrypted packet addressed to us.
            // The firmware clears `pki_encrypted` when the radio itself failed to decrypt,
            // so that flag cannot be used as a gate; the CCM tag check rejects non-PKC packets.
            if myNodeId != 0, packet.to == myNodeId, PkiDecryptionService.shared.hasPrivateKey {
                // Get sender's public key: prefer from packet, fallback to NodeKeyService
                let senderPubKey = !packet.publicKey.isEmpty
                    ? packet.publicKey
                    : NodeKeyService.shared.publicKey(for: packet.from)

                if let pubKey = senderPubKey,
                   let plaintext = PkiDecryptionService.shared.tryDecrypt(
                       ciphertext: ciphertext,
                       senderPublicKey: pubKey,
                       fromNode: packet.from,
                       packetId: packet.id
                   ) {
                    // Successfully decrypted — parse as Data proto and route normally
                    if let decoded = try? Meshtastic_Data(serializedBytes: plaintext) {
                        var decryptedPacket = packet
                        decryptedPacket.decoded = decoded
                        // Decrypted with our private key: the sender used PKI, even though
                        // the firmware left `pki_encrypted` false.
                        decryptedPacket.pkiEncrypted = true
                        AppLogger.shared.log("[PKI] Decrypted packet from \(nodeDisplayName(packet.from)) portnum=\(decoded.portnum)", debug: true)
                        recordRequestEcho(decryptedPacket)
                        notifyPacketObserved(decryptedPacket)
                        // Re-enter dispatch with decoded payload
                        dispatchDecoded(decoded, packet: decryptedPacket)
                        break
                    }
                }
                AppLogger.shared.log("[PKI] Decryption failed for packet from \(nodeDisplayName(packet.from))", debug: true)
            }

            // Channel-PSK fallback: MQTT-relayed packets on a channel whose downlink the
            // radio does not decrypt arrive still channel-encrypted. Decrypt them with the
            // channel key whose hash matches `packet.channel` and route them normally.
            if let result = ChannelCrypto.tryDecrypt(
                ciphertext: ciphertext,
                channelHash: packet.channel,
                packetId: packet.id,
                from: packet.from,
                to: packet.to,
                channels: knownCryptoChannels()
            ) {
                var decryptedPacket = packet
                decryptedPacket.decoded = result.data
                decryptedPacket.channel = UInt32(result.channelIndex)
                AppLogger.shared.log(
                    "[ChanDec] Decrypted channel packet from \(nodeDisplayName(packet.from)) "
                        + "(hash=\(packet.channel), channel=\(result.channelIndex), portnum=\(result.data.portnum))",
                    debug: true
                )
                recordRequestEcho(decryptedPacket)
                notifyPacketObserved(decryptedPacket)
                dispatchDecoded(result.data, packet: decryptedPacket)
                break
            }

            // Encrypted message we can't decode.
            if SettingsService.shared.debugMessages {
                let from = nodeDisplayName(packet.from)
                AppLogger.shared.log("[MSG] Encrypted from \(from) CH-hash:\(packet.channel) MQTT:\(packet.viaMqtt) PKI:\(packet.pkiEncrypted)", debug: true)
            }
            handleEncryptedPacket(packet, ciphertext: ciphertext)
        default:
            break
        }
    }

    /// Routes a decoded payload to its portnum handler. Shared by radio-decoded packets
    /// and packets the client decrypted itself (PKI or channel key).
    private func dispatchDecoded(_ data: Meshtastic_Data, packet: Meshtastic_MeshPacket) {
        switch data.portnum {
        case .textMessageApp:    handleTextMessage(data: data, packet: packet)
        case .positionApp:       handlePosition(data: data, packet: packet)
        case .nodeinfoApp:       handleNodeInfoPacket(data: data, packet: packet)
        case .routingApp:        handleRoutingPacket(data: data, packet: packet)
        case .adminApp:          handleAdminPacket(data: data, packet: packet)
        case .waypointApp:       handleWaypointPacket(data: data, packet: packet)
        case .telemetryApp:      handleTelemetry(data: data, packet: packet)
        case .paxcounterApp:     handlePaxCounter(data: data, packet: packet)
        case .tracerouteApp:     handleTraceroutePacket(data: data, packet: packet)
        case .neighborinfoApp:   handleNeighborInfoPacket(data: data, packet: packet)
        case .nodeStatusApp:     handleNodeStatusPacket(data: data, packet: packet)
        case .storeForwardApp:   handleStoreForwardPacket(data: data, packet: packet)
        default:
            if SettingsService.shared.debugDevice {
                AppLogger.shared.log("[Protocol] Unhandled portnum \(data.portnum) from \(String(format: "!%08x", packet.from))", debug: true)
            }
        }
    }

    // MARK: - Store & Forward

    /// Store & Forward history: a router replays stored texts as STORE_FORWARD_APP packets
    /// (ROUTER_TEXT_DIRECT / ROUTER_TEXT_BROADCAST) under a fresh header id; the message's
    /// own id travels in `original_id` (firmware 2.8.3). Replays are shown as the text
    /// messages they are; heartbeat, stats and history summaries only go to the log.
    private func handleStoreForwardPacket(data: Meshtastic_Data, packet: Meshtastic_MeshPacket) {
        let storeForward: Meshtastic_StoreAndForward
        do {
            storeForward = try Meshtastic_StoreAndForward(serializedBytes: data.payload)
        } catch {
            AppLogger.shared.log(String(format: "[S&F] Undecodable packet from !%08x: ", packet.from) + "\(error)")
            return
        }
        guard let replay = Self.replayedText(packet: packet, data: data, storeForward: storeForward) else {
            AppLogger.shared.log(
                String(format: "[S&F] %@ from !%08x", "\(storeForward.rr)", packet.from),
                debug: SettingsService.shared.debugDevice
            )
            return
        }
        AppLogger.shared.log(
            String(format: "[S&F] Replayed text of !%08x, id %08x (header id %08x)", replay.from, replay.id, packet.id),
            debug: SettingsService.shared.debugMessages
        )
        handleTextMessage(data: replay.decoded, packet: replay, isStoreForwardReplay: true)
    }

    /// The text packet a replayed history entry was: a broadcast replay gets its broadcast
    /// address back (the router addresses the replay to us), and the id becomes
    /// `original_id` when the router sends one. `nil` for every other Store & Forward
    /// message. Windows `ToReplayedText`.
    nonisolated static func replayedText(
        packet: Meshtastic_MeshPacket,
        data: Meshtastic_Data,
        storeForward: Meshtastic_StoreAndForward
    ) -> Meshtastic_MeshPacket? {
        guard case .text(let text)? = storeForward.variant else { return nil }
        let isBroadcast = storeForward.rr == .routerTextBroadcast
        guard isBroadcast || storeForward.rr == .routerTextDirect else { return nil }

        var decoded = data
        decoded.portnum = .textMessageApp
        decoded.payload = text
        var replay = packet
        replay.decoded = decoded
        if isBroadcast { replay.to = 0xFFFF_FFFF }
        if storeForward.originalID != 0 { replay.id = storeForward.originalID }
        return replay
    }

    /// Whether the message history already holds this text, in the conversation
    /// `handleTextMessage` would file it under.
    private func isTextAlreadyStored(_ packet: Meshtastic_MeshPacket) -> Bool {
        guard let coreDataStore, packet.id != 0 else { return false }
        let isBroadcast = packet.to == 0xFFFF_FFFF || packet.to == 0
        let storageContext: MessageStorageContext
        if !isBroadcast, packet.to == myNodeId || packet.from == myNodeId {
            storageContext = .directMessage(partnerNodeId: packet.from == myNodeId ? packet.to : packet.from)
        } else {
            storageContext = .channel(resolvedChannelIndex(for: packet.channel))
        }
        return coreDataStore.messageExists(packetId: packet.id, senderId: packet.from, context: storageContext)
    }

    /// Channels of the local node whose keys the client can use for channel crypto.
    private func knownCryptoChannels() -> [ChannelCrypto.KnownChannel] {
        var channels = Array(rawChannels.values)
        if channels.isEmpty, tempChannels.targetNodeID == myNodeId {
            channels = tempChannels.activeChannels
        }
        let lora = receivedConfigs[.lora].map(\.lora)
        return ChannelCrypto.knownChannels(from: channels, loraConfig: lora)
    }

    /// Hops the packet travelled, or `nil` when unknown: firmware older than 2.3
    /// sends no `hop_start`, and a hop limit above the start is implausible.
    /// An unknown hop count is never a direct contact (Windows `HandleMeshPacket`).
    nonisolated static func hopCount(hopStart: UInt32, hopLimit: UInt32) -> Int? {
        guard hopStart > 0, hopLimit <= hopStart else { return nil }
        return Int(hopStart) - Int(hopLimit)
    }

    nonisolated static func isDirectRF(hopCount: Int?, viaMqtt: Bool) -> Bool {
        hopCount == 0 && !viaMqtt
    }

    /// A packet our own radio received: not via MQTT and with a measured RSSI.
    nonisolated static func heardOnRadio(viaMqtt: Bool, rxRssi: Int32) -> Bool {
        !viaMqtt && rxRssi != 0
    }

    /// Link memory takes the time the packet was HEARD and only moves forward: a
    /// backlog packet from hours ago is not a contact "now" and must not pull a
    /// fresher contact back (Windows `HandleMeshPacket`).
    private func noteLinkEvidence(_ node: NodeInfo, heardOnRadio: Bool, viaMqtt: Bool, hopCount: Int?, at heardAt: Date) {
        if viaMqtt, node.lastMqttAt.map({ $0 <= heardAt }) ?? true {
            node.lastMqttAt = heardAt
        }
        if heardOnRadio, node.lastRfAt.map({ $0 <= heardAt }) ?? true {
            node.lastRfAt = heardAt
            node.lastRfHops = hopCount
        }
    }

    /// `reporter` hears OUR node directly: its NeighborInfo lists us, or a traceroute
    /// leg out of us carried a real SNR it measured. Accepted only for nodes we hear
    /// over RF ourselves (any hop count) — a node that only reaches us via MQTT cannot
    /// become a direct neighbour through a claim in a payload (Windows `NoteHeardUsDirect`).
    private func noteHeardUsDirect(reporter: UInt32, snr: Float?, at heardAt: Date) {
        guard reporter != 0, reporter != myNodeId, let node = appState?.node(forId: reporter) else { return }
        let linkClass = NodeLinkClass.classify(node, now: Date())
        guard linkClass == .rf || linkClass == .direct else { return }
        // A backlog report must not pull a fresher one back.
        if let known = node.heardUsDirectAt, known > heardAt { return }
        node.heardUsDirectAt = heardAt
        if let snr, snr != 0 { node.heardUsSnr = snr }
        AppLogger.shared.log(
            "[Links] \(nodeDisplayName(reporter)) reports hearing us directly (snr \(snr.map { String(format: "%.1f", $0) } ?? "?"))",
            debug: SettingsService.shared.debugDevice
        )
    }

    /// The radio's receive time of `packet` (see `PacketTime.heardAt`).
    private func heardAt(_ packet: Meshtastic_MeshPacket) -> Date {
        PacketTime.heardAt(rxTime: packet.rxTime, now: Date())
    }

    /// Moves `lastHeard`/`lastSeen` forward to `heardAt`; an older backlog packet
    /// never pulls a fresher contact back.
    private func markHeard(_ node: NodeInfo, at heardAt: Date) {
        let heard = Int32(clamping: Int(heardAt.timeIntervalSince1970))
        guard heard > node.lastHeard else { return }
        node.lastHeard = heard
        node.lastSeen = formatTime(heardAt)
    }

    // MARK: - Text Message

    private func handleTextMessage(
        data: Meshtastic_Data,
        packet: Meshtastic_MeshPacket,
        isStoreForwardReplay: Bool = false
    ) {
        // Ignored node: text and reactions are dropped alike.
        if isFromIgnoredNode(packet.from) { return }

        // Once per session: a Store & Forward replay repeats a message we may have heard
        // live, and a packet can arrive over RF and through the MQTT proxy. Checked before
        // logging, the bell, the chat log and notifications (Windows `NoteTextFirstSeen`).
        let replayNote = isStoreForwardReplay ? " (Store & Forward replay)" : ""
        guard seenTexts.noteFirstSeen(from: packet.from, id: packet.id) else {
            AppLogger.shared.log(
                String(format: "[MSG] dropped: !%08x id %08x was already delivered", packet.from, packet.id) + replayNote,
                debug: SettingsService.shared.debugMessages
            )
            return
        }
        // A replay of a message stored in an earlier session.
        if isStoreForwardReplay, isTextAlreadyStored(packet) {
            AppLogger.shared.log(
                String(format: "[MSG] dropped: !%08x id %08x is already in the history", packet.from, packet.id) + replayNote,
                debug: SettingsService.shared.debugMessages
            )
            return
        }

        // Check for emoji reaction (Data.emoji field is non-zero and replyId is set)
        if data.emoji != 0, data.replyID != 0 {
            handleEmojiReaction(data: data, packet: packet)
            return
        }

        guard let parsed = Self.chatText(from: data.payload) else {
            AppLogger.shared.log("[Protocol] Text message decode failed from \(String(format: "!%08x", packet.from))", debug: SettingsService.shared.debugDevice)
            return
        }
        let text = parsed.text
        let hasAlertBell = parsed.hasAlertBell

        // Hidden or deleted chat: a DM heard before the hide is dropped before anything
        // stores, logs or announces it (Windows 2757–2770).
        let isIncomingDM = packet.to == myNodeId && myNodeId != 0 && packet.from != myNodeId
        var isFreshDM = false
        if isIncomingDM {
            guard let fresh = passHiddenChatGate(for: packet) else { return }
            isFreshDM = fresh
        }

        // The radio's receive time: backlog replayed after a reconnect keeps its real time.
        let messageDate = MessageNotificationService.messageDate(rxTime: packet.rxTime, now: Date())
        let from = nodeDisplayName(packet.from)
        let node = appState?.node(forId: packet.from)
        if node == nil, !isInitializing, myNodeId != 0, packet.from != myNodeId {
            // Unknown sender: ask for its NodeInfo so the name (and key) resolves.
            // A DM to us is low-volume; channel senders also get the global burst guard.
            requestNodeInfoIfAllowed(
                node: packet.from,
                channel: packet.channel,
                burstGuard: packet.to != myNodeId
            )
        }

        let isBroadcast = packet.to == 0xFFFFFFFF || packet.to == 0
        let isDirectMessage = !isBroadcast && (packet.to == myNodeId || packet.from == myNodeId)
        let msg = MessageItem(
            createdAt: messageDate,
            packetId: packet.id == 0 ? nil : packet.id,
            replyToPacketId: data.replyID == 0 ? nil : data.replyID,
            time: formatTime(messageDate),
            from: from,
            fromId: packet.from,
            toId: packet.to,
            message: text,
            channelIndex: resolvedChannelIndex(for: packet.channel),
            channelName: channelName(for: Int(packet.channel)),
            isViaMqtt: packet.viaMqtt,
            senderShortName: node?.shortName ?? "",
            senderColorHex: node?.colorHex ?? "",
            senderNote: node?.note ?? "",
            hasAlertBell: hasAlertBell,
            hopCount: packet.viaMqtt ? nil : Self.hopCount(hopStart: packet.hopStart, hopLimit: packet.hopLimit),
            receivedSnr: packet.viaMqtt || packet.rxSnr == 0 ? nil : packet.rxSnr,
            receivedRssi: packet.viaMqtt || packet.rxRssi == 0 ? nil : Int(packet.rxRssi),
            // A decoded echo of our own DM leaves the send-time guess alone (nil does not merge).
            isPki: isDirectMessage && packet.from != myNodeId ? packet.pkiEncrypted : nil,
            // The radio checked the XEdDSA signature against the sender's key (firmware 2.8).
            isSigned: packet.xeddsaSigned,
            isAutomated: Self.isAutomated(data)
        )

        if SettingsService.shared.debugMessages {
            AppLogger.shared.log("[MSG] From: \(from) To: \(String(format: "%08x", packet.to)) CH:\(packet.channel) MQTT:\(packet.viaMqtt) Bell:\(hasAlertBell) | \(text)", debug: true)
        }

        let isOwn = packet.from == myNodeId

        // Is it a DM?
        if isDirectMessage {
            // Direct message
            appState?.addOrUpdateDM(msg, myNodeId: myNodeId)
            let partnerNodeId = packet.from == myNodeId ? packet.to : packet.from
            if isFreshDM { appState?.markFreshDirectMessage(msg.id, partner: partnerNodeId) }
            coreDataStore?.upsertMessage(msg, isDirect: true, partnerNodeId: partnerNodeId, partnerName: nodeDisplayName(partnerNodeId))
            messageLogger.logDirectMessage(msg, partnerName: from,
                partnerNodeId: packet.from == myNodeId ? packet.to : packet.from)
            if hasAlertBell { triggerAlertBell(msg) }
            MessageNotificationService.shared.handleIncoming(
                msg,
                conversation: String(localized: "Direct message"),
                target: .directMessage(partnerNodeId),
                messageDate: messageDate,
                isOwn: isOwn,
                isInitializing: isInitializing,
                mentionsMe: !isOwn && Mention.mentions(text, nodeId: myNodeId),
                mentionName: mentionNameResolver
            )
            // Sound / Dock bounce / DM window for incoming DMs (not self-sent);
            // the receiver skips backlog using `messageDate` and `isInitializing`.
            if !isOwn {
                let partnerId = packet.from
                NotificationCenter.default.post(
                    name: .incomingDirectMessage,
                    object: nil,
                    userInfo: [
                        "partnerId": partnerId,
                        "message": msg,
                        "messageDate": messageDate,
                        "isInitializing": isInitializing,
                    ]
                )
            }
        } else {
            // Broadcast / channel message
            messageLogger.logChannelMessage(msg)
            deliver(msg)
            if hasAlertBell { triggerAlertBell(msg) }
            MessageNotificationService.shared.handleIncoming(
                msg,
                conversation: msg.channelName,
                target: msg.hasKnownChannel ? .channel(msg.channelIndex) : .allChannels,
                messageDate: messageDate,
                isOwn: isOwn,
                isInitializing: isInitializing,
                mentionsMe: !isOwn && Mention.mentions(text, nodeId: myNodeId),
                mentionName: mentionNameResolver
            )
        }
    }

    /// Applies `HiddenChatPolicy` to an incoming DM. Returns nil when the message must be
    /// dropped, otherwise whether it gets the green "fresh" ring: it brought the chat back,
    /// or follows one that did and the chat has not been looked at yet.
    private func passHiddenChatGate(for packet: Meshtastic_MeshPacket) -> Bool? {
        let partner = packet.from
        let hiddenAt = chatSettings.hiddenDirectMessagePartners[partner]
        let alreadyStored = hiddenAt != nil && packet.id != 0
            && (coreDataStore?.messageExists(
                packetId: packet.id,
                senderId: partner,
                context: .directMessage(partnerNodeId: partner)
            ) ?? false)
        switch HiddenChatPolicy.decide(hiddenAt: hiddenAt, rxTime: packet.rxTime, alreadyStored: alreadyStored, now: Date()) {
        case .show:
            return appState?.hasFreshDirectMessages(for: partner) ?? false
        case .unhide:
            chatSettings.unhideDirectMessageChat(partner)
            AppLogger.shared.log(
                String(format: "[MSG] DM from !%08x id %08x brings the hidden chat back", partner, packet.id),
                debug: SettingsService.shared.debugMessages
            )
            return true
        case .drop:
            AppLogger.shared.log(
                String(format: "[MSG] dropped: DM from !%08x id %08x predates hiding the chat", partner, packet.id),
                debug: SettingsService.shared.debugMessages
            )
            return nil
        }
    }

    /// Resolves @mention tokens to node names for notification texts.
    private var mentionNameResolver: (UInt32) -> String? {
        { [weak appState] nodeId in appState?.mentionName(for: nodeId) }
    }

    /// `Data.bitfield` bit 2 (`is_automation`): the sending client says a bot or script
    /// wrote this, not a person. Self-reported, so advisory only; the Mac never sets it.
    nonisolated static let dataBitfieldAutomation: UInt32 = 1 << 2

    nonisolated static func isAutomated(_ data: Meshtastic_Data) -> Bool {
        data.hasBitfield && data.bitfield & dataBitfieldAutomation != 0
    }

    /// Chat text of a text-message payload with the alert bell (BEL 0x07) stripped.
    nonisolated static func chatText(from payload: Data) -> (text: String, hasAlertBell: Bool)? {
        guard let raw = String(bytes: payload, encoding: .utf8) else { return nil }
        let hasAlertBell = raw.contains("\u{0007}") || raw.contains("🔔")
        let text = raw
            .replacingOccurrences(of: "\u{0007}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (text, hasAlertBell)
    }

    private func handleEncryptedPacket(_ packet: Meshtastic_MeshPacket, ciphertext: Data) {
        let route = EncryptedPacketRoute.route(
            from: packet.from,
            to: packet.to,
            myNodeId: myNodeId,
            hasRecentInfoRequest: recentInfoRequests.hasRecentRequest(to: packet.from)
        )
        if route == .ignoreForeignUnicast {
            AppLogger.shared.log(
                "[PKI] Ignoring overheard encrypted unicast \(String(format: "!%08x", packet.from)) → \(String(format: "!%08x", packet.to))",
                debug: true
            )
            return
        }
        // No placeholder and no NodeInfo request for an ignored node.
        if isFromIgnoredNode(packet.from) { return }

        let channelIndex = Self.resolvedChannelIndex(
            for: packet.channel,
            isEncrypted: true
        )
        let node = appState?.node(forId: packet.from)
        let heardTime = heardAt(packet)
        var message = MessageItem(
            createdAt: heardTime,
            packetId: packet.id == 0 ? nil : packet.id,
            time: formatTime(heardTime),
            from: nodeDisplayName(packet.from),
            fromId: packet.from,
            toId: packet.to,
            message: "",
            channelIndex: channelIndex,
            channelName: MessageItem.unknownChannelName(hash: Int(packet.channel)),
            isEncrypted: true,
            isViaMqtt: packet.viaMqtt,
            senderShortName: node?.shortName ?? "",
            senderColorHex: node?.colorHex ?? "",
            senderNote: node?.note ?? "",
            hopCount: packet.viaMqtt ? nil : Self.hopCount(hopStart: packet.hopStart, hopLimit: packet.hopLimit),
            receivedSnr: packet.viaMqtt || packet.rxSnr == 0 ? nil : packet.rxSnr,
            receivedRssi: packet.viaMqtt || packet.rxRssi == 0 ? nil : Int(packet.rxRssi)
        )

        switch route {
        case .ignoreForeignUnicast:
            return
        case .channelFeed:
            deliver(message)
        case .directMessageFromUs:
            appState?.addOrUpdateDM(message, myNodeId: myNodeId, partnerNodeId: packet.to)
            coreDataStore?.upsertMessage(
                message,
                isDirect: true,
                partnerNodeId: packet.to,
                partnerName: nodeDisplayName(packet.to)
            )
        case .directMessageToUs(let showPlaceholder):
            // Hidden chat: decided before buffering, so a later decrypt cannot bring back
            // a message the gate dropped (its stand-in rx_time would be the receive time).
            // A silently buffered info-request reply is not chat and leaves the gate alone.
            var isFresh = false
            if showPlaceholder {
                guard let fresh = passHiddenChatGate(for: packet) else { return }
                isFresh = fresh
            }
            // Keep the ciphertext: it is decrypted once the sender's key arrives.
            message.cipher = ciphertext
            pendingPki.add(PendingPkiEntry(
                packetId: packet.id,
                from: packet.from,
                to: packet.to,
                channel: packet.channel,
                blob: ciphertext,
                receivedAt: Date(),
                messageId: showPlaceholder ? message.id : nil
            ))
            guard showPlaceholder else {
                // Most likely the answer to an explicit info request, not chat.
                AppLogger.shared.log(
                    "[PKI] Encrypted reply from \(nodeDisplayName(packet.from)) buffered silently (recent info request)",
                    debug: true
                )
                return
            }
            appState?.addOrUpdateDM(message, myNodeId: myNodeId, partnerNodeId: packet.from)
            if isFresh { appState?.markFreshDirectMessage(message.id, partner: packet.from) }
            coreDataStore?.upsertMessage(
                message,
                isDirect: true,
                partnerNodeId: packet.from,
                partnerName: nodeDisplayName(packet.from)
            )
            requestNodeInfoIfAllowed(node: packet.from, channel: packet.channel, burstGuard: false)
        }
    }

    // MARK: - Late PKI Decryption

    /// `MeshPacket.channel` value for entries whose receive channel is unknown
    /// (restored from history); resolves to the node's last good channel.
    private static let unknownPacketChannel = UInt32.max

    private func noteGoodChannel(for packet: Meshtastic_MeshPacket) {
        guard packet.from != 0, packet.from != myNodeId, packet.channel <= 7 else { return }
        lastGoodChannel[packet.from] = packet.channel
    }

    /// Sends an automatic NodeInfo request (carrying our own key) when the throttle allows it.
    private func requestNodeInfoIfAllowed(
        node: UInt32,
        channel: UInt32?,
        force: Bool = false,
        burstGuard: Bool
    ) {
        guard myNodeId != 0, node != 0, node != myNodeId, node != EncryptedPacketRoute.broadcastAddress else {
            return
        }
        guard nodeInfoRequestThrottle.shouldRequest(node: node, force: force, burstGuard: burstGuard) else {
            AppLogger.shared.log(
                "[NodeInfoReq] Skipped \(String(format: "!%08x", node)) (rate-limited)",
                debug: SettingsService.shared.debugDevice
            )
            return
        }
        Task {
            let sent = await self.sendInfoRequest(.userInfo, to: node, channel: channel)
            AppLogger.shared.log(
                "[NodeInfoReq] Automatic request to \(String(format: "!%08x", node)) sent=\(sent) force=\(force)",
                debug: true
            )
        }
    }

    /// Our own `User` for NodeInfo requests: the device's owner record when cached,
    /// completed from `myNodeInfo` and our public key.
    private func makeOwnUser() -> Meshtastic_User {
        let myInfo = appState?.myNodeInfo
        return Self.makeOwnUser(
            base: rawOwner,
            myNodeId: myNodeId,
            longName: myInfo?.longName ?? "",
            shortName: myInfo?.shortName ?? "",
            hardwareModelRaw: myInfo?.hardwareModelRaw ?? 0,
            fallbackPublicKey: ownSecurityPublicKey ?? NodeKeyService.shared.publicKey(for: myNodeId)
        )
    }

    nonisolated static func makeOwnUser(
        base: Meshtastic_User?,
        myNodeId: UInt32,
        longName: String,
        shortName: String,
        hardwareModelRaw: Int,
        fallbackPublicKey: Data?
    ) -> Meshtastic_User {
        var user = base ?? Meshtastic_User()
        let idHex = String(format: "!%08x", myNodeId)
        user.id = idHex
        if user.longName.isEmpty {
            user.longName = longName.isEmpty ? idHex : longName
        }
        if user.shortName.isEmpty {
            user.shortName = shortName.isEmpty ? String(idHex.suffix(4)) : shortName
        }
        if user.hwModel == .unset, hardwareModelRaw != 0,
           let model = Meshtastic_HardwareModel(rawValue: hardwareModelRaw) {
            user.hwModel = model
        }
        if user.isLicensed {
            // Licensed (ham) operators must not use PKI.
            user.publicKey = Data()
        } else if user.publicKey.count != 32, let fallbackPublicKey, fallbackPublicKey.count == 32 {
            user.publicKey = fallbackPublicKey
        }
        return user
    }

    /// Decrypts a buffered PKC blob and parses it as `Meshtastic_Data`.
    nonisolated static func decryptPendingEntry(
        _ entry: PendingPkiEntry,
        senderPublicKey: Data,
        using service: PkiDecryptionService = .shared
    ) -> Meshtastic_Data? {
        guard let plaintext = service.tryDecrypt(
            ciphertext: entry.blob,
            senderPublicKey: senderPublicKey,
            fromNode: entry.from,
            packetId: entry.packetId
        ) else { return nil }
        return try? Meshtastic_Data(serializedBytes: plaintext)
    }

    private func knownPublicKey(for node: UInt32, announcedKey: Data?) -> Data? {
        if let stored = NodeKeyService.shared.publicKey(for: node), stored.count == 32 { return stored }
        if let live = appState?.node(forId: node)?.publicKey, live.count == 32 { return live }
        if let announcedKey, announcedKey.count == 32 { return announcedKey }
        return nil
    }

    /// Decrypts every buffered packet of `node` once its public key is known.
    private func retryPendingPki(for node: UInt32, announcedKey: Data? = nil) {
        guard pendingPki.count(for: node) > 0,
              PkiDecryptionService.shared.hasPrivateKey,
              let senderKey = knownPublicKey(for: node, announcedKey: announcedKey)
        else { return }

        let resolved = pendingPki.resolve(for: node) { entry in
            Self.decryptPendingEntry(entry, senderPublicKey: senderKey)
        }
        for (entry, data) in resolved {
            AppLogger.shared.log(
                "[PKI] Late-decrypted packet from \(nodeDisplayName(node)) portnum=\(data.portnum)",
                debug: true
            )
            dispatchLateDecrypted(data, entry: entry)
        }
    }

    /// After our private key loads: sweep all buffered packets whose sender key is known.
    private func retryAllPendingPkiWithKnownKeys() {
        guard PkiDecryptionService.shared.hasPrivateKey else { return }
        for node in pendingPki.nodeIds {
            retryPendingPki(for: node)
        }
    }

    /// Re-buffers restored DMs that still carry ciphertext, so late decryption
    /// also works across restarts, and asks one still-unknown sender for its key.
    private func restorePendingPkiFromHistory() {
        guard let appState, myNodeId != 0 else { return }
        var senders = Set<UInt32>()
        for (partnerId, conversation) in appState.dmConversations where partnerId != myNodeId {
            for message in conversation.messages where message.canRetryDecrypt && message.fromId == partnerId {
                guard let entry = pendingEntry(for: message) else { continue }
                pendingPki.add(entry)
                senders.insert(partnerId)
            }
        }
        guard !senders.isEmpty else { return }
        retryAllPendingPkiWithKnownKeys()
        for sender in senders.sorted() where pendingPki.count(for: sender) > 0 {
            requestNodeInfoIfAllowed(node: sender, channel: nil, burstGuard: true)
        }
    }

    private func pendingEntry(for message: MessageItem) -> PendingPkiEntry? {
        guard let blob = message.cipher, !blob.isEmpty,
              let packetId = message.packetId,
              message.fromId != 0
        else { return nil }
        return PendingPkiEntry(
            packetId: packetId,
            from: message.fromId,
            to: myNodeId,
            channel: Self.unknownPacketChannel,
            blob: blob,
            receivedAt: Date(),
            messageId: message.id
        )
    }

    /// 🔑 action: decrypt now with the known key, otherwise force a NodeInfo request.
    func retryDecryption(of message: MessageItem) {
        guard message.canRetryDecrypt, let entry = pendingEntry(for: message) else {
            AppLogger.shared.log("[PKI] Retry skipped: message has no stored ciphertext", debug: true)
            return
        }
        pendingPki.add(entry)
        retryPendingPki(for: entry.from)
        if pendingPki.contains(packetId: entry.packetId, for: entry.from) {
            requestNodeInfoIfAllowed(node: entry.from, channel: nil, force: true, burstGuard: false)
        }
    }

    /// Routes a late-decrypted packet by portnum: text updates the placeholder in
    /// place, everything else goes through the normal handlers.
    private func dispatchLateDecrypted(_ data: Meshtastic_Data, entry: PendingPkiEntry) {
        var packet = Meshtastic_MeshPacket()
        packet.from = entry.from
        packet.to = entry.to
        packet.id = entry.packetId
        packet.channel = EncryptedPacketRoute.nodeInfoRequestChannel(
            requested: entry.channel,
            lastGoodChannel: lastGoodChannel[entry.from]
        )
        packet.pkiEncrypted = true
        // The placeholder's receive time, so the fallback path does not stamp "now".
        packet.rxTime = UInt32(clamping: Int(entry.receivedAt.timeIntervalSince1970))
        packet.decoded = data

        switch data.portnum {
        case .textMessageApp:
            if data.emoji != 0 || !applyLateDecryptedText(data, entry: entry) {
                handleTextMessage(data: data, packet: packet)
            }
        case .positionApp:       handlePosition(data: data, packet: packet)
        case .nodeinfoApp:       handleNodeInfoPacket(data: data, packet: packet)
        case .routingApp:        handleRoutingPacket(data: data, packet: packet)
        case .telemetryApp:      handleTelemetry(data: data, packet: packet)
        case .paxcounterApp:     handlePaxCounter(data: data, packet: packet)
        case .tracerouteApp:     handleTraceroutePacket(data: data, packet: packet)
        case .nodeStatusApp:     handleNodeStatusPacket(data: data, packet: packet)
        default:
            AppLogger.shared.log("[PKI] Late-decrypted portnum \(data.portnum) not handled", debug: true)
        }
    }

    /// Replaces the encrypted placeholder bubble with the decrypted text in
    /// `AppState` and Core Data. Returns `false` when there is no placeholder.
    private func applyLateDecryptedText(_ data: Meshtastic_Data, entry: PendingPkiEntry) -> Bool {
        // Handled by dropping it: `false` would hand the text to `handleTextMessage`.
        if isFromIgnoredNode(entry.from) { return true }
        guard let appState,
              let conversation = appState.dmConversations[entry.from],
              let placeholder = conversation.messages.first(where: {
                  (entry.messageId != nil && $0.id == entry.messageId)
                      || ($0.isEncrypted && $0.fromId == entry.from && $0.packetId == entry.packetId)
              }),
              let parsed = Self.chatText(from: data.payload)
        else { return false }

        let hasAlertBell = parsed.hasAlertBell
        let message = placeholder.applyingLateDecryption(
            text: parsed.text,
            hasAlertBell: hasAlertBell,
            replyToPacketId: data.replyID == 0 ? nil : data.replyID
        )
        // The chat was hidden after the placeholder arrived: update it quietly.
        let isHidden = chatSettings.isDirectMessageChatHidden(entry.from)
        appState.addOrUpdateDM(message, myNodeId: myNodeId, partnerNodeId: entry.from, markUnread: !isHidden)
        coreDataStore?.upsertMessage(
            message,
            isDirect: true,
            partnerNodeId: entry.from,
            partnerName: nodeDisplayName(entry.from)
        )
        messageLogger.logDirectMessage(message, partnerName: message.from, partnerNodeId: entry.from)
        guard !isHidden else { return true }
        if hasAlertBell { triggerAlertBell(message) }
        MessageNotificationService.shared.handleIncoming(
            message,
            conversation: String(localized: "Direct message"),
            target: .directMessage(entry.from),
            messageDate: entry.receivedAt,
            isOwn: false,
            isInitializing: isInitializing,
            mentionsMe: Mention.mentions(parsed.text, nodeId: myNodeId),
            mentionName: mentionNameResolver
        )
        NotificationCenter.default.post(
            name: .incomingDirectMessage,
            object: nil,
            userInfo: [
                "partnerId": entry.from,
                "message": message,
                "messageDate": entry.receivedAt,
                "isInitializing": isInitializing,
            ]
        )
        return true
    }

    // MARK: - Emoji Reaction

    private func handleEmojiReaction(data: Meshtastic_Data, packet: Meshtastic_MeshPacket) {
        let targetPacketId = data.replyID
        let emojiStr = Self.decodeEmojiReaction(data)
        let isBroadcast = packet.to == 0xFFFFFFFF || packet.to == 0
        let context: MessageStorageContext
        if isBroadcast {
            context = .channel(resolvedChannelIndex(for: packet.channel))
        } else {
            let partnerId = packet.from == myNodeId ? packet.to : packet.from
            context = .directMessage(partnerNodeId: partnerId)
        }

        appState?.addReaction(
            emoji: emojiStr,
            from: packet.from,
            toPacketId: targetPacketId,
            context: context
        )

        if SettingsService.shared.debugMessages {
            AppLogger.shared.log("[Reaction] \(nodeDisplayName(packet.from)) reacted \(emojiStr) to packet \(targetPacketId)", debug: true)
        }
    }

    func sendEmojiReaction(_ emoji: String, toPacketId: UInt32, toNodeId: UInt32 = 0xFFFFFFFF, channelIndex: Int = 0) async {
        let packetId = UInt32.random(in: UInt32(UInt8.max)..<UInt32.max)

        var packet = Meshtastic_MeshPacket()
        packet.from = myNodeId
        packet.id = packetId
        packet.to = toNodeId
        packet.channel = UInt32(channelIndex)
        packet.hopLimit = 7
        packet.wantAck = true

        let data = Self.makeEmojiReactionData(emoji: emoji, replyID: toPacketId)

        packet.decoded = data
        if await sendToRadio(packet: packet) {
            raiseLocalPacketSent(packet)
        }

        // Apply reaction locally
        let context: MessageStorageContext = (toNodeId == 0xFFFFFFFF || toNodeId == 0)
            ? .channel(channelIndex)
            : .directMessage(partnerNodeId: toNodeId)
        appState?.addReaction(
            emoji: emoji,
            from: myNodeId,
            toPacketId: toPacketId,
            context: context
        )
    }

    /// Meshtastic uses `emoji` as a boolean marker. The actual (possibly
    /// multi-scalar) emoji is UTF-8 encoded in the payload.
    nonisolated static func decodeEmojiReaction(_ data: Meshtastic_Data) -> String {
        if let payloadEmoji = String(bytes: data.payload, encoding: .utf8),
           !payloadEmoji.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return payloadEmoji
        }

        // Compatibility with older MeshHessen builds that incorrectly stored a
        // single Unicode scalar in the marker field.
        if data.emoji > 1,
           let scalar = Unicode.Scalar(data.emoji),
           !CharacterSet.controlCharacters.contains(scalar) {
            return String(scalar)
        }

        return "👍"
    }

    nonisolated static func makeEmojiReactionData(emoji: String, replyID: UInt32) -> Meshtastic_Data {
        var data = Meshtastic_Data()
        data.portnum = .textMessageApp
        data.payload = Data(emoji.utf8)
        data.replyID = replyID
        data.emoji = 1
        return data
    }

    /// Builds a regular text payload, optionally referencing another packet.
    /// An emoji marker is deliberately not set so replies remain distinct from reactions.
    nonisolated static func makeTextMessageData(text: String, replyToPacketId: UInt32? = nil) -> Meshtastic_Data {
        TextMessageBudget.textMessageData(text: text, replyToPacketId: replyToPacketId)
    }

    // MARK: - Routing / ACK

    /// Maps the firmware 2.8 `ack_proof_status` of a routing packet to the app model.
    nonisolated static func ackProof(from status: Meshtastic_MeshPacket.AckProofStatus) -> AckProof {
        AckProof(rawValue: status.rawValue) ?? .absent
    }

    private func handleRoutingPacket(data: Meshtastic_Data, packet: Meshtastic_MeshPacket) {
        guard data.requestID != 0 else { return }

        let errorCode = Self.routingErrorCode(from: data.payload)
        let routingError = RoutingError.from(code: errorCode)
        if routingError == .unknown {
            AppLogger.shared.log(
                "[ACK] Unknown routing error code \(errorCode) for requestId=\(data.requestID)",
                debug: true
            )
        }
        let matchedAdminRequest = adminRoutingTracker.record(
            requestID: data.requestID,
            sourceNodeID: packet.from,
            error: routingError
        )
        if matchedAdminRequest, routingError != .none {
            AppLogger.shared.log(
                "[Admin] Routing NACK correlated with packetID=\(data.requestID): \(routingError.display)",
                debug: true
            )
        }
        if routingError != .none, let refused = takeTrackedRequest(data.requestID) {
            pendingTraceroutes.removeValue(forKey: data.requestID)
            AppLogger.shared.log(
                "[Request] \(refused.kind) to \(String(format: "!%08x", refused.dest)) refused: \(routingError.wireName)"
            )
            onRequestRefused?(refused.dest, refused.kind, routingError)
        }
        // Only our own message counts (packet ids are not unique across senders);
        // its conversation comes from the message, not from who answered.
        let ownMessage = appState?.findOwnMessage(packetId: data.requestID, myNodeId: myNodeId)
        let storageContext: MessageStorageContext? = ownMessage.map { message in
            message.isDirect ? .directMessage(partnerNodeId: message.toId) : .channel(message.channelIndex)
        }
        // Who answered decides: the addressee is a receipt, our own node's implicit
        // ACK (a relay repeated the packet) means forwarded (Android/Windows rules).
        let event = DeliveryEvent(
            fromId: packet.from,
            error: routingError,
            relayNode: packet.relayNode,
            bearer: RelayBearer(packet.transportMechanism),
            ackProof: Self.ackProof(from: packet.ackProofStatus)
        )
        appState?.applyDelivery(
            requestId: data.requestID,
            event: event,
            myNodeId: myNodeId,
            context: storageContext,
            ackProof: event.ackProof
        )
        coreDataStore?.updateDeliveryState(
            requestId: data.requestID,
            event: event,
            myNodeId: myNodeId,
            storageContext: storageContext
        )

        if routingError == .none {
            telemetryDatabase.markAckReceived(packetId: data.requestID)
        }

        if routingError == .none {
            AppLogger.shared.log(
                "[ACK] Routing ACK for requestId=\(data.requestID) from \(String(format: "!%08x", packet.from))"
                    + (packet.relayNode != 0 ? String(format: " (relay …%02x)", packet.relayNode) : "")
                    + (event.bearer != .unknown ? " via \(event.bearer)" : ""),
                debug: SettingsService.shared.debugMessages
            )
        } else {
            AppLogger.shared.log(
                "[ACK] Routing NACK for requestId=\(data.requestID) from \(String(format: "!%08x", packet.from)): "
                    + "\(routingError.wireName) (canRetry=\(routingError.canRetry))",
                debug: SettingsService.shared.debugMessages
            )
        }
    }

    /// The `error_reason` of a Routing payload, 0 (success) when it is not set.
    /// The payload comes from the mesh: one that does not decode returns -1, which maps
    /// to `RoutingError.unknown`, so a damaged packet never reads as delivered.
    nonisolated static func routingErrorCode(from payload: Data) -> Int {
        guard let routing = try? Meshtastic_Routing(serializedBytes: payload) else { return -1 }
        return routing.errorReason.rawValue
    }

    /// Decodes a protobuf varint at the given index. Returns (value, bytesConsumed).
    private func decodeVarint(_ data: Data, from start: Data.Index) -> (UInt64, Int) {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var idx = start
        while idx < data.endIndex {
            let byte = data[idx]
            result |= UInt64(byte & 0x7F) << shift
            idx += 1
            if byte & 0x80 == 0 {
                return (result, idx - start)
            }
            shift += 7
            if shift >= 64 { return (0, 0) }
        }
        return (0, 0)
    }

    // MARK: - Position

    private func handlePosition(data: Meshtastic_Data, packet: Meshtastic_MeshPacket) {
        guard let pos = try? Meshtastic_Position(serializedBytes: data.payload) else {
            AppLogger.shared.log("[Protocol] Position parse failed from \(String(format: "!%08x", packet.from))", debug: SettingsService.shared.debugDevice)
            return
        }
        guard pos.latitudeI != 0 || pos.longitudeI != 0 else { return }

        let lat = Double(pos.latitudeI) / 1e7
        let lon = Double(pos.longitudeI) / 1e7
        let alt = Int(pos.altitude)
        guard GeoMath.isValidCoordinate(latitude: lat, longitude: lon) else {
            AppLogger.shared.log("[Protocol] Ignored invalid position from \(String(format: "!%08x", packet.from))")
            return
        }

        if let node = appState?.node(forId: packet.from) {
            node.latitude = lat
            node.longitude = lon
            node.altitude = alt
            node.groundSpeed = pos.groundSpeed
            node.groundTrack = pos.groundTrack
            appState?.recalculateDistance(for: packet.from)
        } else {
            bufferPendingPosition(nodeId: packet.from, latitude: lat, longitude: lon, altitude: alt)
        }

        telemetryDatabase.insertNodePosition(
            nodeId: packet.from,
            latitude: lat,
            longitude: lon,
            altitude: alt,
            groundSpeed: pos.groundSpeed,
            groundTrack: pos.groundTrack,
            timestamp: heardAt(packet)
        )

        // Location logging
        if SettingsService.shared.locationLoggingEnabled {
            let name = appState?.node(forId: packet.from)?.name ?? String(format: "!%08x", packet.from)
            LocationLogger.shared.logPosition(nodeId: packet.from, name: name, latitude: lat, longitude: lon, altitude: alt)
        }
    }

    private func bufferPendingPosition(nodeId: UInt32, latitude: Double, longitude: Double, altitude: Int) {
        let now = Date()
        pendingPositions = pendingPositions.filter {
            now.timeIntervalSince($0.value.receivedAt) <= Self.pendingPositionLifetime
        }
        if pendingPositions[nodeId] == nil, pendingPositions.count >= Self.maxPendingPositions,
           let oldest = pendingPositions.min(by: { $0.value.receivedAt < $1.value.receivedAt })?.key {
            pendingPositions.removeValue(forKey: oldest)
        }
        pendingPositions[nodeId] = PendingPosition(
            latitude: latitude,
            longitude: longitude,
            altitude: altitude,
            receivedAt: now
        )
        AppLogger.shared.log(
            "[Protocol] Buffered position for unknown node \(String(format: "!%08x", nodeId))",
            debug: SettingsService.shared.debugDevice
        )
    }

    /// Applies (and removes) a buffered position once the node is known.
    private func applyPendingPosition(to nodeId: UInt32) {
        guard let pending = pendingPositions.removeValue(forKey: nodeId) else { return }
        guard Date().timeIntervalSince(pending.receivedAt) <= Self.pendingPositionLifetime,
              let node = appState?.node(forId: nodeId) else { return }
        node.latitude = pending.latitude
        node.longitude = pending.longitude
        node.altitude = pending.altitude
        appState?.recalculateDistance(for: nodeId)
        AppLogger.shared.log(
            "[Protocol] Applied buffered position to \(node.nodeId)",
            debug: SettingsService.shared.debugDevice
        )
    }

    /// Restores the last stored position of nodes the radio no longer has a
    /// position for. Existing positions are never overwritten.
    @discardableResult
    func backfillStoredPositions() async -> Int {
        let stored = await telemetryDatabase.latestNodePositions()
        guard let appState, !stored.isEmpty else { return 0 }
        var restored = 0
        for (nodeId, position) in stored {
            guard let node = appState.node(forId: nodeId),
                  node.latitude == nil || node.longitude == nil else { continue }
            node.latitude = position.latitude
            node.longitude = position.longitude
            node.altitude = position.altitude
            appState.recalculateDistance(for: nodeId)
            restored += 1
        }
        AppLogger.shared.log("[Protocol] Restored \(restored) node positions from the position history", debug: true)
        return restored
    }

    /// Restores statuses the radio has not re-broadcast yet (devices only send
    /// them about every 12 h). Only nodes without a live status are touched.
    @discardableResult
    func backfillStoredNodeStatuses() async -> Int {
        let stored = await telemetryDatabase.nodeStatuses()
        guard let appState, !stored.isEmpty else { return 0 }
        var restored = 0
        for (nodeId, status) in stored {
            guard let node = appState.node(forId: nodeId), node.status.isEmpty else { continue }
            node.status = status
            restored += 1
        }
        AppLogger.shared.log("[Protocol] Restored \(restored) node statuses from the database", debug: true)
        return restored
    }

    // MARK: - NodeStatus (portnum 36)

    /// Decodes a `StatusMessage` payload into its trimmed text. An empty string
    /// means the node cleared its status; `nil` means the payload is invalid.
    nonisolated static func nodeStatusText(from payload: Data) -> String? {
        guard let message = try? Meshtastic_StatusMessage(serializedBytes: payload) else { return nil }
        return message.status.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func handleNodeStatusPacket(data: Meshtastic_Data, packet: Meshtastic_MeshPacket) {
        guard let status = Self.nodeStatusText(from: data.payload) else {
            AppLogger.shared.log(
                "[Protocol] NodeStatus parse failed from \(String(format: "!%08x", packet.from))",
                debug: SettingsService.shared.debugDevice
            )
            return
        }
        // Unknown senders are only persisted; the backfill applies it once they appear.
        appState?.node(forId: packet.from)?.status = status
        telemetryDatabase.upsertNodeStatus(nodeId: packet.from, status: status, timestamp: Date())
        AppLogger.shared.log(
            "[Protocol] NodeStatus from \(nodeDisplayName(packet.from)): \(status.isEmpty ? "<cleared>" : status)",
            debug: true
        )
    }

    // MARK: - NodeInfo (portnum 4)

    private func handleNodeInfoPacket(data: Meshtastic_Data, packet: Meshtastic_MeshPacket) {
        guard let user = try? Meshtastic_User(serializedBytes: data.payload) else {
            AppLogger.shared.log("[Protocol] NodeInfo(user) parse failed from \(String(format: "!%08x", packet.from))", debug: SettingsService.shared.debugDevice)
            return
        }

        // Identity gate, as for the device's NodeDB rows (see `admitIdentity`).
        guard admitIdentity(nodeNum: packet.from, publicKey: user.publicKey, name: user.longName) else { return }

        // If this is our own node
        if packet.from == myNodeId || myNodeId == 0 {
            // Only cache once the identity is known: a foreign user (with its
            // public key) must never become the base of our own set_owner.
            if packet.from == myNodeId, myNodeId != 0 {
                rawOwner = user
            }
            let existingFW = appState?.myNodeInfo?.firmwareVersion ?? ""
            let hwModel = user.hwModel != .unset ? hardwareModelName(user.hwModel) : (appState?.myNodeInfo?.hardwareModel ?? "Unknown")
            var myInfo = MyNodeInfo(
                nodeId: packet.from,
                shortName: user.shortName,
                longName: user.longName,
                hardwareModel: hwModel,
                firmwareVersion: existingFW
            )
            if user.hwModel != .unset { myInfo.hardwareModelRaw = user.hwModel.rawValue }
            applyCachedDeviceInfo(to: &myInfo)
            appState?.myNodeInfo = myInfo
        }

        let nodeId = packet.from
        let node = makeNodeInfo(from: user, num: nodeId)
        let hasRealUser = AppState.hasRealUserNames(node)
        if !hasRealUser { applyStoredIdentity(to: node) }
        appState?.upsertNode(node)
        applyPendingPosition(to: nodeId)
        // A User packet never carries a position: persist the merged node so
        // the stored coordinates, battery and SNR are not overwritten with nil.
        coreDataStore?.upsertNode(appState?.node(forId: nodeId) ?? node)
        if hasRealUser { rememberIdentity(of: appState?.node(forId: nodeId) ?? node) }
        retryPendingPki(for: nodeId, announcedKey: user.publicKey)
    }

    // MARK: - NodeInfo (from NodeInfo message)

    private func handleNodeInfo(_ info: Meshtastic_NodeInfo) {
        let user = info.user
        // Identity gate (FW 2.8: number = crc32(public key)): a node that reappears under
        // its key-derived number takes its history along; the stale row of a number whose
        // node moved on is dropped.
        guard admitIdentity(nodeNum: info.num, publicKey: user.publicKey, name: user.longName) else {
            let target = resolveRetiredNode(info.num)
            if info.isFavorite, target != 0, target != myNodeId { onRetiredFavorite?(target) }
            return
        }
        let node = makeNodeInfo(from: user, num: info.num)
        let hasRealUser = AppState.hasRealUserNames(node)
        // A row without user: names, hardware and role from an earlier session.
        if !hasRealUser { applyStoredIdentity(to: node) }

        // Apply GPS if present
        let position = info.position
        if position.latitudeI != 0 || position.longitudeI != 0,
           GeoMath.isValidCoordinate(
               latitude: Double(position.latitudeI) / 1e7,
               longitude: Double(position.longitudeI) / 1e7
           ) {
            node.latitude = Double(position.latitudeI) / 1e7
            node.longitude = Double(position.longitudeI) / 1e7
            node.altitude = Int(position.altitude)
            node.groundSpeed = position.groundSpeed
            node.groundTrack = position.groundTrack
        }

        // Apply telemetry
        node.snrFloat = info.snr
        node.snr = info.snr != 0 ? String(format: "%.1f dB", info.snr) : "-"
        node.lastHeard = Int32(bitPattern: info.lastHeard)
        node.lastSeen = info.lastHeard > 0 ? formatTimestamp(Int(info.lastHeard)) : "-"
        let metrics = info.deviceMetrics
        node.batteryLevel = metrics.batteryLevel
        node.viaMqtt = info.viaMqtt
        node.hopsAway = info.hasHopsAway ? Int(info.hopsAway) : nil
        node.isFavorite = info.isFavorite
        node.isIgnored = info.isIgnored
        node.isKeyManuallyVerified = info.isKeyManuallyVerified
        node.isOwnNode = info.num == myNodeId
        node.signsPackets = info.hasXeddsaSigned_p
        if FirmwareCapabilities.supportsV28(appState?.myNodeInfo?.firmwareVersion) {
            node.heardOnCurrentLora = info.heardOnCurrentLora
        }

        // Apply saved color/note from settings
        node.colorHex = SettingsService.shared.colorHex(for: info.num)
        node.note = SettingsService.shared.note(for: info.num)

        if info.num == myNodeId {
            rawOwner = user
            let existingFW = appState?.myNodeInfo?.firmwareVersion ?? ""
            let hwModel = user.hwModel != .unset ? hardwareModelName(user.hwModel) : (appState?.myNodeInfo?.hardwareModel ?? "Unknown")
            // `node` carries the stored names when the row has no user.
            var myInfo = MyNodeInfo(
                nodeId: info.num,
                shortName: node.shortName,
                longName: node.longName,
                hardwareModel: hwModel,
                firmwareVersion: existingFW
            )
            if user.hwModel != .unset { myInfo.hardwareModelRaw = user.hwModel.rawValue }
            applyCachedDeviceInfo(to: &myInfo)
            appState?.myNodeInfo = myInfo
        }

        appState?.upsertNode(node, refreshNodeDatabaseFlags: true)
        applyPendingPosition(to: info.num)
        coreDataStore?.upsertNode(appState?.node(forId: info.num) ?? node)
        if hasRealUser { rememberIdentity(of: appState?.node(forId: info.num) ?? node) }
        retryPendingPki(for: info.num, announcedKey: user.publicKey)

        AppLogger.shared.log("[Protocol] NodeInfo: \(node.name) (\(node.nodeId))", debug: SettingsService.shared.debugDevice)
    }

    // MARK: - Channel

    private func handleChannel(_ channel: Meshtastic_Channel, sourceNodeID: UInt32) {
        if sourceNodeID == myNodeId {
            reportedChannelSlots.insert(Int(channel.index))
            if channel.role == .disabled {
                rawChannels.removeValue(forKey: Int(channel.index))
            } else {
                rawChannels[Int(channel.index)] = channel
            }
        }

        if isCollectingChannelSnapshot {
            guard tempChannels.record(channel, from: sourceNodeID) else { return }
            AppLogger.shared.log(
                "[Protocol] Channel slot \(channel.index) received (\(channel.role)); "
                    + "\(tempChannels.receivedIndices.count)/\(tempChannels.requestedIndices.count)",
                debug: SettingsService.shared.debugDevice
            )
            return
        }

        if channel.role == .disabled {
            appState?.channels.removeAll { $0.id == Int(channel.index) }
            AppLogger.shared.log(
                "[Protocol] Channel \(channel.index) disabled",
                debug: SettingsService.shared.debugDevice
            )
            if !isInitializing { onChannelsChanged?() }
            return
        }
        let info = Self.channelInfo(from: channel)
        if let idx = appState?.channels.firstIndex(where: { $0.id == info.id }) {
            appState?.channels[idx] = info
        } else {
            appState?.channels.append(info)
        }
        appState?.channels.sort { $0.id < $1.id }
        coreDataStore?.upsertChannel(info)
        if !isInitializing { onChannelsChanged?() }

        AppLogger.shared.log(
            "[Protocol] Channel \(channel.index): \(info.name) [\(info.role)]",
            debug: SettingsService.shared.debugDevice
        )
    }

    /// On-air names of the own channels with MQTT downlink, or nil while the handshake is
    /// still loading the channels.
    var mqttDownlinkChannelNames: [String]? {
        guard !isInitializing else { return nil }
        let lora = receivedConfigs[.lora]?.lora
        return rawChannels.values
            .filter { $0.role != .disabled && $0.settings.downlinkEnabled }
            .sorted { $0.index < $1.index }
            .map {
                ChannelCrypto.effectiveName(
                    settingsName: $0.settings.name,
                    usePreset: lora?.usePreset ?? true,
                    modemPreset: lora?.modemPreset
                )
            }
    }

    nonisolated static func channelInfo(from channel: Meshtastic_Channel) -> ChannelInfo {
        let name = extractChannelName(channel)
        let s = channel.settings
        let pskBase64 = s.psk.base64EncodedString()
        return ChannelInfo(
            id: Int(channel.index),
            name: name,
            psk: pskBase64,
            role: channel.role == .primary ? "PRIMARY" : "SECONDARY",
            uplinkEnabled: s.uplinkEnabled,
            downlinkEnabled: s.downlinkEnabled,
            useAead: s.useAead,
            positionPrecision: Int(s.moduleSettings.positionPrecision)
        )
    }

    private func finishChannelSnapshot() {
        defer { isCollectingChannelSnapshot = false }
        guard tempChannels.isComplete else {
            let missing = tempChannels.requestedIndices.subtracting(tempChannels.receivedIndices).sorted()
            AppLogger.shared.log(
                "[Protocol] Channel snapshot incomplete; preserving current channels. Missing slots: \(missing)",
                debug: true
            )
            return
        }

        if tempChannels.targetNodeID == myNodeId {
            rawChannels = Dictionary(
                tempChannels.activeChannels.map { (Int($0.index), $0) },
                uniquingKeysWith: { _, latest in latest }
            )
        }
        let activeChannels = tempChannels.activeChannels.map { Self.channelInfo(from: $0) }
        appState?.channels = activeChannels
        activeChannels.forEach { coreDataStore?.upsertChannel($0) }
        coreDataStore?.removeChannelsNotIn(indices: Set(activeChannels.map(\.id)))
        AppLogger.shared.log(
            "[Protocol] Published authoritative channel snapshot with \(activeChannels.count) active slots",
            debug: true
        )
        if !isInitializing { onChannelsChanged?() }
    }

    private func beginChannelSnapshot(for targetNodeID: UInt32, requestedIndices: Set<Int> = Set(0..<8)) {
        tempChannels.begin(targetNodeID: targetNodeID, requestedIndices: requestedIndices)
        isCollectingChannelSnapshot = true
    }

    private func cancelChannelSnapshot() {
        isCollectingChannelSnapshot = false
    }

    private nonisolated static func extractChannelName(_ channel: Meshtastic_Channel) -> String {
        let s = channel.settings
        if !s.name.isEmpty { return s.name }
        if channel.role == .primary { return "Default" }
        return "Channel \(channel.index)"
    }

    // MARK: - Config

    private func handleConfig(_ config: Meshtastic_Config) {
        switch config.payloadVariant {
        case .lora:
            receivedConfigs[.lora] = config
            telemetryDatabase.noteRadioSettings(config.lora)
            AppLogger.shared.log("[Protocol] Config: LoRa region=\(config.lora.region.rawValue) modem=\(config.lora.modemPreset.rawValue) hopLimit=\(config.lora.hopLimit) txEnabled=\(config.lora.txEnabled)", debug: SettingsService.shared.debugDevice)
        case .device:
            receivedConfigs[.device] = config
            AppLogger.shared.log("[Protocol] Config: Device", debug: SettingsService.shared.debugDevice)
        case .position:
            receivedConfigs[.position] = config
            AppLogger.shared.log("[Protocol] Config: Position", debug: SettingsService.shared.debugDevice)
        case .power:
            receivedConfigs[.power] = config
            AppLogger.shared.log("[Protocol] Config: Power", debug: SettingsService.shared.debugDevice)
        case .network:
            receivedConfigs[.network] = config
            AppLogger.shared.log("[Protocol] Config: Network wifiEnabled=\(config.network.wifiEnabled) ssid='\(config.network.wifiSsid)' psk=\(config.network.wifiPsk.isEmpty ? "empty" : "set") ntp='\(config.network.ntpServer)'", debug: SettingsService.shared.debugDevice)
        case .display:
            receivedConfigs[.display] = config
            AppLogger.shared.log("[Protocol] Config: Display", debug: SettingsService.shared.debugDevice)
        case .bluetooth:
            receivedConfigs[.bluetooth] = config
            AppLogger.shared.log("[Protocol] Config: Bluetooth", debug: SettingsService.shared.debugDevice)
        case .security:
            receivedConfigs[.security] = config
            let sec = config.security
            if sec.publicKey.count == 32 {
                ownSecurityPublicKey = sec.publicKey
            }
            if !sec.privateKey.isEmpty {
                PkiDecryptionService.shared.setPrivateKey(sec.privateKey)
                retryAllPendingPkiWithKnownKeys()
            }
            AppLogger.shared.log("[Protocol] Config: Security (pubKey=\(sec.publicKey.count)B, privKey=\(sec.privateKey.count)B)", debug: SettingsService.shared.debugDevice)
        case .sessionkey:
            receivedConfigs[.session] = config
            // SessionkeyConfig is an empty message — the actual session key
            // comes via admin.sessionPasskey (handled in handleAdminPacket).
            AppLogger.shared.log("[Protocol] Config: Sessionkey", debug: SettingsService.shared.debugDevice)
        case .deviceUi:
            receivedConfigs[.deviceUI] = config
            AppLogger.shared.log("[Protocol] Config: DeviceUI", debug: SettingsService.shared.debugDevice)
        case .none:
            AppLogger.shared.log("[Protocol] Config received (empty)", debug: SettingsService.shared.debugDevice)
        }
    }

    private func handleModuleConfig(_ moduleConfig: Meshtastic_ModuleConfig) {
        switch moduleConfig.payloadVariant {
        case .mqtt:
            receivedModuleConfigs["mqtt"] = moduleConfig
            onMqttConfigurationReceived?(moduleConfig.mqtt)
            AppLogger.shared.log("[Protocol] ModuleConfig: MQTT", debug: SettingsService.shared.debugDevice)
        case .serial:
            receivedModuleConfigs["serial"] = moduleConfig
            AppLogger.shared.log("[Protocol] ModuleConfig: Serial", debug: SettingsService.shared.debugDevice)
        case .telemetry:
            receivedModuleConfigs["telemetry"] = moduleConfig
            AppLogger.shared.log("[Protocol] ModuleConfig: Telemetry", debug: SettingsService.shared.debugDevice)
        case .externalNotification:
            receivedModuleConfigs[MeshModuleConfigCategory.externalNotification.rawValue] = moduleConfig
        case .storeForward:
            receivedModuleConfigs[MeshModuleConfigCategory.storeForward.rawValue] = moduleConfig
        case .rangeTest:
            receivedModuleConfigs[MeshModuleConfigCategory.rangeTest.rawValue] = moduleConfig
        case .cannedMessage:
            receivedModuleConfigs[MeshModuleConfigCategory.cannedMessage.rawValue] = moduleConfig
        case .audio:
            receivedModuleConfigs[MeshModuleConfigCategory.audio.rawValue] = moduleConfig
        case .remoteHardware:
            receivedModuleConfigs[MeshModuleConfigCategory.remoteHardware.rawValue] = moduleConfig
        case .neighborInfo:
            receivedModuleConfigs[MeshModuleConfigCategory.neighborInfo.rawValue] = moduleConfig
        case .ambientLighting:
            receivedModuleConfigs[MeshModuleConfigCategory.ambientLighting.rawValue] = moduleConfig
        case .detectionSensor:
            receivedModuleConfigs[MeshModuleConfigCategory.detectionSensor.rawValue] = moduleConfig
        case .paxcounter:
            receivedModuleConfigs[MeshModuleConfigCategory.paxcounter.rawValue] = moduleConfig
        case .statusmessage:
            receivedModuleConfigs[MeshModuleConfigCategory.statusMessage.rawValue] = moduleConfig
        case .trafficManagement:
            receivedModuleConfigs[MeshModuleConfigCategory.trafficManagement.rawValue] = moduleConfig
        case .tak:
            receivedModuleConfigs[MeshModuleConfigCategory.tak.rawValue] = moduleConfig
        case .meshBeacon:
            receivedModuleConfigs[MeshModuleConfigCategory.meshBeacon.rawValue] = moduleConfig
        case nil:
            AppLogger.shared.log("[Protocol] ModuleConfig received (empty)", debug: SettingsService.shared.debugDevice)
        }
    }

    // MARK: - Admin

    private func handleAdminPacket(data: Meshtastic_Data, packet: Meshtastic_MeshPacket) {
        guard let admin = try? Meshtastic_AdminMessage(serializedBytes: data.payload) else {
            AppLogger.shared.log("[Protocol] Admin parse failed from \(String(format: "!%08x", packet.from))", debug: true)
            return
        }

        AppLogger.shared.log("[Protocol] Admin response: \(String(describing: admin.payloadVariant)), passkey=\(admin.sessionPasskey.count) bytes", debug: true)

        adminResponseSequence &+= 1
        adminResponses.append(
            AdminResponseRecord(
                sequence: adminResponseSequence,
                sourceNodeID: packet.from,
                requestID: data.requestID,
                message: admin
            )
        )
        if adminResponses.count > 512 {
            adminResponses.removeFirst(adminResponses.count - 512)
        }

        // Session keys are scoped to the responding node and expire after five
        // minutes. Keeping remote keys separate prevents a remote read from
        // invalidating subsequent local configuration writes.
        if !admin.sessionPasskey.isEmpty {
            if packet.from == myNodeId {
                sessionPasskey = admin.sessionPasskey
                localSessionPasskeyDate = Date()
            } else if packet.from != 0 {
                remoteSessionPasskeys[packet.from] = admin.sessionPasskey
                remoteSessionPasskeyDates[packet.from] = Date()
            }
            AppLogger.shared.log("[Protocol] Session passkey updated for \(String(format: "!%08x", packet.from)) (\(admin.sessionPasskey.count) bytes)", debug: true)
        }

        switch admin.payloadVariant {
        case .getChannelResponse(let channel):
            if packet.from == myNodeId {
                handleChannel(channel, sourceNodeID: packet.from)
            }
        case .getOwnerResponse(let owner):
            if packet.from == myNodeId {
                rawOwner = owner
                appState?.myNodeInfo?.shortName = owner.shortName
                appState?.myNodeInfo?.longName = owner.longName
                if let node = appState?.node(forId: packet.from) {
                    node.shortName = owner.shortName
                    node.longName = owner.longName
                    node.name = owner.longName.isEmpty ? owner.shortName : owner.longName
                }
            }
        case .getConfigResponse(let config):
            if packet.from == myNodeId { handleConfig(config) }
            AppLogger.shared.log("[Protocol] Admin getConfigResponse received", debug: true)
        case .getModuleConfigResponse(let moduleConfig):
            if packet.from == myNodeId { handleModuleConfig(moduleConfig) }
            AppLogger.shared.log("[Protocol] Admin getModuleConfigResponse received", debug: true)
        case .getDeviceMetadataResponse(let meta):
            if packet.from == myNodeId { handleDeviceMetadata(meta) }
        case .getUiConfigResponse(let config):
            if packet.from == myNodeId {
                var wrapper = Meshtastic_Config()
                wrapper.deviceUi = config
                handleConfig(wrapper)
            }
        default:
            break
        }
    }

    // MARK: - DeviceMetadata

    private func handleDeviceMetadata(_ meta: Meshtastic_DeviceMetadata) {
        lastDeviceMetadata = meta
        // Metadata can arrive before the own NodeInfo; keep it instead of dropping it.
        if appState?.myNodeInfo == nil, myNodeId != 0 {
            appState?.myNodeInfo = MyNodeInfo(
                nodeId: myNodeId,
                shortName: "",
                longName: "",
                hardwareModel: hardwareModelName(meta.hwModel),
                firmwareVersion: ""
            )
        }
        if var myInfo = appState?.myNodeInfo {
            if meta.hwModel != .unset {
                myInfo.hardwareModel = hardwareModelName(meta.hwModel)
            }
            applyCachedDeviceInfo(to: &myInfo)
            appState?.myNodeInfo = myInfo
        }
        AppLogger.shared.log(
            "[Protocol] DeviceMetadata: FW=\(meta.firmwareVersion), HW=\(meta.hwModel), "
                + "wifi=\(meta.hasWifi_p), bt=\(meta.hasBluetooth_p)"
                + (meta.bootloaderVersion != 0 ? String(format: ", bootloader=0x%06X", meta.bootloaderVersion) : "")
                + (meta.bleAddress.isEmpty ? "" : ", ble=\(meta.bleAddress)"),
            debug: SettingsService.shared.debugDevice
        )
    }

    /// Re-applies the session's cached `DeviceMetadata` and `pio_env` to a
    /// (re)created `MyNodeInfo` so they are not lost.
    private func applyCachedDeviceInfo(to info: inout MyNodeInfo) {
        if !lastPioEnv.isEmpty {
            info.pioEnv = lastPioEnv
        }
        guard let meta = lastDeviceMetadata else { return }
        if !meta.firmwareVersion.isEmpty {
            info.firmwareVersion = meta.firmwareVersion
        }
        if meta.hwModel != .unset {
            info.hardwareModelRaw = meta.hwModel.rawValue
        }
        info.hasWifi = meta.hasWifi_p
        info.hasBluetooth = meta.hasBluetooth_p
    }

    private func clearDeviceInfoCache() {
        lastDeviceMetadata = nil
        lastPioEnv = ""
        lastMyInfo = nil
    }

    private func requestDeviceMetadata() async {
        await ensureSessionKey()
        guard !sessionPasskey.isEmpty else { return }
        var admin = Meshtastic_AdminMessage()
        admin.getDeviceMetadataRequest = true
        admin.sessionPasskey = sessionPasskey
        await sendAdminMessage(admin)
        AppLogger.shared.log("[Protocol] Requested DeviceMetadata", debug: SettingsService.shared.debugDevice)
    }

    // MARK: - Firmware update (admin commands; no callers yet — see plans 025/026)

    /// ESP32 only: asks the firmware to reboot into the OTA loader (`.otaWifi` or `.otaBle`). The loader
    /// later refuses any image whose SHA-256 differs from `sha256`. The firmware answers with a
    /// ClientNotification ("Rebooting to … OTA" or a reason it cannot). Returns false when the hash is
    /// not 32 bytes, no session key is available, or the message could not be sent.
    @discardableResult
    func sendOtaRequest(mode: Meshtastic_OTAMode, sha256: Data) async -> Bool {
        guard sha256.count == 32 else {
            AppLogger.shared.log("[OTA] ota_request refused: SHA-256 must be 32 bytes, got \(sha256.count)")
            return false
        }
        await ensureSessionKey()
        guard let admin = Self.makeOtaRequestAdmin(mode: mode, sha256: sha256, sessionPasskey: sessionPasskey) else {
            AppLogger.shared.log("[OTA] ota_request not sent: no session key")
            return false
        }
        let sent = await sendAdminMessage(admin)
        let hex = sha256.map { String(format: "%02x", $0) }.joined()
        AppLogger.shared.log("[OTA] ota_request sent=\(sent) (mode=\(mode), hash=\(hex))")
        return sent
    }

    /// nRF52 / RP2040: reboots into the USB (UF2 mass-storage / serial) bootloader. Not for Bluetooth
    /// DFU — that is triggered through the device's DFU GATT service.
    @discardableResult
    func enterDfuMode() async -> Bool {
        await ensureSessionKey()
        guard let admin = Self.makeEnterDfuModeAdmin(sessionPasskey: sessionPasskey) else {
            AppLogger.shared.log("[DFU] enter_dfu_mode_request not sent: no session key")
            return false
        }
        let sent = await sendAdminMessage(admin)
        AppLogger.shared.log("[DFU] enter_dfu_mode_request sent=\(sent)")
        return sent
    }

    /// Pure builder for `sendOtaRequest`; nil when the hash is not 32 bytes or the passkey is empty.
    nonisolated static func makeOtaRequestAdmin(
        mode: Meshtastic_OTAMode,
        sha256: Data,
        sessionPasskey: Data
    ) -> Meshtastic_AdminMessage? {
        guard sha256.count == 32, !sessionPasskey.isEmpty else { return nil }
        var event = Meshtastic_AdminMessage.OTAEvent()
        event.rebootOtaMode = mode
        event.otaHash = sha256
        var admin = Meshtastic_AdminMessage()
        admin.otaRequest = event
        admin.sessionPasskey = sessionPasskey
        return admin
    }

    /// Pure builder for `enterDfuMode`; nil when the passkey is empty.
    nonisolated static func makeEnterDfuModeAdmin(sessionPasskey: Data) -> Meshtastic_AdminMessage? {
        guard !sessionPasskey.isEmpty else { return nil }
        var admin = Meshtastic_AdminMessage()
        admin.enterDfuModeRequest = true
        admin.sessionPasskey = sessionPasskey
        return admin
    }

    // MARK: - Display mirror (firmware 2.8, local connection only)

    /// How long the device gets to answer a mirror request. PhoneAPI (firmware
    /// 2.8.3+) answers at once; older firmware and locked builds stay silent.
    nonisolated static let displayMirrorAckTimeout: Duration = .seconds(4)

    /// Starts or stops continuous display mirroring and waits for the device's
    /// answer: an ACK, a NAK (BAD_REQUEST before the handshake finished,
    /// NOT_AUTHORIZED on a locked device, NO_RESPONSE when every mirror slot is
    /// taken) or silence (`.unanswered`). nil when nothing was sent. Unlike most
    /// admin bool verbs, `false` is meaningful here: it stops the stream.
    @discardableResult
    func setDisplayMirror(
        _ enabled: Bool,
        ackTimeout: Duration = MeshtasticProtocolService.displayMirrorAckTimeout
    ) async -> AdminWriteOutcome? {
        let requestID = await sendSetDisplayMirror(enabled)
        return await awaitLocalAdminOutcome(requestID, timeout: ackTimeout, label: "set_display_mirror(\(enabled))")
    }

    /// Requests a single framebuffer frame and waits for the device's answer (as
    /// `setDisplayMirror`). The frame itself arrives as `FromRadio.displayFrame` chunks.
    @discardableResult
    func requestDisplayFrame(
        ackTimeout: Duration = MeshtasticProtocolService.displayMirrorAckTimeout
    ) async -> AdminWriteOutcome? {
        let requestID = await sendDisplayFrameRequest()
        return await awaitLocalAdminOutcome(requestID, timeout: ackTimeout, label: "get_display_frame_request")
    }

    /// Send half of `setDisplayMirror`: puts the request on the wire and returns its
    /// packet id (nil without a link or session key), so a caller can send several
    /// requests before waiting for any answer.
    func sendSetDisplayMirror(_ enabled: Bool) async -> UInt32? {
        await ensureSessionKey()
        guard !sessionPasskey.isEmpty else {
            AppLogger.shared.log("[DisplayMirror] set_display_mirror(\(enabled)) not sent: no session key")
            return nil
        }
        var admin = Meshtastic_AdminMessage()
        admin.setDisplayMirror = enabled
        admin.sessionPasskey = sessionPasskey
        let requestID = await sendAdminPacket(admin, toNodeID: myNodeId, wantResponse: true)
        AppLogger.shared.log("[DisplayMirror] set_display_mirror(\(enabled)) sent=\(requestID != nil)")
        return requestID
    }

    /// Send half of `requestDisplayFrame`; see `sendSetDisplayMirror`.
    func sendDisplayFrameRequest() async -> UInt32? {
        await ensureSessionKey()
        guard !sessionPasskey.isEmpty else {
            AppLogger.shared.log("[DisplayMirror] get_display_frame_request not sent: no session key")
            return nil
        }
        var admin = Meshtastic_AdminMessage()
        admin.getDisplayFrameRequest = true
        admin.sessionPasskey = sessionPasskey
        let requestID = await sendAdminPacket(admin, toNodeID: myNodeId, wantResponse: true)
        AppLogger.shared.log("[DisplayMirror] get_display_frame_request sent=\(requestID != nil)", debug: true)
        return requestID
    }

    /// Await half: the device's answer to a local admin request sent by one of the
    /// send halves above. nil when the request was not sent; silence until the
    /// timeout (or a cancelled wait) is `.unanswered`.
    func awaitLocalAdminOutcome(
        _ requestID: UInt32?,
        timeout: Duration = MeshtasticProtocolService.displayMirrorAckTimeout,
        label: String = "request"
    ) async -> AdminWriteOutcome? {
        guard let requestID else { return nil }
        let outcome: AdminWriteOutcome
        do {
            outcome = try await awaitAdminOutcome(requestID: requestID, timeout: timeout)
        } catch {
            outcome = .unanswered
        }
        AppLogger.shared.log("[DisplayMirror] \(label) → \(Self.describe(outcome))")
        return outcome
    }

    private nonisolated static func describe(_ outcome: AdminWriteOutcome?) -> String {
        switch outcome {
        case nil: return "not sent"
        case .acknowledged?: return "ACK"
        case .rejected(let error)?: return "NAK \(error.wireName)"
        case .unanswered?: return "no answer"
        }
    }

    // MARK: - Remote input (display mirror remote control)

    /// Pure builder for `sendInputEvent`; nil when the passkey is empty.
    nonisolated static func makeInputEventAdmin(
        eventCode: UInt32,
        kbChar: UInt32 = 0,
        touchX: UInt32 = 0,
        touchY: UInt32 = 0,
        sessionPasskey: Data
    ) -> Meshtastic_AdminMessage? {
        guard !sessionPasskey.isEmpty else { return nil }
        var event = Meshtastic_AdminMessage.InputEvent()
        event.eventCode = eventCode
        event.kbChar = kbChar
        event.touchX = touchX
        event.touchY = touchY
        var admin = Meshtastic_AdminMessage()
        admin.sendInputEvent = event
        admin.sessionPasskey = sessionPasskey
        return admin
    }

    /// Remote input for the connected device's own UI (a navigation code from
    /// `DisplayMirrorInput`, a typed character as `.anyKey` + `kbChar`, or a touch at
    /// panel coordinates). Fire and forget, like the Windows client: no ack wait.
    func sendInputEvent(eventCode: UInt32, kbChar: UInt32 = 0, touchX: UInt32 = 0, touchY: UInt32 = 0) async {
        await ensureSessionKey()
        guard let admin = Self.makeInputEventAdmin(
            eventCode: eventCode, kbChar: kbChar, touchX: touchX, touchY: touchY,
            sessionPasskey: sessionPasskey
        ) else {
            AppLogger.shared.log("[DisplayMirror] input event not sent: no session key")
            return
        }
        let sent = await sendAdminMessage(admin)
        AppLogger.shared.log(
            "[DisplayMirror] input event \(eventCode) char=\(kbChar) touch=\(touchX),\(touchY) sent=\(sent)",
            debug: true
        )
    }

    private func requestSecurityConfig() async {
        await ensureSessionKey()
        guard !sessionPasskey.isEmpty else { return }
        var admin = Meshtastic_AdminMessage()
        admin.getConfigRequest = .securityConfig
        admin.sessionPasskey = sessionPasskey
        await sendAdminMessage(admin)
        AppLogger.shared.log("[Protocol] Requested SecurityConfig", debug: SettingsService.shared.debugDevice)
    }

    // MARK: - Waypoint (portnum 8)

    private func handleWaypointPacket(data: Meshtastic_Data, packet: Meshtastic_MeshPacket) {
        let from = nodeDisplayName(packet.from)
        let protobuf: Meshtastic_Waypoint
        do {
            protobuf = try Meshtastic_Waypoint(serializedBytes: data.payload)
        } catch {
            AppLogger.shared.log("[Waypoint] Invalid payload from \(from): \(error.localizedDescription)")
            return
        }

        let expiration = protobuf.expire == 0
            ? nil
            : Date(timeIntervalSince1970: TimeInterval(protobuf.expire))
        let waypoint = MeshWaypoint(
            id: protobuf.id,
            latitude: Double(protobuf.latitudeI) / 1e7,
            longitude: Double(protobuf.longitudeI) / 1e7,
            name: protobuf.name,
            detail: protobuf.description_p,
            icon: protobuf.icon,
            expiration: expiration,
            lockedTo: protobuf.lockedTo,
            sourceNodeId: packet.from,
            channelIndex: packet.channel,
            receivedAt: heardAt(packet)
        )

        if waypoint.isExpired {
            waypoints.removeValue(forKey: waypoint.id)
            onWaypointRemoved?(waypoint.id)
            AppLogger.shared.log("[Waypoint] Removed expired waypoint \(waypoint.id)", debug: SettingsService.shared.debugDevice)
            return
        }

        guard GeoMath.isValidCoordinate(latitude: waypoint.latitude, longitude: waypoint.longitude) else {
            AppLogger.shared.log("[Waypoint] Ignored waypoint \(waypoint.id) from \(from): invalid position")
            return
        }

        waypoints[waypoint.id] = waypoint
        onWaypointReceived?(waypoint)

        AppLogger.shared.log(
            "[Waypoint] From \(from): \"\(waypoint.displayName)\" id=\(waypoint.id) at (\(String(format: "%.5f", waypoint.latitude)), \(String(format: "%.5f", waypoint.longitude)))",
            debug: SettingsService.shared.debugDevice
        )

        // Inject as a channel message so the user sees it
        let heardTime = waypoint.receivedAt
        let chIndex = resolvedChannelIndex(for: packet.channel)
        let chName = channelName(for: Int(packet.channel))
        let node = appState?.node(forId: packet.from)
        let msg = MessageItem(
            createdAt: heardTime,
            packetId: packet.id,
            time: formatTime(heardTime), from: from, fromId: packet.from, toId: packet.to,
            message: String(localized: "📍 Waypoint: \(waypoint.displayName) (\(String(format: "%.5f", waypoint.latitude)), \(String(format: "%.5f", waypoint.longitude)))"),
            channelIndex: chIndex,
            channelName: chName,
            isViaMqtt: packet.viaMqtt,
            senderShortName: node?.shortName ?? "",
            senderColorHex: node?.colorHex ?? "",
            senderNote: node?.note ?? "",
            hopCount: packet.viaMqtt ? nil : Self.hopCount(hopStart: packet.hopStart, hopLimit: packet.hopLimit),
            receivedSnr: packet.viaMqtt || packet.rxSnr == 0 ? nil : packet.rxSnr,
            receivedRssi: packet.viaMqtt || packet.rxRssi == 0 ? nil : Int(packet.rxRssi)
        )
        deliver(msg)
    }

    @discardableResult
    func sendWaypoint(
        _ waypoint: MeshWaypoint,
        toNodeId: UInt32 = 0xFFFFFFFF,
        channelIndex: Int = 0
    ) async -> Bool {
        guard myNodeId != 0,
              GeoMath.isValidCoordinate(latitude: waypoint.latitude, longitude: waypoint.longitude) else {
            return false
        }

        var protobuf = Meshtastic_Waypoint()
        protobuf.id = waypoint.id
        protobuf.latitudeI = Int32((waypoint.latitude * 1e7).rounded())
        protobuf.longitudeI = Int32((waypoint.longitude * 1e7).rounded())
        protobuf.expire = waypoint.expiration.map {
            UInt32(clamping: Int($0.timeIntervalSince1970))
        } ?? 0
        protobuf.lockedTo = waypoint.lockedTo
        protobuf.name = String(waypoint.name.prefix(30))
        protobuf.description_p = String(waypoint.detail.prefix(100))
        protobuf.icon = waypoint.icon

        guard let payload = try? protobuf.serializedData() else { return false }
        var decoded = Meshtastic_Data()
        decoded.portnum = .waypointApp
        decoded.payload = payload

        var packet = Meshtastic_MeshPacket()
        packet.from = myNodeId
        packet.to = toNodeId
        packet.channel = UInt32(clamping: channelIndex)
        packet.id = UInt32.random(in: 1..<UInt32.max)
        packet.hopLimit = 7
        packet.wantAck = true
        packet.decoded = decoded

        let sent = await sendToRadio(packet: packet)
        if sent { waypoints[waypoint.id] = waypoint }
        return sent
    }

    @discardableResult
    func deleteWaypoint(
        id: UInt32,
        lockedTo: UInt32 = 0,
        toNodeId: UInt32 = 0xFFFFFFFF,
        channelIndex: Int = 0
    ) async -> Bool {
        let deletion = MeshWaypoint(
            id: id,
            latitude: 0,
            longitude: 0,
            name: "",
            detail: "",
            icon: 0,
            expiration: Date(timeIntervalSince1970: 1),
            lockedTo: lockedTo,
            sourceNodeId: myNodeId,
            channelIndex: UInt32(clamping: channelIndex),
            receivedAt: Date()
        )
        let sent = await sendWaypoint(deletion, toNodeId: toNodeId, channelIndex: channelIndex)
        if sent { waypoints.removeValue(forKey: id) }
        return sent
    }

    /// Drops a waypoint the user removed from the map, so that it does not come back
    /// with the next change. Its sender can still send it again.
    func forgetWaypoint(id: UInt32) {
        waypoints.removeValue(forKey: id)
    }

    // MARK: - Traceroute (portnum 70)

    /// Pending traceroute requests keyed by packet ID
    var pendingTraceroutes: [UInt32: TracerouteResult] = [:]

    /// Completed traceroute results (most recent first)
    var tracerouteResults: [TracerouteResult] = TracerouteStore.shared.loadAll()
        .sorted { $0.requestTime > $1.requestTime }

    /// Uses the generated protobuf decoder so malformed/truncated payloads throw
    /// instead of advancing a hand-written cursor beyond the payload bounds.
    nonisolated static func decodeRouteDiscovery(_ payload: Data) throws -> Meshtastic_RouteDiscovery {
        try Meshtastic_RouteDiscovery(serializedBytes: payload)
    }

    /// A request asks us for data (`wantResponse`) and is not itself a reply (`requestID == 0`).
    /// Such packets must not be stored as results; the firmware answers them on its own.
    nonisolated static func isIncomingRequest(_ data: Meshtastic_Data, to: UInt32, myNodeId: UInt32) -> Bool {
        myNodeId != 0 && to == myNodeId && data.wantResponse && data.requestID == 0
    }

    // MARK: - Funk-Echo

    /// Records a request another station sent to us (journal + indicator), stamped with the
    /// time our radio heard it. During the handshake (which spans channel loading, where the
    /// radio replays its queued backlog) requests are buffered and journaled once the
    /// handshake ends; only requests from the last three minutes are announced.
    /// The traceroute/telemetry handlers keep their own `isIncomingRequest` guard, so
    /// requests are never stored as results even while this feature is off.
    private func recordRequestEcho(_ packet: Meshtastic_MeshPacket) {
        guard SettingsService.shared.funkEchoEnabled,
              let event = RequestEchoClassifier.classify(
                  myNodeId: myNodeId,
                  packet: packet,
                  timestamp: PacketTime.heardAt(rxTime: packet.rxTime, now: Date())
              )
        else { return }

        if isInitializing {
            pendingRequestEchoes.append(event)
        } else {
            commitRequestEcho(event)
        }
    }

    /// Journals the requests buffered during the handshake, oldest first.
    private func flushPendingRequestEchoes() {
        for event in pendingRequestEchoes.drain() {
            commitRequestEcho(event)
        }
    }

    private func commitRequestEcho(_ event: RequestEchoEvent) {
        let expected = RequestEchoExpectation.compute(
            type: event.type,
            detail: event.detail,
            hasOwnPosition: hasOwnPosition,
            channelPrecisionBits: requestChannelPrecision(event.channel)
        )
        telemetryDatabase.upsertRequestEcho(event, expected: expected)
        let announce = RequestEchoClassifier.isFreshRequest(event.timestamp, now: Date())
        appState?.registerRequestEcho(event, announce: announce)
        AppLogger.shared.log(
            "[FunkEcho] \(event.type.rawValue)\(event.detail.map { "/\($0)" } ?? "") request from "
                + "\(String(format: "!%08x", event.fromId)) (hops=\(event.hops.map(String.init) ?? "?"), "
                + "mqtt=\(event.viaMqtt)\(announce ? "" : ", backlog"))",
            debug: true
        )
    }

    /// Feeds the situation map; skips the handshake backlog and our own packets.
    private func notifyPacketObserved(_ packet: Meshtastic_MeshPacket) {
        guard let onPacketObserved, !isInitializing,
              packet.from != myNodeId,
              let observation = PacketObservation.from(packet, now: Date())
        else { return }
        onPacketObserved(observation)
    }

    private var hasOwnPosition: Bool {
        guard let own = appState?.node(forId: myNodeId),
              let latitude = own.latitude, let longitude = own.longitude else { return false }
        return latitude != 0 || longitude != 0
    }

    /// Position precision of the channel a request arrived on. Only indices 0…7 name a
    /// channel slot; anything else (hash/PKI) falls back to full precision.
    private func requestChannelPrecision(_ channel: UInt32) -> UInt32 {
        guard channel <= 7,
              let info = appState?.channels.first(where: { $0.id == Int(channel) }) else { return 32 }
        return UInt32(clamping: info.positionPrecision)
    }

    private func handleTraceroutePacket(data: Meshtastic_Data, packet: Meshtastic_MeshPacket) {
        if Self.isIncomingRequest(data, to: packet.to, myNodeId: myNodeId) {
            AppLogger.shared.log(
                "[Traceroute] Ignoring incoming traceroute request from \(nodeDisplayName(packet.from))",
                debug: SettingsService.shared.debugDevice
            )
            return
        }
        let route: Meshtastic_RouteDiscovery
        do {
            route = try Self.decodeRouteDiscovery(data.payload)
        } catch {
            AppLogger.shared.log(
                "[Protocol] Traceroute parse failed from \(String(format: "!%08x", packet.from)): \(error.localizedDescription)",
                debug: SettingsService.shared.debugDevice
            )
            return
        }

        let from = nodeDisplayName(packet.from)
        let hopNodeIds = route.route
        let hopNames = hopNodeIds.map { nodeId in
            nodeId == TracerouteHop.unknownNodeId
                ? String(localized: "Unknown intermediate hop")
                : nodeDisplayName(nodeId)
        }
        let hopStr = hopNames.isEmpty ? "(direct)" : hopNames.joined(separator: " → ")

        AppLogger.shared.log(
            "[Traceroute] From \(from): route = \(hopStr) (\(hopNames.count) hops)",
            debug: SettingsService.shared.debugDevice
        )

        let snrTowards = route.snrTowards

        // Build TracerouteResult
        var hops: [TracerouteHop] = []
        for (i, hopNodeId) in hopNodeIds.enumerated() {
            let encodedSNR = i < snrTowards.count ? snrTowards[i] : nil
            hops.append(tracerouteRelayHop(hopNodeId, encodedSNR: encodedSNR))
        }

        // Add the target node as the final hop
        let targetNode = appState?.node(forId: packet.from)
        let targetEncodedSNR = hopNodeIds.count < snrTowards.count
            ? snrTowards[hopNodeIds.count]
            : nil
        hops.append(TracerouteHop(
            nodeId: packet.from,
            nodeName: targetNode?.name ?? from,
            snr: TracerouteHop.decodedSNR(targetEncodedSNR),
            latitude: targetNode?.latitude,
            longitude: targetNode?.longitude,
            viaMqtt: TracerouteHop.isLikelyMqttLink(targetEncodedSNR)
        ))

        // Return leg: element 0 of the back path is the target, already the last forward hop.
        let returnHops = tracerouteReturnHops(
            destination: packet.from,
            routeBack: route.routeBack,
            snrBack: route.snrBack,
            replyViaMqtt: packet.transportMechanism == .transportMqtt
        )

        // Check if this is a response to a pending request
        if let requestId = data.requestID != 0 ? data.requestID : nil,
           let pending = pendingTraceroutes.removeValue(forKey: requestId) {
            let responseTime = Date()
            let sourcePosition = appState?.effectiveOwnCoordinate()
            let completed = TracerouteResult(
                requestId: requestId,
                requestTime: pending.requestTime,
                sourceNodeId: myNodeId,
                sourceLatitude: pending.sourceLatitude ?? sourcePosition?.latitude,
                sourceLongitude: pending.sourceLongitude ?? sourcePosition?.longitude,
                targetNodeId: pending.targetNodeId,
                targetName: pending.targetName,
                hops: hops,
                responseTime: responseTime,
                returnHops: returnHops
            )
            storeTracerouteResult(completed)
        } else {
            let sourcePosition = appState?.effectiveOwnCoordinate()
            let result = TracerouteResult(
                requestId: data.requestID != 0 ? data.requestID : packet.id,
                sourceNodeId: myNodeId,
                sourceLatitude: sourcePosition?.latitude,
                sourceLongitude: sourcePosition?.longitude,
                targetNodeId: packet.from,
                targetName: from,
                hops: hops,
                responseTime: Date(),
                returnHops: returnHops
            )
            storeTracerouteResult(result)
        }

        // Insert traceroute hops into telemetry database
        let traceHops = hops.enumerated().map { (i, hop) in
            (nodeId: hop.nodeId, snrTowards: hop.snr, snrBack: nil as Float?)
        }
        let heardTime = heardAt(packet)
        telemetryDatabase.insertTracerouteHops(
            requestId: data.requestID != 0 ? data.requestID : packet.id,
            sourceNodeId: myNodeId,
            destNodeId: packet.from,
            hops: traceHops,
            returnHops: returnHops.map { (nodeId: $0.nodeId, snr: $0.snr) },
            timestamp: heardTime
        )
        telemetryDatabase.noteTracerouteAnswered(
            requestId: data.requestID, sourceNodeId: myNodeId, at: heardTime
        )

        // RF-link evidence: adjacent nodes of a traceroute path heard each other.
        if myNodeId != 0 {
            for link in Self.tracerouteLinks(source: myNodeId, destination: packet.from, route: route) {
                telemetryDatabase.upsertRfLink(
                    observer: link.observer,
                    neighbor: link.neighbor,
                    snr: link.snr,
                    source: .traceroute,
                    timestamp: heardTime
                )
                // The leg out of us was measured by its receiver: it hears us directly.
                if link.neighbor == myNodeId {
                    noteHeardUsDirect(reporter: link.observer, snr: link.snr, at: heardTime)
                }
            }
        }
    }

    /// A relay (or unknown intermediate hop) of a traceroute leg with its decoded SNR.
    private func tracerouteRelayHop(_ nodeId: UInt32, encodedSNR: Int32?) -> TracerouteHop {
        let isUnknown = nodeId == TracerouteHop.unknownNodeId
        let node = isUnknown ? nil : appState?.node(forId: nodeId)
        return TracerouteHop(
            nodeId: nodeId,
            nodeName: isUnknown
                ? String(localized: "Unknown intermediate hop")
                : node?.name ?? nodeDisplayName(nodeId),
            snr: TracerouteHop.decodedSNR(encodedSNR),
            latitude: node?.latitude,
            longitude: node?.longitude,
            viaMqtt: TracerouteHop.isLikelyMqttLink(encodedSNR)
        )
    }

    /// The return leg after the target: relays of `route_back` with the SNR they heard the
    /// previous hop with, then our own node with our radio's reading of the reply. Empty when
    /// the reply carries no return leg (very old firmware). `replyViaMqtt`: our node got the
    /// reply from MQTT, so the last link was no radio link whatever its reading says.
    private func tracerouteReturnHops(
        destination: UInt32,
        routeBack: [UInt32],
        snrBack: [Int32],
        replyViaMqtt: Bool
    ) -> [TracerouteHop] {
        let links = TraceroutePath.back(
            source: myNodeId,
            destination: destination,
            routeBack: routeBack,
            snrBack: snrBack
        )
        guard links.count > 1 else { return [] }
        let ownCoordinate = appState?.effectiveOwnCoordinate()
        var returnHops = links.dropFirst().dropLast().map { link in
            tracerouteRelayHop(link.nodeId, encodedSNR: link.encodedSnr)
        }
        returnHops.append(TracerouteHop(
            nodeId: myNodeId,
            nodeName: String(localized: "Me (source)"),
            snr: TracerouteHop.decodedSNR(links.last?.encodedSnr),
            latitude: ownCoordinate?.latitude,
            longitude: ownCoordinate?.longitude,
            viaMqtt: replyViaMqtt || TracerouteHop.isLikelyMqttLink(links.last?.encodedSnr)
        ))
        return returnHops
    }

    /// Adjacent hop pairs of a traceroute reply as directed RF observations. The
    /// forward path is `[source, route…, destination]` with `snrTowards`, the return
    /// path `[destination, routeBack…, source]` with `snrBack`; `snr[i]` was measured
    /// by the receiver `path[i + 1]` hearing `path[i]`. Segments without a real RF
    /// measurement (raw ≤ -128 sentinel or 0 = MQTT/non-RF leg) and unknown hops are
    /// skipped, which also keeps MQTT bridges out of the link table.
    nonisolated static func tracerouteLinks(
        source: UInt32,
        destination: UInt32,
        route: Meshtastic_RouteDiscovery
    ) -> [RfLinkObservation] {
        func links(_ path: [UInt32], _ snrs: [Int32]) -> [RfLinkObservation] {
            var result: [RfLinkObservation] = []
            for index in 0..<max(0, path.count - 1) where index < snrs.count {
                let raw = snrs[index]
                guard !isNonRfSnr(raw) else { continue }
                let sender = path[index]
                let receiver = path[index + 1]
                guard sender != 0, receiver != 0, sender != receiver,
                      sender != TracerouteHop.unknownNodeId,
                      receiver != TracerouteHop.unknownNodeId else { continue }
                result.append(RfLinkObservation(observer: receiver, neighbor: sender, snr: Float(raw) / 4))
            }
            return result
        }
        let forward = [source] + route.route + [destination]
        let back = [destination] + route.routeBack + [source]
        return links(forward, route.snrTowards) + links(back, route.snrBack)
    }

    /// Raw traceroute SNR (dB × 4) that carries no RF measurement.
    nonisolated static func isNonRfSnr(_ raw: Int32) -> Bool {
        raw <= -128 || raw == 0
    }

    private func storeTracerouteResult(_ result: TracerouteResult) {
        tracerouteResults.insert(result, at: 0)
        TracerouteStore.shared.save(result)

        if let targetNode = appState?.node(forId: result.targetNodeId) {
            targetNode.lastTracerouteHopCount = result.hops.count
        }
        coreDataStore?.updateNodeTracerouteHopCount(
            nodeId: result.targetNodeId,
            hopCount: result.hops.count
        )
    }

    /// Send a traceroute request to a target node.
    ///
    /// With `rfOnly` the request is pre-encrypted with the primary channel key so the
    /// OK_TO_MQTT bit inside the payload stays cleared: for plaintext packets the firmware
    /// ORs its own `config_ok_to_mqtt` into the bitfield, but it transmits pre-encrypted
    /// payloads untouched, so MQTT gateways refuse to uplink the request. Falls back to
    /// the normal request when the primary key is unknown or its channel hash is 0.
    func sendTraceroute(to targetNodeId: UInt32, rfOnly: Bool = false) async -> Bool {
        let packetId = UInt32.random(in: UInt32(UInt8.max)..<UInt32.max)

        let routeDiscovery = Meshtastic_RouteDiscovery()
        _ = routeDiscovery // empty request

        guard let payload = try? routeDiscovery.serializedData() else { return false }

        var data = Meshtastic_Data()
        data.portnum = .tracerouteApp
        data.payload = payload
        data.wantResponse = true

        var packet: Meshtastic_MeshPacket
        var isRFOnlyPacket = false
        if rfOnly, let rfOnlyPacket = rfOnlyTraceroutePacket(data: data, to: targetNodeId, packetId: packetId) {
            packet = rfOnlyPacket
            isRFOnlyPacket = true
        } else {
            if rfOnly {
                AppLogger.shared.log("[Traceroute] RF-only request not possible; sending a normal request", debug: true)
            }
            packet = Meshtastic_MeshPacket()
            packet.id = packetId
            packet.to = targetNodeId
            packet.hopLimit = 7
            packet.wantAck = true
            packet.decoded = data
        }

        // Record pending traceroute
        let targetName = nodeDisplayName(targetNodeId)
        let sourcePosition = appState?.effectiveOwnCoordinate()
        let pending = TracerouteResult(
            requestId: packetId,
            sourceNodeId: myNodeId,
            sourceLatitude: sourcePosition?.latitude,
            sourceLongitude: sourcePosition?.longitude,
            targetNodeId: targetNodeId,
            targetName: targetName
        )
        pendingTraceroutes[packetId] = pending
        trackRequest(packetId, dest: targetNodeId, kind: "Traceroute")

        guard await sendToRadio(packet: packet) else {
            pendingTraceroutes.removeValue(forKey: packetId)
            _ = takeTrackedRequest(packetId)
            return false
        }
        telemetryDatabase.noteTracerouteRequest(
            requestId: packetId, sourceNodeId: myNodeId, destNodeId: targetNodeId, rfOnly: isRFOnlyPacket
        )

        let mode = isRFOnlyPacket ? " (RF only, ok_to_mqtt=0)" : ""
        AppLogger.shared.log("[Traceroute] Request sent to \(targetName) (packetId=\(packetId))\(mode)", debug: true)
        return true
    }

    /// Builds the pre-encrypted RF-only traceroute request (Windows `TrySendHfOnlyTracerouteAsync`),
    /// or nil when it cannot be built (unknown own node, no primary key, channel hash 0).
    private func rfOnlyTraceroutePacket(data: Meshtastic_Data, to targetNodeId: UInt32, packetId: UInt32) -> Meshtastic_MeshPacket? {
        guard myNodeId != 0 else { return nil }
        let primaryIndex = rawChannels.values.first(where: { $0.role == .primary }).map { Int($0.index) } ?? 0
        guard let primary = knownCryptoChannels().first(where: { $0.index == primaryIndex }) else { return nil }
        return Self.rfOnlyTraceroutePacket(
            data: data, from: myNodeId, to: targetNodeId, packetId: packetId, primaryChannel: primary
        )
    }

    nonisolated static func rfOnlyTraceroutePacket(
        data: Meshtastic_Data,
        from ownNodeId: UInt32,
        to targetNodeId: UInt32,
        packetId: UInt32,
        primaryChannel: ChannelCrypto.KnownChannel
    ) -> Meshtastic_MeshPacket? {
        // The firmware treats channel 0 of an outgoing packet as a channel index, not a hash.
        let hash = primaryChannel.hash
        guard hash != 0 else { return nil }

        var requestData = data
        // Bit 0 = OK_TO_MQTT (deliberately cleared), bit 1 = WANT_RESPONSE.
        requestData.bitfield = 1 << 1
        guard let plaintext = try? requestData.serializedData(),
              let ciphertext = ChannelCrypto.encrypt(
                  plaintext, for: primaryChannel, packetId: packetId, fromNode: ownNodeId, toNode: targetNodeId
              ) else { return nil }

        var packet = Meshtastic_MeshPacket()
        packet.from = ownNodeId // the nonce depends on it
        packet.to = targetNodeId
        packet.id = packetId
        packet.channel = UInt32(hash)
        packet.encrypted = ciphertext
        packet.wantAck = false
        packet.hopLimit = 7
        packet.hopStart = 7
        return packet
    }

    // MARK: - Device Config (admin requests)

    /// Request all device configs from the connected node via admin messages.
    /// Config request field numbers: 0=Device, 1=Position, 2=Power, 3=Network, 4=Display, 5=LoRa, 6=Bluetooth
    /// Module config request field numbers: 0=MQTT
    func requestAllDeviceConfigs(timeout: Duration = .seconds(10)) async throws -> DeviceConfigSnapshot {
        guard connectionService?.isConnected == true else {
            throw DeviceConfigError.notConnected
        }
        await ensureSessionKey()
        guard !sessionPasskey.isEmpty else {
            AppLogger.shared.log("[Protocol] requestAllDeviceConfigs aborted: no session key", debug: true)
            throw DeviceConfigError.missingSessionKey
        }

        receivedConfigs.removeAll()
        receivedModuleConfigs.removeValue(forKey: "mqtt")

        // Request each config type
        let configTypes: [Meshtastic_AdminMessage.ConfigType] = [
            .deviceConfig, .positionConfig, .powerConfig,
            .networkConfig, .displayConfig, .loraConfig, .bluetoothConfig
        ]
        for configType in configTypes {
            var admin = Meshtastic_AdminMessage()
            admin.getConfigRequest = configType
            admin.sessionPasskey = sessionPasskey
            guard await sendAdminMessage(admin) else {
                throw DeviceConfigError.requestFailed
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        // Request MQTT module config
        var mqttAdmin = Meshtastic_AdminMessage()
        mqttAdmin.getModuleConfigRequest = .mqttConfig
        mqttAdmin.sessionPasskey = sessionPasskey
        guard await sendAdminMessage(mqttAdmin) else {
            throw DeviceConfigError.requestFailed
        }
        AppLogger.shared.log("[Protocol] Requested all device configs", debug: SettingsService.shared.debugDevice)

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            try Task.checkCancellation()
            if let snapshot = currentDeviceConfigSnapshot {
                return snapshot
            }
            try await Task.sleep(for: .milliseconds(100))
        }

        throw DeviceConfigError.incompleteResponse(missingDeviceConfigCategories)
    }

    /// Save only changed device configs back to the node.
    /// Returns `true` when a commit was sent and the node is expected to reboot.
    func saveDeviceConfigs(_ snapshot: DeviceConfigSnapshot, replacing original: DeviceConfigSnapshot) async throws -> Bool {
        guard snapshot != original else { return false }
        guard connectionService?.isConnected == true else {
            throw DeviceConfigError.notConnected
        }
        await ensureSessionKey()
        guard !sessionPasskey.isEmpty else {
            AppLogger.shared.log("[Protocol] saveDeviceConfigs aborted: no session key", debug: true)
            throw DeviceConfigError.missingSessionKey
        }

        // Begin edit settings session
        var beginEdit = Meshtastic_AdminMessage()
        beginEdit.beginEditSettings = true
        beginEdit.sessionPasskey = sessionPasskey
        guard await sendAdminMessage(beginEdit) else {
            throw DeviceConfigError.writeFailed("Begin Edit")
        }

        do {
            try await writeChangedDeviceConfigs(snapshot, replacing: original)
        } catch {
            await closeEditTransaction(passkey: sessionPasskey)
            throw error
        }

        // Commit edit settings
        var commitEdit = Meshtastic_AdminMessage()
        commitEdit.commitEditSettings = true
        commitEdit.sessionPasskey = sessionPasskey
        guard await sendAdminMessage(commitEdit) else {
            throw DeviceConfigError.writeFailed("Commit")
        }

        AppLogger.shared.log("[Protocol] Changed device configs saved", debug: SettingsService.shared.debugDevice)
        return true
    }

    /// Commits after a failed local save. While the edit stays open, the node keeps every
    /// later change only in memory, and all of them are lost with the next restart. The
    /// remote save commits after a refused section as well. Runs even when the save was cancelled.
    private func closeEditTransaction(passkey: Data) async {
        var commit = Meshtastic_AdminMessage()
        commit.commitEditSettings = true
        commit.sessionPasskey = passkey
        let message = commit
        let isClosed = await Task { await self.sendAdminMessage(message) }.value
        AppLogger.shared.log("[Protocol] Save failed, open edit closed: \(isClosed)")
    }

    private func writeChangedDeviceConfigs(
        _ snapshot: DeviceConfigSnapshot,
        replacing original: DeviceConfigSnapshot
    ) async throws {
        // Avoid writing unchanged categories. Besides being faster, this prevents a
        // partial load from overwriting valid device settings with default values.
        let configs: [(String, Meshtastic_Config.OneOf_PayloadVariant)] = [
            ("Device", .device(snapshot.device)),
            ("Position", .position(snapshot.position)),
            ("Power", .power(snapshot.power)),
            ("Network", .network(snapshot.network)),
            ("Display", .display(snapshot.display)),
            ("LoRa", .lora(snapshot.lora)),
            ("Bluetooth", .bluetooth(snapshot.bluetooth)),
        ]
        let changedCategories = Set(Self.changedDeviceConfigCategories(snapshot, replacing: original))

        for entry in configs where changedCategories.contains(entry.0) {
            var config = Meshtastic_Config()
            config.payloadVariant = entry.1
            var admin = Meshtastic_AdminMessage()
            admin.setConfig = config
            admin.sessionPasskey = sessionPasskey
            guard await sendAdminMessage(admin) else {
                throw DeviceConfigError.writeFailed(entry.0)
            }
            try await Task.sleep(for: .milliseconds(300))
        }

        if snapshot.mqtt != original.mqtt {
            var moduleConfig = Meshtastic_ModuleConfig()
            moduleConfig.mqtt = snapshot.mqtt
            var mqttAdmin = Meshtastic_AdminMessage()
            mqttAdmin.setModuleConfig = moduleConfig
            mqttAdmin.sessionPasskey = sessionPasskey
            guard await sendAdminMessage(mqttAdmin) else {
                throw DeviceConfigError.writeFailed("MQTT")
            }
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    nonisolated static func changedDeviceConfigCategories(
        _ snapshot: DeviceConfigSnapshot,
        replacing original: DeviceConfigSnapshot
    ) -> [String] {
        var categories: [String] = []
        if snapshot.device != original.device { categories.append("Device") }
        if snapshot.position != original.position { categories.append("Position") }
        if snapshot.power != original.power { categories.append("Power") }
        if snapshot.network != original.network { categories.append("Network") }
        if snapshot.display != original.display { categories.append("Display") }
        if snapshot.lora != original.lora { categories.append("LoRa") }
        if snapshot.bluetooth != original.bluetooth { categories.append("Bluetooth") }
        if snapshot.mqtt != original.mqtt { categories.append("MQTT") }
        return categories
    }

    nonisolated static func mismatchedDeviceConfigCategories(
        actual: DeviceConfigSnapshot,
        expected: DeviceConfigSnapshot,
        categories: [String]
    ) -> [String] {
        let differences = Set(changedDeviceConfigCategories(actual, replacing: expected))
        return categories.filter(differences.contains)
    }

    private var currentDeviceConfigSnapshot: DeviceConfigSnapshot? {
        guard let device = receivedConfigs[.device]?.device,
              let position = receivedConfigs[.position]?.position,
              let lora = receivedConfigs[.lora]?.lora,
              let bluetooth = receivedConfigs[.bluetooth]?.bluetooth,
              let network = receivedConfigs[.network]?.network,
              let display = receivedConfigs[.display]?.display,
              let power = receivedConfigs[.power]?.power,
              let mqtt = receivedModuleConfigs["mqtt"]?.mqtt
        else { return nil }

        return DeviceConfigSnapshot(
            device: device,
            position: position,
            lora: lora,
            bluetooth: bluetooth,
            network: network,
            display: display,
            power: power,
            mqtt: mqtt
        )
    }

    private var missingDeviceConfigCategories: [String] {
        var missing: [String] = []
        let expected: [(ConfigCategory, String)] = [
            (.device, "Device"), (.position, "Position"), (.lora, "LoRa"),
            (.bluetooth, "Bluetooth"), (.network, "Network"),
            (.display, "Display"), (.power, "Power"),
        ]
        missing.append(contentsOf: expected.compactMap { receivedConfigs[$0.0] == nil ? $0.1 : nil })
        if receivedModuleConfigs["mqtt"] == nil { missing.append("MQTT") }
        return missing
    }

    // MARK: - Complete Local / Remote Administration

    private enum CompleteAdminRequestKind: Hashable {
        case owner
        case config(MeshConfigCategory)
        case module(MeshModuleConfigCategory)
        case channel(Int)
        case metadata
        case cannedMessages
        case ringtone

        var progressTitle: String {
            switch self {
            case .owner: return String(localized: "Owner")
            case .config(let category): return category.title
            case .module(let category): return category.title
            case .channel(let index): return String(localized: "Channel \(index + 1)")
            case .metadata: return String(localized: "Device metadata")
            case .cannedMessages: return String(localized: "Canned messages")
            case .ringtone: return String(localized: "Ringtone")
            }
        }
    }

    /// Reads every core and module category supported by the generated schema.
    /// Unsupported categories remain marked as unavailable in the returned
    /// snapshot and are consequently excluded from later writes.
    ///
    /// Modules that need firmware 2.8 are skipped when the target's firmware
    /// is known to be older: the local device's version, or for a remote node
    /// `knownFirmwareVersion` (metadata loaded earlier). Unknown → not skipped.
    func requestCompleteConfiguration(
        from target: AdminTarget = .local,
        selection requestedSelection: MeshConfigurationRequestSelection = .all,
        knownFirmwareVersion: String? = nil,
        timeout: Duration = .seconds(30),
        progress: ((AdminConfigurationLoadProgress) -> Void)? = nil
    ) async throws -> MeshConfigurationSnapshot {
        guard connectionService?.isConnected == true else {
            throw DeviceConfigError.notConnected
        }
        guard let destination = target.destination(localNodeID: myNodeId) else {
            throw DeviceConfigError.invalidTarget
        }

        let targetFirmwareVersion = target.isRemote
            ? knownFirmwareVersion
            : (appState?.myNodeInfo?.firmwareVersion).flatMap { $0.isEmpty ? nil : $0 }
                ?? lastDeviceMetadata?.firmwareVersion
                ?? knownFirmwareVersion
        let selection = requestedSelection.removingModules(unsupportedByFirmware: targetFirmwareVersion)
        guard !selection.isEmpty else { return MeshConfigurationSnapshot() }
        var requestQueue: [(Meshtastic_AdminMessage, CompleteAdminRequestKind)] = []

        if selection.includeOwner {
            var request = Meshtastic_AdminMessage()
            request.getOwnerRequest = true
            requestQueue.append((request, .owner))
        }
        for category in MeshConfigCategory.allCases where selection.configCategories.contains(category) {
            var request = Meshtastic_AdminMessage()
            request.getConfigRequest = category.requestType
            requestQueue.append((request, .config(category)))
        }
        for category in MeshModuleConfigCategory.allCases where selection.moduleCategories.contains(category) {
            var request = Meshtastic_AdminMessage()
            request.getModuleConfigRequest = category.requestType
            requestQueue.append((request, .module(category)))
        }
        for index in selection.channelIndices.sorted() where (0..<8).contains(index) {
            var request = Meshtastic_AdminMessage()
            request.getChannelRequest = UInt32(index + 1)
            requestQueue.append((request, .channel(index)))
        }
        if selection.includeMetadata {
            var request = Meshtastic_AdminMessage()
            request.getDeviceMetadataRequest = true
            requestQueue.append((request, .metadata))
        }
        if selection.includeCannedMessages {
            var request = Meshtastic_AdminMessage()
            request.getCannedMessageModuleMessagesRequest = true
            requestQueue.append((request, .cannedMessages))
        }
        if selection.includeRingtone {
            var request = Meshtastic_AdminMessage()
            request.getRingtoneRequest = true
            requestQueue.append((request, .ringtone))
        }

        let totalSteps = selection.requestCount
        assert(totalSteps == requestQueue.count)
        if let firstRequest = requestQueue.first {
            progress?(
                AdminConfigurationLoadProgress(
                    completedSteps: 0,
                    totalSteps: totalSteps,
                    currentStep: firstRequest.1.progressTitle
                )
            )
        }
        let key = try await ensureAdminSession(for: target, destination: destination, timeout: timeout)

        let requestedChannelIndices = Set(selection.channelIndices.filter { (0..<8).contains($0) })
        var channelResponses = ChannelSnapshotAccumulator()
        channelResponses.begin(
            targetNodeID: destination,
            requestedIndices: requestedChannelIndices
        )
        let publishesLocalChannelSnapshot = !target.isRemote
            && requestedChannelIndices == Set(0..<8)
        if publishesLocalChannelSnapshot {
            beginChannelSnapshot(for: destination)
        }
        defer {
            if publishesLocalChannelSnapshot {
                finishChannelSnapshot()
            }
        }

        var snapshot = MeshConfigurationSnapshot()
        let clock = ContinuousClock()
        var inactivityWindow = AdminInactivityWindow(timeout: timeout, startingAt: clock.now)
        var receivedResponse = false

        // Radios have a shallow admin queue. Send exactly one request and wait
        // for its response (or the Windows-compatible 8-second category
        // timeout) before advancing to the next category.
        for (stepIndex, requestEntry) in requestQueue.enumerated() {
            let (rawRequest, kind) = requestEntry
            try Task.checkCancellation()
            guard !inactivityWindow.isExpired(at: clock.now) else { break }
            progress?(
                AdminConfigurationLoadProgress(
                    completedSteps: stepIndex,
                    totalSteps: totalSteps,
                    currentStep: kind.progressTitle
                )
            )
            let baselineSequence = adminResponseSequence
            var request = rawRequest
            request.sessionPasskey = key
            guard let requestID = await sendAdminPacket(
                request,
                toNodeID: destination,
                wantResponse: true
            ) else {
                throw DeviceConfigError.requestFailed
            }

            let categoryDeadline = min(
                inactivityWindow.deadline,
                clock.now.advanced(by: .seconds(8))
            )
            var matchingRecord: AdminResponseRecord?
            while clock.now < categoryDeadline {
                try Task.checkCancellation()
                try throwIfAdminRoutingFailed(requestID: requestID)
                matchingRecord = adminResponses.first { record in
                    guard record.sequence > baselineSequence,
                          record.sourceNodeID == destination
                            || (!target.isRemote && record.sourceNodeID == 0)
                    else { return false }
                    let requestMatches = record.requestID != 0 && record.requestID == requestID
                    let kindMatches = inferredRequestKind(for: record.message) == kind
                    return requestMatches || kindMatches
                }
                if matchingRecord != nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            try throwIfAdminRoutingFailed(requestID: requestID)
            adminRoutingTracker.finish(requestID)

            if let matchingRecord {
                apply(matchingRecord.message, kind: kind, to: &snapshot)
                if case .getChannelResponse(let channel) = matchingRecord.message.payloadVariant {
                    channelResponses.record(channel, from: destination)
                    if publishesLocalChannelSnapshot {
                        tempChannels.record(channel, from: destination)
                    }
                }
                receivedResponse = true
                inactivityWindow.recordActivity(at: clock.now)
            } else {
                AppLogger.shared.log(
                    "[Admin] No response for \(String(describing: kind)); continuing sequential load",
                    debug: SettingsService.shared.debugDevice
                )
            }
            progress?(
                AdminConfigurationLoadProgress(
                    completedSteps: stepIndex + 1,
                    totalSteps: totalSteps,
                    currentStep: kind.progressTitle
                )
            )
        }

        if requestedSelection == .all, !receivedResponse {
            throw DeviceConfigError.adminTimedOut(String(localized: "Read configuration"))
        }

        if !requestedChannelIndices.isEmpty {
            snapshot.channels = channelResponses.activeChannels
            snapshot.channelsLoaded = channelResponses.isComplete
        }
        snapshot.channels.sort { $0.index < $1.index }
        if snapshot.position.fixedPosition,
           let node = appState?.node(forId: destination),
           let latitude = node.latitude,
           let longitude = node.longitude {
            var fixed = Meshtastic_Position()
            fixed.latitudeI = Int32((latitude * 1e7).rounded())
            fixed.longitudeI = Int32((longitude * 1e7).rounded())
            fixed.altitude = Int32(clamping: node.altitude ?? 0)
            snapshot.fixedPosition = fixed
        }
        return snapshot
    }

    /// Writes the exact diff in one firmware edit transaction. Locally a failed
    /// category ends the save: the sections written so far are committed (see
    /// `closeEditTransaction`), later ones are not sent. Remote saves wait for the
    /// target's answers instead (see `saveRemoteConfiguration`); `ackTimeout`
    /// overrides the remote write timeout (default `remoteWriteAckTimeout`).
    @discardableResult
    func saveCompleteConfiguration(
        _ snapshot: MeshConfigurationSnapshot,
        replacing original: MeshConfigurationSnapshot,
        to target: AdminTarget = .local,
        timeout: Duration = .seconds(30),
        ackTimeout: Duration? = nil
    ) async throws -> MeshConfigurationDiff {
        lastRemoteWriteReport = nil
        let diff = MeshConfigurationDiff.between(snapshot, and: original)
        guard !diff.isEmpty else { return diff }
        guard connectionService?.isConnected == true else {
            throw DeviceConfigError.notConnected
        }
        guard let destination = target.destination(localNodeID: myNodeId) else {
            throw DeviceConfigError.invalidTarget
        }
        let writes = configurationWrites(for: diff, of: snapshot)
        if target.isRemote {
            try await saveRemoteConfiguration(
                writes,
                target: target,
                destination: destination,
                timeout: timeout,
                ackTimeout: ackTimeout ?? Self.remoteWriteAckTimeout(for: timeout)
            )
            return diff
        }
        let key = try await ensureAdminSession(for: target, destination: destination, timeout: timeout)

        func write(_ message: Meshtastic_AdminMessage, label: String) async throws {
            var authenticated = message
            authenticated.sessionPasskey = key
            guard let requestID = await sendAdminPacket(
                authenticated,
                toNodeID: destination,
                wantResponse: false
            ) else {
                throw DeviceConfigError.writeFailed(label)
            }
            try await waitForAdminRoutingOutcome(requestID: requestID)
        }

        var begin = Meshtastic_AdminMessage()
        begin.beginEditSettings = true
        try await write(begin, label: String(localized: "Begin Edit"))

        do {
            for entry in writes {
                try await write(entry.message, label: entry.label)
            }
        } catch {
            await closeEditTransaction(passkey: key)
            throw error
        }

        var commit = Meshtastic_AdminMessage()
        commit.commitEditSettings = true
        try await write(commit, label: String(localized: "Commit"))
        sessionPasskey = Data()
        localSessionPasskeyDate = nil
        return diff
    }

    /// The section writes of a save, in transaction order (without begin/commit).
    private func configurationWrites(
        for diff: MeshConfigurationDiff,
        of snapshot: MeshConfigurationSnapshot
    ) -> [(label: String, message: Meshtastic_AdminMessage)] {
        var writes: [(label: String, message: Meshtastic_AdminMessage)] = []

        for category in diff.changedConfigCategories {
            // SessionkeyConfig carries no editable values; the actual key is in
            // AdminMessage.sessionPasskey and must not be set as normal config.
            guard category != .session else { continue }
            var message = Meshtastic_AdminMessage()
            message.setConfig = snapshot.config(for: category)
            writes.append((category.title, message))
        }

        for category in diff.changedModuleCategories {
            var message = Meshtastic_AdminMessage()
            message.setModuleConfig = snapshot.moduleConfig(for: category)
            writes.append((category.title, message))
        }

        if diff.ownerChanged {
            var message = Meshtastic_AdminMessage()
            message.setOwner = snapshot.owner
            writes.append((String(localized: "Owner"), message))
        }

        if diff.channelsChanged {
            for channel in snapshot.channels.sorted(by: { $0.index < $1.index }) {
                var message = Meshtastic_AdminMessage()
                message.setChannel = channel
                writes.append((String(localized: "Channel \(channel.index)"), message))
            }
        }

        if diff.cannedMessageTextChanged {
            var message = Meshtastic_AdminMessage()
            message.setCannedMessageModuleMessages = snapshot.cannedMessageText
            writes.append((String(localized: "Canned messages"), message))
        }

        if diff.ringtoneChanged {
            var message = Meshtastic_AdminMessage()
            message.setRingtoneMessage = snapshot.ringtone
            writes.append((String(localized: "Ringtone"), message))
        }

        if diff.fixedPositionChanged {
            var message = Meshtastic_AdminMessage()
            if let position = snapshot.fixedPosition {
                message.setFixedPosition = position
            } else {
                message.removeFixedPosition = true
            }
            writes.append((String(localized: "Fixed position"), message))
        }
        return writes
    }

    /// Remote save with confirmed writes (Windows `SaveButton_Click`): the
    /// begin-edit is awaited (a refusal ends the save before anything else is
    /// sent; an expired session key is renewed once), then every section and the
    /// commit go out at a 200 ms pace and their answers are judged together into
    /// `lastRemoteWriteReport`. Any refused section throws `writesRefused`.
    private func saveRemoteConfiguration(
        _ writes: [(label: String, message: Meshtastic_AdminMessage)],
        target: AdminTarget,
        destination: UInt32,
        timeout: Duration,
        ackTimeout: Duration
    ) async throws {
        var begin = Meshtastic_AdminMessage()
        begin.beginEditSettings = true
        let beginLabel = String(localized: "Starting the change")
        let (beginOutcome, key) = try await sendConfirmedRemoteAdminWrite(
            begin,
            label: beginLabel,
            target: target,
            destination: destination,
            timeout: timeout,
            ackTimeout: Self.beginEditAckTimeout(for: ackTimeout)
        )
        if case .rejected(let error) = beginOutcome {
            clearRemoteAdminSession(for: destination)
            throw DeviceConfigError.writeRefused(section: beginLabel, error: error)
        }
        // An unanswered begin does not stop the save (Windows does the same):
        // the answer may just be lost; the read-back check follows.

        var commit = Meshtastic_AdminMessage()
        commit.commitEditSettings = true
        let batch = writes + [(String(localized: "The commit"), commit)]
        var pending: [(label: String, requestID: UInt32, deadline: ContinuousClock.Instant)] = []
        for (index, entry) in batch.enumerated() {
            var message = entry.message
            message.sessionPasskey = key
            guard let requestID = await sendAdminPacket(
                message,
                toNodeID: destination,
                wantResponse: false,
                ackTimeout: ackTimeout
            ) else {
                for sent in pending { adminRoutingTracker.finish(sent.requestID) }
                clearRemoteAdminSession(for: destination)
                throw DeviceConfigError.writeFailed(entry.label)
            }
            pending.append((entry.label, requestID, ContinuousClock.now.advanced(by: ackTimeout)))
            if index < batch.count - 1 {
                try await Task.sleep(for: Self.remoteWritePacing)
            }
        }

        let outcomes = try await awaitAdminOutcomes(pending.map { ($0.requestID, $0.deadline) })
        clearRemoteAdminSession(for: destination)

        var report = AdminWriteReport()
        for (entry, outcome) in zip(pending, outcomes) {
            switch outcome {
            case .acknowledged: report.acknowledged.append(entry.label)
            case .rejected(let error): report.rejected.append((entry.label, error))
            case .unanswered: report.unanswered.append(entry.label)
            }
        }
        AppLogger.shared.log(
            "[Admin] Remote save to \(String(format: "!%08x", destination)): "
                + "\(report.acknowledged.count) acknowledged, \(report.rejected.count) refused, "
                + "\(report.unanswered.count) unanswered of \(pending.count)"
        )
        lastRemoteWriteReport = report
        if !report.rejected.isEmpty {
            throw DeviceConfigError.writesRefused(report.rejected)
        }
    }

    /// Pause between the writes of a remote save (Windows `QueueWriteAsync`).
    private static let remoteWritePacing: Duration = .milliseconds(200)

    /// One remote admin write that waits for the target's answer. An
    /// ADMIN_BAD_SESSION_KEY (the target keeps a key for 300 s, easily exceeded
    /// while editing) renews the session key once and repeats the write.
    private func sendConfirmedRemoteAdminWrite(
        _ message: Meshtastic_AdminMessage,
        label: String,
        target: AdminTarget,
        destination: UInt32,
        wantResponse: Bool = false,
        timeout: Duration,
        ackTimeout: Duration
    ) async throws -> (outcome: AdminWriteOutcome, key: Data) {
        func attempt(with key: Data) async throws -> AdminWriteOutcome {
            var authenticated = message
            authenticated.sessionPasskey = key
            guard let requestID = await sendAdminPacket(
                authenticated,
                toNodeID: destination,
                wantResponse: wantResponse,
                ackTimeout: ackTimeout
            ) else {
                throw DeviceConfigError.writeFailed(label)
            }
            return try await awaitAdminOutcome(requestID: requestID, timeout: ackTimeout)
        }

        var key = try await ensureAdminSession(for: target, destination: destination, timeout: timeout)
        var outcome = try await attempt(with: key)
        if outcome == .rejected(.adminBadSessionKey) {
            AppLogger.shared.log(
                "[Admin] Session key refused by \(String(format: "!%08x", destination)) — renewing and retrying"
            )
            clearRemoteAdminSession(for: destination)
            key = try await ensureAdminSession(for: target, destination: destination, timeout: timeout)
            outcome = try await attempt(with: key)
        }
        return (outcome, key)
    }

    // MARK: - Configuration backup / restore (local node)

    /// Reads the local node's complete configuration into a backup file.
    func exportConfigurationBackup(
        timeout: Duration = .seconds(30),
        now: Date = Date(),
        progress: ((AdminConfigurationLoadProgress) -> Void)? = nil
    ) async throws -> ConfigBackupFile {
        let snapshot = try await requestCompleteConfiguration(
            from: .local,
            timeout: timeout,
            progress: progress
        )
        return ConfigBackupFile(
            snapshot: snapshot,
            nodeId: myNodeId,
            firmwareVersion: localFirmwareVersion(fallback: snapshot.metadata) ?? "",
            myInfo: lastMyInfo,
            now: now
        )
    }

    /// Lays `file` over the device's current configuration and writes the
    /// difference in one edit transaction. The security config is kept when the
    /// backup belongs to another node.
    @discardableResult
    func restoreConfigurationBackup(
        _ file: ConfigBackupFile,
        timeout: Duration = .seconds(30),
        progress: ((AdminConfigurationLoadProgress) -> Void)? = nil,
        willWrite: (() -> Void)? = nil
    ) async throws -> MeshConfigurationDiff {
        let original = try await requestCompleteConfiguration(
            from: .local,
            timeout: timeout,
            progress: progress
        )
        let updated = file.apply(
            to: original,
            connectedNodeId: myNodeId,
            connectedFirmware: localFirmwareVersion(fallback: original.metadata)
        )
        if !MeshConfigurationDiff.between(updated, and: original).isEmpty {
            willWrite?()
        }
        let diff = try await saveCompleteConfiguration(updated, replacing: original, to: .local, timeout: timeout)
        AppLogger.shared.log(
            "[Backup] Restored \(diff.labels.count) sections from backup of \(ConfigBackupFile.formatNodeId(file.nodeId))"
        )
        return diff
    }

    /// The local firmware version from MyNodeInfo or DeviceMetadata, nil if unknown.
    func localFirmwareVersion(fallback metadata: Meshtastic_DeviceMetadata? = nil) -> String? {
        let candidates = [
            appState?.myNodeInfo?.firmwareVersion,
            lastDeviceMetadata?.firmwareVersion,
            metadata?.firmwareVersion,
        ]
        return candidates.compactMap { $0 }.first { !$0.isEmpty }
    }

    /// Sends a single admin action. Remote targets: waits for the target's
    /// answer (a refusal throws `routingFailed`). Local targets keep the short
    /// wait — a local reboot or reset usually restarts before answering — and
    /// report `.acknowledged` unless a NAK came.
    @discardableResult
    func performAdminAction(
        _ action: AdminNodeAction,
        on target: AdminTarget = .local,
        timeout: Duration = .seconds(30),
        ackTimeout: Duration? = nil
    ) async throws -> AdminWriteOutcome {
        guard connectionService?.isConnected == true else {
            throw DeviceConfigError.notConnected
        }
        guard let destination = target.destination(localNodeID: myNodeId) else {
            throw DeviceConfigError.invalidTarget
        }
        if target.isRemote {
            let (outcome, _) = try await sendConfirmedRemoteAdminWrite(
                action.adminMessage(),
                label: String(localized: "Administrative action"),
                target: target,
                destination: destination,
                timeout: timeout,
                ackTimeout: ackTimeout ?? Self.remoteWriteAckTimeout(for: timeout)
            )
            if case .rejected(let error) = outcome {
                throw DeviceConfigError.routingFailed(error)
            }
            return outcome
        }
        let key = try await ensureAdminSession(for: target, destination: destination, timeout: timeout)
        var message = action.adminMessage()
        message.sessionPasskey = key
        guard let requestID = await sendAdminPacket(
            message,
            toNodeID: destination,
            wantResponse: false
        ) else {
            throw DeviceConfigError.writeFailed(String(localized: "Administrative action"))
        }
        try await waitForAdminRoutingOutcome(requestID: requestID)
        return .acknowledged
    }

    /// Windows parity quick setup: SHORT_SLOW, EU_868 (forced: the profile is only
    /// valid there), hop limit 7, TX on, ok_to_mqtt on, ignore_mqtt off, and the
    /// Mesh Hessen channel in the first free secondary slot. Does not wait for the
    /// reboot that follows; use `verifyMeshHessenQuickConfiguration` afterwards.
    @discardableResult
    func applyMeshHessenQuickConfiguration(
        to target: AdminTarget = .local,
        timeout: Duration = .seconds(30)
    ) async throws -> MeshConfigurationDiff {
        let original = try await requestCompleteConfiguration(from: target, timeout: timeout)
        var updated = original
        updated.lora.usePreset = true
        updated.lora.modemPreset = .shortSlow
        updated.lora.region = .eu868
        updated.lora.hopLimit = 7
        updated.lora.txEnabled = true
        updated.lora.configOkToMqtt = true
        updated.lora.ignoreMqtt = false

        let meshPSK = Data(base64Encoded: Self.meshHessenPSK) ?? Data()
        let alreadyPresent = updated.channels.contains { $0.settings.psk == meshPSK }
        if !alreadyPresent,
           let freeIndex = (1..<8).first(where: { index in
               !updated.channels.contains { $0.index == Int32(index) && $0.role != .disabled }
           }) {
            var settings = Meshtastic_ChannelSettings()
            settings.name = Self.meshHessenChannelName
            settings.psk = meshPSK
            settings.uplinkEnabled = true
            settings.downlinkEnabled = true
            var channel = Meshtastic_Channel()
            channel.index = Int32(freeIndex)
            channel.role = .secondary
            channel.settings = settings
            updated.channels.removeAll { $0.index == Int32(freeIndex) }
            updated.channels.append(channel)
        }
        return try await saveCompleteConfiguration(
            updated,
            replacing: original,
            to: target,
            timeout: timeout
        )
    }

    /// Maximum `StatusMessageConfig.node_status` length in UTF-8 bytes.
    nonisolated static let nodeStatusMaxBytes = 79

    /// Sets (or, with an empty text, clears) the own node's status through the
    /// StatusMessage module. Only that module is read and written; the device
    /// does not reboot.
    func setOwnNodeStatus(_ text: String, timeout: Duration = .seconds(30)) async throws {
        let status = UTF8Limits.clamp(
            text.trimmingCharacters(in: .whitespacesAndNewlines),
            maxBytes: Self.nodeStatusMaxBytes
        )
        let original = try await requestCompleteConfiguration(
            from: .local,
            selection: .module(.statusMessage),
            timeout: timeout
        )
        guard original.loadedModuleCategories.contains(.statusMessage) else {
            throw DeviceConfigError.incompleteResponse([MeshModuleConfigCategory.statusMessage.title])
        }
        var updated = original
        updated.statusMessage.nodeStatus = status
        try await saveCompleteConfiguration(updated, replacing: original, to: .local, timeout: timeout)

        guard myNodeId != 0 else { return }
        appState?.node(forId: myNodeId)?.status = status
        telemetryDatabase.upsertNodeStatus(nodeId: myNodeId, status: status, timestamp: Date())
    }

    /// Re-reads LoRa and channels and returns the unmet Mesh Hessen profile items
    /// (empty when the profile is active).
    func verifyMeshHessenQuickConfiguration(
        target: AdminTarget = .local,
        timeout: Duration = .seconds(30)
    ) async throws -> [String] {
        var selection = MeshConfigurationRequestSelection.channels
        selection.configCategories = [.lora]
        let snapshot = try await requestCompleteConfiguration(from: target, selection: selection, timeout: timeout)
        return Self.meshHessenProfileIssues(in: snapshot)
    }

    /// Human-readable profile items the snapshot does not satisfy, mirroring the
    /// Windows read-back check (`VerifyMeshHessenProfile`).
    nonisolated static func meshHessenProfileIssues(in snapshot: MeshConfigurationSnapshot) -> [String] {
        var issues: [String] = []
        if snapshot.loadedConfigCategories.contains(.lora) {
            let lora = snapshot.lora
            if !lora.usePreset || lora.modemPreset != .shortSlow {
                issues.append(String(localized: "Modem preset is not SHORT_SLOW"))
            }
            if lora.region != .eu868 {
                issues.append(String(localized: "Region is not EU_868"))
            }
            if lora.hopLimit != 7 {
                issues.append(String(localized: "Hop limit is \(lora.hopLimit) instead of 7"))
            }
            if !lora.configOkToMqtt {
                issues.append(String(localized: "OK to MQTT is off"))
            }
            if lora.ignoreMqtt {
                issues.append(String(localized: "Ignore MQTT is on"))
            }
        } else {
            issues.append(String(localized: "LoRa configuration could not be read"))
        }
        if snapshot.channelsLoaded {
            let meshPSK = Data(base64Encoded: meshHessenPSK) ?? Data()
            if !snapshot.channels.contains(where: { $0.settings.psk == meshPSK }) {
                issues.append(String(localized: "Mesh Hessen channel is missing"))
            }
        } else {
            issues.append(String(localized: "Channels could not be read"))
        }
        return issues
    }

    func clearRemoteAdminSession(for nodeID: UInt32) {
        remoteSessionPasskeys.removeValue(forKey: nodeID)
        remoteSessionPasskeyDates.removeValue(forKey: nodeID)
    }

    private func ensureAdminSession(
        for target: AdminTarget,
        destination: UInt32,
        timeout: Duration
    ) async throws -> Data {
        let now = Date()
        if target.isRemote,
           let key = remoteSessionPasskeys[destination],
           !key.isEmpty,
           now.timeIntervalSince(remoteSessionPasskeyDates[destination] ?? .distantPast) < 240 {
            return key
        }
        if !target.isRemote,
           !sessionPasskey.isEmpty,
           localSessionPasskeyDate == nil
                || now.timeIntervalSince(localSessionPasskeyDate ?? .distantPast) < 240 {
            return sessionPasskey
        }

        if target.isRemote {
            clearRemoteAdminSession(for: destination)
        } else {
            sessionPasskey = Data()
            localSessionPasskeyDate = nil
        }

        let baseline = adminResponseSequence
        var request = Meshtastic_AdminMessage()
        request.getConfigRequest = .sessionkeyConfig
        guard let requestID = await sendAdminPacket(
            request,
            toNodeID: destination,
            wantResponse: true
        ) else {
            throw DeviceConfigError.requestFailed
        }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            try Task.checkCancellation()
            try throwIfAdminRoutingFailed(requestID: requestID)
            if target.isRemote,
               let key = remoteSessionPasskeys[destination], !key.isEmpty {
                adminRoutingTracker.finish(requestID)
                return key
            }
            if !target.isRemote, !sessionPasskey.isEmpty {
                adminRoutingTracker.finish(requestID)
                return sessionPasskey
            }

            if let response = adminResponses.last(where: {
                $0.sequence > baseline
                    && ($0.sourceNodeID == destination || (!target.isRemote && $0.sourceNodeID == 0))
                    && !$0.message.sessionPasskey.isEmpty
            }) {
                adminRoutingTracker.finish(requestID)
                return response.message.sessionPasskey
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try throwIfAdminRoutingFailed(requestID: requestID)
        adminRoutingTracker.finish(requestID)
        throw DeviceConfigError.missingSessionKey
    }

    private func inferredRequestKind(for message: Meshtastic_AdminMessage) -> CompleteAdminRequestKind? {
        switch message.payloadVariant {
        case .getOwnerResponse: return .owner
        case .getConfigResponse(let config):
            guard let category = MeshConfigCategory(config: config) else { return nil }
            return .config(category)
        case .getModuleConfigResponse(let config):
            guard let category = MeshModuleConfigCategory(moduleConfig: config) else { return nil }
            return .module(category)
        case .getChannelResponse(let channel): return .channel(Int(channel.index))
        case .getDeviceMetadataResponse: return .metadata
        case .getCannedMessageModuleMessagesResponse: return .cannedMessages
        case .getRingtoneResponse: return .ringtone
        case .getUiConfigResponse: return .config(.deviceUI)
        default: return nil
        }
    }

    private func apply(
        _ message: Meshtastic_AdminMessage,
        kind: CompleteAdminRequestKind,
        to snapshot: inout MeshConfigurationSnapshot
    ) {
        switch (kind, message.payloadVariant) {
        case (.owner, .getOwnerResponse(let owner)):
            snapshot.owner = owner
            snapshot.ownerLoaded = true
        case (.config(let category), .getConfigResponse(let config)):
            snapshot.apply(config)
            snapshot.loadedConfigCategories.insert(category)
        case (.config(.deviceUI), .getUiConfigResponse(let config)):
            snapshot.deviceUI = config
            snapshot.loadedConfigCategories.insert(.deviceUI)
        case (.module(let category), .getModuleConfigResponse(let config)):
            snapshot.apply(config)
            snapshot.loadedModuleCategories.insert(category)
        case (.channel, .getChannelResponse(let channel)):
            snapshot.channels.removeAll { $0.index == channel.index }
            snapshot.channels.append(channel)
        case (.metadata, .getDeviceMetadataResponse(let metadata)):
            snapshot.metadata = metadata
            snapshot.metadataLoaded = true
        case (.cannedMessages, .getCannedMessageModuleMessagesResponse(let text)):
            snapshot.cannedMessageText = text
            snapshot.cannedMessageTextLoaded = true
        case (.ringtone, .getRingtoneResponse(let ringtone)):
            snapshot.ringtone = ringtone
            snapshot.ringtoneLoaded = true
        default:
            break
        }
    }

    // MARK: - NeighborInfo (portnum 71)

    /// The reporting node lists every node it hears directly over RF, with SNR. The
    /// packet itself may reach us over any route (relays, MQTT); its content still
    /// describes genuine RF links at the reporter, so it feeds `rf_links`.
    private func handleNeighborInfoPacket(data: Meshtastic_Data, packet: Meshtastic_MeshPacket) {
        let info: Meshtastic_NeighborInfo
        do {
            info = try Meshtastic_NeighborInfo(serializedBytes: data.payload)
        } catch {
            AppLogger.shared.log(
                "[NeighborInfo] Parse failed from \(nodeDisplayName(packet.from)): \(error.localizedDescription)",
                debug: SettingsService.shared.debugDevice
            )
            return
        }
        guard info.nodeID != 0 else { return }

        let heardTime = heardAt(packet)
        for neighbor in info.neighbors where neighbor.nodeID != 0 {
            telemetryDatabase.upsertRfLink(
                observer: info.nodeID,
                neighbor: neighbor.nodeID,
                snr: neighbor.snr,
                source: .neighborInfo,
                timestamp: heardTime
            )
            if myNodeId != 0, neighbor.nodeID == myNodeId {
                noteHeardUsDirect(reporter: info.nodeID, snr: neighbor.snr, at: heardTime)
            }
        }

        AppLogger.shared.log(
            "[NeighborInfo] From \(nodeDisplayName(info.nodeID)): \(info.neighbors.count) neighbor(s) reported",
            debug: SettingsService.shared.debugDevice
        )
    }

    // MARK: - Raw Protobuf Field Parsers (for messages not in our generated code)

    private func parseVarintField(_ data: Data, fieldNumber: UInt64) -> UInt64? {
        var index = data.startIndex
        while index < data.endIndex {
            let (tag, tagByteCount) = decodeVarint(data, from: index)
            guard tagByteCount > 0 else { return nil }
            index += tagByteCount

            let currentField = tag >> 3
            let wireType = tag & 0x07
            if currentField == fieldNumber && wireType == 0 {
                let (value, valueByteCount) = decodeVarint(data, from: index)
                return valueByteCount > 0 ? value : nil
            }

            switch wireType {
            case 0:
                let (_, byteCount) = decodeVarint(data, from: index)
                guard byteCount > 0 else { return nil }
                index += byteCount
            case 1:
                guard index + 8 <= data.endIndex else { return nil }
                index += 8
            case 2:
                let (length, byteCount) = decodeVarint(data, from: index)
                guard byteCount > 0, length <= UInt64(data.endIndex - index - byteCount) else { return nil }
                index += byteCount + Int(length)
            case 5:
                guard index + 4 <= data.endIndex else { return nil }
                index += 4
            default:
                return nil
            }
        }
        return nil
    }

    // MARK: - Telemetry

    private func handleTelemetry(data: Meshtastic_Data, packet: Meshtastic_MeshPacket) {
        if Self.isIncomingRequest(data, to: packet.to, myNodeId: myNodeId) {
            AppLogger.shared.log(
                "[Telemetry] Ignoring incoming telemetry request from \(nodeDisplayName(packet.from))",
                debug: SettingsService.shared.debugDevice
            )
            return
        }
        guard packet.from != 0 else { return }
        let node = nodeForTelemetry(senderID: packet.from)
        defer { coreDataStore?.upsertNode(node) }

        // Covers senders created just now by `nodeForTelemetry` too.
        let timestamp = heardAt(packet)
        markHeard(node, at: timestamp)

        // Node position for day/night classification
        let lat = node.latitude ?? 0
        let lon = node.longitude ?? 0

        // Parse the Telemetry envelope (contains a variant oneof)
        guard let telemetry = try? Meshtastic_Telemetry(serializedBytes: data.payload) else {
            AppLogger.shared.log("[Protocol] Telemetry parse failed from \(nodeDisplayName(packet.from))", debug: SettingsService.shared.debugDevice)
            return
        }

        switch telemetry.variant {
        case .deviceMetrics(let metrics):
            if metrics.hasBatteryLevel, metrics.batteryLevel > 0 {
                node.batteryLevel = metrics.batteryLevel
            }
            if metrics.hasVoltage, metrics.voltage > 0 {
                node.voltage = metrics.voltage
            }
            if metrics.hasChannelUtilization {
                node.channelUtilization = metrics.channelUtilization
            }
            if metrics.hasAirUtilTx {
                node.airUtilTx = metrics.airUtilTx
            }

            telemetryDatabase.insertDeviceTelemetrySample(
                nodeId: packet.from,
                timestamp: timestamp,
                batteryPercent: metrics.hasBatteryLevel ? Double(metrics.batteryLevel) : nil,
                voltage: metrics.hasVoltage ? Double(metrics.voltage) : nil,
                channelUtilization: metrics.hasChannelUtilization ? Double(metrics.channelUtilization) : nil,
                airUtilTx: metrics.hasAirUtilTx ? Double(metrics.airUtilTx) : nil,
                uptimeSeconds: metrics.hasUptimeSeconds ? Double(metrics.uptimeSeconds) : nil,
                latitude: lat, longitude: lon
            )

            AppLogger.shared.log("[Protocol] DeviceMetrics from \(nodeDisplayName(packet.from)): bat=\(metrics.batteryLevel)% v=\(String(format: "%.2f", metrics.voltage))V chUtil=\(String(format: "%.1f", metrics.channelUtilization))% airTx=\(String(format: "%.1f", metrics.airUtilTx))%", debug: SettingsService.shared.debugDevice)

        case .environmentMetrics(let env):
            if env.hasTemperature { node.temperature = env.temperature }
            if env.hasRelativeHumidity { node.relativeHumidity = env.relativeHumidity }
            if env.hasBarometricPressure { node.barometricPressure = env.barometricPressure }
            if env.hasIaq { node.airQualityIndex = env.iaq }

            telemetryDatabase.insertEnvironmentTelemetrySample(
                nodeId: packet.from,
                timestamp: timestamp,
                sample: EnvironmentTelemetrySample(
                    temperature: env.hasTemperature ? Double(env.temperature) : nil,
                    relativeHumidity: env.hasRelativeHumidity ? Double(env.relativeHumidity) : nil,
                    barometricPressure: env.hasBarometricPressure ? Double(env.barometricPressure) : nil,
                    gasResistance: env.hasGasResistance ? Double(env.gasResistance) : nil,
                    voltage: env.hasVoltage ? Double(env.voltage) : nil,
                    current: env.hasCurrent ? Double(env.current) : nil,
                    iaq: env.hasIaq ? Double(env.iaq) : nil,
                    distance: env.hasDistance ? Double(env.distance) : nil,
                    lux: env.hasLux ? Double(env.lux) : nil,
                    whiteLux: env.hasWhiteLux ? Double(env.whiteLux) : nil,
                    irLux: env.hasIrLux ? Double(env.irLux) : nil,
                    uvLux: env.hasUvLux ? Double(env.uvLux) : nil,
                    windDirection: env.hasWindDirection ? Double(env.windDirection) : nil,
                    windSpeed: env.hasWindSpeed ? Double(env.windSpeed) : nil,
                    weight: env.hasWeight ? Double(env.weight) : nil,
                    windGust: env.hasWindGust ? Double(env.windGust) : nil,
                    windLull: env.hasWindLull ? Double(env.windLull) : nil,
                    radiation: env.hasRadiation ? Double(env.radiation) : nil,
                    rainfall1Hour: env.hasRainfall1H ? Double(env.rainfall1H) : nil,
                    rainfall24Hours: env.hasRainfall24H ? Double(env.rainfall24H) : nil,
                    soilMoisture: env.hasSoilMoisture ? Double(env.soilMoisture) : nil,
                    soilTemperature: env.hasSoilTemperature ? Double(env.soilTemperature) : nil,
                    lightningStrikeCount1Hour: Self.lightningStrikeCount(env),
                    lightningDistance: Self.lightningDistance(env)
                ),
                latitude: lat, longitude: lon
            )

            AppLogger.shared.log("[Protocol] EnvironmentMetrics from \(nodeDisplayName(packet.from)): temp=\(String(format: "%.1f", env.temperature))°C hum=\(String(format: "%.0f", env.relativeHumidity))% pres=\(String(format: "%.0f", env.barometricPressure))hPa", debug: SettingsService.shared.debugDevice)

        case .airQualityMetrics(let air):
            if air.hasPm25Standard { node.pm25 = air.pm25Standard }
            if air.hasPm100Standard { node.pm10 = air.pm100Standard }

            var values: [TelemetrySeriesMetric: Double] = [:]
            func store(_ metric: TelemetrySeriesMetric, _ present: Bool, _ value: Double) {
                if present { values[metric] = value }
            }
            store(.pm10Standard, air.hasPm10Standard, Double(air.pm10Standard))
            store(.pm25Standard, air.hasPm25Standard, Double(air.pm25Standard))
            store(.pm100Standard, air.hasPm100Standard, Double(air.pm100Standard))
            store(.pm40Standard, air.hasPm40Standard, Double(air.pm40Standard))
            store(.pm10Environmental, air.hasPm10Environmental, Double(air.pm10Environmental))
            store(.pm25Environmental, air.hasPm25Environmental, Double(air.pm25Environmental))
            store(.pm100Environmental, air.hasPm100Environmental, Double(air.pm100Environmental))
            store(.particles03Um, air.hasParticles03Um, Double(air.particles03Um))
            store(.particles05Um, air.hasParticles05Um, Double(air.particles05Um))
            store(.particles10Um, air.hasParticles10Um, Double(air.particles10Um))
            store(.particles25Um, air.hasParticles25Um, Double(air.particles25Um))
            store(.particles40Um, air.hasParticles40Um, Double(air.particles40Um))
            store(.particles50Um, air.hasParticles50Um, Double(air.particles50Um))
            store(.particles100Um, air.hasParticles100Um, Double(air.particles100Um))
            store(.particlesTypicalSize, air.hasParticlesTps, Double(air.particlesTps))
            store(.co2, air.hasCo2, Double(air.co2))
            store(.co2Temperature, air.hasCo2Temperature, Double(air.co2Temperature))
            store(.co2Humidity, air.hasCo2Humidity, Double(air.co2Humidity))
            store(.formaldehyde, air.hasFormFormaldehyde, Double(air.formFormaldehyde))
            store(.formaldehydeHumidity, air.hasFormHumidity, Double(air.formHumidity))
            store(.formaldehydeTemperature, air.hasFormTemperature, Double(air.formTemperature))
            store(.pmTemperature, air.hasPmTemperature, Double(air.pmTemperature))
            store(.pmHumidity, air.hasPmHumidity, Double(air.pmHumidity))
            store(.pmVocIndex, air.hasPmVocIdx, Double(air.pmVocIdx))
            store(.pmNoxIndex, air.hasPmNoxIdx, Double(air.pmNoxIdx))
            telemetryDatabase.insertAirQualityTelemetry(
                nodeId: packet.from,
                timestamp: timestamp,
                sample: AirQualityTelemetrySample(values: values),
                latitude: lat,
                longitude: lon
            )
            AppLogger.shared.log(
                "[Protocol] AirQualityMetrics from \(nodeDisplayName(packet.from)): PM2.5=\(air.pm25Standard) PM10=\(air.pm100Standard)",
                debug: SettingsService.shared.debugDevice
            )

        case .powerMetrics(let power):
            let channels: [(Int, Float, Float, Bool)] = [
                (1, power.ch1Voltage, power.ch1Current, power.hasCh1Voltage || power.hasCh1Current),
                (2, power.ch2Voltage, power.ch2Current, power.hasCh2Voltage || power.hasCh2Current),
                (3, power.ch3Voltage, power.ch3Current, power.hasCh3Voltage || power.hasCh3Current),
                (4, power.ch4Voltage, power.ch4Current, power.hasCh4Voltage || power.hasCh4Current),
                (5, power.ch5Voltage, power.ch5Current, power.hasCh5Voltage || power.hasCh5Current),
                (6, power.ch6Voltage, power.ch6Current, power.hasCh6Voltage || power.hasCh6Current),
                (7, power.ch7Voltage, power.ch7Current, power.hasCh7Voltage || power.hasCh7Current),
                (8, power.ch8Voltage, power.ch8Current, power.hasCh8Voltage || power.hasCh8Current)
            ]
            node.powerMetrics = channels.compactMap { channel, voltage, current, isPresent in
                guard isPresent else { return nil }
                return PowerChannelMetric(channel: channel, voltage: voltage, current: current)
            }
            telemetryDatabase.insertPowerTelemetry(
                nodeId: packet.from,
                timestamp: timestamp,
                channels: [
                    PowerChannelTelemetrySample(channel: 1, voltage: power.hasCh1Voltage ? Double(power.ch1Voltage) : nil, current: power.hasCh1Current ? Double(power.ch1Current) : nil),
                    PowerChannelTelemetrySample(channel: 2, voltage: power.hasCh2Voltage ? Double(power.ch2Voltage) : nil, current: power.hasCh2Current ? Double(power.ch2Current) : nil),
                    PowerChannelTelemetrySample(channel: 3, voltage: power.hasCh3Voltage ? Double(power.ch3Voltage) : nil, current: power.hasCh3Current ? Double(power.ch3Current) : nil),
                    PowerChannelTelemetrySample(channel: 4, voltage: power.hasCh4Voltage ? Double(power.ch4Voltage) : nil, current: power.hasCh4Current ? Double(power.ch4Current) : nil),
                    PowerChannelTelemetrySample(channel: 5, voltage: power.hasCh5Voltage ? Double(power.ch5Voltage) : nil, current: power.hasCh5Current ? Double(power.ch5Current) : nil),
                    PowerChannelTelemetrySample(channel: 6, voltage: power.hasCh6Voltage ? Double(power.ch6Voltage) : nil, current: power.hasCh6Current ? Double(power.ch6Current) : nil),
                    PowerChannelTelemetrySample(channel: 7, voltage: power.hasCh7Voltage ? Double(power.ch7Voltage) : nil, current: power.hasCh7Current ? Double(power.ch7Current) : nil),
                    PowerChannelTelemetrySample(channel: 8, voltage: power.hasCh8Voltage ? Double(power.ch8Voltage) : nil, current: power.hasCh8Current ? Double(power.ch8Current) : nil)
                ],
                latitude: lat,
                longitude: lon
            )

        case .localStats(let stats):
            node.localStats = NodeLocalStats(
                uptimeSeconds: stats.uptimeSeconds,
                channelUtilization: stats.channelUtilization,
                airUtilTx: stats.airUtilTx,
                packetsTx: stats.numPacketsTx,
                packetsRx: stats.numPacketsRx,
                packetsRxBad: stats.numPacketsRxBad,
                onlineNodes: stats.numOnlineNodes,
                totalNodes: stats.numTotalNodes,
                duplicatePackets: stats.numRxDupe,
                relayedPackets: stats.numTxRelay,
                canceledRelays: stats.numTxRelayCanceled,
                heapTotalBytes: stats.heapTotalBytes,
                heapFreeBytes: stats.heapFreeBytes,
                droppedTransmissions: stats.numTxDropped,
                noiseFloor: stats.noiseFloor
            )
            telemetryDatabase.insertLocalStatsTelemetry(
                nodeId: packet.from,
                timestamp: timestamp,
                sample: LocalTelemetrySample(
                    uptimeSeconds: Double(stats.uptimeSeconds),
                    channelUtilization: Double(stats.channelUtilization),
                    airUtilTx: Double(stats.airUtilTx),
                    packetsTx: Double(stats.numPacketsTx),
                    packetsRx: Double(stats.numPacketsRx),
                    packetsRxBad: Double(stats.numPacketsRxBad),
                    onlineNodes: Double(stats.numOnlineNodes),
                    totalNodes: Double(stats.numTotalNodes),
                    rxDuplicates: Double(stats.numRxDupe),
                    txRelays: Double(stats.numTxRelay),
                    canceledRelays: Double(stats.numTxRelayCanceled),
                    heapTotalBytes: Double(stats.heapTotalBytes),
                    heapFreeBytes: Double(stats.heapFreeBytes),
                    txDropped: Double(stats.numTxDropped),
                    noiseFloor: Double(stats.noiseFloor)
                ),
                latitude: lat,
                longitude: lon
            )

        case .healthMetrics(let health):
            node.healthMetrics = NodeHealthMetrics(
                heartRateBPM: health.heartBpm,
                oxygenSaturation: health.spO2,
                temperature: health.temperature
            )
            telemetryDatabase.insertHealthTelemetry(
                nodeId: packet.from,
                timestamp: timestamp,
                sample: HealthTelemetrySample(
                    heartRate: health.hasHeartBpm ? Double(health.heartBpm) : nil,
                    spO2: health.hasSpO2 ? Double(health.spO2) : nil,
                    temperature: health.hasTemperature ? Double(health.temperature) : nil
                ),
                latitude: lat,
                longitude: lon
            )

        case .hostMetrics(let host):
            node.hostMetrics = NodeHostMetrics(
                uptimeSeconds: host.uptimeSeconds,
                freeMemoryBytes: host.freememBytes,
                diskFreeBytes: host.diskfree1Bytes,
                load1: host.load1,
                load5: host.load5,
                load15: host.load15,
                userString: host.userString
            )
            telemetryDatabase.insertHostTelemetry(
                nodeId: packet.from,
                timestamp: timestamp,
                sample: HostTelemetrySample(
                    uptimeSeconds: Double(host.uptimeSeconds),
                    freeMemoryBytes: Double(host.freememBytes),
                    disk1FreeBytes: Double(host.diskfree1Bytes),
                    disk2FreeBytes: host.hasDiskfree2Bytes ? Double(host.diskfree2Bytes) : nil,
                    disk3FreeBytes: host.hasDiskfree3Bytes ? Double(host.diskfree3Bytes) : nil,
                    load1: Double(host.load1) / 100,
                    load5: Double(host.load5) / 100,
                    load15: Double(host.load15) / 100,
                    userString: host.hasUserString ? host.userString : nil
                ),
                latitude: lat,
                longitude: lon
            )

        case .trafficManagementStats(let stats):
            node.trafficStats = NodeTrafficStats(
                packetsInspected: stats.packetsInspected,
                positionDedupDrops: stats.positionDedupDrops,
                nodeInfoCacheHits: stats.nodeinfoCacheHits,
                rateLimitDrops: stats.rateLimitDrops,
                unknownPacketDrops: stats.unknownPacketDrops,
                hopExhaustedPackets: stats.hopExhaustedPackets,
                routerHopsPreserved: stats.routerHopsPreserved
            )
            telemetryDatabase.insertTrafficTelemetry(
                nodeId: packet.from,
                timestamp: timestamp,
                sample: TrafficTelemetrySample(
                    packetsInspected: Double(stats.packetsInspected),
                    positionDedupDrops: Double(stats.positionDedupDrops),
                    nodeInfoCacheHits: Double(stats.nodeinfoCacheHits),
                    rateLimitDrops: Double(stats.rateLimitDrops),
                    unknownPacketDrops: Double(stats.unknownPacketDrops),
                    hopExhaustedPackets: Double(stats.hopExhaustedPackets),
                    routerHopsPreserved: Double(stats.routerHopsPreserved)
                ),
                latitude: lat,
                longitude: lon
            )

        case .soilWaterMetrics(let soilWater):
            let sample = Self.soilWaterSample(soilWater)
            if !sample.values.isEmpty {
                telemetryDatabase.insertSoilWaterTelemetry(
                    nodeId: packet.from,
                    timestamp: timestamp,
                    sample: sample,
                    latitude: lat,
                    longitude: lon
                )
            }
            AppLogger.shared.log(
                "[Protocol] SoilWaterMetrics from \(nodeDisplayName(packet.from)): \(sample.values.count) values",
                debug: SettingsService.shared.debugDevice
            )

        case nil:
            AppLogger.shared.log(
                "[Protocol] Empty telemetry response from \(nodeDisplayName(packet.from))",
                debug: SettingsService.shared.debugDevice
            )
        }
    }

    // MARK: - Telemetry Extraction

    /// A reported strike count is kept even when 0, so charts and alarms can fall back.
    nonisolated static func lightningStrikeCount(_ env: Meshtastic_EnvironmentMetrics) -> Double? {
        env.hasLightningStrikeCount1H ? Double(env.lightningStrikeCount1H) : nil
    }

    /// A storm distance of 0 means "no storm detected" and is dropped.
    nonisolated static func lightningDistance(_ env: Meshtastic_EnvironmentMetrics) -> Double? {
        guard env.hasLightningDistanceKm, env.lightningDistanceKm != 0 else { return nil }
        return Double(env.lightningDistanceKm)
    }

    /// Every soil/water field is proto3-optional; only present fields are kept.
    nonisolated static func soilWaterSample(_ metrics: Meshtastic_SoilWaterMetrics) -> SoilWaterTelemetrySample {
        var values: [TelemetrySeriesMetric: Double] = [:]
        func store(_ metric: TelemetrySeriesMetric, _ present: Bool, _ value: Float) {
            if present { values[metric] = Double(value) }
        }
        store(.soilPH, metrics.hasSoilPh, metrics.soilPh)
        store(.waterPH, metrics.hasPh, metrics.ph)
        store(.electricalConductivity, metrics.hasElectricalConductivity, metrics.electricalConductivity)
        store(.salinity, metrics.hasSalinity, metrics.salinity)
        store(.nitrogen, metrics.hasNitrogen, metrics.nitrogen)
        store(.phosphorus, metrics.hasPhosphorus, metrics.phosphorus)
        store(.potassium, metrics.hasPotassium, metrics.potassium)
        store(.dissolvedOxygen, metrics.hasDissolvedOxygen, metrics.dissolvedOxygen)
        store(.orp, metrics.hasOrp, metrics.orp)
        store(.chemicalOxygenDemand, metrics.hasChemicalOxygenDemand, metrics.chemicalOxygenDemand)
        store(.biochemicalOxygenDemand, metrics.hasBiochemicalOxygenDemand, metrics.biochemicalOxygenDemand)
        store(.turbidity, metrics.hasTurbidity, metrics.turbidity)
        store(.nitrate, metrics.hasNitrate, metrics.nitrate)
        store(.ammonium, metrics.hasAmmonium, metrics.ammonium)
        store(.solarIrradiance, metrics.hasSolarIrradiance, metrics.solarIrradiance)
        return SoilWaterTelemetrySample(values: values)
    }

    private func handlePaxCounter(data: Meshtastic_Data, packet: Meshtastic_MeshPacket) {
        guard packet.from != 0 else { return }
        let node = nodeForTelemetry(senderID: packet.from)
        let wifi = UInt32(clamping: parseVarintField(data.payload, fieldNumber: 1) ?? 0)
        let ble = UInt32(clamping: parseVarintField(data.payload, fieldNumber: 2) ?? 0)
        let uptimeSeconds = UInt32(clamping: parseVarintField(data.payload, fieldNumber: 3) ?? 0)
        node.paxMetrics = NodePaxMetrics(wifi: wifi, ble: ble, uptimeSeconds: uptimeSeconds)
        let timestamp = heardAt(packet)
        markHeard(node, at: timestamp)
        telemetryDatabase.insertPaxTelemetry(
            nodeId: packet.from,
            timestamp: timestamp,
            sample: PaxTelemetrySample(
                wifiCount: Double(wifi),
                bleCount: Double(ble),
                uptimeSeconds: Double(uptimeSeconds)
            ),
            latitude: node.latitude ?? 0,
            longitude: node.longitude ?? 0
        )
        coreDataStore?.upsertNode(node)
    }

    // MARK: - Channel Requests

    private func requestAllChannels() async {
        guard configComplete else {
            AppLogger.shared.log("[Protocol] requestAllChannels skipped: config not complete", debug: true)
            return
        }
        guard myNodeId != 0 else {
            AppLogger.shared.log("[Protocol] requestAllChannels skipped: myNodeId unknown", debug: true)
            return
        }

        // BLE braucht mehr Zeit zwischen Requests als Serial/TCP
        let isBLE = connectionService?.type == .bluetooth
        let delayBetweenRequests: UInt64 = isBLE ? 300 : 150
        let delayBetweenRounds: UInt64 = isBLE ? 3 : 5

        AppLogger.shared.log("[Protocol] Requesting channels (BLE=\(isBLE))...", debug: true)
        for round in 0..<3 {
            for idx in 0..<8 {
                if tempChannels.receivedIndices.contains(idx) { continue }
                await sendGetChannelRequest(index: idx)
                try? await Task.sleep(for: .milliseconds(delayBetweenRequests))
            }
            try? await Task.sleep(for: .seconds(delayBetweenRounds))
            let missing = (0..<8).filter { !tempChannels.receivedIndices.contains($0) }
            AppLogger.shared.log(
                "[Protocol] Channel round \(round + 1): received "
                    + "\(tempChannels.receivedIndices.count) channels, missing: \(missing)",
                debug: true
            )
            if missing.isEmpty { break }
        }
        AppLogger.shared.log(
            "[Protocol] Channel loading complete: \(tempChannels.receivedIndices.count) slots answered",
            debug: true
        )
    }

    // MARK: - Send Methods

    @discardableResult
    func sendMqttProxyMessage(_ message: Meshtastic_MqttClientProxyMessage) async -> Bool {
        var toRadio = Meshtastic_ToRadio()
        toRadio.mqttClientProxyMessage = message
        return await sendRaw(toRadio)
    }

    @discardableResult
    func requestNodeInfo(
        _ type: NodeInfoRequestType,
        from destinationId: UInt32,
        channel: UInt32? = nil,
        reportRefusal: Bool = true
    ) async -> Bool {
        // An encrypted reply within the next 30 s answers this request, not a chat message.
        recentInfoRequests.note(node: destinationId)
        if type == .userInfo {
            _ = nodeInfoRequestThrottle.shouldRequest(node: destinationId, force: true, burstGuard: false)
        }
        return await sendInfoRequest(
            type,
            to: destinationId,
            channel: channel,
            trackingKind: reportRefusal ? type.displayName : nil
        )
    }

    // MARK: - Refused own requests

    private func trackRequest(_ packetID: UInt32, dest: UInt32, kind: String) {
        let now = Date()
        trackedRequests = trackedRequests.filter {
            now.timeIntervalSince($0.value.at) <= Self.trackedRequestLifetime
        }
        trackedRequests[packetID] = (dest, kind, now)
    }

    private func takeTrackedRequest(_ packetID: UInt32) -> (dest: UInt32, kind: String)? {
        guard let entry = trackedRequests.removeValue(forKey: packetID) else { return nil }
        return (entry.dest, entry.kind)
    }

    /// Sends an info request. A user-info request carries our own `User` (with our
    /// public key) so the node can reply PKI-encrypted and learns our key.
    /// With `trackingKind` a routing NAK for it is reported via `onRequestRefused`;
    /// automatic requests pass nil (Windows does not track those either).
    @discardableResult
    private func sendInfoRequest(
        _ type: NodeInfoRequestType,
        to destinationId: UInt32,
        channel: UInt32?,
        trackingKind: String? = nil
    ) async -> Bool {
        guard myNodeId != 0, destinationId != 0 else { return false }

        let data: Meshtastic_Data
        do {
            data = try Self.makeNodeInfoRequestData(
                type,
                destinationId: destinationId,
                timestamp: UInt32(clamping: Int(Date().timeIntervalSince1970)),
                ownUser: type == .userInfo ? makeOwnUser() : nil,
                ownNodeId: myNodeId
            )
        } catch {
            AppLogger.shared.log("[Protocol] Could not encode \(type.rawValue) request: \(error.localizedDescription)")
            return false
        }

        var packet = Meshtastic_MeshPacket()
        packet.from = myNodeId
        packet.to = destinationId
        packet.channel = EncryptedPacketRoute.nodeInfoRequestChannel(
            requested: channel,
            lastGoodChannel: lastGoodChannel[destinationId]
        )
        packet.id = UInt32.random(in: 1..<UInt32.max)
        packet.wantAck = false
        packet.hopLimit = 7
        packet.hopStart = 7
        packet.decoded = data

        if let trackingKind {
            trackRequest(packet.id, dest: destinationId, kind: trackingKind)
        }
        let sent = await sendToRadio(packet: packet)
        if sent {
            AppLogger.shared.log("[Protocol] \(type.rawValue) request sent to \(nodeDisplayName(destinationId))", debug: true)
        } else if trackingKind != nil {
            _ = takeTrackedRequest(packet.id)
        }
        return sent
    }

    nonisolated static func makeNodeInfoRequestData(
        _ type: NodeInfoRequestType,
        destinationId: UInt32,
        timestamp: UInt32,
        ownUser: Meshtastic_User? = nil,
        ownNodeId: UInt32 = 0
    ) throws -> Meshtastic_Data {
        var data = Meshtastic_Data()
        data.wantResponse = true
        data.dest = destinationId

        switch type {
        case .userInfo:
            data.portnum = .nodeinfoApp
            if let ownUser {
                data.payload = try ownUser.serializedData()
            }

        case .position:
            var position = Meshtastic_Position()
            position.time = timestamp
            data.portnum = .positionApp
            data.payload = try position.serializedData()

        case .paxCounter:
            data.portnum = .paxcounterApp

        case .neighborInfo:
            // The module answers want_response with the node's neighbour table (at most one
            // reply per 3 min). Remote nodes get an empty payload like the Android app sends;
            // our own node gets Android's dummy NeighborInfo (one neighbour id 0 / SNR 0, which
            // the firmware ignores) so it answers without recording a phantom neighbour first.
            data.portnum = .neighborinfoApp
            if ownNodeId != 0, destinationId == ownNodeId {
                var neighbor = Meshtastic_Neighbor()
                neighbor.nodeID = 0
                neighbor.snr = 0
                neighbor.lastRxTime = timestamp
                neighbor.nodeBroadcastIntervalSecs = 3600
                var info = Meshtastic_NeighborInfo()
                info.nodeID = ownNodeId
                info.lastSentByID = ownNodeId
                info.nodeBroadcastIntervalSecs = 3600
                info.neighbors = [neighbor]
                data.payload = try info.serializedData()
            }

        case .deviceMetrics, .environmentMetrics, .airQualityMetrics,
             .powerMetrics, .localStats, .hostMetrics:
            var telemetry = Meshtastic_Telemetry()
            switch type {
            case .deviceMetrics:
                telemetry.deviceMetrics = Meshtastic_DeviceMetrics()
            case .environmentMetrics:
                telemetry.environmentMetrics = Meshtastic_EnvironmentMetrics()
            case .airQualityMetrics:
                telemetry.airQualityMetrics = Meshtastic_AirQualityMetrics()
            case .powerMetrics:
                telemetry.powerMetrics = Meshtastic_PowerMetrics()
            case .localStats:
                telemetry.localStats = Meshtastic_LocalStats()
            case .hostMetrics:
                telemetry.hostMetrics = Meshtastic_HostMetrics()
            default:
                break
            }
            data.portnum = .telemetryApp
            data.payload = try telemetry.serializedData()
        }

        return data
    }

    /// Returns whether the message reached the radio.
    @discardableResult
    func sendTextMessage(
        _ text: String,
        toNodeId: UInt32 = 0xFFFFFFFF,
        channelIndex: Int = 0,
        replyToPacketId: UInt32? = nil
    ) async -> Bool {
        guard myNodeId != 0 else {
            AppLogger.shared.log("[Protocol] sendTextMessage skipped: protocol not ready (myNodeId=0)", debug: true)
            return false
        }
        let packetId = UInt32.random(in: UInt32(UInt8.max)..<UInt32.max)
        let replyTargetId = replyToPacketId.flatMap { $0 == 0 ? nil : $0 }

        var packet = Meshtastic_MeshPacket()
        packet.from = myNodeId
        packet.id = packetId
        packet.to = toNodeId
        packet.channel = UInt32(channelIndex)
        packet.hopLimit = 7
        packet.wantAck = true
        packet.decoded = Self.makeTextMessageData(text: text, replyToPacketId: replyTargetId)

        // Optimistic local message so the sender sees it immediately.
        let isBroadcast = toNodeId == 0xFFFFFFFF || toNodeId == 0
        let ts = formatTime()
        let myId = myNodeId
        let myName = appState?.myNodeInfo?.longName.isEmpty == false
            ? (appState?.myNodeInfo?.longName ?? String(localized: "Me"))
            : (appState?.myNodeInfo?.shortName.isEmpty == false
                ? (appState?.myNodeInfo?.shortName ?? String(localized: "Me"))
                : String(localized: "Me"))

        let outgoing = MessageItem(
            packetId: packetId,
            replyToPacketId: replyTargetId,
            time: ts,
            from: myName,
            fromId: myId,
            toId: toNodeId,
            message: text,
            channelIndex: channelIndex,
            channelName: channelName(for: channelIndex),
            deliveryState: .pending,
            isPki: isBroadcast ? nil : hasPeerPublicKey(toNodeId)
        )

        if isBroadcast {
            appState?.appendMessage(outgoing)
            coreDataStore?.upsertMessage(outgoing, isDirect: false, partnerNodeId: nil)
            messageLogger.logChannelMessage(outgoing)
        } else {
            appState?.addOrUpdateDM(outgoing, myNodeId: myId)
            coreDataStore?.upsertMessage(outgoing, isDirect: true, partnerNodeId: toNodeId, partnerName: nodeDisplayName(toNodeId))
            messageLogger.logDirectMessage(outgoing, partnerName: nodeDisplayName(toNodeId), partnerNodeId: toNodeId)
        }

        if !isBroadcast {
            await ensureLocalContactForDM(toNodeId)
        }
        let sent = await sendToRadio(packet: packet)
        if sent {
            raiseLocalPacketSent(packet)
        } else {
            let failState: MessageDeliveryState = .failed(String(localized: "Not connected"))
            let storageContext: MessageStorageContext = isBroadcast
                ? .channel(channelIndex)
                : .directMessage(partnerNodeId: toNodeId)
            appState?.updateDeliveryState(requestId: packetId, state: failState, context: storageContext)
            coreDataStore?.updateDeliveryState(
                requestId: packetId,
                state: failState,
                storageContext: storageContext
            )
        }
        return sent
    }

    // MARK: - Local echo

    /// The copy of a sent packet that phone apps get to see; the original is left alone.
    /// `from` = our node (Android files packets from its own node as sent messages),
    /// `rx_time` = now, `pki_encrypted` so a PKI DM lands in the phone's end-to-end
    /// conversation. The id stays, so the phone can match the routing ACKs.
    /// Windows `LocalEcho`.
    nonisolated static func localEcho(
        of sent: Meshtastic_MeshPacket,
        myNodeId: UInt32,
        pki: Bool,
        now: Date
    ) -> Meshtastic_MeshPacket {
        var echo = sent
        echo.from = myNodeId
        echo.rxTime = UInt32(clamping: Int(now.timeIntervalSince1970))
        echo.pkiEncrypted = pki
        return echo
    }

    private func raiseLocalPacketSent(_ sent: Meshtastic_MeshPacket) {
        guard let onLocalPacketSent else { return }
        let isDirect = sent.to != 0 && sent.to != 0xFFFF_FFFF
        let pki = isDirect && hasPeerPublicKey(sent.to)
        onLocalPacketSent(Self.localEcho(of: sent, myNodeId: myNodeId, pki: pki, now: Date()))
    }

    // MARK: - DM contact push

    /// Best guess for the 🔒/🔓 marker of an outgoing DM: our node encrypts with PKI when it
    /// holds the peer's 32-byte key, which `ensureLocalContactForDM` pushes before sending.
    private func hasPeerPublicKey(_ nodeId: UInt32) -> Bool {
        let stored = nodeKeyService.publicKey(for: nodeId).flatMap { $0.isEmpty ? nil : $0 }
        return (stored ?? appState?.node(forId: nodeId)?.publicKey)?.count == 32
    }

    /// The node's identity for `add_contact`, or nil without a 32-byte public key (a keyless
    /// contact is never sent). Names: live node, then the key store, then the placeholder.
    /// Key: the key store, then the live node. Windows `BuildSharedContact`; `hwModel` is skipped.
    nonisolated static func sharedContact(
        nodeId: UInt32,
        node: NodeInfo?,
        storedNames: (shortName: String, longName: String)?,
        publicKey: Data?
    ) -> Meshtastic_SharedContact? {
        let key = publicKey.flatMap { $0.isEmpty ? nil : $0 } ?? node?.publicKey ?? Data()
        guard key.count == 32 else { return nil }

        func nonBlank(_ value: String?) -> String? {
            guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return value
        }
        let liveName = node.flatMap { NodeInfo.isPlaceholderName($0.name, for: nodeId) ? nil : $0.name }
        let longName = nonBlank(node?.longName)
            ?? nonBlank(liveName)
            ?? nonBlank(storedNames?.longName)
            ?? NodeInfo.placeholderName(for: nodeId)
        let shortName = nonBlank(node?.shortName)
            ?? nonBlank(storedNames?.shortName)
            ?? String(format: "%04x", nodeId & 0xFFFF)

        var user = Meshtastic_User()
        user.id = String(format: "!%08x", nodeId)
        user.longName = longName
        user.shortName = shortName
        user.publicKey = key

        var contact = Meshtastic_SharedContact()
        contact.nodeNum = nodeId
        contact.user = user
        return contact
    }

    /// Before a DM: make sure our own node holds the recipient's identity and public key, as
    /// Android and Windows do. Without it a DM to a node the radio evicted goes out with the
    /// channel key (readable on the primary channel) or fails with PKI_SEND_FAIL. Firmware
    /// 2.7.12+ gets `add_contact`; older or unknown firmware favourites the node so it is not
    /// evicted. Best effort: never throws and never stops the DM. Windows `EnsureLocalContactForDmAsync`.
    private func ensureLocalContactForDM(_ dest: UInt32) async {
        guard dest != 0, dest != UInt32.max, myNodeId != 0, dest != myNodeId else { return }
        let destText = String(format: "!%08x", dest)
        let now = Date()
        if let last = localContactPushed[dest], now.timeIntervalSince(last) < Self.localContactPushInterval {
            return
        }
        localContactPushed[dest] = now

        if FirmwareCapabilities.supportsAddContact(localFirmwareVersion()) {
            guard let contact = Self.sharedContact(
                nodeId: dest,
                node: appState?.node(forId: dest),
                storedNames: nodeKeyService.storedNames(for: dest),
                publicKey: nodeKeyService.publicKey(for: dest)
            ) else {
                AppLogger.shared.log(
                    "[DM] No public key known for \(destText) — nothing to push to our node "
                        + "(it decides: PKI if it holds the key, else channel)"
                )
                return
            }
            var admin = Meshtastic_AdminMessage()
            admin.addContact = contact
            // Only a key already held; waiting for one would delay the DM (Windows sends without).
            if !sessionPasskey.isEmpty {
                admin.sessionPasskey = sessionPasskey
            }
            guard await sendAdminPacket(admin, toNodeID: myNodeId, wantResponse: false) != nil else {
                AppLogger.shared.log("[DM] add_contact for \(destText) could not be sent")
                return
            }
            AppLogger.shared.log("[DM] add_contact \(destText) (\(contact.user.shortName)) pushed to our node before the DM")
            // ToRadio is handled in order; a breath for the NodeDB write before the DM is encrypted.
            try? await Task.sleep(for: .milliseconds(100))
        } else if appState?.node(forId: dest)?.isFavorite == true {
            AppLogger.shared.log("[DM] Firmware < 2.7.12 or unknown: \(destText) is already a favourite", debug: true)
        } else if await setFavorite(true, nodeId: dest) {
            AppLogger.shared.log(
                "[DM] Firmware < 2.7.12 or unknown: favourited \(destText) on our node (legacy eviction guard, as Android does)"
            )
        } else {
            AppLogger.shared.log("[DM] Firmware < 2.7.12 or unknown: favouriting \(destText) failed (no session key)")
        }
    }

    func setOwner(shortName: String, longName: String) async {
        await ensureSessionKey()
        guard !sessionPasskey.isEmpty else {
            AppLogger.shared.log("[Protocol] setOwner aborted: no session key", debug: true)
            return
        }

        if rawOwner == nil {
            AppLogger.shared.log("[Protocol] setOwner: no device owner known; writing names only", debug: true)
        }
        let owner = Self.ownerForWrite(
            base: rawOwner,
            shortName: shortName,
            longName: longName,
            nodeId: myNodeId
        )

        var admin = Meshtastic_AdminMessage()
        admin.setOwner = owner
        admin.sessionPasskey = sessionPasskey
        if await sendAdminMessage(admin) {
            rawOwner = owner
        }
    }

    @discardableResult
    func sendSOSAlert(_ customText: String? = nil, channelIndex: Int = 0) async -> Bool {
        let extra = customText.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } ?? ""
        let msg = TextMessageBudget.truncating(
            AlertBell.text(extra),
            authTag: appState?.channelUsesAead(channelIndex) ?? false
        )
        return await sendTextMessage(msg, channelIndex: channelIndex)
    }

    @discardableResult
    func setFavorite(_ isFavorite: Bool, nodeId: UInt32) async -> Bool {
        await ensureSessionKey()
        guard !sessionPasskey.isEmpty, nodeId != 0 else { return false }

        var admin = Meshtastic_AdminMessage()
        if isFavorite {
            admin.setFavoriteNode = nodeId
        } else {
            admin.removeFavoriteNode = nodeId
        }
        admin.sessionPasskey = sessionPasskey

        let sent = await sendAdminMessage(admin)
        if sent { appState?.node(forId: nodeId)?.isFavorite = isFavorite }
        return sent
    }

    // MARK: - Node management (local NodeDB)

    /// Admin message for a NodeDB action on the local radio (Windows `RemoveNodeFromDeviceAsync` /
    /// `SetNodeIgnoredAsync`).
    nonisolated static func nodeManagementAdmin(
        _ action: NodeManagementAction,
        nodeId: UInt32,
        sessionPasskey: Data
    ) -> Meshtastic_AdminMessage {
        var admin = Meshtastic_AdminMessage()
        switch action {
        case .remove:   admin.removeByNodenum = nodeId
        case .ignore:   admin.setIgnoredNode = nodeId
        case .unignore: admin.removeIgnoredNode = nodeId
        }
        admin.sessionPasskey = sessionPasskey
        return admin
    }

    /// Deletes a node from the local radio's NodeDB (admin `remove_by_nodenum`, Android "Remove
    /// node") and, once sent, from the node list. It reappears when heard again; telemetry,
    /// messages and its stored key are kept. Refuses node 0 and our own node.
    @discardableResult
    func removeNodeFromDevice(_ nodeId: UInt32) async -> Bool {
        guard nodeId != 0, nodeId != myNodeId else { return false }
        await ensureSessionKey()
        guard !sessionPasskey.isEmpty else { return false }

        let admin = Self.nodeManagementAdmin(.remove, nodeId: nodeId, sessionPasskey: sessionPasskey)
        guard await sendAdminMessage(admin) else { return false }
        appState?.removeNode(nodeId)
        pendingPositions.removeValue(forKey: nodeId)
        coreDataStore?.hideNodeFromNodeDatabaseMirror(nodeId: nodeId)
        identityCache.removeValue(forKey: nodeId)
        telemetryDatabase.deleteNodeIdentity(nodeId: nodeId)
        AppLogger.shared.log("[Admin] RemoveByNodenum sent for \(String(format: "!%08x", nodeId))")
        return true
    }

    /// Marks a node ignored on the local radio (admin `set_ignored_node` / `remove_ignored_node`,
    /// Android "Ignore"): the firmware then drops every packet from it. Refuses our own node.
    @discardableResult
    func setNodeIgnored(_ ignored: Bool, nodeId: UInt32) async -> Bool {
        guard nodeId != 0, nodeId != myNodeId else { return false }
        await ensureSessionKey()
        guard !sessionPasskey.isEmpty else { return false }

        let admin = Self.nodeManagementAdmin(ignored ? .ignore : .unignore, nodeId: nodeId, sessionPasskey: sessionPasskey)
        guard await sendAdminMessage(admin) else { return false }
        appState?.node(forId: nodeId)?.isIgnored = ignored
        AppLogger.shared.log(
            "[Admin] \(ignored ? "SetIgnoredNode" : "RemoveIgnoredNode") sent for \(String(format: "!%08x", nodeId))"
        )
        return true
    }

    /// The firmware already drops an ignored node's packets at the router; this keeps the ones
    /// the client decodes itself (MQTT proxy, late PKI decryption) out of the chat as well.
    private func isFromIgnoredNode(_ from: UInt32) -> Bool {
        guard from != myNodeId, appState?.node(forId: from)?.isIgnored == true else { return false }
        AppLogger.shared.log("[MSG] dropped: \(String(format: "!%08x", from)) is ignored")
        return true
    }

    // MARK: - Manual key verification

    /// Maps a device notification to a handshake step of the firmware's KeyVerificationModule;
    /// nil when it is not part of one (Windows `ToKeyVerificationEvent`).
    nonisolated static func keyVerificationEvent(from note: Meshtastic_ClientNotification) -> KeyVerificationEvent? {
        switch note.payloadVariant {
        case .keyVerificationNumberInform(let inform):
            return KeyVerificationEvent(
                step: .numberInform,
                nonce: inform.nonce,
                remoteName: inform.remoteLongname,
                securityNumber: inform.securityNumber,
                isSender: false,
                code: nil
            )
        case .keyVerificationNumberRequest(let request):
            return KeyVerificationEvent(
                step: .numberRequest,
                nonce: request.nonce,
                remoteName: request.remoteLongname,
                securityNumber: 0,
                isSender: true,
                code: nil
            )
        case .keyVerificationFinal(let final):
            // The dedicated field wins once a firmware fills it. Otherwise only the responding
            // side's text carries this session's code: the initiating side formats its notice
            // from a buffer it never refreshed, so that text must not be trusted there.
            let code: String?
            if KeyVerificationCode.isCode(final.verificationCharacters) {
                code = final.verificationCharacters
            } else {
                code = final.isSender ? nil : KeyVerificationCode.fromNoticeText(note.message)
            }
            return KeyVerificationEvent(
                step: .final,
                nonce: final.nonce,
                remoteName: final.remoteLongname,
                securityNumber: 0,
                isSender: final.isSender,
                code: code
            )
        default:
            guard note.type == .keyVerificationLicensedUnavailable else { return nil }
            return KeyVerificationEvent(
                step: .unavailable,
                nonce: 0,
                remoteName: "",
                securityNumber: 0,
                isSender: false,
                code: nil
            )
        }
    }

    /// True when the key verification dialog owns this notice, so a generic device-notice
    /// surface (036's interceptor) must not show it a second time. "Unavailable" stays a notice.
    nonisolated static func isDeviceNoticeHandledByKeyVerification(_ note: Meshtastic_ClientNotification) -> Bool {
        guard let event = keyVerificationEvent(from: note) else { return false }
        return event.step != .unavailable
    }

    /// `AdminMessage.key_verification` for our own node (the device does all the cryptography).
    nonisolated static func keyVerificationAdmin(
        _ messageType: Meshtastic_KeyVerificationAdmin.MessageType,
        remoteNodenum: UInt32 = 0,
        nonce: UInt64 = 0,
        securityNumber: UInt32? = nil,
        sessionPasskey: Data
    ) -> Meshtastic_AdminMessage {
        var request = Meshtastic_KeyVerificationAdmin()
        request.messageType = messageType
        request.remoteNodenum = remoteNodenum
        request.nonce = nonce
        if let securityNumber { request.securityNumber = securityNumber }
        var admin = Meshtastic_AdminMessage()
        admin.keyVerification = request
        admin.sessionPasskey = sessionPasskey
        return admin
    }

    /// Asks our node to start a verification with `remote`. The device answers nothing by
    /// itself; the next sign of life is a number request once the other node replied.
    func startKeyVerification(remote: UInt32) async -> Bool {
        guard remote != 0, remote != myNodeId else { return false }
        return await sendKeyVerification(.initiateVerification, remoteNodenum: remote)
    }

    /// Hands the other node's security number to our node. A wrong number is dropped silently
    /// by the firmware; the session stays open for another try.
    func provideSecurityNumber(nonce: UInt64, number: UInt32) async -> Bool {
        await sendKeyVerification(.provideSecurityNumber, nonce: nonce, securityNumber: number)
    }

    /// The user's verdict on the code comparison: accept marks the key as manually verified on
    /// the device, reject (also the cancel path at any point) ends the session.
    func finishKeyVerification(nonce: UInt64, accept: Bool) async -> Bool {
        await sendKeyVerification(accept ? .doVerify : .doNotVerify, nonce: nonce)
    }

    /// The verification code of a session we started, from the keys this client knows;
    /// nil when one is missing.
    func computeOutgoingVerificationCode(remote: UInt32, nonce: UInt64, number: UInt32) -> String? {
        let ownKey = ownSecurityPublicKey ?? nodeKeyService.publicKey(for: myNodeId)
        let nodeKey = appState?.node(forId: remote)?.publicKey ?? Data()
        let remoteKey = nodeKey.isEmpty ? nodeKeyService.publicKey(for: remote) : nodeKey
        return KeyVerificationCode.forInitiator(
            securityNumber: number,
            nonce: nonce,
            ownNum: myNodeId,
            remoteNum: remote,
            ownKey: ownKey,
            remoteKey: remoteKey
        )
    }

    private func sendKeyVerification(
        _ messageType: Meshtastic_KeyVerificationAdmin.MessageType,
        remoteNodenum: UInt32 = 0,
        nonce: UInt64 = 0,
        securityNumber: UInt32? = nil
    ) async -> Bool {
        await ensureSessionKey()
        guard !sessionPasskey.isEmpty else { return false }
        AppLogger.shared.log(
            "[KeyVerify] > \(messageType) remote=\(String(format: "!%08x", remoteNodenum))",
            debug: true
        )
        let admin = Self.keyVerificationAdmin(
            messageType,
            remoteNodenum: remoteNodenum,
            nonce: nonce,
            securityNumber: securityNumber,
            sessionPasskey: sessionPasskey
        )
        return await sendAdminMessage(admin)
    }

    /// Adds or removes a favorite in the NodeDB of the selected admin target.
    /// For a remote target the command is authenticated with that node's own
    /// session key and routed to it instead of mutating the locally connected
    /// radio.
    /// Remote targets wait for the target's answer (a refusal throws
    /// `routingFailed`); the local target keeps the unconfirmed local command.
    @discardableResult
    func setFavorite(
        _ isFavorite: Bool,
        nodeId: UInt32,
        on target: AdminTarget,
        timeout: Duration = .seconds(30),
        ackTimeout: Duration? = nil
    ) async throws -> AdminWriteOutcome {
        guard nodeId != 0,
              let destination = target.destination(localNodeID: myNodeId)
        else { throw DeviceConfigError.invalidTarget }
        let label = String(localized: "Remote favorite")
        if !target.isRemote {
            guard await setFavorite(isFavorite, nodeId: nodeId) else {
                throw DeviceConfigError.writeFailed(label)
            }
            return .acknowledged
        }

        var admin = Meshtastic_AdminMessage()
        if isFavorite {
            admin.setFavoriteNode = nodeId
        } else {
            admin.removeFavoriteNode = nodeId
        }
        let (outcome, _) = try await sendConfirmedRemoteAdminWrite(
            admin,
            label: label,
            target: target,
            destination: destination,
            wantResponse: true,
            timeout: timeout,
            ackTimeout: ackTimeout ?? Self.remoteWriteAckTimeout(for: timeout)
        )
        if case .rejected(let error) = outcome {
            throw DeviceConfigError.routingFailed(error)
        }
        return outcome
    }

    @discardableResult
    func synchronizeDeviceTime(to date: Date = Date()) async -> Bool {
        await ensureSessionKey()
        guard !sessionPasskey.isEmpty else { return false }
        var admin = Meshtastic_AdminMessage()
        admin.setTimeOnly = UInt32(clamping: Int(date.timeIntervalSince1970))
        admin.sessionPasskey = sessionPasskey
        return await sendAdminMessage(admin)
    }

    @discardableResult
    func setFixedPosition(latitude: Double, longitude: Double, altitude: Int) async -> Bool {
        await ensureSessionKey()
        guard !sessionPasskey.isEmpty,
              (-90...90).contains(latitude),
              (-180...180).contains(longitude) else { return false }

        var position = Meshtastic_Position()
        position.latitudeI = Int32((latitude * 1e7).rounded())
        position.longitudeI = Int32((longitude * 1e7).rounded())
        position.altitude = Int32(clamping: altitude)
        position.time = UInt32(clamping: Int(Date().timeIntervalSince1970))

        var admin = Meshtastic_AdminMessage()
        admin.setFixedPosition = position
        admin.sessionPasskey = sessionPasskey
        return await sendAdminMessage(admin)
    }

    @discardableResult
    func removeFixedPosition() async -> Bool {
        await ensureSessionKey()
        guard !sessionPasskey.isEmpty else { return false }
        var admin = Meshtastic_AdminMessage()
        admin.removeFixedPosition = true
        admin.sessionPasskey = sessionPasskey
        return await sendAdminMessage(admin)
    }

    @discardableResult
    func setChannel(index: Int, name: String, psk: Data, isSecondary: Bool,
                    uplinkEnabled: Bool, downlinkEnabled: Bool) async -> Bool {
        await ensureSessionKey()
        guard !sessionPasskey.isEmpty else {
            AppLogger.shared.log("[Protocol] setChannel aborted: no session key", debug: true)
            return false
        }

        let name = UTF8Limits.clamp(name, maxBytes: UTF8Limits.channelNameBytes)
        var settings = Meshtastic_ChannelSettings()
        settings.name = name
        settings.psk = psk
        settings.uplinkEnabled = uplinkEnabled
        settings.downlinkEnabled = downlinkEnabled

        var channel = Meshtastic_Channel()
        channel.index = Int32(index)
        channel.settings = settings
        channel.role = isSecondary ? .secondary : .primary

        AppLogger.shared.log("[Protocol] setChannel idx=\(index), name=\(name), role=\(channel.role), psk=\(psk.count) bytes, passkey=\(sessionPasskey.count) bytes", debug: true)

        var admin = Meshtastic_AdminMessage()
        admin.setChannel = channel
        admin.sessionPasskey = sessionPasskey

        guard await sendAdminMessage(admin) else {
            AppLogger.shared.log("[Protocol] setChannel failed to send slot \(index)", debug: true)
            return false
        }
        // Give the device time to process
        try? await Task.sleep(for: .milliseconds(500))

        // Optimistic local state update — add the channel to appState immediately
        // so the app can decrypt messages without waiting for a full re-sync.
        handleChannel(channel, sourceNodeID: myNodeId)

        return true
    }

    func deleteChannel(index: Int) async {
        await ensureSessionKey()
        guard !sessionPasskey.isEmpty else {
            AppLogger.shared.log("[Protocol] deleteChannel aborted: no session key", debug: true)
            return
        }

        guard let raw = rawActiveChannelSnapshot() else {
            AppLogger.shared.log("[Protocol] deleteChannel aborted: raw channel snapshot incomplete", debug: true)
            return
        }

        let remaining = Self.reindexedChannels(raw, removing: index)
        let writes = remaining + Self.disabledChannels(from: remaining.count)
        for channel in writes {
            var admin = Meshtastic_AdminMessage()
            admin.setChannel = channel
            admin.sessionPasskey = sessionPasskey
            guard await sendAdminMessage(admin) else { return }
        }

        writes.forEach { handleChannel($0, sourceNodeID: myNodeId) }
        coreDataStore?.removeChannelsNotIn(indices: Set(remaining.map { Int($0.index) }))
    }

    /// The first secondary slot the radio reported as disabled. A slot it has not reported yet
    /// may hold a channel, and writing to it would replace that channel.
    func freeSecondaryChannelSlot() throws -> Int {
        let unreported = Set(0..<8).subtracting(reportedChannelSlots)
        let used = Set(rawChannels.keys).union(appState?.channels.map(\.id) ?? [])
        if let slot = ChannelSlotAllocator.firstFreeSecondarySlot(usedIndices: used.union(unreported)) {
            return slot
        }
        throw unreported.isEmpty
            ? ChannelManagementError.noFreeSecondarySlot
            : ChannelManagementError.channelsNotLoaded
    }

    @discardableResult
    func addMeshHessenChannel() async -> Bool {
        // Don't add if a channel with this name already exists
        if let existing = appState?.channels.first(where: {
            $0.name.localizedCaseInsensitiveCompare(MeshtasticProtocolService.meshHessenChannelName) == .orderedSame
        }) {
            AppLogger.shared.log("[Protocol] Mesh Hessen channel already exists at index \(existing.id), skipping", debug: true)
            return true
        }

        guard let psk = Data(base64Encoded: MeshtasticProtocolService.meshHessenPSK),
              let freeIndex = try? freeSecondaryChannelSlot()
        else { return false }
        return await setChannel(
            index: freeIndex,
            name: MeshtasticProtocolService.meshHessenChannelName,
            psk: psk,
            isSecondary: true,
            uplinkEnabled: true,
            downlinkEnabled: true
        )
    }

    /// Removes duplicate channels from the device, keeping only the first
    /// occurrence of each channel name. Sends all changes in rapid fire
    /// because the firmware may reset TCP after channel writes.
    func cleanupDuplicateChannels() async {
        await ensureSessionKey()
        guard !sessionPasskey.isEmpty else {
            AppLogger.shared.log("[Protocol] cleanupDuplicateChannels aborted: no session key", debug: true)
            return
        }

        guard let current = rawActiveChannelSnapshot() else {
            AppLogger.shared.log("[Protocol] cleanupDuplicateChannels aborted: raw channel snapshot incomplete", debug: true)
            return
        }
        guard !current.isEmpty else { return }

        let desired = Self.deduplicatedChannels(current)
        let removed = current.count - desired.count
        if removed == 0 {
            AppLogger.shared.log("[Protocol] No duplicate channels found", debug: true)
            return
        }

        AppLogger.shared.log(
            "[Protocol] Cleaning up \(removed) duplicate channel(s): keeping \(desired.map { Self.extractChannelName($0) })",
            debug: true
        )

        // Write desired channels into slots 0..<desired.count, then disable
        // the rest. Send rapidly — no sleep between writes — to get them all
        // out before a potential TCP reset.
        let writes = desired + Self.disabledChannels(from: desired.count)
        for channel in writes {
            var admin = Meshtastic_AdminMessage()
            admin.setChannel = channel
            admin.sessionPasskey = sessionPasskey
            await sendAdminMessage(admin)
        }

        // Update local state optimistically
        writes.forEach { handleChannel($0, sourceNodeID: myNodeId) }
        coreDataStore?.removeChannelsNotIn(indices: Set(desired.map { Int($0.index) }))

        AppLogger.shared.log("[Protocol] Channel cleanup complete: \(desired.count) channels remain", debug: true)
    }

    /// Raw device protos for every active slot shown in `appState.channels`,
    /// sorted by index; nil when any of them is missing from the cache.
    private func rawActiveChannelSnapshot() -> [Meshtastic_Channel]? {
        let shownIndices = (appState?.channels ?? []).map(\.id).sorted()
        let raw = shownIndices.compactMap { rawChannels[$0] }
        guard raw.count == shownIndices.count else { return nil }
        return raw
    }

    // MARK: - Channel / Owner Write Builders

    /// Removes `index` and moves the survivors into contiguous slots. Each proto
    /// is copied as received from the device; only `index` and `role` change.
    nonisolated static func reindexedChannels(
        _ raw: [Meshtastic_Channel],
        removing index: Int
    ) -> [Meshtastic_Channel] {
        normalizedSlots(
            raw.filter { Int($0.index) != index && $0.role != .disabled }
                .sorted { $0.index < $1.index }
        )
    }

    /// Keeps slot 0 and the first occurrence of every (name, PSK) pair, then
    /// reindexes. Compares the raw settings, never UI display names, so an
    /// unnamed primary is not confused with a channel literally named "Default".
    nonisolated static func deduplicatedChannels(_ raw: [Meshtastic_Channel]) -> [Meshtastic_Channel] {
        struct Key: Hashable {
            let name: String
            let psk: Data
        }
        var seen = Set<Key>()
        var kept: [Meshtastic_Channel] = []
        for channel in raw.filter({ $0.role != .disabled }).sorted(by: { $0.index < $1.index }) {
            let key = Key(name: channel.settings.name.lowercased(), psk: channel.settings.psk)
            let isNew = seen.insert(key).inserted
            if channel.index == 0 || isNew {
                kept.append(channel)
            }
        }
        return normalizedSlots(kept)
    }

    /// Copies the device's own `User` and overwrites only the names, so fields
    /// such as `isLicensed`, `publicKey`, `role` and `hwModel` survive.
    nonisolated static func ownerForWrite(
        base: Meshtastic_User?,
        shortName: String,
        longName: String,
        nodeId: UInt32
    ) -> Meshtastic_User {
        var owner: Meshtastic_User
        if let base {
            owner = base
        } else {
            owner = Meshtastic_User()
            owner.id = String(format: "!%08x", nodeId)
        }
        owner.shortName = shortName
        owner.longName = longName
        return owner
    }

    private nonisolated static func normalizedSlots(_ channels: [Meshtastic_Channel]) -> [Meshtastic_Channel] {
        channels.enumerated().map { newIndex, original in
            var channel = original
            channel.index = Int32(newIndex)
            channel.role = newIndex == 0 ? .primary : .secondary
            return channel
        }
    }

    private nonisolated static func disabledChannels(from start: Int) -> [Meshtastic_Channel] {
        (min(start, 8)..<8).map { index in
            var channel = Meshtastic_Channel()
            channel.index = Int32(index)
            channel.role = .disabled
            return channel
        }
    }

    // MARK: - Session close (ToRadio.disconnect)

    /// Tells the firmware that this API session is over.
    nonisolated static func makeDisconnect() -> Meshtastic_ToRadio {
        var toRadio = Meshtastic_ToRadio()
        toRadio.disconnect = true
        return toRadio
    }

    /// Sends `ToRadio.disconnect` once per session, before `disconnect()` closes the transport.
    ///
    /// Without it the node keeps the API session open until its 15-minute idle timeout, and
    /// nRF52 firmware before 2.8.0 keeps Bluetooth switched off for that long after a serial
    /// session. Best effort: nothing is sent without a live link, and the caller waits at most
    /// `timeout` — the transport may already be dead.
    func closeSession(timeout: Duration = .milliseconds(1500)) async {
        guard !sessionCloseSent, !isDisconnecting,
              let conn = connectionService, conn.isConnected,
              let (data, _) = encodeToRadio(Self.makeDisconnect(), for: conn.type)
        else { return }
        sessionCloseSent = true

        let outcome = await BoundedOperation.run(timeout: timeout) {
            try await conn.write(data)
        }
        switch outcome {
        case .finished:
            AppLogger.shared.log("[Protocol] Sent ToRadio.disconnect (session closed on the device)")
        case .failed(let reason):
            AppLogger.shared.log("[Protocol] ToRadio.disconnect failed: \(reason)")
        case .timedOut:
            AppLogger.shared.log("[Protocol] ToRadio.disconnect not confirmed within \(timeout) — continuing teardown")
        }
    }

    func disconnect() {
        isDisconnecting = true
        pendingRequestEchoes.removeAll()
        rawChannels.removeAll()
        reportedChannelSlots.removeAll()
        rawOwner = nil
        ownSecurityPublicKey = nil
        pendingPositions.removeAll()
        clearDeviceInfoCache()
        stopHeartbeat()
        PkiDecryptionService.shared.clearPrivateKey()
        connectionService?.disconnect()
    }

    // MARK: - Heartbeat / Link watchdog

    /// A plain keepalive. The nonce must stay 0: a non-zero nonce makes the
    /// firmware broadcast its NodeInfo on the mesh.
    nonisolated static func makeHeartbeat() -> Meshtastic_ToRadio {
        var toRadio = Meshtastic_ToRadio()
        toRadio.heartbeat = Meshtastic_Heartbeat()
        return toRadio
    }

    private func startHeartbeat() {
        stopHeartbeat()
        linkWatchdog.reset(now: Date())
        heartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(LinkWatchdog.heartbeatInterval))
                guard !Task.isCancelled else { break }
                guard let self, !self.isDisconnecting, self.connectionService != nil else { break }

                let now = Date()
                if self.linkWatchdog.checkStale(now: now) {
                    AppLogger.shared.log(
                        "[Protocol] Link stale — requesting reconnect (\(self.linkWatchdog.describe(now: now)))"
                    )
                    self.onLinkStale?()
                    break
                }

                await self.sendRaw(Self.makeHeartbeat())
                self.linkWatchdog.onHeartbeatSent(now: Date())
                await self.requestOwnLocalStats()
                AppLogger.shared.log("[Protocol] Heartbeat sent", debug: SettingsService.shared.debugDevice)
            }
        }
    }

    /// Asks our own node for its radio counters (bad packets, noise floor, dropped sends). On its
    /// own the firmware only sends them every 15 minutes, and a share needs two reports. The
    /// request is addressed to the node itself, so it never goes on air.
    private func requestOwnLocalStats() async {
        await sendInfoRequest(.localStats, to: myNodeId, channel: 0)
    }

    private func stopHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
    }

    /// Firmware update: stops heartbeat and link watchdog so a device busy rebooting into its
    /// loader is never declared stale (which would start an automatic reconnect).
    func suspendLinkSupervision() {
        stopHeartbeat()
        AppLogger.shared.log("[Protocol] Link supervision suspended (firmware update)")
    }

    /// Restarts heartbeat and watchdog after a firmware update that left the link up (refused or
    /// cancelled before the link was released). No-op without a live connection.
    func resumeLinkSupervision() {
        guard !isDisconnecting, connectionService?.isConnected == true else { return }
        startHeartbeat()  // also resets the watchdog, so the suspended period never counts as silence
        AppLogger.shared.log("[Protocol] Link supervision resumed")
    }

    /// True while the heartbeat / watchdog loop is running (diagnostics and tests).
    var isLinkSupervisionActive: Bool { heartbeatTask != nil }

    // MARK: - Private send helpers

    /// Internal (not private) for tests.
    func sendWantConfig(configOnly: Bool = false) async {
        var toRadio = Meshtastic_ToRadio()
        if configOnly {
            toRadio.wantConfigID = Self.wantConfigOnlyNonce
        } else {
            var generator = SystemRandomNumberGenerator()
            toRadio.wantConfigID = Self.randomWantConfigNonce(using: &generator)
        }
        await sendRaw(toRadio)
        AppLogger.shared.log(
            configOnly ? "[Protocol] WantConfigId sent (config only — node list kept)" : "[Protocol] WantConfigId sent",
            debug: SettingsService.shared.debugDevice
        )
    }

    private func sendGetChannelRequest(index: Int) async {
        await ensureSessionKey()
        var admin = Meshtastic_AdminMessage()
        admin.getChannelRequest = UInt32(index + 1)  // 1-based
        admin.sessionPasskey = sessionPasskey
        await sendAdminMessage(admin)
    }

    private func ensureSessionKey() async {
        guard sessionPasskey.isEmpty else { return }
        guard myNodeId != 0 else {
            AppLogger.shared.log("[Protocol] Session key request skipped: myNodeId unknown", debug: SettingsService.shared.debugDevice)
            return
        }

        var admin = Meshtastic_AdminMessage()
        admin.getConfigRequest = .sessionkeyConfig
        await sendAdminMessage(admin)
        // Wait up to 4s for passkey
        let deadline = Date().addingTimeInterval(4)
        while sessionPasskey.isEmpty && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if sessionPasskey.isEmpty {
            AppLogger.shared.log("[Protocol] Warning: No session key received after timeout", debug: true)
        }
    }

    @discardableResult
    private func sendAdminMessage(_ admin: Meshtastic_AdminMessage) async -> Bool {
        await sendAdminPacket(admin, toNodeID: myNodeId, wantResponse: true) != nil
    }

    /// Pure packet construction is kept separate so destination/session behavior
    /// can be covered without a physical radio in unit tests.
    nonisolated static func makeAdminMeshPacket(
        payload: Data,
        fromNodeID: UInt32,
        toNodeID: UInt32,
        packetID: UInt32,
        wantResponse: Bool,
        targetPublicKey: Data?,
        adminChannel: UInt32
    ) -> Meshtastic_MeshPacket {
        var innerData = Meshtastic_Data()
        innerData.portnum = .adminApp
        innerData.payload = payload
        innerData.wantResponse = wantResponse

        var packet = Meshtastic_MeshPacket()
        packet.from = fromNodeID
        packet.to = toNodeID
        packet.id = packetID
        packet.decoded = innerData
        packet.wantAck = true
        packet.priority = .reliable

        let isRemote = fromNodeID != toNodeID
        if isRemote {
            // Windows parity: do not rely on the firmware default for remote admin.
            packet.hopLimit = 7
            packet.hopStart = 7
        }
        if isRemote, let targetPublicKey, targetPublicKey.count == 32 {
            packet.channel = 0
            packet.publicKey = targetPublicKey
            packet.pkiEncrypted = true
        } else if isRemote {
            packet.channel = adminChannel
        } else {
            packet.channel = 0
        }
        return packet
    }

    /// `DEFAULT_REBOOT_SECONDS` of the firmware: how long it waits before a restart it
    /// decided on itself.
    nonisolated static let firmwareRebootSeconds = 7

    /// Seconds until the node restarts because of this admin message, nil when it does not
    /// (or, for a shutdown, does not come back).
    nonisolated static func restartDelaySeconds(_ admin: Meshtastic_AdminMessage) -> Int? {
        switch admin.payloadVariant {
        case .rebootSeconds(let seconds):
            // A negative value cancels a scheduled restart.
            return seconds >= 0 ? Int(seconds) : nil
        case .commitEditSettings(true), .nodedbReset, .factoryResetDevice, .factoryResetConfig:
            return firmwareRebootSeconds
        default:
            return nil
        }
    }

    /// Sends one admin packet and registers it for routing correlation. The
    /// registration is dropped after 60 s, or later when a confirmed write waits
    /// longer (`ackTimeout` + 10 s), so the answer can still be matched.
    @discardableResult
    private func sendAdminPacket(
        _ admin: Meshtastic_AdminMessage,
        toNodeID: UInt32,
        wantResponse: Bool,
        ackTimeout: Duration? = nil
    ) async -> UInt32? {
        guard let data = try? admin.serializedData() else { return nil }
        guard myNodeId != 0, toNodeID != 0, toNodeID != UInt32.max else { return nil }
        let packetID = UInt32.random(in: 1..<UInt32(Int32.max))
        let isRemote = toNodeID != myNodeId
        let targetPublicKey = isRemote ? adminTargetPublicKey(for: toNodeID) : nil
        let configuredAdminChannel = isRemote ? configuredAdminChannelIndex() : nil
        let packet = Self.makeAdminMeshPacket(
            payload: data,
            fromNodeID: myNodeId,
            toNodeID: toNodeID,
            packetID: packetID,
            wantResponse: wantResponse,
            targetPublicKey: targetPublicKey,
            adminChannel: configuredAdminChannel ?? 0
        )
        let path: String
        if !isRemote {
            path = "local"
        } else if packet.pkiEncrypted {
            path = "pki"
        } else if configuredAdminChannel != nil {
            path = "admin-channel"
        } else {
            path = "primary-fallback"
        }

        AppLogger.shared.log(
            "[Admin] Sending target=\(String(format: "!%08x", toNodeID)) "
                + "path=\(path) channel=\(packet.channel) pki=\(packet.pkiEncrypted) "
                + "keySize=\(targetPublicKey?.count ?? 0) packetID=\(packetID) payloadSize=\(data.count)",
            debug: true
        )

        adminRoutingTracker.register(
            requestID: packetID,
            destination: toNodeID,
            acceptsZeroSource: toNodeID == myNodeId
        )
        guard await sendToRadio(packet: packet) else {
            adminRoutingTracker.finish(packetID)
            return nil
        }
        if !isRemote, let seconds = Self.restartDelaySeconds(admin) {
            onLocalRestartExpected?(seconds)
        }
        let autoFinish = max(Duration.seconds(60), (ackTimeout ?? .zero) + .seconds(10))
        Task { [weak self] in
            try? await Task.sleep(for: autoFinish)
            self?.adminRoutingTracker.finish(packetID)
        }
        return packetID
    }

    private func adminTargetPublicKey(for nodeID: UInt32) -> Data? {
        if let liveKey = appState?.node(forId: nodeID)?.publicKey, liveKey.count == 32 {
            return liveKey
        }
        if let storedKey = NodeKeyService.shared.publicKey(for: nodeID), storedKey.count == 32 {
            return storedKey
        }
        return nil
    }

    private func configuredAdminChannelIndex() -> UInt32? {
        appState?.channels
            .filter { (0..<8).contains($0.id) }
            .sorted { $0.id < $1.id }
            .first { channel in
                channel.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                    == "admin"
            }
            .map { UInt32($0.id) }
    }

    private func throwIfAdminRoutingFailed(requestID: UInt32) throws {
        guard let error = adminRoutingTracker.takeFailure(for: requestID) else { return }
        adminRoutingTracker.finish(requestID)
        throw DeviceConfigError.routingFailed(error)
    }

    /// How long a remote target gets to answer a write: the configured timeout,
    /// but at least 20 s — a relayed answer takes its time (Windows `WriteAckTimeout`).
    nonisolated static func remoteWriteAckTimeout(for configured: Duration) -> Duration {
        max(configured, .seconds(20))
    }

    /// The begin-edit is waited for before anything else is sent, so it gets at most 15 s.
    nonisolated static func beginEditAckTimeout(for writeAckTimeout: Duration) -> Duration {
        min(.seconds(15), writeAckTimeout)
    }

    /// Waits for the target's answer to one confirmed write.
    private func awaitAdminOutcome(requestID: UInt32, timeout: Duration) async throws -> AdminWriteOutcome {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        return try await awaitAdminOutcomes([(requestID, deadline)])[0]
    }

    /// Waits for several confirmed writes at once; each has its own deadline
    /// (its send time plus the ack timeout). Silence until the deadline is `.unanswered`.
    private func awaitAdminOutcomes(
        _ requests: [(requestID: UInt32, deadline: ContinuousClock.Instant)]
    ) async throws -> [AdminWriteOutcome] {
        var results = [AdminWriteOutcome?](repeating: nil, count: requests.count)
        defer {
            for request in requests { adminRoutingTracker.finish(request.requestID) }
        }
        while true {
            let now = ContinuousClock.now
            for (index, request) in requests.enumerated() where results[index] == nil {
                if let outcome = adminRoutingTracker.outcome(for: request.requestID) {
                    results[index] = outcome
                } else if now >= request.deadline {
                    results[index] = .unanswered
                }
            }
            if results.allSatisfy({ $0 != nil }) { return results.compactMap { $0 } }
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Local writes: wait briefly and tolerate silence — a local commit often
    /// reboots the device before it answers. A NAK still throws.
    private func waitForAdminRoutingOutcome(
        requestID: UInt32,
        timeout: Duration = .seconds(1)
    ) async throws {
        defer { adminRoutingTracker.finish(requestID) }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            try Task.checkCancellation()
            try throwIfAdminRoutingFailed(requestID: requestID)
            if adminRoutingTracker.isAcknowledged(requestID) { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        try throwIfAdminRoutingFailed(requestID: requestID)
    }

    @discardableResult
    private func sendToRadio(packet: Meshtastic_MeshPacket) async -> Bool {
        var toRadio = Meshtastic_ToRadio()
        toRadio.packet = packet
        return await sendRaw(toRadio)
    }

    /// Wire bytes for one `ToRadio`: raw protobuf on BLE, `0x94 0xC3` + 2-byte big-endian
    /// length + protobuf on serial/TCP.
    private func encodeToRadio(_ toRadio: Meshtastic_ToRadio, for type: ConnectionType) -> (data: Data, payloadCount: Int)? {
        guard let payload = try? toRadio.serializedData() else { return nil }
        // The radio drops anything longer, on every transport. MQTT proxy payloads come from
        // the broker and can be of any size.
        guard let framed = try? MeshtasticStreamFrameCodec.frame(payload) else {
            AppLogger.shared.log("[Protocol] ToRadio of \(payload.count) bytes not sent: size not accepted by the radio")
            return nil
        }
        return (type == .bluetooth ? payload : framed, payload.count)
    }

    @discardableResult
    private func sendRaw(_ toRadio: Meshtastic_ToRadio) async -> Bool {
        guard let conn = connectionService, !isDisconnecting else {
            AppLogger.shared.log("[Protocol] sendRaw skipped: not connected", debug: true)
            return false
        }
        guard let (data, payloadCount) = encodeToRadio(toRadio, for: conn.type) else { return false }

        AppLogger.shared.log("[Protocol] sendRaw: \(data.count) bytes (payload=\(payloadCount), type=\(conn.type))", debug: true)

        do {
            try await conn.write(data)
            return true
        } catch {
            AppLogger.shared.log("[Protocol] Write error: \(error.localizedDescription)", debug: true)
            return false
        }
    }

    // MARK: - Alert Bell

    private func triggerAlertBell(_ msg: MessageItem) {
        appState?.activeAlertBell = msg
        appState?.showAlertBell = true
        NotificationCenter.default.post(name: .alertBellTriggered, object: msg)
    }

    // MARK: - Helpers

    private func makeNodeInfo(from user: Meshtastic_User, num: UInt32) -> NodeInfo {
        let nodeIdHex = "!" + String(format: "%08x", num)
        let node = NodeInfo(
            id: num,
            nodeId: nodeIdHex,
            shortName: user.shortName,
            longName: user.longName
        )
        node.hardwareModel = hardwareModelName(user.hwModel)
        // Without a real user the proto default role (.client) would demote a known
        // router; the role comes only with names (Windows `hasRealUser`).
        if AppState.hasRealUserNames(node) {
            node.role = String(describing: user.role)
            node.isInfrastructure = Self.isInfrastructureRole(user.role)
        }
        node.isOwnNode = num == myNodeId
        node.colorHex = SettingsService.shared.colorHex(for: num)
        node.note = SettingsService.shared.note(for: num)
        if !user.publicKey.isEmpty {
            node.publicKey = user.publicKey
            nodeKeyService.checkAndUpdate(
                nodeId: num,
                shortName: user.shortName,
                longName: user.longName,
                publicKey: user.publicKey
            )
        } else if let storedKey = nodeKeyService.publicKey(for: num) {
            // A row without key (userless NodeDB row) keeps the key we stored earlier.
            node.publicKey = storedKey
        }
        return node
    }

    // MARK: - Node identity store

    /// Loads the identity cache and the retired node numbers for a session.
    /// `initialize()` calls it; tests call it directly.
    func loadIdentityState() {
        identityCache = telemetryDatabase.nodeIdentities()
        pendingIdentityWrites.removeAll()
        retiredNodes = telemetryDatabase.retiredNodes()
        coreDataStore?.setRetiredNodeNumbers(Set(retiredNodes.keys))
    }

    /// Remembers a node's real names, hardware and role (session cache and telemetry.db).
    /// During the handshake the write is batched; `finishIdentityHandshake` stores the batch.
    private func rememberIdentity(of node: NodeInfo) {
        guard AppState.hasRealUserNames(node) else { return }
        let cached = identityCache[node.id]
        let hwModel = Self.storableHardwareModel(node.hardwareModel)
        let identity = TelemetryDatabaseService.NodeIdentity(
            nodeId: node.id,
            shortName: node.shortName,
            longName: node.longName,
            hwModel: hwModel.isEmpty ? (cached?.hwModel ?? "") : hwModel,
            role: node.role.isEmpty ? (cached?.role ?? "") : node.role
        )
        guard identity != cached else { return }
        identityCache[node.id] = identity
        if isInitializing {
            pendingIdentityWrites[node.id] = identity
        } else {
            telemetryDatabase.upsertNodeIdentity(identity)
        }
    }

    /// Fills names (and hardware/role where still unknown) of a node without a user
    /// record from the stored identity. Returns false when nothing is stored.
    @discardableResult
    private func applyStoredIdentity(to node: NodeInfo) -> Bool {
        guard let stored = identityCache[node.id], stored.hasNames else { return false }
        node.shortName = stored.shortName
        node.longName = stored.longName
        node.name = NodeInfo.resolvedName(id: node.id, shortName: stored.shortName, longName: stored.longName)
        if Self.storableHardwareModel(node.hardwareModel).isEmpty, !stored.hwModel.isEmpty {
            node.hardwareModel = stored.hwModel
        }
        if node.role.isEmpty, !stored.role.isEmpty {
            node.role = stored.role
            node.isInfrastructure = Self.isInfrastructureRoleName(stored.role)
        }
        return true
    }

    /// Stores the identities learned during the handshake in one transaction and names
    /// the nodes that are still placeholders from what an earlier session stored.
    private func finishIdentityHandshake() {
        if !pendingIdentityWrites.isEmpty {
            telemetryDatabase.upsertNodeIdentities(Array(pendingIdentityWrites.values))
            AppLogger.shared.log("[Identity] Stored \(pendingIdentityWrites.count) node identities", debug: true)
            pendingIdentityWrites.removeAll()
        }
        guard let appState else { return }
        var named = 0
        for node in appState.nodes.values where NodeInfo.isPlaceholderName(node.name, for: node.id) {
            let restored = NodeInfo(id: node.id, nodeId: node.nodeId, shortName: "", longName: "")
            restored.hardwareModel = node.hardwareModel
            restored.role = node.role
            guard applyStoredIdentity(to: restored) else { continue }
            appState.upsertNode(restored)
            coreDataStore?.upsertNode(node)
            named += 1
        }
        if named > 0 {
            AppLogger.shared.log("[Identity] Named \(named) nodes from the identity store (device NodeDB had no user)")
        }
    }

    // MARK: - Node renumbering (firmware 2.8: number = crc32(public key))

    /// Where a retired number went (0 = the number is not retired).
    func resolveRetiredNode(_ nodeId: UInt32) -> UInt32 {
        retiredNodes[nodeId]?.newId ?? 0
    }

    /// Gate for every identity a node presents — a device NodeDB row or a User packet —
    /// before it reaches the key store and the node list. Returns false when it must be
    /// dropped: the stale identity of a number whose node moved on. Recognises a
    /// renumbering on the way and migrates. A move is accepted only when the new number
    /// is the CRC of the presented key, so a User broadcast cannot claim another node's
    /// history by copying its public key.
    private func admitIdentity(nodeNum: UInt32, publicKey: Data, name: String) -> Bool {
        guard nodeNum != 0 else { return true }
        let usableKey = NodeIdentityRules.isUsableKey(publicKey)
        let keyBase64 = usableKey ? publicKey.base64EncodedString() : ""

        if let retired = retiredNodes[nodeNum] {
            // Our own live number is never a ghost, and a DIFFERENT key under the old number
            // means another node really uses it now. Without a key, or with the key that
            // moved, it is the old identity.
            let stale = nodeNum != myNodeId
                && (!usableKey || (!retired.keyBase64.isEmpty && retired.keyBase64 == keyBase64))
            if stale {
                AppLogger.shared.log(
                    "[Identity] \(Self.hex(nodeNum)) is retired (moved to \(Self.hex(retired.newId))) — stale identity ignored",
                    debug: SettingsService.shared.debugDevice
                )
                return false
            }
            AppLogger.shared.log("[Identity] retired number \(Self.hex(nodeNum)) is in use again — no longer suppressed")
            retiredNodes.removeValue(forKey: nodeNum)
            telemetryDatabase.unretireNode(nodeNum)
            coreDataStore?.unretireNodeNumber(nodeNum)
        }

        guard usableKey else { return true }
        for oldId in nodeKeyService.nodeIds(withKey: publicKey, excluding: nodeNum) {
            // Somebody else showing OUR key under its CRC while we still run under another
            // number is a duplicated key (the firmware warns about it), not us moving.
            if oldId == myNodeId { continue }
            if NodeIdentityRules.isRenumbering(presented: nodeNum, stored: oldId, publicKey: publicKey) {
                migrateNodeIdentity(
                    old: oldId, new: nodeNum, keyBase64: keyBase64, name: name,
                    isOwn: nodeNum == myNodeId, byKey: true
                )
            }
        }
        return true
    }

    /// Our own node number as the device reports it in `my_info`. `previous` is the
    /// number an earlier my_info of THIS session carried (0 = first one). A second
    /// my_info with another number is the firmware telling us our node moved; across
    /// connections the factory device id recognises the same device under a new number.
    private func noteOwnIdentity(previous: UInt32, current: UInt32, deviceId: Data) {
        guard current != 0 else { return }
        if previous != 0, previous != current {
            AppLogger.shared.log("[Identity] own node moved during the session: \(Self.hex(previous)) → \(Self.hex(current))")
            migrateNodeIdentity(
                old: previous, new: current, keyBase64: oldKeyBase64(of: previous), name: nil,
                isOwn: true, byKey: false
            )
        }
        guard NodeIdentityRules.isUsableDeviceId(deviceId) else { return }
        let deviceHex = deviceId.map { String(format: "%02x", $0) }.joined()
        let last = telemetryDatabase.deviceNodeNum(deviceHex)
        if last != 0, last != current, last != previous {
            AppLogger.shared.log("[Identity] this device was \(Self.hex(last)) at the last connection, now \(Self.hex(current))")
            migrateNodeIdentity(
                old: last, new: current, keyBase64: oldKeyBase64(of: last), name: nil,
                isOwn: true, byKey: false
            )
        }
        telemetryDatabase.setDeviceNodeNum(deviceHex, current)
    }

    private func oldKeyBase64(of nodeId: UInt32) -> String {
        nodeKeyService.publicKey(for: nodeId)?.base64EncodedString() ?? ""
    }

    /// Re-files a node under its new number: node list, Core Data, session caches,
    /// telemetry.db and the key store; remembers the old number as retired; tells the
    /// coordinator, which moves what it owns (settings, dashboards, polling, waypoints,
    /// DM logs, favourite).
    private func migrateNodeIdentity(
        old: UInt32, new: UInt32, keyBase64: String, name: String?, isOwn: Bool, byKey: Bool
    ) {
        guard old != 0, new != 0, old != new else { return }
        let isPlaceholder: (String) -> Bool = {
            NodeInfo.isPlaceholderName($0, for: new) || NodeInfo.isPlaceholderName($0, for: old)
        }

        var label = name ?? ""
        let oldNode = appState?.node(forId: old)
        if isPlaceholder(label), let oldNode { label = oldNode.name }
        let wasFavorite = oldNode?.isFavorite ?? false

        if var identity = identityCache.removeValue(forKey: old), identityCache[new] == nil {
            identity.nodeId = new
            identityCache[new] = identity
        }
        if var pending = pendingIdentityWrites.removeValue(forKey: old), pendingIdentityWrites[new] == nil {
            pending.nodeId = new
            pendingIdentityWrites[new] = pending
        }
        if isPlaceholder(label), let known = identityCache[new] {
            label = known.longName.isEmpty ? known.shortName : known.longName
        }
        if isPlaceholder(label) { label = Self.hex(new) }

        remoteSessionPasskeys.removeValue(forKey: old)
        remoteSessionPasskeyDates.removeValue(forKey: old)
        if let position = pendingPositions.removeValue(forKey: old), pendingPositions[new] == nil {
            pendingPositions[new] = position
        }
        if let channel = lastGoodChannel.removeValue(forKey: old), lastGoodChannel[new] == nil {
            lastGoodChannel[new] = channel
        }
        for (id, waypoint) in waypoints where waypoint.sourceNodeId == old || waypoint.lockedTo == old {
            var moved = waypoint
            if moved.sourceNodeId == old { moved.sourceNodeId = new }
            if moved.lockedTo == old { moved.lockedTo = new }
            waypoints[id] = moved
        }

        retiredNodes.removeValue(forKey: new)
        for (chained, entry) in retiredNodes where entry.newId == old {
            var updated = entry
            updated.newId = new
            retiredNodes[chained] = updated
        }
        retiredNodes[old] = TelemetryDatabaseService.NodeRenumber(
            oldId: old, newId: new, keyBase64: keyBase64, timestamp: Date()
        )

        appState?.remapNode(from: old, to: new, name: label, isOwn: isOwn)
        let messages = coreDataStore?.remapNode(from: old, to: new) ?? 0
        let rows = telemetryDatabase.migrateNodeId(old: old, new: new, keyBase64: keyBase64)

        // Same key: it simply belongs to the new number now. Own device with possibly a
        // new key: forget the old entry; the new key is stored when the device presents it.
        if byKey {
            nodeKeyService.rename(from: old, to: new)
        } else {
            nodeKeyService.remove(old)
        }

        AppLogger.shared.log(
            "[Identity] node renumbered: \(Self.hex(old)) → \(Self.hex(new)) (\(label)), "
                + (isOwn ? "own node, " : "")
                + (byKey ? "same public key" : "local device")
                + "; \(rows) telemetry rows and \(messages) message-store rows re-filed"
        )
        onNodeRenumbered?(NodeRenumbered(
            oldId: old, newId: new, name: label, isOwnNode: isOwn, byKey: byKey, wasFavorite: wasFavorite
        ))
    }

    private static func hex(_ nodeId: UInt32) -> String {
        String(format: "!%08x", nodeId)
    }

    /// "Unknown" is the display text for an unset hardware model, never a stored value.
    nonisolated static func storableHardwareModel(_ model: String) -> String {
        model == "Unknown" ? "" : model
    }

    nonisolated static func isInfrastructureRoleName(_ role: String) -> Bool {
        let infrastructure: [Meshtastic_Config.DeviceConfig.Role] = [
            .router, .routerClient, .repeater, .routerLate, .clientBase,
        ]
        return infrastructure.contains { String(describing: $0) == role }
    }

    nonisolated private static func isInfrastructureRole(_ role: Meshtastic_Config.DeviceConfig.Role) -> Bool {
        switch role {
        case .router, .routerClient, .repeater, .routerLate, .clientBase:
            return true
        default:
            return false
        }
    }

    private func nodeDisplayName(_ nodeId: UInt32) -> String {
        appState?.node(forId: nodeId)?.name ?? NodeInfo.placeholderName(for: nodeId)
    }

    private func nodeForTelemetry(senderID: UInt32) -> NodeInfo {
        if let existing = appState?.node(forId: senderID) {
            return existing
        }

        let node = NodeInfo(
            id: senderID,
            nodeId: String(format: "!%08x", senderID),
            shortName: "",
            longName: ""
        )
        applyStoredIdentity(to: node)
        appState?.upsertNode(node)
        AppLogger.shared.log(
            "[Protocol] Created fallback node for telemetry sender \(node.nodeId)",
            debug: SettingsService.shared.debugDevice
        )
        return node
    }

    private func channelName(for index: Int) -> String {
        // In Meshtastic: channel indices 0–7 are valid slot indices.
        // Higher values are channel hashes — the message was sent on a channel
        // where we don't have the matching PSK to decrypt it.
        if index <= 7 {
            return appState?.channels.first(where: { $0.id == index })?.name ?? "Channel \(index)"
        } else {
            return String(localized: "Other Channel (\(index & 0xFF))")
        }
    }

    /// Returns a valid decoded channel index (0–7), or the explicit unknown
    /// context for encrypted packets and hash-based channel values.
    nonisolated static func resolvedChannelIndex(
        for packetChannel: UInt32,
        isEncrypted: Bool
    ) -> Int {
        guard !isEncrypted, packetChannel <= 7 else {
            return MessageItem.unknownChannelIndex
        }
        return Int(packetChannel)
    }

    private func resolvedChannelIndex(for packetChannel: UInt32) -> Int {
        Self.resolvedChannelIndex(for: packetChannel, isEncrypted: false)
    }

    private func deliver(_ msg: MessageItem) {
        appState?.appendMessage(msg)
        coreDataStore?.upsertMessage(msg, isDirect: false, partnerNodeId: nil)
    }

    private func formatTime(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }

    private func formatTimestamp(_ ts: Int) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ts))
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f.string(from: date)
    }

    private func hardwareModelName(_ model: Meshtastic_HardwareModel) -> String {
        switch model {
        case .unset:
            return "Unknown"
        case .UNRECOGNIZED(let value):
            return "HW(\(value))"
        default:
            return String(describing: model)
        }
    }
}

extension Notification.Name {
    static let alertBellTriggered = Notification.Name("MeshHessen.alertBellTriggered")
    static let incomingDirectMessage = Notification.Name("MeshHessen.incomingDirectMessage")
}

// MARK: - Seen text packets

/// Text packets already delivered, keyed by `(from << 32) | id`, forgetting the oldest
/// beyond `capacity` (Windows `NoteTextFirstSeen`). Packet id 0 means "no id" and is
/// never deduplicated.
struct SeenTextKeys {
    static let defaultCapacity = 2048

    let capacity: Int
    private var keys = Set<UInt64>()
    private var order: [UInt64] = []

    init(capacity: Int = SeenTextKeys.defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    var count: Int { keys.count }

    /// True the first time `(from, id)` is seen.
    mutating func noteFirstSeen(from: UInt32, id: UInt32) -> Bool {
        guard id != 0 else { return true }
        let key = UInt64(from) << 32 | UInt64(id)
        guard keys.insert(key).inserted else { return false }
        order.append(key)
        if order.count > capacity {
            keys.remove(order.removeFirst())
        }
        return true
    }
}
