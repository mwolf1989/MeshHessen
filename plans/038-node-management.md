# Plan 038: Node management — remove from NodeDB, ignore node, manual key verification 🔐

> **Executor instructions**: Follow this plan step by step and commit after each step. Run every verification command before moving on. If anything in "STOP conditions" happens, stop and report. When done, update this plan's row in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/Services/MeshtasticProtocolService.swift MeshHessen/Models/NodeInfo.swift MeshHessen/AppState.swift MeshHessen/AppCoordinator.swift MeshHessen/MeshHessenApp.swift MeshHessen/Persistence/MeshCoreDataStore.swift MeshHessen/Views/NodeListView.swift MeshHessen/Views/NodesTabView.swift MeshHessen/Views/NodeInfoSheet.swift MeshHessen/Views/MainView.swift MeshHessen/Views/MapView.swift MeshHessen/Views/VectorMeshMapView.swift`

## Status

- **Priority**: P2
- **Effort**: L (two S items, one M–L item)
- **Risk**: MED. Steps 2–3 send admin messages to the own radio. Steps 4–5 run a two-party handshake that has not been tried on hardware.
- **Depends on**: nothing hard. Every admin and ClientNotification field needed is already in the 2.8.2 `Generated/`. Soft dependencies: 030 (`ClientNotification.type`, only for the "licensed mode" step), 036 (notice interceptor), 037 (delete the `node_identity` row), 040 (persists the "Show ignored" filter).
- **Category**: direction
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

Windows 1.7.4 has three node context actions the Mac lacks: delete a node from the radio's NodeDB (#103), ignore it as the Android app does (#104), and verify its key manually with the firmware's KeyVerificationModule. On the Mac, a dead or spamming node stays in the radio and in the list. Key-verification notices are only logged, and the device's "verified" and "ignored" flags are dropped on import.

## Repo facts (read once)

- Reference (READ-ONLY) `/Volumes/Dock/code/Private/mesh/mh_windowsclient` @ `bd288d2`:
  - `Services/MeshtasticProtocolService.cs`: `RemoveNodeFromDeviceAsync` / `SetNodeIgnoredAsync` 4811–4842; flag import 3085–3087, merged from device snapshots only 3311–3318; text from ignored nodes dropped before the reaction branch 2427–2437; ClientNotification routing (`RouteKeyVerification` first, else generic notice) 1393–1404.
  - Key verification: `Services/MeshtasticProtocolService.KeyVerification.cs` (121 lines: event mapping, three admin senders, client-side code); `Models/KeyVerification.cs` (119 lines: `KeyVerificationCode`); `KeyVerificationWindow.cs` (341 lines: phase machine, 60 s per phase, 6 s number check, close sends `DoNotVerify`); `MainWindow.KeyVerification.cs` (73 lines: one dialog at a time, incoming step opens it with remote id 0, accept marks the node by id or by a long name only one node has).
  - `MainWindow.NodeList.cs`: filter `!IsIgnored || own` 141–143; ignore/delete handlers and `RemoveNodeFromUi` 285–326. `Models/NodeInfo.cs` 79–80: 🔐 when verified, else 🔑.
  - Tests: `MeshhessenClient.Tests/NodeIgnoreRemoveTests.cs` (82 lines); `KeyVerificationWindowTests.cs` 60–190; `Fw284FollowupTests.cs` 240–380 (hash byte order, code vector `"01oo 24PO"`, notice text, number parsing, notice→step mapping).
  - Strings: `Resources/Strings.en.xaml` / `.de.xaml` 724–749 (`StrKv*`) and 1614–1643 (`StrNodeIgnore*`, `StrNodeDelete*`, `StrNodeFilterShowIgnored`); reuse the wording for English keys and German translations. Mac icons: `nosign` for 🚫, `trash` for 🗑, `checkmark.shield.fill` for 🔐.
