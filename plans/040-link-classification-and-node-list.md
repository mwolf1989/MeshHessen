# Plan 040: Link classification (direct / RF / MQTT-only, 48 h memory) and node list (role column, sort groups, persisted filters)

> **Executor instructions**: Follow this plan step by step. Step 1 is a pure refactor that the later steps build on — commit after each step. Run every verification command before moving on. If anything in "STOP conditions" occurs, stop and report. When done, update this plan's row in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/Models/NodeInfo.swift MeshHessen/Views/NodesTabView.swift MeshHessen/Views/NodeListView.swift MeshHessen/Views/NodeInfoSheet.swift MeshHessen/Views/MapView.swift MeshHessen/Views/VectorMeshMapView.swift MeshHessen/Views/MeshStatusIndicatorsView.swift MeshHessen/AppState.swift MeshHessen/AppCoordinator.swift MeshHessen/Services/SettingsService.swift MeshHessen/Services/TelemetryDatabaseService.swift MeshHessen/Services/MeshtasticProtocolService.swift MeshHessen/Models/MeshEnums.swift`

## Status

- **Priority**: P2
- **Effort**: L
- **Risk**: MED (changes what "direct" means everywhere; UI-heavy)
- **Depends on**: 031 (unknown hops are `nil`, `PacketTime.heardAt`, forward-only stamps). Soft: 038 (adds `NodeInfo.isIgnored`; the "show ignored" filter is a no-op until then), 037 (must reload link evidence after a renumber), 041 (also edits the map neighbour-line code — merge carefully).
- **Category**: direction
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

On the Mac "direct" is whatever the last packet looked like: one MQTT or relayed copy drops a neighbour out of "Direct RF only", and after a reconnect only the device NodeDB decides. Windows 1.7.3.8 (`CHANGELOG.md` line 76) keeps its own 48 h link memory per node — direct / RF / MQTT-only / unknown — restored from telemetry.db on connect, and filters, tile colour and map neighbour lines follow it. The node list also lacks Windows' separate sortable Role column (#86, line 113), SNR/RSSI sorting by displayed groups (#83, line 142), favourites mixing into an explicit sort (line 142), and persisted filters (#96, line 61). Both Mac lists (`NodesTabView`, `NodeListView`) duplicate their filter/sort code.

## Repo facts (read once)

- Mac: `NodeInfo` (`Models/NodeInfo.swift`) has `hopsAway`, `viaMqtt`, `lastDirectHeard: Int32`, `directSnr`, `directRssi`, `isDirectRF` (225: `hopsAway == 0 && !viaMqtt && lastDirectHeard > 0`). `NodeSortOrder` (4–56) always puts own → favourite → pinned first; covered by `FeatureParityProtocolTests.swift` `NodeListParityTests.prioritySorting` and `ModelTests.swift` 98–125. `packet_rx` **already has `via_mqtt`** (`TelemetryDatabaseService.swift` 187 — the Windows schema change is not needed); the Mac stores SNR/RSSI 0 (not NULL) when unmeasured. `rf_links` rows with `neighbor == myNodeId` are "X heard us" (from neighbour info and traceroute; `tracerouteLinks` MPS 2572). `appState.filteredNodes` (AppState 22–34) applies the text filter (name, short name, id, note).
- Windows reference (READ-ONLY, `bd288d2`):
  - `MeshhessenClient/Models/NodeInfo.cs`: `LinkClass` 3–14, evidence fields 92–103, `RfMemory` 116, `Link` 125–138, `LinkTooltip` 144–179, `RoleDisplay` 303–318, `SnrDisplay`/`RssiDisplay` 348–366, `TileColor`/`AvatarColor`.
  - `MeshhessenClient/Models/NodeSortKeys.cs` (all: groups 0 direct-with-value, 1 relayed by −hops, 2 MQTT with earlier direct SNR, 3 MQTT only, 4 unknown; battery/distance groups).
  - `MeshhessenClient/Services/MeshtasticProtocolService.cs` 1475–1505 (live evidence: heard-on-radio = not MQTT and RSSI ≠ 0; forward-only), `NoteHeardUsDirect` 2593–2620 (only for nodes already RF/direct), call sites 2586 (neighbour info) and 2687 (traceroute).
  - `MeshhessenClient/Services/TelemetryDatabaseService.cs` `LinkEvidence`/`GetLinkEvidence` 2417–2530; `MainWindow.NodeList.cs` `ApplyNodeSortAndFilterCore` 101–187 (filters, role sort, favourites rule), `ApplyLinkEvidence` 225–272, `NeighborLineEvidence` 276–281.
  - Tests: `MeshhessenClient.Tests/LinkClassTests.cs` (9 facts), `LinkEvidenceTests.cs` (3), `NodeSortKeysTests.cs` 72–135.

