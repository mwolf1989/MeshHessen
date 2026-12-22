import AppKit
import SwiftUI

struct MessageSearchField: View {
    @Binding var text: String
    let isSearching: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)

            TextField("Nachrichten durchsuchen", text: $text)
                .textFieldStyle(.plain)
                .accessibilityLabel("Nachrichten durchsuchen")

            if isSearching {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Nachrichten werden durchsucht")
            } else if !text.isEmpty {
                Button("Suche löschen", systemImage: "xmark.circle.fill") {
                    text = ""
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(.quaternary)
        }
        .frame(minWidth: 180, idealWidth: 280, maxWidth: 360)
    }
}

/// Byte counter under a composer. Turns red and explains why when the text does not fit
/// one packet; the composers then disable Send instead of cutting the text.
struct MessageByteCounter: View {
    let text: String
    var replyId: UInt32 = 0
    /// Direct messages and AEAD channels carry an authentication tag, which costs 8 bytes.
    var authTag = false

    var body: some View {
        let bytes = TextMessageBudget.bytes(of: text)
        let maximum = TextMessageBudget.maxTextBytes(replyId: replyId, authTag: authTag)
        let fits = TextMessageBudget.fits(text: text, replyId: replyId, authTag: authTag)
        VStack(alignment: .trailing, spacing: 2) {
            if !fits {
                Text("Message too long: \(bytes) of \(maximum) bytes – umlauts, Hebrew and Cyrillic take 2 bytes per character, emoji 4")
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("\(bytes)/\(maximum) Bytes")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(fits ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                .help("Bytes of this message / maximum per packet. Umlauts, Hebrew and Cyrillic take 2 bytes per character, emoji 4; a reply costs 5 bytes")
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// Shared delivery state label used in both channel and DM message bubbles.
struct DeliveryStateLabel: View {
    let state: MessageDeliveryState
    var ackProof: AckProof = .absent
    var relayNode: UInt32 = 0
    var relayBearer: RelayBearer = .unknown

    var body: some View {
        switch state {
        case .none:
            EmptyView()
        case .pending:
            Text("Warte auf ACK…")
                .font(.caption2)
                .foregroundStyle(.orange)
        case .forwarded:
            let help = Self.forwardedHelp(relayNode: relayNode, bearer: relayBearer)
            Text("✓✓ Forwarded")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .help(help)
                .accessibilityLabel("Forwarded")
                .accessibilityValue(help)
        case .unproven:
            Text("⚠ Delivery not proven")
                .font(.caption2)
                .foregroundStyle(.orange)
                .help("A receipt arrived, but the radio found its cryptographic proof invalid. It may be forged, so it is unknown whether the message arrived.")
        case .acknowledged:
            HStack(spacing: 3) {
                Text("Zugestellt")
                    .font(.caption2)
                    .foregroundStyle(.green)
                AckProofBadge(proof: ackProof)
            }
        case .failed(let reason):
            Text(reason)
                .font(.caption2)
                .foregroundStyle(.red)
        }
    }
}

extension DeliveryStateLabel {
    /// Tooltip of a forwarded message: what it means, the relay's id byte and
    /// how its copy was heard (Windows `StatusTooltip` for `Relayed`).
    static func forwardedHelp(relayNode: UInt32, bearer: RelayBearer) -> String {
        var text = String(localized: "Relayed – another node has passed the message on, the recipient has not confirmed yet")
        if relayNode != 0 {
            text += String(format: " (…%02x)", relayNode & 0xFF)
        }
        switch bearer {
        case .lora:
            text += " · " + String(localized: "heard on the air")
        case .mqtt:
            text += " · " + String(localized: "only heard via MQTT, the radio keeps retrying")
        case .udp:
            text += " · " + String(localized: "only heard via the local network (UDP), the radio keeps retrying")
        case .unknown:
            break
        }
        return text
    }
}

/// Signed-ACK marker (firmware 2.8) next to a receipt. New receipts with an invalid proof show
/// as "Delivery not proven" instead.
private struct AckProofBadge: View {
    let proof: AckProof

    var body: some View {
        switch proof {
        case .valid:
            Image(systemName: "checkmark.shield")
                .font(.caption2)
                .foregroundStyle(.green)
                .help("Receipt cryptographically verified")
                .accessibilityLabel("Receipt cryptographically verified")
        case .invalid:
            Image(systemName: "exclamationmark.shield")
                .font(.caption2)
                .foregroundStyle(.red)
                .help("Receipt signature INVALID — possibly forged")
                .accessibilityLabel("Receipt signature INVALID — possibly forged")
        case .absent, .noKey:
            EmptyView()
        }
    }
}

/// Reaction picker popover: recent reactions, the 32 quick reactions and an "Other…"
/// field that takes any single emoji (the Character Viewer can fill it).
struct EmojiPickerView: View {
    let onSelect: (String) -> Void

    @State private var settings = SettingsService.shared
    @State private var otherEmoji = ""
    @FocusState private var otherFocused: Bool

    private static let gridColumns = Array(repeating: GridItem(.fixed(28), spacing: 4), count: EmojiReaction.columns)

    private var trimmedOther: String {
        otherEmoji.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !settings.recentReactionEmojis.isEmpty {
                section("Recent", emojis: settings.recentReactionEmojis)
            }
            section("Quick reactions", emojis: EmojiReaction.allEmojis)

            HStack(spacing: 6) {
                TextField("Other…", text: $otherEmoji)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                    .focused($otherFocused)
                    .onSubmit(submitOther)
                Button {
                    otherFocused = true
                    CharacterPalette.open()
                } label: {
                    Image(systemName: "face.smiling")
                }
                .buttonStyle(.borderless)
                .help("Emoji & Symbols (⌃⌘Space)")
                .accessibilityLabel("Emoji & Symbols")
                Button("React", action: submitOther)
                    .disabled(!EmojiReaction.isSingleEmoji(trimmedOther))
            }
        }
        .padding(8)
    }

    private func section(_ title: LocalizedStringKey, emojis: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            LazyVGrid(columns: Self.gridColumns, alignment: .leading, spacing: 4) {
                ForEach(emojis, id: \.self) { emoji in
                    Button(emoji) { onSelect(emoji) }
                        .buttonStyle(.plain)
                        .font(.title3)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
            }
        }
    }

    private func submitOther() {
        let emoji = trimmedOther
        guard EmojiReaction.isSingleEmoji(emoji) else { return }
        otherEmoji = ""
        onSelect(emoji)
    }
}

/// The system Character Viewer: the full emoji catalogue with search, recents and
/// favourites; it inserts into the focused text field at the caret.
enum CharacterPalette {
    /// Opens the viewer on the next run-loop turn, after a focus change has landed.
    @MainActor
    static func open() {
        Task { @MainActor in
            await Task.yield()
            NSApp.orderFrontCharacterPalette(nil)
        }
    }
}

/// 😀 button in the composer row: focuses the input and opens the Character Viewer.
struct CharacterPaletteButton: View {
    var focus: FocusState<Bool>.Binding

    var body: some View {
        Button {
            focus.wrappedValue = true
            CharacterPalette.open()
        } label: {
            Text(verbatim: "😀")
        }
        .buttonStyle(.borderless)
        .help("Emoji & Symbols (⌃⌘Space)")
        .accessibilityLabel("Emoji & Symbols")
    }
}

/// Shows reaction pills below a message bubble
struct ReactionPillsView: View {
    let reactions: [String: [UInt32]]
    var nameForNode: ((UInt32) -> String)? = nil

    var body: some View {
        if !reactions.isEmpty {
            HStack(spacing: 4) {
                ForEach(reactions.sorted(by: { $0.key < $1.key }), id: \.key) { emoji, senders in
                    HStack(spacing: 2) {
                        Text(emoji).font(.caption)
                        if senders.count > 1 {
                            Text("\(senders.count)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.15))
                    .clipShape(Capsule())
                    .help(tooltip(emoji: emoji, senders: senders))
                }
            }
        }
    }

    private func tooltip(emoji: String, senders: [UInt32]) -> String {
        guard let nameForNode else { return "" }
        let names = senders.map(nameForNode)
        return "\(emoji)  \(names.joined(separator: ", "))"
    }
}

/// Compact context shown while composing a reply.
struct ReplyComposerBanner: View {
    let message: MessageItem
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrowshape.turn.up.left.fill")
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 1) {
                Text("Antwort an \(message.from)")
                    .font(.caption)
                    .fontWeight(.semibold)
                Text(message.message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Antwort abbrechen")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Jump to quote

/// Where the message a reply quotes lives (Windows `ReplyQuote_Click`).
enum QuoteJump {
    enum Target: Equatable {
        /// In the list the reply is shown in.
        case sameList(UUID)
        case channel(Int, UUID)
        /// A channel message whose channel is unknown: only the "All Channels" feed shows it.
        case allChannels(UUID)
        case directMessage(UInt32, UUID)
    }

    /// Looks in `localMessages` first, then in every channel and conversation; nil when the
    /// quoted message is not loaded.
    @MainActor
    static func resolve(replyTo packetId: UInt32, localMessages: [MessageItem], appState: AppState) -> Target? {
        guard packetId != 0 else { return nil }
        if let local = localMessages.first(where: { $0.packetId == packetId }) {
            return .sameList(local.id)
        }
        if let channelMessage = appState.allMessages.first(where: { $0.packetId == packetId }) {
            return channelMessage.hasKnownChannel
                ? .channel(channelMessage.channelIndex, channelMessage.id)
                : .allChannels(channelMessage.id)
        }
        for conversation in appState.dmConversations.values.sorted(by: { $0.id < $1.id }) {
            if let message = conversation.messages.first(where: { $0.packetId == packetId }) {
                return .directMessage(conversation.id, message.id)
            }
        }
        return nil
    }

    /// How long a jumped-to message keeps its ring.
    static let highlightDuration: Duration = .seconds(2)
    /// How long the "not loaded" caption stays.
    static let notFoundDuration: Duration = .seconds(4)
}

/// Per-list state of quote jumps: the message ringed after a jump and the "not loaded" caption.
@MainActor
@Observable
final class QuoteJumpState {
    private(set) var highlightedId: UUID?
    private(set) var showsNotFound = false
    @ObservationIgnored private var highlightTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    /// Scrolls `id` to the middle of the list (after the list had a turn to update, e.g.
    /// when a search was just cleared) and rings it for `QuoteJump.highlightDuration`.
    func reveal(_ id: UUID, using proxy: ScrollViewProxy) {
        highlightTask?.cancel()
        highlightTask = Task { @MainActor [weak self] in
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
            withAnimation { proxy.scrollTo(id, anchor: .center) }
            self?.highlightedId = id
            try? await Task.sleep(for: QuoteJump.highlightDuration)
            guard !Task.isCancelled else { return }
            self?.highlightedId = nil
        }
    }

    func showNotFound() {
        noticeTask?.cancel()
        withAnimation { showsNotFound = true }
        noticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: QuoteJump.notFoundDuration)
            guard !Task.isCancelled else { return }
            withAnimation { self?.showsNotFound = false }
        }
    }
}

/// Caption under a message list after a quote jump found nothing.
struct QuoteNotFoundNotice: View {
    var body: some View {
        Text("The quoted message is not loaded. Load older messages and try again.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .transition(.opacity)
    }
}

/// A quoted message preview displayed inside a reply bubble; tapping it jumps to the original.
private struct ReplyContextView: View {
    let target: MessageItem?
    var onTap: (() -> Void)?
    @State private var isHovering = false

    var body: some View {
        if let onTap {
            content
                .contentShape(Rectangle())
                .onTapGesture(perform: onTap)
                .onHover { inside in
                    if inside, !isHovering {
                        NSCursor.pointingHand.push()
                    } else if !inside, isHovering {
                        NSCursor.pop()
                    }
                    isHovering = inside
                }
                .onDisappear {
                    // A tap that navigates away ends the hover without an exit event.
                    if isHovering { NSCursor.pop() }
                    isHovering = false
                }
                .help("Jump to the quoted message")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(named: Text("Jump to the quoted message"), onTap)
        } else {
            content
        }
    }

    private var content: some View {
        HStack(alignment: .top, spacing: 6) {
            Rectangle()
                .fill(Color.accentColor.opacity(0.7))
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 1) {
                Text(target?.from ?? String(localized: "Ursprüngliche Nachricht"))
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .foregroundStyle(.secondary)
                Text(target?.message ?? String(localized: "Nicht mehr verfügbar"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
    }
}

/// Unified message bubble used in both channel chat and DM conversations.
struct MessageBubbleView: View {
    @Environment(\.appState) private var appState
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.openWindow) private var openWindow

    let message: MessageItem
    let isMine: Bool
    var protocolReady: Bool = true
    var showColorDot: Bool = false
    var showMqttIndicator: Bool = false
    var replyTarget: MessageItem?
    /// Green ring: the message brought a hidden chat back, or a quote jump landed here.
    var isHighlighted: Bool = false
    var onReply: (() -> Void)?
    var onReaction: ((String) -> Void)?
    var onRetry: (() -> Void)?
    /// Tap on the quoted message: jump to the original.
    var onQuoteTap: (() -> Void)?

    @State private var pendingURL: URL?
    @State private var showLinkConfirmation = false
    @State private var showEmojiPicker = false
    @State private var showNodeInfo: NodeInfo?
    @State private var showTraceroute: NodeInfo?
    @State private var showTelemetry: NodeInfo?
    @State private var showNoteEditor = false
    @State private var noteDraft = ""

    private static let pkiHelp = Text("End-to-end encrypted (PKI): only the recipient can read this message")
    private static let channelKeyHelp = Text(
        "Encrypted with the channel key – the sending node had no public key for the peer; anyone holding this channel can read it"
    )
    private static let automatedHelp = Text(
        "Sent automatically – the sender's program states that a bot or script wrote this message, not a person. The statement comes from the sender itself and cannot be verified."
    )
    private static let signedHelp = Text(
        "Signed – your radio verified the signature (XEdDSA) against the sender's public key. The message comes from the node that holds this key."
    )

    var body: some View {
        VStack(alignment: isMine ? .trailing : .leading, spacing: 2) {
            // Header: sender name, optional color dot, optional MQTT indicator, timestamp
            HStack(spacing: 6) {
                if !isMine {
                    if showColorDot,
                       !message.senderColorHex.isEmpty,
                       let color = Color(hex: message.senderColorHex) {
                        Circle().fill(color).frame(width: 8, height: 8)
                    }
                    Text(message.from)
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.secondary)
                }
                if showMqttIndicator && message.isViaMqtt {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .help("Via MQTT")
                }
                Spacer(minLength: 0)
                if mentionsMe {
                    Image(systemName: "at")
                        .font(.caption2.bold())
                        .foregroundStyle(Color.accentColor)
                        .help("Mentions you")
                        .accessibilityLabel("Mentions you")
                }
                if message.isAutomated {
                    Text(verbatim: "🤖")
                        .font(.caption2)
                        .help(Self.automatedHelp)
                }
                if message.isSigned {
                    Text(verbatim: "🔏")
                        .font(.caption2)
                        .help(Self.signedHelp)
                }
                if message.isDirect, let isPki = message.isPki {
                    Text(verbatim: isPki ? "🔒" : "🔓")
                        .font(.caption2)
                        .help(isPki ? Self.pkiHelp : Self.channelKeyHelp)
                }
                Text(message.timeLabel())
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            // Reply context and message body share one bubble.
            VStack(alignment: .leading, spacing: 5) {
                if message.replyToPacketId != nil {
                    ReplyContextView(target: replyTarget, onTap: onQuoteTap)
                }

                HStack(spacing: 4) {
                    if message.hasAlertBell {
                        Image(systemName: "bell.fill")
                            .foregroundStyle(.red)
                            .font(.caption)
                    }
                    if message.isEncrypted {
                        Image(systemName: "lock.fill")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                            .help("Verschlüsselt — Kanalschlüssel (PSK) nicht konfiguriert")
                        Text(encryptedMessageText)
                            .italic()
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .contextMenu { messageContextMenu }
                        if message.canRetryDecrypt && !isMine {
                            Button {
                                coordinator.protocol_.retryDecryption(of: message)
                            } label: {
                                Image(systemName: "key.fill")
                            }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .disabled(!protocolReady)
                            .help("Decrypt now or request the sender's key")
                            .accessibilityLabel("Request key and decrypt")
                        }
                    } else {
                        Text(renderedMessageText)
                            .textSelection(.enabled)
                            .contextMenu { messageContextMenu }
                            .help(mentionHelp)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                message.isEncrypted
                    ? Color.secondary.opacity(0.08)
                    : (isMine ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.12))
            )
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay {
                if isHighlighted {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.green, lineWidth: 2)
                }
            }
            .animation(.easeOut(duration: 0.3), value: isHighlighted)
            .contextMenu { messageContextMenu }
            .popover(isPresented: $showEmojiPicker) {
                EmojiPickerView { emoji in
                    showEmojiPicker = false
                    react(emoji)
                }
            }

            // Reaction pills
            ReactionPillsView(reactions: message.reactionsByEmoji) { nodeId in
                appState.node(forId: nodeId)?.name ?? NodeInfo.placeholderName(for: nodeId)
            }

            if let receptionSummary {
                Label(receptionSummary.text, systemImage: receptionSummary.symbol)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(receptionSummary.color)
                    .help(receptionSummary.help)
                    .accessibilityLabel("Message reception")
                    .accessibilityValue(receptionSummary.text)
            }

            if isMine {
                HStack(spacing: 6) {
                    DeliveryStateLabel(
                        state: message.deliveryState,
                        ackProof: message.ackProof,
                        relayNode: message.relayNode,
                        relayBearer: message.relayBearer
                    )
                    if case .failed = message.deliveryState, let onRetry {
                        Button("Erneut senden", action: onRetry)
                            .buttonStyle(.link)
                            .font(.caption2)
                            .accessibilityLabel("Nachricht erneut senden")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: isMine ? .trailing : .leading)
        .environment(\.openURL, OpenURLAction { url in
            if let nodeId = Mention.nodeId(fromLink: url) {
                if let node = appState.node(forId: nodeId) { showNodeInfo = node }
                return .handled
            }
            pendingURL = url
            showLinkConfirmation = true
            return .handled
        })
        .alert("Link öffnen?", isPresented: $showLinkConfirmation, presenting: pendingURL) { url in
            Button("Öffnen") {
                NSWorkspace.shared.open(url)
            }
            Button("Link kopieren") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
            }
            Button("Abbrechen", role: .cancel) {}
        } message: { url in
            Text(url.absoluteString)
        }
        .alert("Node Note", isPresented: $showNoteEditor) {
            TextField("Note", text: $noteDraft)
            Button("Save") { saveNote() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Store a local note for this message sender.")
        }
        .sheet(item: $showNodeInfo) { node in
            NodeInfoSheet(node: node)
        }
        .sheet(item: $showTraceroute) { node in
            TracerouteSheet(targetNodeId: node.id, targetName: node.name)
        }
        .sheet(item: $showTelemetry) { node in
            TelemetryView(nodeId: node.id, nodeName: node.name)
        }
    }

    @ViewBuilder
    private var messageContextMenu: some View {
        Button {
            copyMessageText()
        } label: {
            Label("Nachricht kopieren", systemImage: "doc.on.doc")
        }

        if message.routablePacketId != nil {
            if onReply != nil || onReaction != nil {
                Divider()
            }
            if let onReply {
                Button {
                    onReply()
                } label: {
                    Label("Antworten", systemImage: "arrowshape.turn.up.left")
                }
            }

            if let onReaction {
                if onReply != nil {
                    Divider()
                }
                ForEach(["👍", "❤️", "😂", "👎"], id: \.self) { emoji in
                    Button(emoji) { react(emoji) }
                }
                Divider()
                Button("More Reactions…") { showEmojiPicker = true }
            }
        }

        if let senderNode {
            Divider()
            if senderNode.id != appState.myNodeInfo?.nodeId {
                Button {
                    coordinator.openDirectMessage(nodeId: senderNode.id, openWindow: openWindow)
                } label: {
                    Label("Send Direct Message", systemImage: "bubble.left")
                }
            }
            Button { showNodeInfo = senderNode } label: {
                Label("Show Node Info", systemImage: "info.circle")
            }
            Button {
                coordinator.router.navigateToNodeOnMap(nodeNum: senderNode.id)
            } label: {
                Label("Show on Map", systemImage: "map")
            }
            .disabled(senderNode.latitude == nil || senderNode.longitude == nil)
            Button(
                senderNode.isFavorite
                    ? String(localized: "Remove Favorite")
                    : String(localized: "Add Favorite")
            ) {
                Task {
                    _ = await coordinator.protocol_.setFavorite(
                        !senderNode.isFavorite,
                        nodeId: senderNode.id
                    )
                }
            }
            Button(
                senderNode.isPinned
                    ? String(localized: "Unpin")
                    : String(localized: "Pin")
            ) {
                senderNode.isPinned.toggle()
                coordinator.coreDataStore.updateNodePinState(
                    nodeId: senderNode.id,
                    isPinned: senderNode.isPinned
                )
            }
            Button("Edit Note…") {
                noteDraft = senderNode.note
                showNoteEditor = true
            }
            Menu("Set Color") {
                ForEach(nodeColorPresets, id: \.hex) { preset in
                    Button(preset.name) {
                        setColor(preset.hex, for: senderNode)
                    }
                }
                Divider()
                Button("Clear Color") { setColor("", for: senderNode) }
            }
            Divider()
            Button("Toggle Position Track") {
                appState.mapPathToggleNodeId = senderNode.id
                coordinator.router.navigateToNodeOnMap(nodeNum: senderNode.id)
            }
            Button("Traceroute…") { showTraceroute = senderNode }
                .disabled(senderNode.id == appState.myNodeInfo?.nodeId)
            Button("Telemetry…") { showTelemetry = senderNode }
        }

        if message.fromId != 0, message.fromId != appState.myNodeInfo?.nodeId {
            if senderNode == nil {
                Divider()
            }
            Menu("Request Info") {
                ForEach(NodeInfoRequestType.allCases) { requestType in
                    Button {
                        Task { await coordinator.protocol_.requestNodeInfo(requestType, from: message.fromId) }
                    } label: {
                        Label(requestType.displayName, systemImage: requestType.systemImage)
                    }
                }
            }
        }
    }

    private var myNodeId: UInt32 { appState.myNodeInfo?.nodeId ?? 0 }

    /// Every reaction goes through here so it lands in the recent reactions.
    private func react(_ emoji: String) {
        SettingsService.shared.noteRecentReaction(emoji)
        onReaction?(emoji)
    }

    private var mentionsMe: Bool {
        !isMine && !message.isEncrypted && Mention.mentions(message.message, nodeId: myNodeId)
    }

    /// Message body with formatting; @mention tokens become "@Name". The node lookup
    /// only happens for texts that contain a token.
    private var renderedMessageText: AttributedString {
        let text = visibleMessageText
        guard text.contains("@!") else { return MessageFormatting.attributed(text) }
        return MessageFormatting.attributed(text, mentionName: appState.mentionName(for:), myNodeId: myNodeId)
    }

    /// Tooltip naming each mentioned node with its id: SwiftUI `Text` has no per-run tooltip.
    private var mentionHelp: Text {
        let tokens = Mention.tokens(in: visibleMessageText)
        guard !tokens.isEmpty else { return Text(verbatim: "") }
        var seen = Set<UInt32>()
        let entries = tokens.compactMap { token -> String? in
            guard seen.insert(token.nodeId).inserted else { return nil }
            let id = String(format: "!%08x", token.nodeId)
            guard let name = appState.mentionName(for: token.nodeId) else { return id }
            return "@\(name) (\(id))"
        }
        return Text("Mentions: \(entries.joined(separator: ", "))")
    }

    private var senderNode: NodeInfo? {
        guard message.fromId != 0 else { return nil }
        return appState.node(forId: message.fromId)
    }

    private var visibleMessageText: String {
        guard message.hasAlertBell else { return message.message }
        var value = message.message.replacingOccurrences(of: "\u{0007}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasPrefix("🔔") {
            value.removeFirst()
            value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value.isEmpty ? String(localized: "Emergency alert") : value
    }

    private var receptionSummary: (text: String, symbol: String, color: Color, help: String)? {
        guard !message.isViaMqtt, let hopCount = message.hopCount else { return nil }
        if hopCount > 0 {
            let text = localizedHopCount(hopCount)
            return (text, "point.3.connected.trianglepath.dotted", .secondary,
                    String(localized: "Relayed message; end-to-end RSSI/SNR is not available"))
        }

        var parts: [String] = []
        if let snr = message.receivedSnr { parts.append(String(format: "SNR %.1f dB", snr)) }
        if let rssi = message.receivedRssi { parts.append("RSSI \(rssi) dBm") }
        guard !parts.isEmpty else { return nil }
        let color: Color
        if let snr = message.receivedSnr {
            color = snr >= 0 ? .green : (snr >= -10 ? .orange : .red)
        } else if let rssi = message.receivedRssi {
            color = rssi >= -90 ? .green : (rssi >= -110 ? .orange : .red)
        } else {
            color = .secondary
        }
        return (parts.joined(separator: " · "), "antenna.radiowaves.left.and.right", color,
                String(localized: "Direct RF reception quality"))
    }

    private var encryptedMessageText: String {
        if !protocolReady {
            return String(localized: "Kanal wird noch geladen…")
        }
        if message.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return String(localized: "Verschlüsselte Nachricht – kein passender Schlüssel verfügbar")
        }
        return message.message
    }

    private func copyMessageText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(visibleMessageText, forType: .string)
    }

    private func setColor(_ colorHex: String, for node: NodeInfo) {
        node.colorHex = colorHex
        SettingsService.shared.setColorHex(colorHex, for: node.id)
        coordinator.coreDataStore.updateNodeCustomization(
            nodeId: node.id,
            colorHex: colorHex,
            note: node.note
        )
    }

    private func saveNote() {
        guard let node = senderNode else { return }
        let note = noteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        node.note = note
        SettingsService.shared.setNote(note, for: node.id)
        coordinator.coreDataStore.updateNodeCustomization(
            nodeId: node.id,
            colorHex: node.colorHex,
            note: note
        )
    }
}