- Mac 2.8.2 protos: `admin.pb.swift`: `removeByNodenum` 431, `setIgnoredNode` 522, `removeIgnoredNode` 532, `keyVerification` 614, and `Meshtastic_KeyVerificationAdmin` 1495 with `.initiateVerification`, `.provideSecurityNumber`, `.doVerify`, `.doNotVerify`; `mesh.pb.swift`: `NodeInfo.isIgnored` 3655, `isKeyManuallyVerified` 3664, `ClientNotification.keyVerification*` 4616–4661, `verificationCharacters` 4713; missing: `ClientNotification.type` / `NotificationType` (grep count 0).
- **No Core Data change.** Windows stores neither flag; the device owns both, as it owns `isFavorite`, which the Mac does not store either. Both are refreshed from every NodeDB snapshot. Removal reuses the existing `isInNodeDatabase` column.
- **Testing limits**: no test captures sent packets, because there is no fake transport and `ensureSessionKey` (MPS 4716) waits 4 s. Test pure `nonisolated static` builders instead (pattern: `makeAdminMeshPacket` 4743). Feed frames through `onVirtualFromRadioPayload` (harness: `NodeStatusTests.swift` 132–170).
- `Localizable.xcstrings`: only add keys. Always run the xcodebuild check: new files that use the protobuf API need `import SwiftProtobuf` (`MemberImportVisibility`).

## Current state (excerpts at `6a75d35`)

1. `MeshtasticProtocolService.swift`: `handleNodeInfo` (1764–1820) copies `node.isFavorite = info.isFavorite` (1788), but neither new flag; `setFavorite(_:nodeId:)` (4314–4329) is the local-admin pattern to follow: `ensureSessionKey`, `admin.sessionPasskey`, `sendAdminMessage`, and change `appState` only on success; the `.clientNotification` case (679–681) logs and calls `onClientNotification`. `AppCoordinator` 113–115 forwards the text to the OTA handler; `handleTextMessage` (880), `applyLateDecryptedText` (1287) and `handleEncryptedPacket` (993, placeholder + NodeInfo request) have no ignore check.
2. `AppState.upsertNode` (425–476) copies NodeDB-only flags in `if refreshNodeDatabaseFlags { … }` (457–462). There is no per-node removal, only `resetNodeDatabaseMirror` (573) and `resetAll`.
3. `MeshCoreDataStore`: `resetNodeDatabaseMirror()` (348–373) sets `isInNodeDatabase = false` on all rows; `hydrate` (795–820) skips those rows; `upsertNode` (491) sets the flag back to `true`.
4. Node menus, none with remove/ignore/verify: `NodesTabView.nodeContextMenu` (334–403), shared by table and tile; `NodeListView` inline `.contextMenu` (43–107); `MapView.showNodeMenu` 1490–1555: `Kind` 1878–1896, dispatch 1582–1600, closures 1008, host 105–118; `VectorMeshMapView` 696–745: `Kind` 983–1000, dispatch 780–800, closure 36.
5. Filters are `@State`: `NodeListView` 10–29 (menu 136–147) and `NodesTabView` 12–31 (menu 256–270). The tile key icon is `lock.shield.fill` (`NodesTabView` 520). `NodeInfoSheet` 223–239 shows the key.

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass (baseline 793) |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**:
- The drift-check files.
- New files: `Models/KeyVerification.swift`, `Services/KeyVerificationCode.swift`, `Services/KeyVerificationSession.swift`, `Views/KeyVerificationView.swift`.
- `Localizable.xcstrings`.
- New tests `Tests/MeshHessenTests/NodeIgnoreRemoveTests.swift` and `KeyVerificationTests.swift`.

**Out of scope**:
- Remote-admin variants.
- Persisting the filter (040).
- Hiding ignored nodes on the map (Windows hides them in the list only).
- `isMuted`.
- Deleting telemetry, messages or `NodeKeyService` keys on removal (Windows keeps them).

## Git workflow

Branch `feat/038-node-management`; one conventional commit per step. Do not push.

## Steps

### Step 1: Flags and admin builders

- `NodeInfo`: add `var isIgnored = false` and `var isKeyManuallyVerified = false`. Add `func passesIgnoredFilter(showIgnored: Bool) -> Bool { showIgnored || !isIgnored || isOwnNode }` (the hook for 040).
- Copy both flags in `handleNodeInfo` and in the `refreshNodeDatabaseFlags` branch of `upsertNode`.
- Outside that branch, set `existing.isKeyManuallyVerified = false` when a non-empty incoming `publicKey` differs from the stored one. The device drops the flag together with the old key.
- Add `nonisolated static func nodeManagementAdmin(_ action: NodeManagementAction, nodeId:, sessionPasskey:) -> Meshtastic_AdminMessage` with actions `.remove`, `.ignore`, `.unignore`.

