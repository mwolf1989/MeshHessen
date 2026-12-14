# Plan 031: Node data correctness — unknown hops are not direct, names are never blanked, battery 🔌, packets stamped with rx_time

> **Executor instructions**: Follow this plan step by step. Steps are independent unless noted — commit after each. Run every verification command before moving on. If anything in "STOP conditions" occurs, stop and report. When done, update this plan's row in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/Services/MeshtasticProtocolService.swift MeshHessen/Services/TelemetryDatabaseService.swift MeshHessen/AppState.swift MeshHessen/Models/NodeInfo.swift MeshHessen/Persistence/MeshCoreDataStore.swift MeshHessen/Services/NodeKeyService.swift MeshHessen/Services/MessageNotificationService.swift MeshHessen/Views/NodesTabView.swift MeshHessen/Views/NodeListView.swift MeshHessen/Views/NodeInfoSheet.swift`

## Status

- **Priority**: P1
- **Effort**: M (four S/M items)
- **Risk**: MED (touches the packet hot path and every node-list view; no schema change)
- **Depends on**: none. Plans 037 and 040 build on this one; plan 035 should reuse the `PacketTime` helper from step 4.
- **Category**: bug
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

Four node-data defects that Windows fixed in 1.7.3.6–1.7.4 (`CHANGELOG.md` lines 20, 23, 62, 76, 105, 143): (1) a packet without `hop_start` (unknown hop count) counts as a 0-hop direct contact, so it sets `lastDirectHeard`, writes an `rf_links` "rx" row, a map neighbour line and direct SNR/RSSI samples; (2) a NodeDB row or User packet with empty names wipes a known name — in memory, in Core Data and in the key store — so known nodes fall back to "Meshtastic abcd" after the first connect of a session; (3) mains-powered nodes (firmware battery level 101) show "101%"; (4) telemetry, positions, packet_rx, RF links, traceroutes and waypoints are stamped with the processing time, so the backlog the radio replays after connecting lands as one burst at the connect time, and `lastHeard` can jump backwards or forwards wrongly.

## Repo facts (read once)

- Mac repo `/Volumes/Dock/code/Private/mesh/MeshHessen`, Swift Testing in `Tests/MeshHessenTests/`; baseline `swift test` → 793 tests in 102 suites pass. UI strings: English in code, German added to `MeshHessen/Localizable.xcstrings` (only add keys).
- Windows reference (READ-ONLY) `/Volumes/Dock/code/Private/mesh/mh_windowsclient` @ `bd288d2`:
  - hop count: `MeshhessenClient/Services/MeshtasticProtocolService.cs` 1436–1438 (`hopStart == 0 || hopLimit > hopStart` → null), `IsDirectRx` 222–227, `HandleMeshPacket` 1407–1530 (heard time, link memory forward-only), NodeDB `HasHopsAway` 3090.
  - names: `Models/NodeInfo.cs` `IsPlaceholderName` 21–33; `MergeNodeInfo_NoLock` (names only with `hasUser`) 3270–3325; `HandleNodeInfoPacket` `hasRealUser` 3200–3215.
  - battery: `Models/NodeInfo.cs` `Battery` 42–47 (`null → "-"`, `> 100 → "🔌"`), `IsPowered`; `Models/NodeSortKeys.cs` `BatteryGroup/BatteryKey`.
  - rx_time: `PacketHeardAt` 5558–5567 (0 / before 2020 / more than 5 min in the future → now); `TelemetryDatabaseService.cs` `UpsertRfLink` 705–740 (`last_seen = MAX(...)`, SNR only from a newer row).
  - tests: `MeshhessenClient.Tests/NodeIdentityTests.cs` (128–175 names, 86 last-seen), `LinkClassTests.cs` 17, `TelemetryStorageTests.cs` 75–140.
- Existing Mac helper `MessageNotificationService.messageDate(rxTime:now:)` (`MessageNotificationService.swift` ~68) has the 2020 floor but no future clamp.

## Current state (excerpts at `6a75d35`)

