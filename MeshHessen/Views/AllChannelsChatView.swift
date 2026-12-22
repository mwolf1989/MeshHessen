import SwiftUI

/// Combined channel feed with a send-channel picker. Selecting a concrete
/// destination also updates the regular channel selection, matching Windows.
struct AllChannelsChatView: View {
    @Environment(\.appState) private var appState
    @Environment(AppCoordinator.self) private var coordinator
    @State private var kioskState = KioskState.shared
    @State private var sendChannelIndex = 0
    @State private var messageText = ""
    @State private var showFormatToolbar = false
    @State private var isSending = false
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

    private var messages: [MessageItem] {
        if isSearchActive { return searchResults }
        return appState.allMessages.sorted { $0.createdAt < $1.createdAt }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                MessageSearchField(text: $searchText, isSearching: isSearching)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if isSearchActive, !isSearching, messages.isEmpty {
                            ContentUnavailableView.search(text: normalizedSearchText)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 36)
                        }

                        ForEach(messages) { message in
                            VStack(alignment: .leading, spacing: 3) {
                                Label(
                                    channelDisplayName(for: message),
                                    systemImage: "number"
                                )
                                .font(.caption2.bold())
                                .foregroundStyle(.tint)

                                MessageBubbleView(
                                    message: message,
                                    isMine: message.fromId == appState.myNodeInfo?.nodeId,
                                    protocolReady: appState.protocolReady,
                                    showColorDot: true,
                                    showMqttIndicator: true,
                                    replyTarget: replyTarget(for: message),
                                    isHighlighted: quoteJump.highlightedId == message.id,
                                    onReply: !message.hasKnownChannel
                                        || message.routablePacketId == nil ? nil : {
                                        sendChannelIndex = message.channelIndex
                                        replyingTo = message
                                        inputFocused = true
                                    },
                                    onReaction: reactionHandler(for: message),
                                    onRetry: retryHandler(for: message),
                                    onQuoteTap: message.replyToPacketId == nil ? nil : {
                                        jumpToQuote(of: message, using: proxy)
                                    }
                                )
                            }
                            .id(message.id)
                        }
                    }
                    .padding(12)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: messages.count) { _, _ in
                    guard !isSearchActive else { return }
                    if let last = messages.last {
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
                    }
                }

                if showFormatToolbar {
                    MessageFormatToolbar(text: $messageText)
                }

                MentionSuggestionList(model: mentions, text: $messageText)

                HStack(spacing: 8) {
                    Picker("Send on", selection: $sendChannelIndex) {
                        ForEach(appState.channels) { channel in
                            Text(channel.displayName).tag(channel.id)
                        }
                    }
                    .frame(width: 180)

                    if !kioskState.isFeatureLocked(.sos) {
                        Button("SOS") { showSOSConfirmation = true }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                            .disabled(!appState.protocolReady || isSending)
                    }

                    MessageFormatToggleButton(isExpanded: $showFormatToolbar)
                    CharacterPaletteButton(focus: $inputFocused)

                    TextField("Message…", text: $messageText, axis: .vertical)
                        .lineLimit(1...6)
                        .focused($inputFocused)
                        .mentionAutocomplete(text: $messageText, model: mentions)
                        .onKeyPress(.return, phases: .down) { press in
                            if mentions.acceptSelection(in: &messageText) { return .handled }
                            if press.modifiers.contains(.shift) {
                                messageText += "\n"
                                return .handled
                            }
                            if canSend { send() }
                            return .handled
                        }

                    Button("Send", systemImage: "paperplane.fill", action: send)
                        .buttonStyle(.borderedProminent)
                        .disabled(!canSend)
                        .keyboardShortcut(.return, modifiers: .command)
                }

                MessageByteCounter(
                    text: trimmedMessage,
                    replyId: replyingTo?.packetId ?? 0,
                    authTag: usesAuthTag
                )
            }
            .padding(10)
        }
        .onAppear {
            appState.isAllChannelsFeedVisible = true
            if appState.channels.contains(where: { $0.id == appState.selectedChannelIndex }) {
                sendChannelIndex = appState.selectedChannelIndex
            } else {
                sendChannelIndex = appState.channels.first?.id ?? 0
            }
            for channelIndex in Array(appState.channelUnreadCounts.keys) {
                appState.clearChannelUnread(channelIndex)
            }
        }
        .onDisappear { appState.isAllChannelsFeedVisible = false }
        .onChange(of: sendChannelIndex) { _, newValue in
            appState.selectedChannelIndex = newValue
        }
        .task(id: normalizedSearchText) {
            await runSearch()
        }
        .confirmationDialog("SOS-Alarm senden?", isPresented: $showSOSConfirmation) {
            Button("SOS senden", role: .destructive) { sendSOS() }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Der Notruf wird auf dem ausgewählten Sendekanal übertragen.")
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
            let results = await coordinator.searchChannelMessages(query, scope: .allChannels)
            try Task.checkCancellation()
            searchResults = results
            isSearching = false
        } catch is CancellationError {
            return
        } catch {
            isSearching = false
            AppLogger.shared.log("[History] All-channel search failed: \(error.localizedDescription)")
        }
    }

    private var trimmedMessage: String {
        messageText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var usesAuthTag: Bool { appState.channelUsesAead(sendChannelIndex) }

    private var canSend: Bool {
        !trimmedMessage.isEmpty
            && TextMessageBudget.fits(text: trimmedMessage, replyId: replyingTo?.packetId ?? 0, authTag: usesAuthTag)
            && !isSending
            && appState.protocolReady
    }

    private func channelDisplayName(for message: MessageItem) -> String {
        if message.isUnknownChannel {
            return message.channelName
        }
        if let channel = appState.channels.first(where: { $0.id == message.channelIndex }),
           !channel.name.isEmpty {
            return channel.name
        }
        return message.channelName.isEmpty
            ? String(localized: "Channel \(message.channelIndex)")
            : message.channelName
    }

    private func send() {
        let text = trimmedMessage
        let replyPacketID = replyingTo?.packetId
        guard !text.isEmpty,
              TextMessageBudget.fits(text: text, replyId: replyPacketID ?? 0, authTag: usesAuthTag)
        else { return }
        messageText = ""
        replyingTo = nil
        isSending = true
        Task {
            await coordinator.sendMessage(
                text,
                toChannelIndex: sendChannelIndex,
                replyToPacketId: replyPacketID
            )
            isSending = false
        }
    }

    private func sendSOS() {
        let extra = trimmedMessage
        let text = TextMessageBudget.truncating(AlertBell.text(extra), authTag: usesAuthTag)
        messageText = ""
        replyingTo = nil
        isSending = true
        Task {
            await coordinator.sendMessage(text, toChannelIndex: sendChannelIndex)
            isSending = false
        }
    }

    private func replyTarget(for message: MessageItem) -> MessageItem? {
        guard message.hasKnownChannel,
              let packetID = message.replyToPacketId
        else {
            return nil
        }
        return messages.first {
            $0.channelIndex == message.channelIndex && $0.packetId == packetID
        }
    }

    // MARK: - Jump to quote

    private func jumpToQuote(of message: MessageItem, using proxy: ScrollViewProxy) {
        guard let replyTo = message.replyToPacketId else { return }
        let sameChannel = appState.allMessages.filter {
            $0.hasKnownChannel == message.hasKnownChannel && $0.channelIndex == message.channelIndex
        }
        guard let target = QuoteJump.resolve(replyTo: replyTo, localMessages: sameChannel, appState: appState) else {
            quoteJump.showNotFound()
            return
        }
        switch target {
        case .sameList(let id), .channel(_, let id), .allChannels(let id):
            // Every channel message is in this feed.
            reveal(id, using: proxy)
        case .directMessage:
            coordinator.showQuotedMessage(target, openWindow: openWindow)
        }
    }

    private func consumeJumpRequest(using proxy: ScrollViewProxy) {
        guard let id = appState.messageJumpRequest,
              appState.allMessages.contains(where: { $0.id == id })
        else { return }
        appState.messageJumpRequest = nil
        reveal(id, using: proxy)
    }

    private func reveal(_ id: UUID, using proxy: ScrollViewProxy) {
        if isSearchActive { searchText = "" }
        quoteJump.reveal(id, using: proxy)
    }

    private func reactionHandler(for message: MessageItem) -> ((String) -> Void)? {
        guard message.hasKnownChannel,
              let packetID = message.routablePacketId
        else {
            return nil
        }
        return { emoji in
            Task {
                await coordinator.sendEmojiReaction(
                    emoji,
                    toPacketId: packetID,
                    toNodeId: UInt32.max,
                    channelIndex: message.channelIndex
                )
            }
        }
    }

    private func retryHandler(for message: MessageItem) -> (() -> Void)? {
        guard message.hasKnownChannel,
              case .failed = message.deliveryState,
              message.fromId == appState.myNodeInfo?.nodeId
        else { return nil }
        return {
            Task {
                await coordinator.sendMessage(
                    message.message,
                    toChannelIndex: message.channelIndex,
                    replyToPacketId: message.replyToPacketId
                )
            }
        }
    }
}
