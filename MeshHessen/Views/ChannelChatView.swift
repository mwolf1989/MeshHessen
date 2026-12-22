import SwiftUI

/// Per-channel chat message list with send bar and SOS button.
struct ChannelChatView: View {
    @Environment(\.appState) private var appState
    @Environment(AppCoordinator.self) private var coordinator
    @State private var kioskState = KioskState.shared

    let channelIndex: Int
    @State private var messageText = ""
    @State private var showFormatToolbar = false
    @State private var isSending = false
    @State private var isLoadingOlder = false
    @State private var hasMoreHistory = true
    @State private var suppressNextAutoScroll = false
    @State private var showDeleteConfirmation = false
    @State private var deletionScope: MessageHistoryDeletionScope = .all
    @State private var showSOSConfirmation = false
    @State private var replyingTo: MessageItem?
    @State private var searchText = ""
    @State private var searchResults: [MessageItem] = []
    @State private var isSearching = false
    @State private var mentions = MentionAutocompleteModel()
    @State private var quoteJump = QuoteJumpState()
    @Environment(\.openWindow) private var openWindow
    @FocusState private var inputFocused: Bool

    private var normalizedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearchActive: Bool { !normalizedSearchText.isEmpty }

    private var usesAuthTag: Bool { appState.channelUsesAead(channelIndex) }

    private var canSend: Bool {
        let text = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty
            && TextMessageBudget.fits(text: text, replyId: replyingTo?.packetId ?? 0, authTag: usesAuthTag)
            && !isSending
    }

    private var messages: [MessageItem] {
        if isSearchActive { return searchResults }
        return channelList
    }

