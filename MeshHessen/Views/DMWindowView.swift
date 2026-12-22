import SwiftUI

/// Floating DM window — one tab per active DM conversation.
struct DMWindowView: View {
    @Environment(\.appState) private var appState
    @Environment(AppCoordinator.self) private var coordinator
    @State private var selectedNodeId: UInt32?
    @State private var messageText = ""
    @State private var settings = SettingsService.shared
    @State private var pendingChatDeletion: UInt32?
    @FocusState private var inputFocused: Bool

    /// Conversations without the hidden ones.
    private var conversations: [DirectMessageConversation] {
        let hidden = settings.hiddenDirectMessagePartners
        return appState.dmConversations.values.filter { hidden[$0.id] == nil }.sorted {
            $0.displayName(in: appState) < $1.displayName(in: appState)
        }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selectedNodeId) {
                ForEach(conversations) { conv in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(conv.displayName(in: appState))
                                    .fontWeight(conv.hasUnread ? .bold : .medium)
                                    .foregroundStyle(conv.hasUnread ? Color.orange : Color.primary)
                                if conv.hasUnread {
                                    Circle()
                                        .fill(Color.orange)
                                        .frame(width: 8, height: 8)
                                }
                            }
                            if let last = conv.messages.last {
                                Text(last.message)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                    }
                    .tag(conv.id)
                    .contextMenu {
                        DirectMessageChatMenu(
                            onHide: {
                                if selectedNodeId == conv.id { selectedNodeId = nil }
                                coordinator.hideDirectMessageChat(conv.id)
                            },
                            onDelete: { pendingChatDeletion = conv.id }
                        )
                    }
                }
            }
            .listStyle(.sidebar)
            .deleteChatConfirmation(partner: $pendingChatDeletion) { nodeId in
                if selectedNodeId == nodeId { selectedNodeId = nil }
                coordinator.deleteDirectMessageChat(nodeId)
            }
            .navigationTitle("Direct Messages")
        } detail: {
            if let nodeId = selectedNodeId,
               !settings.isDirectMessageChatHidden(nodeId),
               let conv = appState.dmConversations[nodeId] {
                DMConversationView(conversation: conv, coordinator: coordinator)
                    .id(conv.id)
            } else {                ContentUnavailableView(
                    "No Conversation Selected",
                    systemImage: "message",
                    description: Text("Select a conversation from the sidebar.")
                )
            }
        }
        .onAppear(perform: consumeTargetNode)
        .onChange(of: appState.dmTargetNodeId) { _, _ in consumeTargetNode() }
        .onChange(of: selectedNodeId) { _, newId in
            markConversationRead(newId)
        }
    }

    /// If a target node was set (e.g. from a context menu), select it and clear the flag.
    private func consumeTargetNode() {
        guard let targetId = appState.dmTargetNodeId else { return }
        appState.dmTargetNodeId = nil
        selectedNodeId = targetId
        markConversationRead(targetId)
    }

    /// Clears the unread flag on the selected conversation.
    private func markConversationRead(_ nodeId: UInt32?) {
        guard let nodeId, let conv = appState.dmConversations[nodeId] else { return }
        conv.hasUnread = false
        // Persist unread state to CoreData
        coordinator.coreDataStore.setConversationUnread(partnerNodeId: nodeId, hasUnread: false)
    }
}

/// One direct-message conversation: history, composer, SOS. Used by the DM window
/// and inline in the Messages tab sidebar.
struct DMConversationView: View {
    let conversation: DirectMessageConversation
    let coordinator: AppCoordinator
    @Environment(\.appState) private var appState
    @State private var messageText = ""
    @State private var showFormatToolbar = false
    @State private var isSending = false
    @State private var isLoadingOlder = false
    @State private var hasMoreHistory = true
    @State private var suppressNextAutoScroll = false
    @State private var showDeleteConfirmation = false
    @State private var deletionScope: MessageHistoryDeletionScope = .all
    @State private var showSOSConfirmation = false
    @State private var kioskState = KioskState.shared
    @State private var replyingTo: MessageItem?
    @State private var mentions = MentionAutocompleteModel()
    @State private var quoteJump = QuoteJumpState()
    @Environment(\.openWindow) private var openWindow
    @FocusState private var inputFocused: Bool

    private var partnerName: String {
        conversation.displayName(in: appState)
    }