## Current state (excerpts at `6a75d35`)

1. `NodesTabView.swift` 12–16 and `NodeListView.swift` 10–14: `@State private var ageFilter / favoritesOnly / infrastructureOnly / directOnly / hideMqttNodes` (not persisted); identical `sortedNodes` (22–31 / 21–29): `(!directOnly || node.isDirectRF) && (!hideMqttNodes || !node.viaMqtt)` then `settings.nodeSortOrder.sorted(filtered)`.
2. Table columns (`NodesTabView` 120–246): "Name", "Node ID", "Hardware / Role" (156, role shown raw, e.g. `routerLate`), "Battery", "Direct RF" (187, value only if `isDirectRF`), "Distance", "Last Heard", "Note"; no header sorting.
3. Other "direct" consumers: tile `tileBackground` (720), `MeshStatusIndicatorsView` 83–88 (24 h), map neighbour lines from `DirectNeighborContact`s with a 24 h cutoff (`MapView.swift` 1382–1386, `VectorMeshMapView.swift` 526–530 and the age fade at 874).

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**: drift-check files, new `MeshHessen/Models/NodeListModel.swift` and `MeshHessen/Models/NodeLinkClass.swift`, `Localizable.xcstrings`, new `Tests/MeshHessenTests/NodeListModelTests.swift` and `LinkClassTests.swift`, the two existing node-sort tests above.

**Out of scope**: no Core Data change (filters → UserDefaults, evidence → telemetry.db); the map's "all RF links" layer (plan 041); ignore/remove actions (plan 038); the firmware 2.8 📶 flag stays RF evidence, never direct.

## Git workflow

Branch `feat/040-link-class-node-list`; one conventional commit per step. Do not push.

## Steps

### Step 1: Extract a testable node-list model (no behaviour change)
`NodeListModel.swift`: `struct NodeListFilter: Codable, Equatable` (age, favouritesOnly, infrastructureOnly, directOnly, hideMqtt, showIgnored), `enum NodeListColumn` (name, nodeId, role, battery, snr, rssi, distance, lastHeard), `struct NodeListSort: Equatable { var column: NodeListColumn?; var ascending: Bool }`, and `static func apply(_:filter:sort:defaultOrder:now:) -> [NodeInfo]`. Move today's predicates and `NodeSortOrder` use into it; both views call it. Keep `NodeSortOrder` as the menu type.

**Verify**: existing `prioritySorting` and `ModelTests` sort tests pass unchanged; add a test that `apply` with an empty filter equals `NodeSortOrder.name.sorted`.

