import SwiftUI
import AppKit

/// Connection type picker + parameter fields + Connect button
struct ConnectSheetView: View {
    @Environment(\.appState) private var appState
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.dismiss) private var dismiss

    @State private var selectedType: ConnectionType = .tcp
    @State private var serialPort = ""
    @State private var tcpHost = ""
    @State private var tcpPort = ""
    @State private var availablePorts: [String] = []
    @State private var isConnecting = false
    @State private var errorMessage: String?
    // BLE scanner state
    @State private var selectedBLEDevice: DiscoveredBLEDevice?
    @State private var isBleScanActive = false
    // TCP host list state
    @State private var settings = SettingsService.shared
    @State private var serviceBrowser = MeshtasticServiceBrowser()
    @State private var tcpSearchStatus: String?
    @State private var favoriteDraft: TcpFavoriteDraft?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Connect to Device")
                .font(.title2.bold())

            // Connection type picker
            Picker("Connection Type", selection: $selectedType) {
                ForEach(ConnectionType.allCases) { type in
                    Text(type.localizedName).tag(type)
                }
            }
            .pickerStyle(.segmented)

            // Type-specific parameters
            Group {
                switch selectedType {
                case .serial:
                    serialFields
                case .bluetooth:
                    bluetoothFields
                case .tcp:
                    tcpFields
                }
            }
            .transition(.opacity)
            .animation(.easeInOut(duration: 0.15), value: selectedType)

            if let err = errorMessage {
                Text(err)
                    .foregroundStyle(.red)
                    .font(.callout)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.escape)

                Button(isConnecting ? "Connecting…" : "Connect") {
                    Task { await connect() }
                }
                .keyboardShortcut(.return)
                .disabled(isConnecting || (selectedType == .bluetooth && selectedBLEDevice == nil))
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 420)
        .onAppear { loadDefaults() }
        .onChange(of: selectedType) { _, newType in
            // Auto-stop BLE scan when switching away from Bluetooth tab
            if newType != .bluetooth && isBleScanActive {
                coordinator.stopBLEScanning()
                isBleScanActive = false
            }
        }
        .onDisappear {
            if isBleScanActive {
                coordinator.stopBLEScanning()
                isBleScanActive = false
            }
        }
    }

    // MARK: - Field groups

    private var serialFields: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Serial Port")
                .font(.headline)
            HStack {
                Picker("Port", selection: $serialPort) {
                    ForEach(availablePorts, id: \.self) { port in
                        Text(port).tag(port)
                    }
                }
                .labelsHidden()

                Button {
                    availablePorts = SerialConnectionService.availablePorts
                    AppLogger.shared.log("[UI] Refreshed serial ports: \(availablePorts.count) found", debug: true)
                    if !availablePorts.contains(serialPort) {
                        serialPort = availablePorts.first ?? ""
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh port list")
            }
            Text("Baud rate: 115200, 8N1")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var bluetoothFields: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Bluetooth Device")
                .font(.headline)

            if coordinator.discoveredBLEDevices.isEmpty {
                ContentUnavailableView {
                    Label(isBleScanActive ? "Scanning…" : "No Devices", systemImage: isBleScanActive ? "antenna.radiowaves.left.and.right" : "dot.radiowaves.left.and.right")
                } description: {
                    Text(isBleScanActive
                         ? "Searching for nearby Meshtastic nodes via Bluetooth."
                         : "Press \"Scan\" to search for nearby Meshtastic nodes.")
                }
                .frame(height: 100)
            } else {
                List(coordinator.discoveredBLEDevices) { device in
                    Button {
                        selectedBLEDevice = device
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.name)
                                    .fontWeight(selectedBLEDevice?.id == device.id ? .bold : .regular)
                                Text(device.id.uuidString.prefix(18) + "…")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("\(device.rssi) dBm")
                                .font(.caption)
                                .foregroundStyle(rssiColor(device.rssi))
                            if selectedBLEDevice?.id == device.id {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .frame(height: 176)
            }

            HStack {
                Button(isBleScanActive ? "Stop Scan" : "Scan for Devices") {
                    if isBleScanActive {
                        coordinator.stopBLEScanning()
                        isBleScanActive = false
                    } else {
                        selectedBLEDevice = nil
                        coordinator.startBLEScanning()
                        isBleScanActive = true
                    }
                }
                .buttonStyle(.bordered)

                if let dev = selectedBLEDevice {
                    Spacer()
                    Label(dev.name, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.caption)
                }
            }

            Text("Make sure Bluetooth is enabled and the Meshtastic node is powered on.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func rssiColor(_ rssi: Int) -> Color {
        if rssi > -60 { return .green }
        if rssi > -80 { return .orange }
        return .red
    }

    private var tcpFields: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("TCP / WiFi")
                .font(.headline)
            HStack {
                TextField("Host (e.g. 192.168.1.1)", text: $tcpHost)
                    .textFieldStyle(.roundedBorder)
                tcpHostMenu
                TextField("Port", text: $tcpPort)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 70)
            }
            HStack(spacing: 8) {
                Button {
                    openFavoriteEditor()
                } label: {
                    Label("Favourite…", systemImage: isCurrentHostFavorite ? "star.fill" : "star")
                }
                .help("Name this address and keep it as a favourite")

                Button {
                    Task { await searchLocalNetwork() }
                } label: {
                    Label("Search Network", systemImage: "magnifyingglass")
                }
                .disabled(serviceBrowser.isSearching)
                .help("Search the local network for Meshtastic nodes")

                if serviceBrowser.isSearching {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
            }
            .buttonStyle(.bordered)
            if let tcpSearchStatus {
                Text(tcpSearchStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .sheet(item: $favoriteDraft) { draft in
            TcpFavoriteSheet(draft: draft) { alias in
                saveFavorite(draft.endpoint, alias: alias)
            } onRemove: {
                removeFavorite(draft.endpoint)
            }
        }
    }

    private var tcpChoices: [TcpHostChoice] {
        TcpEndpointLists.buildChoices(
            favorites: settings.tcpFavoriteHosts,
            recent: settings.tcpRecentHosts,
            discovered: serviceBrowser.discovered
        )
    }

    private var tcpHostMenu: some View {
        Menu {
            let choices = tcpChoices
            if choices.isEmpty {
                Text("No favourites, recent or found hosts yet")
            } else {
                ForEach(choices) { choice in
                    Button(choice.label) {
                        tcpHost = choice.host
                        tcpPort = String(choice.port)
                    }
                }
            }
        } label: {
            Image(systemName: "list.bullet")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Favourites, recently used and found hosts")
    }

    /// The address in the two fields, or nil while it is incomplete. A port typed into the
    /// host field ("host:4404", "[v6]:4404") wins over the port field.
    private var currentTcpEndpoint: TcpEndpoint? {
        guard let parsed = TcpEndpoint.tryParseAddress(tcpHost) else { return nil }
        if parsed.port != TcpEndpoint.defaultPort {
            return TcpEndpoint(host: parsed.host, port: parsed.port)
        }
        guard let port = Int(tcpPort.trimmingCharacters(in: .whitespaces)), (1...65_535).contains(port) else {
            return nil
        }
        return TcpEndpoint(host: parsed.host, port: port)
    }

    private var isCurrentHostFavorite: Bool {
        guard let endpoint = currentTcpEndpoint else { return false }
        return settings.tcpFavoriteHosts.contains { $0.sameAddress(endpoint) }
    }

    private func openFavoriteEditor() {
        guard let endpoint = currentTcpEndpoint else {
            tcpSearchStatus = String(localized: "Enter a host and port first.")
            return
        }
        let favorite = settings.tcpFavoriteHosts.first { $0.sameAddress(endpoint) }
        let suggestion = favorite?.name
            ?? settings.tcpRecentHosts.first { $0.sameAddress(endpoint) }?.name
            ?? serviceBrowser.discovered.first { $0.sameAddress(endpoint) }?.name
            ?? ""
        favoriteDraft = TcpFavoriteDraft(endpoint: endpoint, suggestedName: suggestion, isFavorite: favorite != nil)
    }

    private func saveFavorite(_ endpoint: TcpEndpoint, alias: String) {
        var favorites = settings.tcpFavoriteHosts
        var named = endpoint
        named.name = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        TcpEndpointLists.setFavorite(&favorites, named)
        settings.tcpFavoriteHosts = favorites
        tcpSearchStatus = String(localized: "Saved \(endpoint.address) as a favourite.")
    }

    private func removeFavorite(_ endpoint: TcpEndpoint) {
        var favorites = settings.tcpFavoriteHosts
        TcpEndpointLists.removeFavorite(&favorites, endpoint)
        settings.tcpFavoriteHosts = favorites
        tcpSearchStatus = String(localized: "Removed \(endpoint.address) from the favourites.")
    }

    private func searchLocalNetwork() async {
        tcpSearchStatus = String(localized: "Searching the local network…")
        let found = await serviceBrowser.search()
        tcpSearchStatus = found.isEmpty
            ? String(localized: "No Meshtastic node answered.")
            : String(localized: "Found \(found.count) nodes — pick one from the host list.")
    }

    // MARK: - Actions

    private func loadDefaults() {
        selectedType = settings.lastConnectionType
        tcpHost = settings.lastTcpHost
        tcpPort = String(settings.lastTcpPort)
        availablePorts = SerialConnectionService.availablePorts
        serialPort = settings.lastComPort.isEmpty ? (availablePorts.first ?? "") : settings.lastComPort
    }

    private func cancel() {
        if isConnecting {
            Task { await coordinator.disconnect() }
        }
        dismiss()
    }

    private func connect() async {
        isConnecting = true
        errorMessage = nil

        // Save last used
        settings.lastConnectionType = selectedType

        let params: ConnectionParameters
        switch selectedType {
        case .serial:
            settings.lastComPort = serialPort
            params = .serial(portName: serialPort)
            AppLogger.shared.log("[UI] Connecting via Serial: \(serialPort)", debug: true)
        case .bluetooth:
            guard let device = selectedBLEDevice else {
                errorMessage = String(localized: "Please select a Bluetooth device from the list. Press \"Scan\" to search.")
                isConnecting = false
                return
            }
            settings.lastBluetoothDeviceIdentifier = device.id.uuidString
            settings.lastBluetoothDeviceName = device.name
            // Stop scanning before connecting
            if isBleScanActive {
                coordinator.stopBLEScanning()
                isBleScanActive = false
            }
            params = .bluetooth(deviceAddress: device.id.uuidString, deviceName: device.name)
            AppLogger.shared.log("[UI] Connecting via Bluetooth: \(device.name) (\(device.id))", debug: true)
        case .tcp:
            let endpoint = currentTcpEndpoint
                ?? TcpEndpoint(host: tcpHost.trimmingCharacters(in: .whitespaces), port: Int(tcpPort) ?? 4403)
            settings.lastTcpHost = endpoint.host
            settings.lastTcpPort = endpoint.port
            params = .tcp(hostname: endpoint.host, port: endpoint.port)
            AppLogger.shared.log("[UI] Connecting via TCP: \(endpoint.address)", debug: true)
        }

        await coordinator.connect(type: selectedType, parameters: params)

        isConnecting = false
        if case .error(let e) = appState.connectionState {
            AppLogger.shared.log("[UI] Connection failed: \(e)", debug: true)
            errorMessage = e
        } else if appState.connectionState.isConnected {
            AppLogger.shared.log("[UI] Transport connected; protocol sync continues in background", debug: true)
            dismiss()
        } else {
            let message = appState.protocolStatusMessage ?? String(localized: "Connection still in progress…")
            AppLogger.shared.log("[UI] Connection status unresolved: \(message)", debug: true)
            errorMessage = message
        }
    }
}

// MARK: - Favourite editor

/// What the ★ sheet edits: the address in the fields and the name to suggest.
private struct TcpFavoriteDraft: Identifiable {
    let endpoint: TcpEndpoint
    let suggestedName: String
    let isFavorite: Bool

    var id: String { endpoint.address }
}

/// Names an address and keeps it as a favourite, or renames / removes an existing favourite
/// (Windows `TcpFavoriteDialog`).
private struct TcpFavoriteSheet: View {
    let draft: TcpFavoriteDraft
    let onSave: (String) -> Void
    let onRemove: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var alias = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(draft.isFavorite ? "Edit Favourite" : "Add Favourite")
                .font(.headline)
            LabeledContent("Address") {
                Text(draft.endpoint.address)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
            }
            TextField("Name (e.g. Roof node)", text: $alias)
                .textFieldStyle(.roundedBorder)
            HStack {
                if draft.isFavorite {
                    Button("Remove", role: .destructive) {
                        onRemove()
                        dismiss()
                    }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.escape)
                Button(draft.isFavorite ? "Rename" : "Save") {
                    onSave(alias)
                    dismiss()
                }
                .keyboardShortcut(.return)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear { alias = draft.suggestedName }
    }
}

#Preview {
    ConnectSheetView()
        .environment(\.appState, AppState())
        .environment(AppCoordinator())
}