    /// The channel's loaded messages, whatever the search shows.
    private var channelList: [MessageItem] {
        (appState.channelMessages[channelIndex] ?? []).filter {
            $0.hasKnownChannel && $0.channelIndex == channelIndex
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                MessageSearchField(text: $searchText, isSearching: isSearching)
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
                .disabled(messages.isEmpty)
                .help("Nachrichtenverlauf dieses Kanals bereinigen")
                .padding(.trailing, 12)
                .padding(.top, 4)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if isSearchActive, !isSearching, messages.isEmpty {
                            ContentUnavailableView.search(text: normalizedSearchText)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 36)
                        }

                        if hasMoreHistory && !isSearchActive {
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

                        ForEach(messages) { msg in
                            MessageBubbleView(
                                message: msg,
                                isMine: msg.fromId == appState.myNodeInfo?.nodeId,
                                protocolReady: appState.protocolReady,
                                showColorDot: true,
                                showMqttIndicator: true,
                                replyTarget: replyTarget(for: msg),
                                isHighlighted: quoteJump.highlightedId == msg.id,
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
                .onChange(of: messages.count) { _, _ in
                    guard !isSearchActive else { return }
                    if suppressNextAutoScroll {
                        suppressNextAutoScroll = false
                    } else if let last = messages.last {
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
                        .help("Send SOS broadcast on this channel")
                        .disabled(!appState.protocolReady || isSending)
                    }

                    MessageFormatToggleButton(isExpanded: $showFormatToolbar)
                    CharacterPaletteButton(focus: $inputFocused)

                    TextField("Message…", text: $messageText, axis: .vertical)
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
                    authTag: usesAuthTag
                )
            }
            .padding(10)
        }
        .onAppear {
            appState.clearChannelUnread(channelIndex)
            appState.selectedChannelIndex = channelIndex
        }
        .onChange(of: channelIndex) { _, new in
            replyingTo = nil
            hasMoreHistory = true
            searchText = ""
            searchResults = []
            appState.clearChannelUnread(new)
        }
        .task(id: MessageSearchTaskKey(query: normalizedSearchText, channelIndex: channelIndex)) {
            await runSearch()
        }
        .alert("Nachrichten löschen?", isPresented: $showDeleteConfirmation) {
            Button("Löschen", role: .destructive) {
                replyingTo = nil
                coordinator.clearChannelMessages(channelIndex, scope: deletionScope)
            }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text(deletionConfirmationText)
        }
        .confirmationDialog("SOS-Alarm senden?", isPresented: $showSOSConfirmation) {
            Button("SOS senden", role: .destructive) {
                AppLogger.shared.log("[UI] User triggered SOS alert on channel \(channelIndex)", debug: true)
                sendSOSAlert()
            }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Der Notruf wird auf Kanal \(channelIndex) gesendet. Text im Eingabefeld wird als Zusatztext übernommen.")
        }
    }

    private func runSearch() async {
        let query = normalizedSearchText
        guard !query.isEmpty else {
            searchResults = []
            isSearching = false
            return
        }

        isSearching = true
        do {
            try await Task.sleep(for: .milliseconds(250))
            let results = await coordinator.searchChannelMessages(
                query,
                scope: .channel(channelIndex)
            )
            try Task.checkCancellation()
            searchResults = results
            isSearching = false
        } catch is CancellationError {
            return
        } catch {
            isSearching = false
            AppLogger.shared.log("[History] Channel search failed: \(error.localizedDescription)")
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
            return String(localized: "Alle Nachrichten in diesem Kanal werden unwiderruflich gelöscht.")
        case .olderThanThirtyDays:
            return String(localized: "Alle Nachrichten dieses Kanals, die älter als 30 Tage sind, werden gelöscht.")
        case .olderThanNinetyDays:
            return String(localized: "Alle Nachrichten dieses Kanals, die älter als 90 Tage sind, werden gelöscht.")
        case .olderThanOneYear:
            return String(localized: "Alle Nachrichten dieses Kanals, die älter als ein Jahr sind, werden gelöscht.")
        }
    }

    private func loadOlderHistory(using proxy: ScrollViewProxy) {
        guard !isLoadingOlder else { return }
        let previousFirstID = messages.first?.id
        isLoadingOlder = true
        suppressNextAutoScroll = true
        let page = coordinator.loadOlderChannelMessages(channelIndex)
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
        guard !text.isEmpty,
              TextMessageBudget.fits(text: text, replyId: replyToPacketId ?? 0, authTag: usesAuthTag)
        else { return }
        messageText = ""
        replyingTo = nil
        isSending = true
        AppLogger.shared.log("[UI] Sending message to channel \(channelIndex): \(text.prefix(50))\(text.count > 50 ? "..." : "")", debug: SettingsService.shared.debugMessages)
        Task {
            await coordinator.sendMessage(
                text,
                toChannelIndex: channelIndex,
                replyToPacketId: replyToPacketId
            )
            isSending = false
        }
    }

    private func sendSOSAlert() {
        let additionalText = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        let alertText = TextMessageBudget.truncating(AlertBell.text(additionalText), authTag: usesAuthTag)
        messageText = ""
        replyingTo = nil
        isSending = true
        Task {
            await coordinator.sendMessage(alertText, toChannelIndex: channelIndex)
            isSending = false
        }
    }

    private func beginReply(to message: MessageItem) {
        guard message.hasKnownChannel, message.routablePacketId != nil else { return }
        replyingTo = message
        inputFocused = true
    }

    private func replyTarget(for message: MessageItem) -> MessageItem? {
        guard message.hasKnownChannel,
              let targetPacketId = message.replyToPacketId
        else {
            return nil
        }
        return messages.first { $0.packetId == targetPacketId }
    }

    // MARK: - Jump to quote

    private func jumpToQuote(of message: MessageItem, using proxy: ScrollViewProxy) {
        guard let replyTo = message.replyToPacketId else { return }
        guard let target = QuoteJump.resolve(replyTo: replyTo, localMessages: channelList, appState: appState) else {
            quoteJump.showNotFound()
            return
        }
        if case .sameList(let id) = target {
            reveal(id, using: proxy)
        } else {
            coordinator.showQuotedMessage(target, openWindow: openWindow)
        }
    }

    private func consumeJumpRequest(using proxy: ScrollViewProxy) {
        guard let id = appState.messageJumpRequest, channelList.contains(where: { $0.id == id }) else { return }
        appState.messageJumpRequest = nil
        reveal(id, using: proxy)
    }

    private func reveal(_ id: UUID, using proxy: ScrollViewProxy) {
        if isSearchActive { searchText = "" }
        quoteJump.reveal(id, using: proxy)
    }

    private func reactionHandler(for message: MessageItem) -> ((String) -> Void)? {
        guard message.hasKnownChannel,
              let packetId = message.routablePacketId
        else {
            return nil
        }
        return { emoji in
            Task {
                await coordinator.sendEmojiReaction(
                    emoji,
                    toPacketId: packetId,
                    toNodeId: 0xFFFFFFFF,
                    channelIndex: channelIndex
                )
            }
        }
    }

    private func retryHandler(for message: MessageItem) -> (() -> Void)? {
        guard message.hasKnownChannel,
              case .failed = message.deliveryState,
              message.fromId == appState.myNodeInfo?.nodeId else { return nil }
        return {
            Task {
                await coordinator.sendMessage(
                    message.message,
                    toChannelIndex: channelIndex,
                    replyToPacketId: message.replyToPacketId
                )
            }
        }
    }
}

private struct MessageSearchTaskKey: Hashable {
    let query: String
    let channelIndex: Int
}