1. `MeshtasticProtocolService.swift` 869: `static func hopCount(hopStart:hopLimit:) -> Int { guard hopStart > 0 else { return 0 }; return max(0, Int(hopStart) - Int(hopLimit)) }`. Used in `handleMeshPacket` 693–760 (`senderNode.hopsAway`, `isDirectRF`, `lastDirectHeard = Int32(Date()…)`, `directNeighborContacts`, `insertPacketRx(hopCount: max(0, hopCount))`, `upsertRfLink(... timestamp: Date())`) and for `MessageItem.hopCount` at 922, 1027, 2307. `Tests/MeshHessenTests/FeatureParityProtocolTests.swift` 46–47 assert the bug (`hopStart 0 → 0`, `hopLimit > hopStart → 0`).
2. `handleNodeInfo` (~1767): `node.hopsAway = info.hopsAway > 0 ? Int(info.hopsAway) : (info.viaMqtt ? nil : 0)`; battery 1784–1785: `node.batteryLevel = metrics.batteryLevel; node.battery = metrics.batteryLevel > 0 ? "\(…)%" : "-"` (101 → "101%").
3. `TelemetryDatabaseService.swift` 1471 and 1494 (`rfLinkSnrSamples`, `directRssiSamples`): `AND (hop_count = 0 OR hop_count IS NULL)`; 618 `signalSamples(... hopCount: Int ...)`; 1326 `upsertRfLink` SQL `DO UPDATE SET snr = COALESCE(excluded.snr, snr), last_seen = excluded.last_seen`; 2438 `insertSamples` writes `packet_count` with `INSERT OR REPLACE` (two packets of one node in the same second count once — matters once whole-second rx_time is used).
4. `AppState.swift` 425 `upsertNode`: `existing.shortName = info.shortName; existing.longName = info.longName; existing.name = info.name` unconditionally; 441 `if info.battery != "-" { … batteryLevel … }`; `hopsAway` never merged.
5. `MeshCoreDataStore.swift` 491 `upsertNode` writes `shortName/longName/displayName` unconditionally; `hydrate` (795) only copies colour/note/pin onto a live node. `NodeKeyService.checkAndUpdate` (91) overwrites stored names with the incoming (possibly empty) ones.
6. Battery views: `NodesTabView.swift` 170–181 (table), 577–590 (tile), 738 icon, 759 a11y; `NodeListView.swift` 274; `NodeInfoSheet.swift` 157. `handleTelemetry` 3714–3716 sets `battery = "-"` for > 100 but keeps `batteryLevel = 101`, which the views print.
7. Processing-time stamps: `handlePosition` (1586) ~1615 `insertNodePosition(timestamp: Date())`; `handleTelemetry` 3697–3704 (`lastHeard = Date()`, `let timestamp = Date()`); `handlePaxCounter` ~4041 (no timestamp passed); traceroute `insertTracerouteHops` (uses `clock()` inside, ~1116) and `upsertRfLink(... now)` ~2553; neighbour info ~3571; waypoint `receivedAt: Date()` ~2276.

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**: files in the drift check, new `MeshHessen/Models/PacketTime.swift`, `WaypointPersistenceService`/`MeshWaypoint` only if needed for the stamp, `Localizable.xcstrings`, tests `FeatureParityProtocolTests.swift`, new `Tests/MeshHessenTests/NodeDataCorrectnessTests.swift`.

**Out of scope**: message timestamps, history and their display (plan 035); link classification, 48 h memory, sort groups and filters (plan 040); persisting hardware/role/key and renumbering (plan 037); Funk-Echo backlog toasts (Windows changes them in the same bullet — follow-up); `TracerouteResult.responseTime` stays local (it pairs with a local `requestTime`); repairing old `packet_rx` rows that stored unknown hops as 0.

## Git workflow

Branch `fix/031-node-data-correctness`; one conventional commit per step (`fix(protocol): …`, `fix(nodes): …`). Do not push.

## Steps

