import SwiftUI
import TipKit
import UniformTypeIdentifiers

/// Root view — toolbar + tab-based detail area with alert bell overlay
struct MainView: View {
    @Environment(\.appState) private var appState
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.persistenceController) private var persistenceController

    @State private var showConnectSheet = false
    @State private var showDeviceConfig = false
    @State private var showTools = false
    @State private var showTDeckWizard = false
    @State private var showTileExport = false
    @State private var showStationNameEditor = false
    @State private var showsStatusIndicators = true
    @State private var showKioskUnlock = false
    @State private var showDisconnectConfirmation = false
    @State private var showNodeStatusEditor = false
    @State private var selectedNodeId: UInt32?
    @State private var routedNodeInfo: NodeInfo?
    @State private var kioskState = KioskState.shared
    @State private var settings = SettingsService.shared
    @State private var stationNameRevision = 0
    @State private var updateAvailability: UpdateAvailability?
    @State private var showDatabaseError = false
    @State private var pendingNodeKeyMismatches: [NodeKeyMismatch] = []
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openSettings) private var openSettings

    // Export state
    @State private var exportDocument: CsvDocument?
    @State private var exportFileName: String = "export.csv"
    @State private var showExporter = false

    // Tips
    private let connectionTip = ConnectionTip()
    private let messagesTip = MessagesTip()

    // The window is put together in steps: as one expression the compiler gives up on it.
    var body: some View {
        windowWithDialogs
            .onReceive(NotificationCenter.default.publisher(for: .nodeKeyMismatchDetected)) { notification in
                guard let mismatch = notification.object as? NodeKeyMismatch,
                      !pendingNodeKeyMismatches.contains(where: { $0.id == mismatch.id })
                else { return }
                pendingNodeKeyMismatches.append(mismatch)
            }
            .onChange(of: coordinator.router.navigationState) { _, navigationState in
                consume(navigationState)
            }
            .onChange(of: kioskState.isLocked) { _, _ in
                if isSelectedTabLocked { appState.selectedTab = .messages }
            }
            .onChange(of: appState.selectedTab) { _, tab in
                // "Show on map" while the map is detached: bring its window to the front.
                if tab == .map, appState.mapDetached { openWindow(id: "map") }
            }
            .onChange(of: appState.mapFocusNodeId) { _, nodeId in
                if nodeId != nil, appState.mapDetached { openWindow(id: "map") }
            }
            .task {
                showDatabaseError = persistenceController.loadError != nil
                reopenRememberedWindows()
            }
            .task {
                updateAvailability = await UpdateChecker.shared.checkForUpdate()
            }
            .task {
                await coordinator.autoConnectIfEnabled()
            }
    }

    private var windowWithDialogs: some View {
        windowWithAlerts
            .confirmationDialog(
                "Delete from Node DB?",
                isPresented: isNodeRemovalPresented,
                presenting: coordinator.pendingNodeRemoval
            ) { node in
                Button("Delete", role: .destructive) {
                    Task { await coordinator.removeNode(node) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { node in
                Text(
                    "Delete \(node.name) (\(node.nodeId)) from the device's node DB and from this client?\n\nThe node reappears as soon as it is heard again. Telemetry history and messages are kept."
                )
            }
            .alert(
                "Node Public Key Changed",
                isPresented: isKeyMismatchPresented,
                presenting: pendingNodeKeyMismatches.first
            ) { mismatch in
                Button("Accept New Key", role: .destructive) {
                    resolveNodeKeyMismatch(mismatch, accept: true)
                }
                Button("Keep Existing Key", role: .cancel) {
                    resolveNodeKeyMismatch(mismatch, accept: false)
                }
            } message: { mismatch in
                let name = mismatch.shortName.isEmpty ? String(format: "!%08x", mismatch.nodeId) : mismatch.shortName
                Text(
                    "The public key for \(name) changed. Verify this with the node owner before accepting.\n\nOld: \(mismatch.oldKey.base64EncodedString())\nNew: \(mismatch.newKey.base64EncodedString())"
                )
            }
    }

    private var windowWithAlerts: some View {
        windowContent
            .fileExporter(
                isPresented: $showExporter,
                document: exportDocument,
                contentType: .commaSeparatedText,
                defaultFilename: exportFileName
            ) { result in
                if case .failure(let error) = result {
                    AppLogger.shared.log("[Export] Failed: \(error.localizedDescription)")
                }
            }
            .alert("Disconnect?", isPresented: $showDisconnectConfirmation) {
                Button("Disconnect", role: .destructive) {
                    Task { await coordinator.disconnect() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Do you really want to disconnect from the connected device?")
            }
            .alert("Database could not be opened", isPresented: $showDatabaseError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(
                    "Messages and nodes of this session will not be saved. Quit the app and check that there is enough free disk space.\n\n\(persistenceController.loadError?.localizedDescription ?? "")"
                )
            }
    }

    private var isNodeRemovalPresented: Binding<Bool> {
        Binding(
            get: { coordinator.pendingNodeRemoval != nil },
            set: { if !$0 { coordinator.pendingNodeRemoval = nil } }
        )
    }

    private var isKeyMismatchPresented: Binding<Bool> {
        Binding(
            get: { !pendingNodeKeyMismatches.isEmpty },
            set: { _ in }
        )
    }

    /// Window layout with its sheets.
    private var windowContent: some View {
        ZStack(alignment: .top) {
            NavigationSplitView {
                // Sidebar: node list
                VStack(spacing: 0) {
                    // Connection tip when disconnected
                    if !appState.connectionState.isConnected {
                        TipView(connectionTip)
                            .padding(.horizontal, 8)
                            .padding(.top, 4)
                    }
                    if kioskState.isFeatureLocked(.nodes) {
                        ContentUnavailableView(
                            "Nodes Locked",
                            systemImage: "lock.fill",
                            description: Text("Unlock kiosk mode to view the node list.")
                        )
                    } else {
                        NodeListView(selectedNodeId: $selectedNodeId)
                    }
                }
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 300)
            } detail: {
                // Detail: tab view
                VStack(spacing: 0) {
                    tabContent
                }
                .toolbar {
                    mainToolbar
                }
            }
            .onGeometryChange(for: Bool.self) { proxy in
                proxy.size.width >= Self.statusIndicatorsMinWidth
            } action: { isWideEnough in
                showsStatusIndicators = isWideEnough
            }
            .searchable(
                text: Binding(
                    get: { appState.nodeFilter },
                    set: { appState.nodeFilter = $0 }
                ),
                placement: .sidebar,
                prompt: "Filter nodes"
            )

            // Alert Bell Overlay (ZStack over entire window)
            AlertBellOverlay()

            VStack(spacing: 8) {
                if appState.connectionState.isConnected && !appState.protocolReady {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text(appState.protocolStatusMessage ?? String(localized: "Loading mesh data…"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                }
                if let notice = coordinator.deviceNotices.current {
                    DeviceNoticeBanner(notice: notice) {
                        coordinator.deviceNotices.dismiss()
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.top, 10)
            .animation(.easeOut(duration: 0.2), value: coordinator.deviceNotices.current)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if settings.kioskModeEnabled, kioskState.hasPassword {
                HStack(spacing: 8) {
                    Label(
                        kioskState.isLocked
                            ? String(localized: "Kiosk mode locked")
                            : String(localized: "Kiosk mode unlocked"),
                        systemImage: kioskState.isLocked ? "lock.fill" : "lock.open"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        if kioskState.isLocked {
                            showKioskUnlock = true
                        } else {
                            kioskState.lock()
                        }
                    } label: {
                        Label(
                            kioskState.isLocked
                                ? String(localized: "Unlock")
                                : String(localized: "Lock"),
                            systemImage: kioskState.isLocked ? "lock.open" : "lock.fill"
                        )
                    }
                    .buttonStyle(.borderless)
                    .help(
                        kioskState.isLocked
                            ? String(localized: "Unlock protected kiosk features")
                            : String(localized: "Lock protected kiosk features")
                    )
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(.bar)
                .overlay(alignment: .top) { Divider() }
            }
        }
        .sheet(isPresented: $showConnectSheet) {
            ConnectSheetView()
        }
        .sheet(isPresented: $showDeviceConfig) {
            DeviceConfigView()
        }
        .sheet(isPresented: $showTools) {
            ToolsView()
        }
        .sheet(isPresented: $showTDeckWizard) {
            TDeckWizardView()
        }
        .sheet(isPresented: $showTileExport) {
            TDeckWizardView(startAtExport: true)
        }
        .sheet(isPresented: $showStationNameEditor) {
            if let node = appState.myNodeInfo {
                StationNameEditorView(node: node) {
                    stationNameRevision &+= 1
                }
            }
        }
        .sheet(isPresented: $showKioskUnlock) {
            KioskUnlockSheet()
        }
        .sheet(isPresented: $showNodeStatusEditor) {
            NodeStatusSheet(initialStatus: ownNodeStatus)
        }
        .sheet(item: $routedNodeInfo) { node in
            NodeInfoSheet(node: node)
        }
    }

    // MARK: - Tab Content

    @ViewBuilder
    private var tabContent: some View {
        TabView(selection: Binding(
            get: { appState.selectedTab },
            set: { appState.selectedTab = $0 }
        )) {
            MessagesSidebarView()
                .tabItem { Label("Messages", systemImage: "envelope") }
                .tag(MainTab.messages)

            if !kioskState.isFeatureLocked(.nodes) {
                NodesTabView()
                    .tabItem { Label("Nodes", systemImage: "wifi") }
                    .tag(MainTab.nodes)
            }

            if !kioskState.isFeatureLocked(.channels) {
                ChannelsTabView()
                    .tabItem { Label("Channels", systemImage: "antenna.radiowaves.left.and.right") }
                    .tag(MainTab.channels)
            }

            mapTab
                .tabItem { Label("Map", systemImage: "map") }
                .tag(MainTab.map)

            if !kioskState.isFeatureLocked(.debug) {
                DebugView()
                    .tabItem { Label("Debug", systemImage: "ladybug") }
                    .tag(MainTab.debug)
            }

            if !kioskState.isFeatureLocked(.info) {
                InfoView()
                    .tabItem { Label("Info", systemImage: "info.circle") }
                    .tag(MainTab.info)
            }
        }
    }

    /// The map, or a placeholder while the map is in its own window (never two live maps).
    @ViewBuilder
    private var mapTab: some View {
        if appState.mapDetached {
            ContentUnavailableView {
                Label("The map is in its own window.", systemImage: "macwindow.on.rectangle")
            } actions: {
                Button("Bring back") {
                    appState.mapDetached = false
                    dismissWindow(id: "map")
                }
            }
        } else {
            MapView()
        }
    }

    // MARK: - Map Window

    private func openMapWindow() {
        appState.mapDetached = true
        openWindow(id: "map")
    }

    /// Reopens the windows that were open when the app last quit (once per launch).
    private func reopenRememberedWindows() {
        guard WindowReopenState.claimLaunchRestore() else { return }
        if settings.reopenMapWindow {
            openMapWindow()
        }
        if settings.reopenFunkEchoWindow, !kioskState.isFeatureLocked(.funkEcho) {
            openWindow(id: "request-echo")
        }
    }

    // MARK: - Toolbar

    private var ownNodeStatus: String {
        guard let myNodeID = appState.myNodeInfo?.nodeId else { return "" }
        return appState.node(forId: myNodeID)?.status ?? ""
    }

    /// Below this window width the toolbar has no room for the status indicators.
    private static let statusIndicatorsMinWidth: CGFloat = 1100

    /// The indicators only show a state, so in a narrow window they make room for the
    /// buttons, which would otherwise move into the overflow menu. The gap keeps them apart
    /// from the buttons, which macOS 26 would otherwise put into the same capsule.
    @ToolbarContentBuilder
    private var statusIndicatorItems: some ToolbarContent {
        if showsStatusIndicators {
            ToolbarItem(placement: .automatic) {
                MeshStatusIndicatorsView()
            }
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.fixed, placement: .automatic)
            }
        }
    }

    @ToolbarContentBuilder
    private var mainToolbar: some ToolbarContent {
        // Left: Connect button
        ToolbarItem(placement: .navigation) {
            Button {
                if appState.connectionState.isConnected {
                    showDisconnectConfirmation = true
                } else {
                    showConnectSheet = true
                }
            } label: {
                Label(
                    appState.connectionState.isConnected ? "Disconnect" : "Connect",
                    systemImage: appState.connectionState.isConnected
                        ? "network.slash" : "network"
                )
            }
            .help(appState.connectionState.isConnected ? "Disconnect from device" : "Connect to device")
        }

        if appState.myNodeInfo != nil {
            ToolbarItem(placement: .navigation) {
                Button {
                    showStationNameEditor = true
                } label: {
                    HStack(spacing: 4) {
                        Text(activeStationName)
                            .lineLimit(1)
                            .foregroundStyle(activeStationNameColor)
                        Image(systemName: "pencil")
                            .font(.caption2)
                    }
                }
                .help("Edit the global or per-node station name")
            }
        }

        // Center: Status
        ToolbarItem(placement: .principal) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 10, height: 10)
                Text(statusText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let my = appState.myNodeInfo {
                    Text("·")
                        .foregroundStyle(.secondary)
                    Text(my.nodeIdHex)
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                }
                // Left out when empty: its spacing would widen only the trailing side.
                if appState.connectionState.isConnected {
                    ConnectionHeaderIndicators()
                }
            }
            // macOS 26 draws a capsule around the item but adds no inset for plain views.
            .padding(.horizontal, 10)
        }

        statusIndicatorItems

        ToolbarItem(placement: .automatic) {
            Button {
                showNodeStatusEditor = true
            } label: {
                Label("Node Status", systemImage: "text.bubble")
            }
            .disabled(!appState.connectionState.isConnected || appState.myNodeInfo == nil)
            .help("Set the status text your node broadcasts")
        }

        if let updateAvailability {
            ToolbarItem(placement: .automatic) {
                Link(destination: updateAvailability.releaseURL) {
                    Label(
                        "Update \(updateAvailability.version.description)",
                        systemImage: "arrow.down.circle.fill"
                    )
                    .foregroundStyle(.blue)
                }
                .help("Open the available MeshHessen release on GitHub")
            }
        }

        // Right: DM button
        ToolbarItem(placement: .primaryAction) {
            Button {
                openWindow(id: "dm")
            } label: {
                Label(
                    "Direct Messages",
                    systemImage: appState.dmUnreadCount > 0
                        ? "envelope.badge.fill" : "bubble.left.and.bubble.right"
                )
            }
            .help("Open Direct Messages")
            .overlay(alignment: .topTrailing) {
                if appState.dmUnreadCount > 0 {
                    Text("\(appState.dmUnreadCount)")
                        .font(.caption2.bold())
                        .foregroundStyle(.white)
                        .padding(3)
                        .background(Color.red, in: Circle())
                        .offset(x: 6, y: -6)
                }
            }
        }

        // Device Config
        if !kioskState.isFeatureLocked(.nodeConfiguration) {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showDeviceConfig = true
                } label: {
                    Label("Device Config", systemImage: "gearshape.2")
                }
                .help("Device Configuration")
                .disabled(!appState.protocolReady)
            }
        }

        if !kioskState.isFeatureLocked(.dashboard) {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    openWindow(id: "dashboard")
                } label: {
                    Label("Telemetry Dashboard", systemImage: "rectangle.3.group.bubble.left")
                }
                .help("Open the customizable telemetry dashboard")
            }
        }

        // Export menu
        if !kioskState.isFeatureLocked(.tools) {
            // Shown while the connected device reports a display (firmware 2.8);
            // one window scene, so a second click only brings it to the front.
            if appState.connectionState.isConnected, coordinator.protocol_.displayInfo != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        openWindow(id: "display-mirror")
                    } label: {
                        Label("Device Display", systemImage: "display")
                    }
                    .help("Mirror and remote-control the device display")
                }
            }

            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Virtual Node / MQTT Status…") {
                        showTools = true
                    }
                    Button("T-Deck Map Assistant…") {
                        showTDeckWizard = true
                    }
                    Button("Export Local Tile Cache as ZIP…") {
                        showTileExport = true
                    }
                    Divider()
                    Button("Open Map in Its Own Window") {
                        openMapWindow()
                    }
                } label: {
                    Label("Tools", systemImage: "wrench.and.screwdriver")
                }
                .help("Open map and device tools")
            }

            ToolbarItem(placement: .primaryAction) {
                Menu {
                Button("Export Nodes (CSV)") {
                    let csv = MeshExport.nodesToCsv(Array(appState.nodes.values))
                    exportDocument = CsvDocument(csvData: csv)
                    exportFileName = "meshhessen_nodes.csv"
                    showExporter = true
                }
                Button("Export Messages (CSV)") {
                    let csv = MeshExport.messagesToCsv(appState.allMessages)
                    exportDocument = CsvDocument(csvData: csv)
                    exportFileName = "meshhessen_messages.csv"
                    showExporter = true
                }
                Button("Export Channels (CSV)") {
                    let csv = MeshExport.channelsToCsv(appState.channels)
                    exportDocument = CsvDocument(csvData: csv)
                    exportFileName = "meshhessen_channels.csv"
                    showExporter = true
                }
                Button("Export Positions (CSV)") {
                    let csv = MeshExport.positionsToCsv(Array(appState.nodes.values))
                    exportDocument = CsvDocument(csvData: csv)
                    exportFileName = "meshhessen_positions.csv"
                    showExporter = true
                }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .help("Export mesh data as CSV")
            }
        }
    }

    // MARK: - Helpers

    private var statusColor: Color {
        if appState.connectionState.isConnected && !appState.protocolReady {
            return .yellow
        }

        switch appState.connectionState {
        case .connected:    return .green
        case .connecting:   return .yellow
        case .reconnecting: return .orange
        case .disconnected: return .gray
        case .error:        return .red
        }
    }

    private var activeStationName: String {
        _ = stationNameRevision
        guard let node = appState.myNodeInfo else { return "" }
        let global = settings.stationName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !global.isEmpty { return global }
        let perNode = settings.stationName(for: node.nodeId)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !perNode.isEmpty { return perNode }
        let shortName = node.shortName.trimmingCharacters(in: .whitespacesAndNewlines)
        return shortName.isEmpty ? node.nodeIdHex : shortName
    }

    private var activeStationNameColor: Color {
        guard let node = appState.myNodeInfo else { return .secondary }
        if !settings.stationName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .red
        }
        if !settings.stationName(for: node.nodeId).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .orange
        }
        return .secondary
    }

    private func resolveNodeKeyMismatch(_ mismatch: NodeKeyMismatch, accept: Bool) {
        _ = NodeKeyService.shared.resolve(mismatch, acceptNewKey: accept)
        pendingNodeKeyMismatches.removeAll { $0.id == mismatch.id }
    }

    private var statusText: String {
        if appState.connectionState.isConnected && !appState.protocolReady {
            return appState.protocolStatusMessage ?? String(localized: "Connected (initializing…)")
        }
        switch appState.connectionState {
        case .connecting, .disconnected:
            // "Connecting automatically to …" (auto-connect at launch)
            if let message = appState.protocolStatusMessage { return message }
        case .connected, .reconnecting, .error:
            break
        }
        return appState.connectionState.displayText
    }

    private func consume(_ navigationState: NavigationState) {
        if navigationState.selectedTab == .nodes, kioskState.isFeatureLocked(.nodes) {
            appState.selectedTab = .messages
            return
        }
        if navigationState.selectedTab == .channels, kioskState.isFeatureLocked(.channels) {
            appState.selectedTab = .messages
            return
        }
        if navigationState.selectedTab == .debug, kioskState.isFeatureLocked(.debug) {
            appState.selectedTab = .messages
            return
        }
        if navigationState.selectedTab == .info, kioskState.isFeatureLocked(.info) {
            appState.selectedTab = .messages
            return
        }
        switch navigationState.messages {
        case .channels(let channelId, _):
            if let channelId {
                appState.selectedChannelIndex = channelId
                appState.messagesSidebarRequest = .channel(channelId)
            }
        case .directMessages(let userNum, _):
            if let userNum {
                coordinator.openDirectMessage(nodeId: userNum, openWindow: openWindow)
            }
        case nil:
            break
        }

        if let nodeId = navigationState.nodeListSelectedNodeNum {
            selectedNodeId = nodeId
            routedNodeInfo = appState.node(forId: nodeId)
        }

        if case .selectedNode(let nodeId) = navigationState.map {
            appState.mapFocusNodeId = nodeId
        }

        if navigationState.selectedTab == .settings, !kioskState.isFeatureLocked(.settings) {
            openSettings()
        }
    }

    private var isSelectedTabLocked: Bool {
        switch appState.selectedTab {
        case .nodes: return kioskState.isFeatureLocked(.nodes)
        case .channels: return kioskState.isFeatureLocked(.channels)
        case .debug: return kioskState.isFeatureLocked(.debug)
        case .info: return kioskState.isFeatureLocked(.info)
        case .messages, .map: return false
        }
    }
}

#Preview {
    MainView()
        .environment(\.appState, AppState())
        .environment(AppCoordinator())
}