    private var canSend: Bool {
        let text = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty
            && TextMessageBudget.fits(text: text, replyId: replyingTo?.packetId ?? 0, authTag: true)
            && !isSending
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Menu {
                    deletionButton("Alle Nachrichten", scope: .all)
                    Divider()
                    deletionButton("Älter als 30 Tage", scope: .olderThanThirtyDays)
                    deletionButton("Älter als 90 Tage", scope: .olderThanNinetyDays)
                    deletionButton("Älter als ein Jahr", scope: .olderThanOneYear)
                } label: {
                    Label("Nachrichten löschen", systemImage: "trash")
                        .font(.caption)
                }
                .menuStyle(.borderlessButton)
                .foregroundStyle(.secondary)
                .disabled(conversation.messages.isEmpty)
                .help("Nachrichtenverlauf dieser Konversation bereinigen")
                .padding(.trailing, 12)
                .padding(.top, 4)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if hasMoreHistory {
                            Button {
                                loadOlderHistory(using: proxy)
                            } label: {
                                if isLoadingOlder {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Label("Ältere Nachrichten laden", systemImage: "clock.arrow.circlepath")
                                }
                            }
                            .buttonStyle(.borderless)
                            .disabled(isLoadingOlder)
                            .frame(maxWidth: .infinity)
                            .padding(.bottom, 4)
                        }

                        ForEach(conversation.messages) { msg in
                            MessageBubbleView(
                                message: msg,
                                isMine: msg.fromId == appState.myNodeInfo?.nodeId,
                                replyTarget: replyTarget(for: msg),
                                isHighlighted: quoteJump.highlightedId == msg.id
                                    || appState.isFreshDirectMessage(msg.id, partner: conversation.id),
                                onReply: msg.routablePacketId == nil ? nil : {
                                    beginReply(to: msg)
                                },
                                onReaction: reactionHandler(for: msg),
                                onRetry: retryHandler(for: msg),
                                onQuoteTap: msg.replyToPacketId == nil ? nil : {
                                    jumpToQuote(of: msg, using: proxy)
                                }
                            )
                            .id(msg.id)
                        }
                    }
                    .padding(12)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: conversation.messages.count) { _, _ in
                    if suppressNextAutoScroll {
                        suppressNextAutoScroll = false
                    } else if let last = conversation.messages.last {
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
                .onAppear { consumeJumpRequest(using: proxy) }
                .onChange(of: appState.messageJumpRequest) { _, _ in consumeJumpRequest(using: proxy) }
            }

            if quoteJump.showsNotFound {
                QuoteNotFoundNotice()
            }

            Divider()

            VStack(spacing: 6) {
                if let replyingTo {
                    ReplyComposerBanner(message: replyingTo) {
                        self.replyingTo = nil
                        inputFocused = true
                    }
                }

                if showFormatToolbar {
                    MessageFormatToolbar(text: $messageText)
                }

                MentionSuggestionList(model: mentions, text: $messageText)

                HStack(spacing: 8) {
                    if !kioskState.isFeatureLocked(.sos) {
                        Button {
                            showSOSConfirmation = true
                        } label: {
                            Text("SOS")
                                .fontWeight(.bold)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.red)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                        .help("Send SOS directly to \(partnerName)")
                        .disabled(!appState.protocolReady || isSending)
                    }

                    MessageFormatToggleButton(isExpanded: $showFormatToolbar)
                    CharacterPaletteButton(focus: $inputFocused)

                    TextField("Message to \(partnerName)…", text: $messageText, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...6)
                        .frame(maxWidth: .infinity)
                        .focused($inputFocused)
                        .mentionAutocomplete(text: $messageText, model: mentions)
                        .onKeyPress(.return, phases: .down) { press in
                            if mentions.acceptSelection(in: &messageText) { return .handled }
                            if press.modifiers.contains(.shift) {
                                messageText += "\n"
                                return .handled
                            }
                            if canSend { sendMessage() }
                            return .handled
                        }

                    Button(action: sendMessage) {
                        Image(systemName: "paperplane.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSend)
                    .keyboardShortcut(.return, modifiers: .command)
                }

                MessageByteCounter(
                    text: messageText.trimmingCharacters(in: .whitespacesAndNewlines),
                    replyId: replyingTo?.packetId ?? 0,
                    authTag: true
                )
            }
            .padding(10)
        }
        .navigationTitle("DM: \(partnerName)")
        .task(id: appState.hasFreshDirectMessages(for: conversation.id)) {
            // Messages that brought a hidden chat back keep their ring for 6 s once shown.
            guard appState.hasFreshDirectMessages(for: conversation.id) else { return }
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            appState.freshDirectMessageIds[conversation.id] = nil
        }
        .onAppear {
            conversation.hasUnread = false
            coordinator.coreDataStore.setConversationUnread(partnerNodeId: conversation.id, hasUnread: false)
        }
        .alert("Nachrichten löschen?", isPresented: $showDeleteConfirmation) {
            Button("Löschen", role: .destructive) {
                replyingTo = nil
                coordinator.clearDirectMessages(for: conversation.id, scope: deletionScope)
            }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text(deletionConfirmationText)
        }
        .confirmationDialog("SOS-Alarm senden?", isPresented: $showSOSConfirmation) {
            Button("SOS senden", role: .destructive) {
                sendSOSAlert()
            }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Der Notruf wird als Direktnachricht an \(partnerName) gesendet. Text im Eingabefeld wird als Zusatztext übernommen.")
        }
    }

    @ViewBuilder
    private func deletionButton(_ title: LocalizedStringKey, scope: MessageHistoryDeletionScope) -> some View {
        Button(title, role: .destructive) {
            deletionScope = scope
            showDeleteConfirmation = true
        }
    }

    private var deletionConfirmationText: String {
        switch deletionScope {
        case .all:
            return String(localized: "Alle Nachrichten in dieser Konversation werden unwiderruflich gelöscht.")
        case .olderThanThirtyDays:
            return String(localized: "Alle Direktnachrichten, die älter als 30 Tage sind, werden gelöscht.")
        case .olderThanNinetyDays:
            return String(localized: "Alle Direktnachrichten, die älter als 90 Tage sind, werden gelöscht.")
        case .olderThanOneYear:
            return String(localized: "Alle Direktnachrichten, die älter als ein Jahr sind, werden gelöscht.")
        }
    }

    private func loadOlderHistory(using proxy: ScrollViewProxy) {
        guard !isLoadingOlder else { return }
        let previousFirstID = conversation.messages.first?.id
        isLoadingOlder = true
        suppressNextAutoScroll = true
        let page = coordinator.loadOlderDirectMessages(for: conversation.id)
        hasMoreHistory = page.hasMore
        isLoadingOlder = false
        if page.messages.isEmpty {
            suppressNextAutoScroll = false
        }
        guard let previousFirstID, !page.messages.isEmpty else { return }
        Task { @MainActor in
            await Task.yield()
            proxy.scrollTo(previousFirstID, anchor: .top)
        }
    }

    private func sendMessage() {
        let text = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        let replyToPacketId = replyingTo?.packetId
        guard !text.isEmpty, TextMessageBudget.fits(text: text, replyId: replyToPacketId ?? 0, authTag: true) else { return }
        messageText = ""
        replyingTo = nil
        isSending = true
        Task {
            await coordinator.sendDirectMessage(
                text,
                toNodeId: conversation.id,
                replyToPacketId: replyToPacketId
            )
            isSending = false
        }
    }

    private func sendSOSAlert() {
        let additionalText = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        let alertText = TextMessageBudget.truncating(AlertBell.text(additionalText), authTag: true)
        messageText = ""
        replyingTo = nil
        isSending = true
        AppLogger.shared.log(
            "[UI] User triggered direct SOS alert to \(String(format: "!%08x", conversation.id))",
            debug: true
        )
        Task {
            await coordinator.sendDirectMessage(alertText, toNodeId: conversation.id)
            isSending = false
        }
    }

    private func beginReply(to message: MessageItem) {
        guard message.routablePacketId != nil else { return }
        replyingTo = message
        inputFocused = true
    }

    private func replyTarget(for message: MessageItem) -> MessageItem? {
        guard let targetPacketId = message.replyToPacketId else { return nil }
        return conversation.messages.first { $0.packetId == targetPacketId }
    }

    // MARK: - Jump to quote

    private func jumpToQuote(of message: MessageItem, using proxy: ScrollViewProxy) {
        guard let replyTo = message.replyToPacketId else { return }
        guard let target = QuoteJump.resolve(
            replyTo: replyTo,
            localMessages: conversation.messages,
            appState: appState
        ) else {
            quoteJump.showNotFound()
            return
        }
        if case .sameList(let id) = target {
            quoteJump.reveal(id, using: proxy)
        } else {
            coordinator.showQuotedMessage(target, openWindow: openWindow)
        }
    }

    private func consumeJumpRequest(using proxy: ScrollViewProxy) {
        guard let id = appState.messageJumpRequest,
              conversation.messages.contains(where: { $0.id == id })
        else { return }
        appState.messageJumpRequest = nil
        quoteJump.reveal(id, using: proxy)
    }

    private func reactionHandler(for message: MessageItem) -> ((String) -> Void)? {
        guard let packetId = message.routablePacketId else { return nil }
        return { emoji in
            Task {
                await coordinator.sendEmojiReaction(
                    emoji,
                    toPacketId: packetId,
                    toNodeId: conversation.id,
                    channelIndex: 0
                )
            }
        }
    }

    private func retryHandler(for message: MessageItem) -> (() -> Void)? {
        guard case .failed = message.deliveryState,
              message.fromId == appState.myNodeInfo?.nodeId else { return nil }
        return {
            Task {
                await coordinator.sendDirectMessage(
                    message.message,
                    toNodeId: conversation.id,
                    replyToPacketId: message.replyToPacketId
                )
            }
        }
    }
}

// MARK: - Display Name

extension DirectMessageConversation {
    /// The partner's current node name, so titles follow renames; falls back to the stored name.
    @MainActor
    func displayName(in appState: AppState) -> String {
        if let name = appState.node(forId: id)?.name, !name.isEmpty {
            return name
        }
        return nodeName
    }
}
