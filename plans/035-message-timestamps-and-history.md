# Plan 035: Messages carry the time the radio heard them, every conversation starts with context, DMs show 🔒/🔓

> **Executor instructions**: Follow this plan step by step. Steps are independent — commit after each. Run every verification command before moving on. If anything in "STOP conditions" occurs, stop and report. When done, update this plan's row in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/Services/MeshtasticProtocolService.swift MeshHessen/Services/MessageNotificationService.swift MeshHessen/Models/MessageItem.swift MeshHessen/AppState.swift MeshHessen/Persistence/MeshCoreDataStore.swift MeshHessen/Views/SharedMessageViews.swift MeshHessen/MeshHessen.xcdatamodeld Tests/MeshHessenTests/TestModelFactory.swift`

## Status

- **Priority**: P2
- **Effort**: M
- **Risk**: LOW–MED (Core Data model version; ordering of the live lists)
- **Depends on**: none. Soft: 031 (owns `PacketTime.heardAt`; step 1 creates it identically if 031 has not run yet); 034 (sets the 🔒 state correctly for outgoing DMs once `add_contact` runs). 039 builds on this plan's model version.
- **Category**: bug
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

1. **Backlog shows the connect time.** The radio holds packets for the app while none is connected and back-dates their `rx_time`. The Mac stamps every message with `Date()` and a pre-formatted `HH:mm:ss` string. After a reconnect the backlog therefore shows the connect time and sorts wrongly. Windows 1.7.3.8 (`MessageTimestampTests`) uses the plausible `rx_time` for display, sorting, the notification guard and the stored time, and shows "Yesterday 08:31" or the date for older messages.
2. **Quiet chats open empty.** Hydration loads only the last 24 h, so a quiet channel or an older DM conversation opens empty until the user clicks "Ältere Nachrichten laden". Windows (`LoadDmNewestPerPartner`) starts every channel with its newest 20 plus the last 24 h, and every DM partner with their newest 20.
3. **No encryption marker.** A DM rides on channel index 0 whether it was PKI- or channel-key-encrypted. Windows marks DMs 🔒 (end-to-end) or 🔓 (channel key, readable by anyone on the channel), keeps the flag in its message DB, and leaves old rows unmarked.

Already done on the Mac:
- Hop count, SNR and RSSI are persisted.
- The DM sidebar lists every partner (from `MHConversationEntity`).
- Loading older history is an explicit button (`ChannelChatView.swift` ~76, `DMWindowView.swift` ~137), so Windows' runaway auto-loader bug (`MessageHistory.ShouldLoadOlder`) cannot happen. Keep the button; do not add scroll-triggered loading.

## Repo facts (read once)

- Target repo: `/Volumes/Dock/code/Private/mesh/MeshHessen`. Tests are in `Tests/MeshHessenTests/`. Baseline `swift test` → 793 tests in 102 suites. UI strings: English in code, German in `MeshHessen/Localizable.xcstrings` (only add keys).
- Windows reference (READ-ONLY) `/Volumes/Dock/code/Private/mesh/mh_windowsclient` @ `bd288d2`:
  - `MeshhessenClient/Services/MeshtasticProtocolService.cs`: `PacketHeardAt` / `PlausibleRxUnix` 5551–5581 (0 or year < 2020 → now; more than 5 min in the future → now); `HandleTextMessage` 2414–2520, where it builds `heardAt` and `IsPki` (~2494–2512); late PKI decrypt sets `IsPki = 1` at 1821.
  - `Models/MessageItem.cs`: `FormatTime` 32–38 (today `HH:mm`, yesterday "Yesterday HH:mm", else `dd.MM. HH:mm`); `InsertByTime` 40–48; `IsPki`, `PkiGlyph`, `PkiTooltip` ~312–375. Sent DMs set `IsPki` from "peer key known" (`MainWindow.xaml.cs` 1782).
  - `MainWindow.Kiosk.cs` ~494–559 (`LoadMessagesFromDbAsync`, `HistoryFloor = 20`); `Services/MessageDbManager.cs` 171–209.
  - Tests: `MessageTimestampTests.cs`; `DmPersistenceTests.cs` (`Pki_flag_survives…`, `Newest_per_partner…`).
  - Strings: `StrTimeYesterday`, `StrDmPkiTooltip`, `StrDmChannelKeyTooltip` in `Resources/Strings.{en,de}.xaml`.