### Step 1: Unknown hop count is not direct
- `hopCount(hopStart:hopLimit:) -> Int?`: `nil` when `hopStart == 0` or `hopLimit > hopStart`, else `hopStart - hopLimit`. `isDirectRF(hopCount: Int?, viaMqtt:)` → `hopCount == 0 && !viaMqtt`. Fix every caller (the compiler lists them); `senderNode.hopsAway = hopCount` (nil allowed).
- `insertPacketRx(hopCount: Int?)` (both overloads) binds NULL for nil; `signalSamples(hopCount: Int?)` keeps `guard hopCount == 0`. Change the two SQL filters at 1471/1494 to `hop_count = 0` (drop `OR hop_count IS NULL`).
- `handleNodeInfo`: `node.hopsAway = info.hasHopsAway ? Int(info.hopsAway) : nil`. `AppState.upsertNode`: when `refreshNodeDatabaseFlags` and `info.hopsAway != nil`, copy it (a snapshot without hop info keeps the live count).
- Display: the tile `path` (`NodesTabView` 608–618) renders "Direct RF" for `hopsAway == 0`; widen its outer `if` and add a branch "? hops" for `!viaMqtt && hopsAway == nil && lastHeard > 0`; sidebar row (`NodeListView` 265) same. German "? Hops". (Plan 040 replaces these texts with its link display.)

**Verify**: rewrite `DirectRFClassificationTests.hopCount` (`hopStart 0 → nil`, `2/7 → nil`, `7/7 → 0`, `7/4 → 3`) and `mqttIsNotDirect` (+ `nil` is not direct); new test that `signalSamples(hopCount: nil, …)` is empty.

### Step 2: Names come only from a real user
- `AppState.upsertNode`: take `shortName/longName/name` only when `!info.shortName.isEmpty || !info.longName.isEmpty` (trimmed). `defer` rename logic stays.
- Role comes only with a real user too: `makeNodeInfo` (4941) sets `role = String(describing: user.role)` and the proto default is `.client`, so a userless NodeDB row passes the `!info.role.isEmpty` guard (`upsertNode` 452) and demotes a known router to "client" / `isInfrastructure = false`. In `makeNodeInfo` leave `role` empty (and `isInfrastructure` false) when the user has no names; Windows sets `Role` only with `hasRealUser` (MPS.cs 3096).
- `MeshCoreDataStore.upsertNode`: if the incoming node has no real names (`NodeInfo.isPlaceholderName(node.name, for: node.id)` and both names empty), do not write `shortName/longName/displayName` over a stored non-placeholder value; likewise keep a stored `batteryLevel`/`voltage` when the incoming value is 0 (Windows battery bugs 2 and 3, `CHANGELOG.md` line 20: a NodeDB row without metrics must not wipe the known level).
- `hydrate`: when the live node's name is a placeholder and the stored one is not, copy stored `shortName/longName/name` onto the live node (then `applyResolvedSenderName` runs via a follow-up `upsertNode` or call the same path); copy stored `batteryLevel`/`voltage` when the live node has 0.
- `NodeKeyService.checkAndUpdate`: keep stored names when the incoming ones are both empty (all three branches).

**Verify** (port `NodeIdentityTests` 128–175): `upsertNode` with empty names keeps "Alice" and role "router"; a new node without names gets `NodeInfo.placeholderName`; Core Data round trip — store "Alice", upsert a nameless snapshot, re-read → "Alice" (use `TestModelFactory`/in-memory store as in `PersistenceTests.swift`); key store keeps names for an empty-name update (`NodeKeyServiceTests.swift`).

### Step 3: Battery has one source of truth
- `NodeInfo`: replace the stored `battery` string by a computed `var battery: String` from `batteryLevel` (`0 → "-"`, `> 100 → "🔌"`, else `"N%"`), plus `var isExternallyPowered: Bool { batteryLevel > 100 }` and `var batterySystemImage: String` (`battery.100.bolt` for powered, else the existing 100/75/25/0 buckets). Remove the assignments in `handleNodeInfo`, `handleTelemetry` 3716 and `MeshCoreDataStore.makeNode`; `upsertNode` gates on `info.batteryLevel > 0`. Core Data keeps writing `batteryText` (now derived).
- Use `node.battery` / `node.batterySystemImage` in all five view spots and `NodeInfoSheet`; delete the three private `batteryIcon` copies. Accessibility: "external power" instead of "101 percent battery". Sorting stays numeric (101 ranks above 100, as Windows `BatteryKey`).

