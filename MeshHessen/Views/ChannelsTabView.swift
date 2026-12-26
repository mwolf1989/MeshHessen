import SwiftUI

/// "Channels" tab — manage node channels (add, delete, browser).
struct ChannelsTabView: View {
    @Environment(\.appState) private var appState
    @Environment(AppCoordinator.self) private var coordinator
    @State private var showAddSheet = false
    @State private var showBrowserSheet = false

    private var hasDuplicateChannels: Bool {
        var seen = Set<String>()
        for ch in appState.channels {
            let key = ch.name.lowercased()
            if seen.contains(key) { return true }
            seen.insert(key)
        }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Channels")
                    .font(.headline)
                Spacer()
                Button("Add Mesh Hessen") {
                    Task { await coordinator.addMeshHessenChannel() }
                }
                .buttonStyle(.bordered)
                .disabled(!appState.protocolReady)

                if hasDuplicateChannels {
                    Button("Remove Duplicates") {
                        Task { await coordinator.cleanupDuplicateChannels() }
                    }
                    .buttonStyle(.bordered)
                    .tint(.orange)
                }

                Button { showBrowserSheet = true } label: {
                    Label("Browse", systemImage: "magnifyingglass")
                }
                .buttonStyle(.bordered)
                .disabled(!appState.protocolReady)

                Button { showAddSheet = true } label: {
                    Label("Add", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!appState.protocolReady)
            }
            .padding(12)

            Divider()

            if appState.channels.isEmpty {
                if appState.connectionState.isConnected && !appState.protocolReady {
                    VStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.large)
                        Text(appState.protocolStatusMessage ?? String(localized: "Loading channel configuration…"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(
                        "No Channels",
                        systemImage: "antenna.radiowaves.left.and.right",
                        description: Text("Connect to a node to load channel configuration.")
                    )
                }
            } else {
                List {
                    ForEach(appState.channels) { channel in
                        ChannelRow(channel: channel)
                    }
                    .onDelete { indexSet in
                        let channelIDs = indexSet.compactMap { offset in
                            appState.channels.indices.contains(offset)
                                ? appState.channels[offset].id
                                : nil
                        }
                        for channelID in channelIDs {
                            Task { await coordinator.deleteChannel(at: channelID) }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .sheet(isPresented: $showAddSheet) {
            AddChannelSheet()
        }
        .sheet(isPresented: $showBrowserSheet) {
            ChannelBrowserSheet()
        }
    }
}

private struct ChannelRow: View {
    let channel: ChannelInfo

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if channel.id == 0 {
                        Image(systemName: "star.fill")
                            .foregroundStyle(.yellow)
                            .font(.caption)
                    }
                    Text(channel.displayName)
                        .fontWeight(.medium)
                }
                HStack(spacing: 8) {
                    Text("Ch \(channel.id)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(channel.role)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            HStack(spacing: 4) {
                if channel.useAead {
                    Image(systemName: "shield.lefthalf.filled")
                        .foregroundStyle(.purple)
                        .help("AEAD-encrypted channel (firmware 2.8, experimental)")
                        .accessibilityLabel("AEAD-encrypted channel (firmware 2.8, experimental)")
                }
                if channel.uplinkEnabled {
                    Image(systemName: "arrow.up.circle.fill")
                        .foregroundStyle(.green)
                        .help("Uplink enabled")
                }
                if channel.downlinkEnabled {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(.blue)
                        .help("Downlink enabled")
                }
            }
            .font(.caption)
        }
        .padding(.vertical, 4)
    }
}