**Verify** (`NodeIgnoreRemoveTests.swift`):
- `ignoredAndVerifiedFlagsComeFromNodeDB`: a myInfo + NodeInfo frame sets both flags; a later `nodeinfoApp` User packet does not reset them.
- `keyChangeClearsVerified`.
- `adminBuildersSetTheRightOneofField`: node id and passkey are set.
- `ignoredFilterKeepsOwnNode`.

### Step 2: Remove from NodeDB

- `removeNodeFromDevice(_ nodeId:) async -> Bool` refuses `0` and `myNodeId`, then follows the `setFavorite` pattern. Only on success: call `appState.removeNode(nodeId)` (new); call `coreDataStore.hideNodeFromNodeDatabaseMirror(nodeId:)` (new: a per-node `resetNodeDatabaseMirror` that keeps color, note and pin); if 037 has landed, delete the node's `node_identity` row (Windows `DeleteNodeIdentity`).
- Confirmation: `AppCoordinator.pendingNodeRemoval: NodeInfo?` drives one `.confirmationDialog` in `MainView` with the `StrNodeDeleteConfirm` text. Confirming calls `coordinator.removeNode(_:)`, which reports the result in `appState.protocolStatusMessage`.

**Verify**:
- `hideSingleNodeFromMirror` (style of `PersistenceTests` 460–490): the hidden row is not hydrated, the other rows are, and a later `upsertNode` shows it again.
- `appStateRemoveNode`.

### Step 3: Ignore / unignore, text drop, filter

- `setNodeIgnored(_:nodeId:) async -> Bool` refuses the own node and sets `node.isIgnored` only on success. Status text: `StrNodeIgnored` / `StrNodeUnignored`.
- Guard: if `appState?.node(forId: packet.from)?.isIgnored == true && packet.from != myNodeId`, log `[MSG] dropped: … is ignored` and return. Add it in three places: top of `handleTextMessage`, before the emoji branch (reactions are dropped too); top of `applyLateDecryptedText`; in `handleEncryptedPacket`, before the placeholder and the NodeInfo request.
- Marker: a `nosign` icon (help `StrNodeIgnoredTip`) next to the name in the table Name column (120), the tile `header` (491) and the `NodeListView` row.
- Filter, in both list views: `@State private var showIgnored = false` with a "Show ignored" toggle. Add `&& node.passesIgnoredFilter(showIgnored: showIgnored)` to `sortedNodes`, and add `showIgnored` to `hasAdvancedFilter`.

**Verify**: `textFromIgnoredNodeIsDropped`: a decoded text from an ignored node leaves `channelMessages` and `dmConversations` unchanged; the same packet from another node is stored.

### Step 4: Key verification core (no UI)

- `Models/KeyVerification.swift`: `enum KeyVerificationStep { numberInform, numberRequest, final, unavailable }` and `struct KeyVerificationEvent`.
- `Services/KeyVerificationCode.swift`: exact port of `KeyVerificationCode`, using CryptoKit `SHA256` and little-endian integers.
- `MeshtasticProtocolService`: `nonisolated static func keyVerificationEvent(from:)`, a port of `ToKeyVerificationEvent`. Compile the `.unavailable` branch only if `ClientNotification.type` exists (030); otherwise leave a `// 030:` note; `var onKeyVerificationStep`, called in `.clientNotification` **before** the unchanged `onClientNotification` (the OTA handler needs every text); `nonisolated static func isDeviceNoticeHandledByKeyVerification(_:)`: true for any event other than `.unavailable`. If 036 has landed, set it as `deviceNotices.interceptor`; senders `startKeyVerification(remote:)`, `provideSecurityNumber(nonce:number:)`, `finishKeyVerification(nonce:accept:)`: messages from a static `keyVerificationAdmin(...)`, sent with the `setFavorite` pattern; `computeOutgoingVerificationCode(remote:nonce:number:)`. Own key: `ownSecurityPublicKey ?? NodeKeyService.shared.publicKey(for: myNodeId)`. Remote key: the node's `publicKey`, else from `NodeKeyService`.
- `Services/KeyVerificationSession.swift`: an `@Observable @MainActor final class` that ports the window's phase machine. Phases: requesting, enterNumber, checking, showNumber, compare, done, failed. It talks to the radio through an injected `KeyVerificationDriver` and ignores events with a foreign nonce. A `Task.sleep` timer calls `deadlineElapsed()`. In checking, the deadline goes back to enterNumber with `StrKvNumberWrong`. It exposes `isFinished` and `onVerified(remoteId, remoteName)`. `cancelIfOpen()` sends the reject from an unstructured `Task { }`, never from a view `.task` (014 learning: cancelled tasks skip sleeps).