**Verify**: tests `battery` for 0, 87, 100, 101; `upsertNode` with level 0 keeps 87; Core Data keeps 87 after a level-0 upsert. `grep -rnF 'node.batteryLevel)%' MeshHessen/Views` → no matches.

### Step 4: Stamp storage with the plausible rx_time
- New `MeshHessen/Models/PacketTime.swift`: `enum PacketTime { nonisolated static func heardAt(rxTime: UInt32, now: Date) -> Date }` — `now` when `rxTime` is 0, before 2020-01-01, or more than 300 s after `now` (Windows `PacketHeardAt`). `MessageNotificationService.messageDate` forwards to it (adds only the future clamp; message display/history stays plan 035's).
- `handleMeshPacket`: compute `heardAt` once; use it for `lastDirectHeard`, `DirectNeighborContact.timestamp`, `insertPacketRx(timestamp:)`, `upsertRfLink(timestamp:)`. For every packet from a known node (not our own) set `lastHeard`/`lastSeen` only when `heardAt` is newer (forward-only). `handleTelemetry` 3699 and `handlePaxCounter` 4041 **keep** stamping `lastHeard` — they also cover senders created there by `nodeForTelemetry` — but from `heardAt` and forward-only instead of `Date()`. `lastDirectHeard` also forward-only.
- Pass `heardAt` to `insertNodePosition`, every telemetry insert in `handleTelemetry` (`let timestamp = heardAt`), `insertPaxTelemetry(timestamp:)`, `insertTracerouteHops` (add a `timestamp: Date` parameter, default `clock()`), traceroute and neighbour-info `upsertRfLink`, and `MeshWaypoint.receivedAt`.
- `upsertRfLink` SQL → `DO UPDATE SET snr = CASE WHEN excluded.last_seen >= last_seen THEN COALESCE(excluded.snr, snr) ELSE snr END, last_seen = MAX(last_seen, excluded.last_seen)`.
- `insertSamples`: write the `packet_count` row with `INSERT … ON CONFLICT (node_id, timestamp, variant, metric) DO UPDATE SET value = value + 1` so two packets in one second both count (the reader at ~1964 already `SUM(value)`s; check no other reader counts rows).

**Verify** (port `TelemetryStorageTests` 75–140): `PacketTime.heardAt` for 0, 3600, now − 1 h, now + 10 min; an RF link upserted at T then at T − 1 h keeps `last_seen == T` and its SNR (use the temp-DB pattern in `RfLinkTests.swift`); two `insertPacketRx` with the same whole-second timestamp give `packet_count` 2.

**Verify (all)**: `swift test` → all pass; xcodebuild Debug build succeeds.

## Done criteria

- [ ] `grep -n "hop_count IS NULL" MeshHessen/Services/TelemetryDatabaseService.swift` → no matches
- [ ] `grep -n "timestamp: Date()" MeshHessen/Services/MeshtasticProtocolService.swift` → only non-storage uses (node status, session keys) remain
- [ ] New tests in `NodeDataCorrectnessTests.swift` and the rewritten `DirectRFClassificationTests` pass; `swift test` exits 0; xcodebuild Debug build succeeds
- [ ] Only in-scope files changed; `plans/README.md` row updated

## STOP conditions

- A test or maintainer comment states that `hopStart == 0` must count as direct (e.g. for MQTT-proxy packets) — report instead of changing it.
- `Meshtastic_NodeInfo.hasHopsAway` does not exist in `Generated/mesh.pb.swift` (it does at `6a75d35`; plan 030 regenerates protos).
- Making `battery` computed breaks Core Data hydration in a way that needs a model change.

## Maintenance notes

- Rows written before this plan stored unknown hops as `hop_count = 0`; they still look direct to the SQL filters until retention removes them. Plan 040's link-evidence queries must tolerate that.
- Plan 035 should call `PacketTime.heardAt` rather than adding a second plausibility rule.
- Not verified on hardware: a firmware older than 2.3 (no `hop_start`) and a mains-powered node reporting 101.
