# Plan 042: Chat UX — @-mentions, emoji picker in the composer, hide/delete chat, jump to quote

> **Executor instructions**: Follow this plan step by step. Steps are independent — commit after each. Run every verification command before moving on. If anything in "STOP conditions" occurs, stop and report. When done, update this plan's row in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/Views/SharedMessageViews.swift MeshHessen/Views/MessagesSidebarView.swift MeshHessen/Views/ChannelChatView.swift MeshHessen/Views/AllChannelsChatView.swift MeshHessen/Views/DMWindowView.swift MeshHessen/Views/MessageFormatToolbar.swift MeshHessen/Models/MeshEnums.swift MeshHessen/Models/MessageFormatting.swift MeshHessen/Services/MessageNotificationService.swift MeshHessen/Services/MeshtasticProtocolService.swift MeshHessen/Services/SettingsService.swift MeshHessen/Persistence/MeshCoreDataStore.swift MeshHessen/AppState.swift MeshHessen/AppCoordinator.swift`

## Status

- **Priority**: P3
- **Effort**: L (four M items)
- **Risk**: LOW–MED (step 3 drops gated incoming DMs on purpose; everything else is UI)
- **Depends on**: none hard. Soft: **035** (rx_time stamping / history loading — if it landed, re-check `handleTextMessage` and the history pager before steps 3–4); **038** (if `NodeInfo.isIgnored` exists, skip ignored nodes in mention candidates).
- **Category**: direction
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