**Verify** (`KeyVerificationTests.swift`):
- Ported `Fw284FollowupTests` fixtures: hash vs. a hand-built LE image; `"01oo 24PO"` (byte 4 skipped); `IsCode`, `FromNoticeText`, `FormatNumber`/`parseNumber` with the bad inputs; notice mapping: the initiator's text is not trusted, and `verificationCharacters` wins.
- Ported `KeyVerificationWindowTests` scenarios, with a recording fake driver: started here; an empty number is not sent; started by the other side, then rejected; close cancels with the nonce; a missing code still offers accept/reject.
- Deadlines: checking → enterNumber; requesting → failed.

### Step 5: Key verification UI and markers

- `AppCoordinator`: `var keyVerification: KeyVerificationSession?` and `var keyVerificationWindowRequest = 0`; `startKeyVerification(for:)` needs `appState.protocolReady` (else `StrKvNotConnected`) and is not offered for the own node. If a session is still open, it only bumps the request. Wire `onKeyVerificationStep`. With no open session and a step other than `.unavailable`: create a responder session (remote id 0, the device's long name), bump the request, and call `NSApp.requestUserAttention(.informationalRequest)` if the app is inactive; `onVerified` marks `isKeyManuallyVerified` by id, or by a long name that only one node has.
- `MeshHessenApp`: add `Window("Verify Key", id: "key-verification")` with the DM window's environment (103–115). The main scene opens it on `.onChange(of: coordinator.keyVerificationWindowRequest)`.
- `KeyVerificationView` follows `KeyVerificationWindow.Render()`: lead text, a big monospaced number or code, a "000 000" field, progress, hint; buttons Continue / Codes match / Codes differ / Cancel–Close; `.onDisappear { coordinator.keyVerification?.cancelIfOpen() }`.
- Menus: add "Verify Key…" to both list menus (not for the own node).
- Markers: the tile shows `checkmark.shield.fill` (help "Key manually verified") instead of `lock.shield.fill` when verified. `NodeInfoSheet` shows "(verified)" after the key.

**Verify**: `swift build`; xcodebuild Debug.

### Step 6: Map menus

- Both map `NSMenu`s get `Kind.nodeManagement(UInt32, NodeManagementMenuAction)` (remove / toggleIgnore / verifyKey). Titles follow the node's state; the items are hidden for the own node.
- Both representables get one closure, `onNodeManagement`. The `MapView` host implements it with the same coordinator methods as the lists.

**Verify (all)**: `swift test` all pass; xcodebuild Debug succeeds.

## Done criteria

- [ ] `grep -n "removeByNodenum\|setIgnoredNode\|keyVerification =" MeshHessen/Services/MeshtasticProtocolService.swift` shows the builders.
- [ ] `grep -rn "passesIgnoredFilter" MeshHessen/Views` matches in both list views.
- [ ] No new `.xcdatamodel`.
- [ ] `swift test` exits 0; xcodebuild Debug succeeds; README row updated.

## STOP conditions

- The CryptoKit `Hash1` does not reproduce the hand-built LE-image digest.
- The radio refuses these local admin messages despite the session passkey. Report it; do not add retries.
- The `Window` scene cannot be opened from the coordinator signal, or `.onDisappear` does not fire on close. Report this and propose a sheet on `MainView` instead.

## Maintenance notes

- Not tested on hardware. Before release, someone must test with two radios (one without a display): both roles, a wrong number, the 60 s expiry, and close-to-abort.
- After an app restart, ignored nodes are visible until the NodeDB arrives. Favourites behave the same way.
- Merge overlaps: 036 (`.clientNotification`), 039 (tile/table key icons 🔏), 040 (filter menus, `sortedNodes`), 041 (the same node menus). 042 reads `NodeInfo.isIgnored` for mention suggestions.
