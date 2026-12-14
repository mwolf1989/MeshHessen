# Plan 037: Node identity — remembered names/hardware/role, and history that follows a node to its new number (firmware 2.8 CRC32)

> **Executor instructions**: Follow this plan step by step. Steps build on each other — commit after each. Run every verification command before moving on. If anything in "STOP conditions" occurs, stop and report. When done, update this plan's row in `plans/README.md`. Run this plan with a mid-tier model or better and have the diff reviewed before merge (it rewrites stored data).
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/Services/MeshtasticProtocolService.swift MeshHessen/Services/TelemetryDatabaseService.swift MeshHessen/Services/NodeKeyService.swift MeshHessen/Persistence/MeshCoreDataStore.swift MeshHessen/AppState.swift MeshHessen/AppCoordinator.swift MeshHessen/Services/SettingsService.swift MeshHessen/Services/TelemetryDashboardStore.swift MeshHessen/Services/TelemetryPollingService.swift MeshHessen/Services/WaypointPersistenceService.swift MeshHessen/Services/MessageLogger.swift`

## Status

- **Priority**: P2
- **Effort**: L
- **Risk**: MED–HIGH (re-keys rows in telemetry.db, Core Data, the key CSV and UserDefaults; a wrong match would move one node's history onto another)
- **Depends on**: 031 (names are only taken from a real user; `PacketTime`). Soft: 036 (device-notice surface for the "node renumbered" info), 038 (its "remove from NodeDB" must also delete the `node_identity` row added here).
- **Category**: direction
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

Since firmware 2.8 a node's number is `crc32(public key)`. The 2.7 → 2.8 upgrade, a factory reset or a new key gives every node a new number, and the Mac files everything under the number: DM history, telemetry, colour, note, station name, pin, dashboards, polling plan. An upgraded node shows up as a stranger and its history is orphaned. Windows 1.7.4 (`CHANGELOG.md` line 31) recognises the move and re-files everything; Windows 1.7.3.6 (line 105) also remembers names/hardware/role so a NodeDB row without user is named again.

## Repo facts (read once)

- Mac: Core Data stores node names (`MHNodeEntity.shortName/longName/displayName`, unique `nodeNum`) but not hardware, role or key; public keys live in `node_keys.csv` (`NodeKeyService`). Hydration (`MeshCoreDataStore.hydrate`, 795) runs **after** the handshake (`AppCoordinator.loadMessageHistory`, ~766, called from the connect task ~987). `NodeInfo.id` is a `let`, so a node cannot be re-keyed in place. `myNodeId` is reset to 0 in `initialize()` (MPS 285). `MapZIPArchive.swift` 360 already uses `zlib.crc32`.
- Windows reference (READ-ONLY, `bd288d2`), port the behaviour from:
  - `MeshhessenClient/Models/NodeIdentityRules.cs` (all, 75 lines: CRC, `IsCanonical`, `IsRenumbering`, `IsUsableKey`, `IsUsableDeviceId`, `MoveNodeSetting`).
  - `MeshhessenClient/Services/MeshtasticProtocolService.Identity.cs` (`AdmitIdentity` 50–89, `NoteOwnIdentity` 91–128, `MigrateNodeIdentity` 131–186, `CarryOverNodeState_NoLock` 189–226); call sites `MeshtasticProtocolService.cs` 1313–1318 (my_info), 3014 and 3172 (gates).
  - `MeshhessenClient/Services/TelemetryDatabaseService.cs`: tables `node_identity`/`node_renumber` 180–203; `UpsertNodeIdentities` 359–397, `GetNodeIdentities` 400–418; `MigrateNodeId` 2545–2615, `GetRetiredNodes` 2618, `UnretireNode`, `Get/SetDeviceNodeNum` 2652–2680 (meta key `device_node:<hex>`).
  - Identity store use: `MeshtasticProtocolService.cs` 610–640 (backfill after init), 3090–3100, 3328–3352 (`IdentityOf`, `ApplyStoredIdentity`, `RememberIdentity`).
  - UI side: `MeshhessenClient/MainWindow.Identity.cs` (message DBs, polling, dashboards, per-node settings, open conversations, notice); `Services/NodeKeyService.cs` 235–260 (`FindNodesByKey`, `Rename`); `Services/MessageDatabaseService.cs` 174 `RemapNode`; `Services/TelemetryPollingService.cs` 124; `Models/DashboardModels.cs` 86 `RemapNodeInJson`.
  - Tests: `MeshhessenClient.Tests/NodeRenumberTests.cs` (16 facts, 87–388) and `NodeIdentityTests.cs` 177–250.

## Current state (excerpts at `6a75d35`)

1. `MeshtasticProtocolService.swift` 653: `case .myInfo(let info): myNodeId = info.myNodeNum; …` — `info.deviceID` (`Generated/mesh.pb.swift` 3739) is ignored.
2. `handleNodeInfoPacket` (1724) and `handleNodeInfo` (1764) call `makeNodeInfo(from:num:)` (4932), which immediately calls `NodeKeyService.shared.checkAndUpdate(...)` — a key showing up under a new number is just a "new entry".
3. Per-node data keyed by number: telemetry.db tables (`TelemetryDatabaseService.swift` 179–430: 11 `*_telemetry`/`packet_rx`/`node_positions`/`request_echo` by `node_id`; `telemetry_samples` with unique `(node_id, timestamp, variant, metric)`; `traceroute_hops` `source_node_id/dest_node_id/node_id`; `rf_links` PK `(observer, neighbor, source)`; `rf_link_obs`; `node_status` PK `node_id`); Core Data `MHNodeEntity.nodeNum`, `MHMessageEntity.fromId/toId/partnerNodeId`, `MHConversationEntity.partnerNodeId` (unique); UserDefaults `nodeColor_%08x`, `nodeNote_%08x`, `nodeStationName…` (`SettingsService` 1041–1086); dashboards (`TelemetryDashboardStore`, widget `nodeIds`, zone keys `"<nodeID>:metric:…"` under `telemetryAlarmZones.v2`); polling plan file (`TelemetryPollingService`); waypoints file (`MeshWaypoint.sourceNodeId/lockedTo`); legacy DM logs `DM_<8hex>_<name>.log` (`MessageLogger.discoverDMLogFiles`, read as a fallback in `loadMessageHistory`).

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**: files in the drift check, new `MeshHessen/Models/NodeIdentityRules.swift`, `Localizable.xcstrings`, new tests `Tests/MeshHessenTests/NodeIdentityStoreTests.swift` and `NodeRenumberTests.swift`, `TestModelFactory.swift` only if a helper is needed.

**Out of scope**: a Core Data model version (not needed: identity and renumber tables go into telemetry.db, keys stay in the CSV); link memory (plan 040 — it only has to read the re-keyed tables); the Windows `DeleteOwnPacketRx` cleanup (the Mac never filed own packets); DM-window UI beyond following the selection.

## Git workflow

Branch `feat/037-node-identity`; one conventional commit per step. Do not push.

## Steps

### Step 1: Identity store (names, hardware, role)
Add `node_identity (node_id PK, short_name, long_name, hw_model, role, timestamp)` to telemetry.db — **not** in `telemetryTableNames` (clear/retention must not drop it, like `node_status`; check `TelemetryDashboardParityTests` table-count test stays green). Port `upsertNodeIdentities` (skip rows without any name; empty hw/role keep the stored value) and `nodeIdentities() -> [UInt32: NodeIdentity]`. In MPS keep a session cache loaded in `initialize()`. Remember the identity whenever a real user arrives (live: one write; during the handshake: one transaction after `configComplete`). When a NodeDB row or the node map holds a placeholder name, apply the stored identity (names; hw/role only where empty) — on arrival and once more after the handshake. Also restore `NodeInfo.publicKey` from `NodeKeyService.publicKey(for:)` when a row has no key.

**Verify**: port `NodeIdentityTests` 177–250 — identity survives a new service instance (new `TelemetryDatabaseService` on the same file); a stored identity does not override a newer real user; rows without names are skipped, hardware kept.

### Step 2: Rules
`NodeIdentityRules` (enum, `nonisolated static`): `crc32(_ data: Data) -> UInt32` via `zlib.crc32` (`import zlib`), `canonicalNodeNum`, `isUsableKey` (32 bytes, not all zero), `isCanonical`, `isRenumbering(presented:stored:publicKey:)`, `isUsableDeviceId` (≥ 4 bytes, not all equal).

**Verify**: `"123456789"` → `0xCBF43926`, empty → 0; the five assertions of Windows `A_move_needs_the_same_key_and_the_key_derived_number`; device-id filler cases.

### Step 3: Re-filing primitives (no wiring yet)
- telemetry.db: `node_renumber (old_id PK, new_id, key, timestamp)` (outside `telemetryTableNames`); `migrateNodeId(old:new:keyBase64:) -> Int` in **one** transaction on the write queue (wait for it): plain `UPDATE … SET node_id` for the node_id tables; `telemetry_samples` → `UPDATE OR IGNORE` then `DELETE … WHERE node_id = old`; `traceroute_hops` three columns; `rf_link_obs` two; `rf_links` and `node_status`/`node_identity` exactly as Windows 2575–2594 (fresher row wins, drop self-links); chain update + insert + `DELETE WHERE old_id = new`. Plus `retiredNodes()`, `unretireNode(_:)`, `deviceNodeNum(_ hex:)`, `setDeviceNodeNum(_:_:)` (meta table).
- `NodeKeyService`: `nodeIds(withKey: Data, excluding: UInt32) -> [UInt32]`, `rename(from:to:)` (keep an existing entry of the new number), `remove(_:)`.
- `MeshCoreDataStore.remapNode(from:to:)` with `performAndWait`: node row — if the new number has none, change `nodeNum`/`nodeId`; otherwise fill the new row's empty names/colour/note/position from the old one, OR `isPinned`, delete the old; messages `fromId/toId/partnerNodeId`; conversation — merge into an existing new one (newer `updatedAt`, OR `hasUnread`) or re-key. Race guard: every `upsertNode` runs async on its own background context, so a write for the old number queued before the move could recreate the ghost row afterwards. Take `nodeDatabaseMutationLock` for the remap and make `upsertNode` skip numbers in a `retiredNodeNumbers` set the store holds (fed from step 4); refresh `viewContext` (`refreshAllObjects`, as `resetNodeDatabaseMirror` does) at the end.
- `SettingsService.moveNodeSettings(from:to:)` (colour, note, station name; never overwrite the new number's value); `TelemetryDashboardStore.remapNode` (widget `nodeIds`, drop old zone-state keys); `TelemetryPollingService.remapNode` (dedupe); `WaypointPersistenceService` remap of `sourceNodeId/lockedTo`; `MessageLogger.remapDirectMessageLogs(from:to:)` renames `DM_<old>_*` so the log fallback cannot resurrect a ghost conversation.
- `AppState.remapNode(from:to:name:isOwn:)`: build the new-number `NodeInfo` from the old (or carry over into an existing one, Windows `CarryOverNodeState_NoLock`), remove the old; rewrite `fromId/toId` in `allMessages`/`channelMessages`; move `dmConversations`/`dmUnreadCounts`; retarget `messagesSidebarRequest` and the DM-window selection if they point at the old number.

**Verify**: port `Telemetry_db_keeps_the_newer_row_where_both_numbers_have_one`, `A_chain_of_moves_points_at_the_newest_number`, `Messages_follow_the_node_in_the_message_database` (Core Data in-memory), `Key_store_finds_and_renames_entries`, `Dashboards_follow_the_node`, `Node_settings_move_without_overwriting_what_the_new_number_has` (`SettingsService(defaults:)` with a UUID suite).

### Step 4: Recognise moves and wire them
- MPS `admitIdentity(nodeNum:publicKey:name:) -> Bool` at the top of `handleNodeInfo` and `handleNodeInfoPacket`, **before** `makeNodeInfo` (it calls `checkAndUpdate`). Retired number: drop when not our own and (no usable key or the moved key); otherwise unretire. Then for every `NodeKeyService` id with the same key (except our own number) where `isRenumbering` holds → `migrateNodeIdentity(old:new:keyBase64:name:isOwn:byKey: true)`.
- `.myInfo`: `let previous = myNodeId` before assigning; `noteOwnIdentity(previous:current:deviceId:)` — a second my_info with another number in the session, or `deviceNodeNum(hex) != current` (and ≠ previous) → migrate with `byKey: false` (key entry removed, not renamed); then store `setDeviceNodeNum`.
- `migrateNodeIdentity` order: MPS caches (identity cache, `remoteSessionPasskeys`, `pendingPositions`, last good channel) → `migrateNodeId` → key store → retired map → a single `onNodeRenumbered` callback that `AppCoordinator` handles on the main actor: Core Data remap (synchronous, so a move during the handshake is filed before `loadMessageHistory` hydrates), settings, dashboards, polling, waypoints, DM logs, `AppState.remapNode`, and — if the old node was a device favourite and the new one is not — queue `protocol_.setFavorite(true, nodeId: new)` (not for the own node) and send it only once `appState.protocolReady` is true (a device write triggered by a passive packet must not run mid-handshake; Windows only moves a local setting, the Mac keeps favourites on the device). Log `[Identity] node renumbered: !old → !new (name), …`; show an info notice through plan 036's surface if it exists, else log only. Strings: "Node renumbered" / "%@ moved from %@ to %@ (firmware 2.8 key-based number). Its history moved along." + German.

**Verify**: with the `makeHarness`/`ingest` pattern of `UnknownTelemetrySenderProtocolTests.swift`, port `A_node_reappearing_under_its_key_derived_number_takes_its_history_along`, `The_retired_number_does_not_come_back_until_another_key_uses_it`, `A_number_that_only_copies_a_key_moves_nothing`, `A_nodeinfo_packet_under_the_key_derived_number_moves_the_node_too`, `Both_rows_present_fold_into_the_new_one`, `Own_node_moving_within_a_session_is_followed`, `Own_device_is_followed_by_its_device_id_across_connections`.

**Verify (all)**: `swift test` → all pass; xcodebuild Debug build succeeds.

## Done criteria

- [ ] `grep -n "node_identity\|node_renumber" MeshHessen/Services/TelemetryDatabaseService.swift` shows both tables and neither is in `telemetryTableNames`
- [ ] All 16 Windows `NodeRenumberTests` facts have a Swift counterpart (list them in the commit message of step 4)
- [ ] `swift test` exits 0; xcodebuild Debug build succeeds; only in-scope files changed; `plans/README.md` row updated

## STOP conditions

- `import zlib` is unavailable to the app target (it works in `MapZIPArchive.swift` — if that changed, STOP rather than hand-rolling a second CRC).
- Core Data refuses the re-key because of the `nodeNum` / `partnerNodeId` uniqueness constraints in a way the merge rule above cannot handle.
- A real device shows a number change that is **not** the key CRC (would mean the rule is wrong for some firmware) — report it.

## Maintenance notes

- Security rule: a move needs the same key **and** `new == crc32(key)`; never relax it — otherwise any node could pull another node's history by broadcasting its public key.
- Plan 038's "remove from NodeDB" must also delete the node's `node_identity` row, or the name comes back.
- Plan 040 reads link memory from the re-keyed tables; after a move it must reload its evidence (Windows sets `_linkEvidence = null`).
- Not verified on hardware: a real 2.7 → 2.8 upgrade, a factory reset, an nRF52 without a usable `device_id`, and the deferred `set_favorite` write for the new number.