### Step 2: Link class from our own evidence
- `NodeInfo` gains `lastRfAt: Date?`, `lastRfHops: Int?`, `lastMqttAt: Date?`, `heardUsDirectAt: Date?`, `heardUsSnr: Float?` (keep `lastDirectHeard`/`directSnr` as the direct contact). `NodeLinkClass.swift`: `enum NodeLinkClass { unknown, mqttOnly, rf, direct }` and a pure `static func classify(_ node: NodeInfo, now: Date, memory: TimeInterval = 48 * 3600)` — exact port of Windows `Link` 125–138 (device fallback: not MQTT, `lastHeard` within memory and `hopsAway == 0` → direct; `hopsAway > 0` or `heardOnCurrentLora == true` → RF). `isDirectRF` becomes `classify(self, now: Date()) == .direct`.
- Live (MPS `handleMeshPacket`, after 031): `heardOnRadio = !viaMqtt && rxRssi != 0`, `direct = heardOnRadio && hops == 0`; update `lastMqttAt`, `lastRfAt/lastRfHops`, and the direct contact (also require `rxRssi != 0` for `lastDirectHeard`, `directNeighborContacts`, the `rf_links` "rx" row) — each only forward (`heardAt` newer).
- Heard-us: `noteHeardUsDirect(reporter:snr:at:)` — only when the reporter currently classifies `.rf`/`.direct`, forward-only. Call it from `handleNeighborInfoPacket` (~3571) for a neighbour equal to `myNodeId`, and from the traceroute handler for every `tracerouteLinks` pair whose `neighbor == myNodeId` (observer heard us).

**Verify**: port all 9 `LinkClassTests` facts (pass `now`), e.g. an MQTT copy after a direct contact stays `.direct`; after 49 h an MQTT-only node is `.mqttOnly`; `heardOnCurrentLora` alone is `.rf`; unknown hops never `.direct`.

### Step 3: Restore the 48 h memory on connect
`TelemetryDatabaseService.linkEvidence(myNodeId:) -> [UInt32: NodeLinkEvidence]` — port `GetLinkEvidence` with Mac predicates: radio = `rx_rssi IS NOT NULL AND rx_rssi != 0 AND COALESCE(via_mqtt,0) = 0`; direct adds `hop_count = 0`; MQTT = `via_mqtt = 1`; plus `rf_links` where `observer = me` (direct, no time limit) and `neighbor = me` (heard us). Apply forward-only (Windows `ApplyLinkEvidence` 225–272, heard-us only for RF/direct nodes) to every node after `loadMessageHistory()` in the connect task (`AppCoordinator` ~987), and again after a renumber if plan 037 has landed. Keep the loaded map for the session (keyed by `myNodeId`, like Windows `_linkEvidence`) and also apply it when a node is first inserted into `appState.nodes` later in the session; drop the cache on disconnect.

**Verify**: port the 3 `LinkEvidenceTests` with a temp DB (pattern in `RfLinkTests.swift`), including "MQTT copies and unknown hops are not direct".

### Step 4: Consumers follow the class
Filters: "Direct RF only" → `.direct`; "Hide MQTT nodes" → hides `.mqttOnly` only. Tile `tileBackground` signal colour only for `.direct`. `MeshStatusIndicatorsView` uses `.direct`. Map neighbour lines: cutoff 48 h instead of 24 h (both renderers and the 874 fade), and add one line per node whose `heardUsDirectAt` is newer than its direct contact (Windows `NeighborLineEvidence`). Align `TelemetryDatabaseService.getDirectNeighborContacts` (~633) with the direct rule (`rx_rssi != 0` added to both `WHERE`s) so a map line never exists for a node that is not `.direct`.

### Step 5: Signal column, tooltip, role column, text filter
- Replace "Direct RF" by an "SNR" column (Windows `SnrDisplay` — MQTT: `"x.x / MQTT"` with an earlier direct SNR, else "MQTT"; `hops > 0` → "N hops"; `nil` → "? hops"; else the SNR) and a separate narrow "RSSI" column (Windows `RssiDisplay`: value only when the last packet was direct, else empty). `.help(linkTooltip)` — port `LinkTooltip` (class, evidence age and source, "last packet via MQTT", "48 h memory") with English + German strings. Same tooltip on the tile `path` row.
- Split "Hardware / Role" into "Hardware" and "Role". Add `Meshtastic_Config.DeviceConfig.Role.displayLabel` in `MeshEnums.swift` (Client, Client Mute, Router, Router+Client, Repeater, Tracker, Sensor, TAK, Hidden, Lost & Found, TAK Tracker, Router Late, Client Base) and `NodeInfo.roleLabel` resolving the stored `String(describing:)` value (fallback: raw). Use it in tile, sidebar row and `NodeInfoSheet` too. `AppState.recomputeFilteredNodes` also matches `roleLabel`.