- **Core Data**: the model is at version 5 (`MeshHessen.xcdatamodeld/.xccurrentversion`). Add a new model version (current + 1 at execution time — check `.xccurrentversion`), never edit an existing version. Update `TestModelFactory` (`messageEntity()` ~105–140, and add a `makeVersion<previous>Model()` that removes the new attribute). Lightweight migration is on (`PersistenceController.swift` 12–13). Plan 039 adds `isSigned` and `isAutomated` to the same entity (037 and 038 need no version). Whoever merges second renumbers to the next free number, re-bases on the merged model, and leaves merged versions untouched.

## Current state (excerpts at `6a75d35`)

- `MeshtasticProtocolService.swift` `handleTextMessage` (880–990): `let ts = formatTime()` (894) builds `MessageItem(time: ts, …)`. `createdAt` defaults to `Date()`. Then `let messageDate = MessageNotificationService.messageDate(rxTime: packet.rxTime, now: Date())` (931) is used **only** for notifications.
- The same `formatTime()` stamping happens for the waypoint chat line (~2293), the encrypted placeholder (~1015) and outgoing sends (4235). `formatTime()` (5022) returns `HH:mm:ss` of now.
- `MessageNotificationService.swift` 68–72: `messageDate` rejects values before 2020 but has no future cap.
- `AppState.swift` `appendMessage` (138) and `addOrUpdateDM` (237) **append**. `mergeMessage` (~383) copies `time`.
- `MeshCoreDataStore.swift`:
  - 34: `initialMessageHistoryInterval = 24 h`.
  - `upsertMessage` writes `timeText` (640) and `createdAt` only once.
  - `hydrate` (795) step 4 (~857) fetches `createdAt >= now-24h OR createdAt == nil`.
  - `makeMessage` (967) maps a nil `createdAt` to `.distantPast` and reads `timeText`.
- `SharedMessageViews.swift` 264: `Text(message.time)`.
- Client-side PKI decryption (`MeshtasticProtocolService.swift` 774–795) dispatches `decryptedPacket` with the firmware's `pkiEncrypted`, which is false in that case. Late decryption sets `packet.pkiEncrypted = true` (1265).

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**: the files in the drift check, `MeshHessen/Localizable.xcstrings`, the new `Tests/MeshHessenTests/MessageTimestampTests.swift`, and `PersistenceTests.swift`.

**Out of scope**:
- Node "last heard" stamping (plan 031).
- Scroll-triggered paging.
- Store & Forward timing (039).
- Re-rendering labels at midnight.

## Git workflow

Branch `fix/035-message-timestamps-history`; one conventional commit per step. Do not push.

## Steps

### Step 1: rx_time drives a message's date; the label is derived when shown

1. There must be one plausibility rule. Plan 031 owns it as `enum PacketTime { nonisolated static func heardAt(rxTime: UInt32, now: Date) -> Date }` in `MeshHessen/Models/PacketTime.swift`, with `messageDate` forwarding to it. That rule returns `now` for 0, for times before 2020-01-01, and for times more than 300 s after `now`.
   - If that file exists, use it.
   - If it does not, create it with exactly that name, signature and rule, and make `MessageNotificationService.messageDate(rxTime:now:)` forward to it. 031 will then find it.
2. In `handleTextMessage`, the waypoint line and the encrypted placeholder, pass `createdAt: messageDate` and `time: Self.clockString(messageDate)` (the old `HH:mm:ss`, still written to `timeText` for older builds).
   - `dispatchLateDecrypted` (1256) builds a packet with `rxTime` 0. Set `packet.rxTime` from `entry.receivedAt` there so the fallback path does not stamp "now".
3. Add `MessageItem.timeLabel(now: Date = Date(), calendar: Calendar = .current) -> String`:
   - When `createdAt == .distantPast`, return the stored `time`.
   - Today: `HH:mm`.
   - Yesterday: `"Yesterday \(HH:mm)"` (German "Gestern").
   - Older: numeric date + `HH:mm`.
4. Use `timeLabel` in `SharedMessageViews.swift` 264. Do not change `MeshExport`.
5. Ordered insertion: add `static func insertionIndex(for:in:)`, which scans from the end by `createdAt` (port of `InsertByTime`). Use it for new items in `appendMessage` (`allMessages` and `channelMessages`) and `addOrUpdateDM`. Merges stay in place. The paging cursor (`AppCoordinator.loadOlder*` ~665–700) keeps working because the first element is the oldest again.

**Verify**: add `MessageTimestampTests.swift`:
- Feed three text packets via `onVirtualFromRadioPayload`: `rxTime` 2 h ago (MQTT), yesterday, and 0. Expect `createdAt` within 2 s of the first two and ≈ now for the third.
- A packet 1 h in the future → now.
- `timeLabel` for today, yesterday and 5 days ago, with a fixed calendar and time zone.
- A backlog message older than an existing live message is inserted before it.