Windows 1.7.3.x–1.7.4 added four chat features the Mac lacks: @-mentions in the cross-app wire format (#93), an emoji picker in the composer that also replaces the fixed reaction grid (#92/#94), "Hide chat"/"Delete chat" in the DM sidebar (PR #110), and click-on-quote to jump to the original (#89). Mentions from Android/Windows currently show up on the Mac as raw `@!ffccee11`.

## Repo facts (read once)

- Target repo `/Volumes/Dock/code/Private/mesh/MeshHessen`, baseline `swift test` → 793 tests / 102 suites. Folder-synced Xcode groups: new Swift files need no `project.pbxproj` edit. UI strings English in code + German in `MeshHessen/Localizable.xcstrings` (only add keys).
- Windows reference (READ-ONLY) `/Volumes/Dock/code/Private/mesh/mh_windowsclient` @ `bd288d2`:
  - Mentions: `MeshhessenClient/Models/Mention.cs` (whole file: `Token` regex `@(![0-9a-fA-F]{8})(?![0-9a-fA-F])`, `Format`, `TryParseId`, `MentionsNode`, `TokenAtCaret`, `Candidates` max 8, newest first, never self); composer popup `MainWindow.Compose.cs` 28–120 (`UpdateMentionPopup`, `HandleMentionKey`, `AcceptMention` inserts token + space); detection + toast title `MainWindow.xaml.cs` 2733–2751 (`StrMentionedYou`); rendering `Converters/MessageDocumentConverter.cs` 154–205 (`BuildMention`: "@Name", own node highlighted, id tooltip; name resolver skips placeholder names, `MainWindow.xaml.cs` 3114–3118). Tests `MeshhessenClient.Tests/MentionTests.cs` — port all cases.
  - Emoji: `Helpers/EmojiPickerPopup.cs` 1–160 (catalogue + search + 32 quick + 24 recents, used by composer and tap-back), `Helpers/EmojiPalette.cs` 14–21, tests `EmojiCatalogTests.cs`.
  - Hide/delete: `MainWindow.xaml.cs` 68 (`DmFreshHighlightDuration` = 6 s), 872–942 (`ShouldShowDmSidebar`, `NoteUnhiddenMessage`, fade, `UnhideDmSidebar`), 2757–2783 (gate on live DMs: rx_time ≤ 0 and not in DB → "now"), 3878–3930 (`DmContext_HideChat_Click`, `DmContext_DeleteChat_Click`: delete also sets the hide gate), `MainWindow.Kiosk.cs` 700–711 (history restore never unhides), `Services/SettingsService.cs` 51 + 212–222 (`HiddenDm_<hex>=<unix>`).
  - Jump to quote: `MainWindow.xaml.cs` 6730–6762 (`ReplyQuote_Click`: lookup by id, open DM / other channel, scroll + select, else `StrReplyOriginNotLoaded`), `DirectMessagesWindow.xaml.cs` 363–376.
- Composers are three copies of the same `TextField(axis: .vertical)` (no caret/selection API on macOS 14 — `MessageFormatToolbar` already appends at the end for that reason). DMs open only via `coordinator.openDirectMessage(nodeId:openWindow:)`; sidebar selection via `appState.messagesSidebarRequest`.

## Current state (excerpts at `6a75d35`)

1. `Models/MeshEnums.swift` 298–317: `enum EmojiReaction { static let allEmojis: [String] = [ "👍", "👎", … 32 … ]; columns = 8; rows = 4 }`. `Views/SharedMessageViews.swift` 93–117 `EmojiPickerView` renders that 4×8 grid; bubble menu 410–418 offers `["👍","❤️","😂","👎"]` + "More Reactions…" → popover (318–323).
2. `SharedMessageViews.swift` 189–216 `private struct ReplyContextView` — no tap action; `MessageBubbleView` (218+) gets `replyTarget` resolved locally: `ChannelChatView.swift` 328–335, `AllChannelsChatView.swift` 245–254, `DMWindowView.swift` 352–355 (same conversation only → otherwise "Nicht mehr verfügbar"). Lists use `ScrollViewReader` + `.id(msg.id)`. `AppState.findMessageByPacketId(_:context:)` (277–293) searches everywhere.
3. Message body: `Text(MessageFormatting.attributed(visibleMessageText))` (`SharedMessageViews.swift` 304); `MessageFormatting.attributed/plainText` (`Models/MessageFormatting.swift` 26–45). No mention handling anywhere (`grep -rn mention MeshHessen` → nothing).
4. `Views/MessagesSidebarView.swift` 70–79: `ForEach(conversations) { DirectMessageRow(…) .badge(…) .tag(.directMessage(conversation.id)) }` — no `.contextMenu`. `validated(_:)` (154–163) falls back to `.allChannels` when a conversation disappears.
5. Incoming DMs: `MeshtasticProtocolService.handleTextMessage` (880–978; DM branch 936–968 → `appState?.addOrUpdateDM`, `coreDataStore?.upsertMessage`, `MessageLogger`, `MessageNotificationService.shared.handleIncoming`); encrypted placeholder route `.directMessageToUs` (1052–1071). History restore `MeshCoreDataStore` ~893 calls `addOrUpdateDM(…, markUnread: false)`. `AppCoordinator.clearDirectMessages(for:scope:)` (736–760) deletes Core Data + legacy logs but keeps the `dmConversations` entry.
6. `MessageNotificationService.summary(for:)` (76–88) builds "Sender · Conversation"; body via `MessageFormatting.plainText`.

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**: files in the drift check; new `MeshHessen/Models/Mention.swift`, `MeshHessen/Models/HiddenChatPolicy.swift`, `MeshHessen/Views/MentionAutocomplete.swift`; `Localizable.xcstrings`; new tests `Tests/MeshHessenTests/MentionTests.swift`, `HiddenChatTests.swift`, `QuoteJumpTests.swift`; extend `MessageNotificationTests.swift`.

**Out of scope**: a bundled emoji catalogue with names (see step 2 decision), hide/delete for channels (Windows offers it for DMs only), persisting the "mentions me" flag (computed), Core Data schema changes (none needed), coloured emoji rendering (macOS renders colour emoji natively).

## Git workflow

Branch `feat/042-chat-ux`; one conventional commit per step (`feat(chat): …`). Do not push.

## Steps

### Step 1: @-mentions
- `Models/Mention.swift`: `enum Mention` porting `Mention.cs` 1:1 — `format(_ nodeId:) -> "@!%08x"`, `parseId`, `mentions(_ text:, nodeId:)` (same regex, case-insensitive, trailing boundary), `tokenAtEnd(_ text:) -> (start: String.Index, query: Substring)?` (the Windows `TokenAtCaret` with caret = end of text, because `TextField` exposes no caret), `candidates(_ nodes:, query:, myNodeId:, max: 8)` sorted by `lastHeard` desc, excluding self and id 0 (and `isIgnored` if plan 038 landed).
- Rendering: add `MessageFormatting.attributed(_:mentionName:myNodeId:)` that replaces each token outside code/link runs with "@Name" (`mentionName` returns nil for placeholder names → keep "@!ffccee11"), `.font(.body.bold())`, accent colour; own node additionally `backgroundColor` accent at 0.2. Give each mention run `.link = URL("meshhessen-node://!ffccee11")` and handle that scheme in the bubble's existing `OpenURLAction` (`SharedMessageViews.swift` ~352) by opening `NodeInfoSheet` instead of the link confirmation. SwiftUI `Text` has no per-run tooltip: put `.help("Mentions: @Name (!ffccee11), …")` on the body text instead and note the deviation. `plainText` gets the same name substitution (notifications).
- Marker + notification: in `MessageBubbleView`, when `!isMine && Mention.mentions(message.message, nodeId: myId)`, show an "at" SF Symbol badge in the header. Add `mentionsMe: Bool` to `MessageNotificationEvent`; `summary(for:)` uses title "\(sender) mentioned you" (German "\(sender) hat dich erwähnt") when the last event mentions us. Set it in both `handleIncoming` call sites of `handleTextMessage`.
- Composer: `Views/MentionAutocomplete.swift` — a `ViewModifier` `.mentionAutocomplete(text: Binding<String>)` that reads `appState`, shows a suggestion list (short name, long name, `!id`) **inline above the input row** (not a `.popover`: it would take key focus from the field), and handles `.onKeyPress` ↑/↓/Tab/Return/Escape while visible. Accept replaces the token with `Mention.format(id) + " "`. Apply it to the three `TextField`s (`ChannelChatView` ~171, `AllChannelsChatView` ~119, `DMWindowView` ~214); their existing `.onKeyPress(.return)` must yield to the list while it is visible (check a shared `isActive` state first).

**Verify**: `MentionTests.swift` porting every `MentionTests.cs` case (wire token, boundary/case table, token at end incl. `mail@host` → nil, candidates by short/long-word/id prefix, never self); plus `attributed` renders "@Name" and keeps the raw token for unknown ids; `MessageNotificationTests`: mention title. `swift test`.

### Step 2: Emoji picker — decision and implementation
**Recommendation: use the system Character Viewer for the composer, keep a small custom popover for reactions.** The Character Viewer (`NSApp.orderFrontCharacterPalette(nil)`) already provides the full current Unicode catalogue with categories, search, recents and favourites in the user's language, inserts **at the caret** (which our `TextField` cannot do itself) and needs no bundled data to maintain. It cannot return a value to a callback, so it cannot drive tap-back reactions.
- Composer: add a 😀 button to the composer row of all three chat views (next to `MessageFormatToggleButton`) that sets `inputFocused = true` and then calls `NSApp.orderFrontCharacterPalette(nil)` on the next run-loop turn. Help text "Emoji & Symbols (⌃⌘Space)".
- Reactions: rework `EmojiPickerView` into sections "Recent" (up to 24, persisted in `SettingsService.recentReactionEmojis: [String]`, most recent first) and "Quick reactions" (the existing 32 from `EmojiReaction.allEmojis`), plus an "Other…" field: a one-line `TextField` with a button that opens the Character Viewer into it; submit accepts exactly one grapheme for which `EmojiReaction.isSingleEmoji(_:)` holds (≥1 scalar with `properties.isEmojiPresentation`, or an `isEmoji` scalar followed by U+FE0F / ZWJ sequence). Every picked reaction calls `SettingsService.noteRecentReaction(_:)`. The four inline menu reactions stay.

**Verify**: tests in `MentionTests.swift`'s sibling `EmojiReactionTests` (new file is fine): `isSingleEmoji` true for 👍, ❤️, 🫡, 👨‍👩‍👧, 🇩🇪; false for "a", "👍👍", "", "1"; recents de-duplicate, cap at 24, newest first (use `SettingsService(defaults:)` with a UUID suite).

### Step 3: Hide / delete chat in the sidebar
- `SettingsService.hiddenDirectMessagePartners: [UInt32: Date]` (UserDefaults dictionary, key hex node id → `timeIntervalSince1970`) with `hideDirectMessageChat(_:at:)` / `unhideDirectMessageChat(_:)`.
- `Models/HiddenChatPolicy.swift`: pure `static func decide(hiddenAt: Date?, rxTime: UInt32, alreadyStored: Bool, now: Date) -> Decision` (`.show`, `.unhide`, `.drop`) porting Windows 2757–2770 + 878–890: not hidden → `.show`; plausible `rxTime` (≥ 2020-01-01, reuse `MessageNotificationService.messageDate`) after `hiddenAt` → `.unhide`; plausible and not after → `.drop`; missing rx_time → `alreadyStored ? .drop : .unhide`.
- `MeshCoreDataStore.containsMessage(persistenceKey:) -> Bool` (fetch count, no schema change).
- In `handleTextMessage`'s DM branch (incoming only, `packet.from != myNodeId`) and the `.directMessageToUs` placeholder route, call the policy **before** `addOrUpdateDM`; `.drop` → return without storing/notifying (as Windows); `.unhide` → `unhideDirectMessageChat` and record the message id in `appState.freshMessageIds` (new `Set<UUID>`). History restore never unhides.
- Sidebar: filter `conversations` by the hidden map; add `.contextMenu` to `DirectMessageRow`: "Hide Chat" (sets `hiddenAt = now`; if selected, `selection = .allChannels`) and "Delete Chat…" with a `confirmationDialog` ("Deletes the conversation on this Mac only. The node keeps its copy.") → new `AppCoordinator.deleteDirectMessageChat(_:)` = `clearDirectMessages(for:, scope: .all)` + `appState.dmConversations[id] = nil` + `dmUnreadCounts[id] = nil` + hide gate `hiddenAt = now` (Windows 3925).
- `coordinator.openDirectMessage` unhides. When a conversation with fresh ids is selected, `MessageBubbleView` draws a green 2 pt ring (`isHighlighted` parameter) and a `Task` clears that partner's fresh ids after 6 s.

**Verify**: `HiddenChatTests.swift` — the policy table (not hidden; newer rx; older rx; missing rx stored/unstored), settings round-trip, `deleteDirectMessageChat` removes the conversation and sets the gate (in-memory store via `TestModelFactory`). `swift test`.

### Step 4: Jump to the quoted message
- Make `ReplyContextView` tappable (`onTap` closure, pointing-hand cursor, `.help("Jump to the quoted message")`); add `onQuoteTap: (() -> Void)?` to `MessageBubbleView`.
- Pure resolver `QuoteJump.resolve(replyTo:in context:appState:) -> Target?` (`.sameList(UUID)`, `.channel(Int, UUID)`, `.directMessage(UInt32, UUID)`): local list first, then `appState.findMessageByPacketId(_:)` without context.
- `appState.messageJumpRequest: UUID?`. Same list: `proxy.scrollTo(id, anchor: .center)` and highlight 2 s (reuse step 3's `isHighlighted`). Other list: set the request, then `messagesSidebarRequest = .channel(i)` or `coordinator.openDirectMessage`; each chat view consumes the request in `.onAppear` and `.onChange(of: appState.messageJumpRequest)`.
- Not found → transient caption under the list for 4 s: "The quoted message is not loaded. Load older messages and try again."

**Verify**: `QuoteJumpTests.swift` — same channel, other channel, DM, not found. `swift test`; xcodebuild Debug build.

## Done criteria

- [ ] `grep -rn "orderFrontCharacterPalette" MeshHessen/Views` → composer button present; `grep -n "contextMenu" MeshHessen/Views/MessagesSidebarView.swift` → match
- [ ] `swift test` passes with the new suites; xcodebuild Debug build succeeds
- [ ] Only in-scope files changed; German strings added; `plans/README.md` row updated

## STOP conditions

- `.onKeyPress` on the vertical `TextField` does not receive ↑/↓/Tab while the field is focused (verify in the app); report instead of building an `NSTextView` wrapper.
- `NSApp.orderFrontCharacterPalette` does not insert into the SwiftUI field in the running app — report; do not bundle an emoji catalogue without the maintainer.
- Plan 035 has changed `handleTextMessage`'s DM branch so that rx_time is no longer available at the gate.

## Maintenance notes

- Mentions are wire-compatible with Android/Windows (`@!xxxxxxxx`, meshtastic/design#21); never send names.
- The mention id is shown only in the bubble's tooltip (SwiftUI cannot attach tooltips to text runs); clicking a mention opens the node info.
- The Character Viewer search follows the system language, not English as on Windows — accepted.
- Hidden-chat state is device-independent (keyed by node number only); plan 037's node-number migration may want to move entries.