### Step 6: Sorting by displayed groups; favourites rule
- Port `NodeSortKeys` into `NodeListModel` (SNR and RSSI groups 0–4 with keys; battery: known first, value, 🔌 101 above 100; distance: known first). Role: known first, by label, ties by short name.
- Table: `Table(sortedNodes, selection:, sortOrder: $columnSort)` with a custom `SortComparator` per column that maps to `NodeListSort`; `NodeListModel.apply` does the actual ordering so groups always stay together in both directions.
- Add `.role` and `.rssi` to `NodeSortOrder` (menu, tiles and sidebar reach every column the table has); `.snr`/`.rssi`/`.battery`/`.distance`/`.role` use the `NodeListModel` keys.
- Precedence (decision): a table header sort, while set, wins over the menu; choosing a menu order clears the header sort; the header sort is not persisted (the menu order stays persisted as today). Sidebar and tiles use only the menu order.
- Favourites (decision, mirrors Windows line 142): the default order — no header sort and `nodeSortOrder == .name` — keeps own → favourite → pinned on top; any header sort and every other menu order keep only own and pinned on top.

**Verify**: port `NodeSortKeysTests` 72–135 (`Snr_groups_follow_the_column_display`, best link first in every group, RSSI groups, direct filter follows memory); new tests: favourites mix into a column sort but lead the default order; role sort; 101 sorts above 100.

### Step 7: Persisted filters and the "show ignored" hook
`SettingsService.nodeListFilter: NodeListFilter` (JSON under `nodeListFilter.v1`, observable like `nodeSortOrder` 171); both views bind to it (one shared filter); "Clear Filters" resets it. `showIgnored` is stored now; if plan 038 has landed (`NodeInfo.isIgnored` and `passesIgnoredFilter(showIgnored:)` exist) apply that predicate in `NodeListModel.apply` and add the toggle "Show ignored nodes"; otherwise no toggle and no predicate — note it in the README row so 038 wires it.

**Verify**: round-trip test with `SettingsService(defaults:)` on a UUID suite.

**Verify (all)**: `swift test` → all pass; xcodebuild Debug build succeeds.

## Done criteria

- [ ] `grep -rn "@State private var directOnly\|@State private var hideMqttNodes" MeshHessen/Views` → no matches
- [ ] `grep -n '"Hardware / Role"\|"Direct RF") {' MeshHessen/Views/NodesTabView.swift` → no matches
- [ ] Ported Windows tests (LinkClass 9, LinkEvidence 3, NodeSortKeys group tests) pass; `swift test` exits 0; xcodebuild Debug build succeeds; `plans/README.md` row updated

## STOP conditions

- Plan 031 is not merged (`hopCount` still returns `Int`) — STOP, this plan needs `nil` hops.
- `Table(sortOrder:)` with a custom comparator cannot keep groups together on macOS 14 — fall back to header buttons only after reporting.
- Classification changes `MeshStatusIndicatorsView` numbers in a way a maintainer test pins down.

## Maintenance notes

- Rows written before plan 031 stored unknown hops as `hop_count = 0`, so for up to 48 h after upgrading some old receptions can restore a node as `.direct`; it self-heals as the window moves.
- Evidence load is O(nodes) once per connect; if it ever gets slow, move it off the main actor like `loadPersistedDirectContacts`.
- Not checked in the app: tooltip wording, column widths, header-sort feel, map line count with 48 h.