### Step 2: Each conversation starts with its newest 20 messages

1. In `MeshCoreDataStore`, add `private let initialMessagesPerConversation = 20`.
2. In `hydrate` step 4, after the 24-h fetch:
   - For every `appState.channels` index, and every partner seen in step 3, that has fewer than 20 messages loaded, fetch the newest 20 of that bucket.
   - Reuse the predicates of `fetchChannelMessagePage` / `fetchDirectMessagePage`, with `before: nil`. Run them on the `viewContext`, or collect the results first and then apply them.
   - Skip keys already in `seenPersistenceKeys`.
   - Apply all messages sorted by `createdAt` through the same `appendMessage` / `addOrUpdateDM` calls (`markUnread: false`).

**Verify**: in `PersistenceTests.swift`, port `Newest_per_partner_lists_every_conversation_and_newest_per_channel_floors_the_history`:
- A DM partner whose only message is 3 days old appears with that message.
- A busy partner with 25 recent messages keeps all of them (the 24-h rule).
- A quiet channel with 30 messages from last week hydrates exactly its newest 20.

### Step 3: 🔒/🔓 marker on DMs, persisted

1. Add `var isPki: Bool? = nil` to `MessageItem`. `nil` means unknown, which covers channel messages, old rows and placeholders.
2. Set it:
   - `handleTextMessage` DMs: `packet.pkiEncrypted`. Leave it nil when `packet.from == myNodeId`: a decoded echo of our own DM must not overwrite the send-time value.
   - Client-side PKI path (774–795): set `decryptedPacket.pkiEncrypted = true` before dispatch.
   - Late decryption (`applyingLateDecryption`): `true`.
   - Outgoing DMs in `sendTextMessage`: `true` when a 32-byte key for `toNodeId` is known (`NodeKeyService.shared.publicKey(for:)` or the node's `publicKey`), else `false`.
   - `mergeMessage`: copy it when the incoming value is non-nil.
3. Core Data:
   - Add a new model version (see Repo facts) with `isPki`: optional Boolean, no default, `usesScalarValueType="NO"`, so that nil means unknown.
   - `upsertMessage` writes it only when non-nil. `makeMessage` reads it.
   - Add `bool("isPki")` to `TestModelFactory.messageEntity()`, and `makeVersion5Model()` (or the actual previous number) without it.
4. Bubble: for `message.isDirect`, show "🔒" with help "End-to-end encrypted (PKI): only the recipient can read this message", or "🔓" with help "Encrypted with the channel key – the sending node had no public key for the peer; anyone holding this channel can read it". Place it in the header next to `timeLabel`. Add the German texts from `Strings.de.xaml`.

**Verify**: in `PersistenceTests.swift`:
- `isPki` true, false and nil survive upsert → `makeMessage`, and a channel message stays nil.
- A store at the previous model version with a message migrates, and the message reads back with `isPki == nil` (copy the `legacyMessageStoreMigration` pattern at ~169–235).
- In `MessageTimestampTests.swift`, a DM packet with `pkiEncrypted = true` yields `isPki == true`, and a broadcast yields nil.

**Verify (all)**: `swift test` → all pass; xcodebuild Debug build succeeds.

## Done criteria

- [ ] `grep -n "Text(message.time)" MeshHessen/Views/SharedMessageViews.swift` → no matches
- [ ] `grep -n "initialMessagesPerConversation" MeshHessen/Persistence/MeshCoreDataStore.swift` → found
- [ ] `.xccurrentversion` names a new version containing `isPki`; versions ≤ 5 are byte-identical to `6a75d35`
- [ ] `swift test` exits 0 with the new tests; xcodebuild Debug build succeeds; `plans/README.md` row updated

## STOP conditions

- The new model version fails lightweight migration in the migration test.
- Ordered insertion breaks an existing test that relies on arrival order. Report which one; do not delete the test.
- `PacketTime.heardAt` exists with a different rule than the one above. Report it rather than keep two rules.

## Maintenance notes

- Labels do not refresh at midnight: "today" becomes "yesterday" only on the next redraw.
- Rows stored before this plan keep their old `createdAt` (receive time). Only new messages follow `rx_time`.
- The 🔓 on an outgoing DM is a best guess ("a key is known"). The radio decides PKI vs channel key. Plan 034's `add_contact` makes the guess right in practice.
