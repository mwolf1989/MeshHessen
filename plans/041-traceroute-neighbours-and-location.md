# Plan 041: Traceroute return path, neighbour-info request, "all RF links" map layer, bearing in node info, own location from the connected node

> **Executor instructions**: Follow this plan step by step. Steps are independent — commit after each. Run every verification command before moving on. If anything in "STOP conditions" occurs, stop and report. When done, update this plan's row in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/Models/TracerouteResult.swift MeshHessen/Views/TracerouteSheet.swift MeshHessen/Models/NodeInfoRequestType.swift MeshHessen/Services/MeshtasticProtocolService.swift MeshHessen/Services/TelemetryDatabaseService.swift MeshHessen/Views/MapView.swift MeshHessen/Views/VectorMeshMapView.swift MeshHessen/Views/NodeInfoSheet.swift MeshHessen/AppState.swift MeshHessen/Services/SettingsService.swift MeshHessen/Views/SettingsView.swift`

## Status

- **Priority**: P3
- **Effort**: L (two M items: 1, 3; three S items: 2, 4, 5)
- **Risk**: LOW (read-only requests; no config writes; no schema change)
- **Depends on**: none. Merge conflicts are likely with 040 (neighbour lines / link evidence in `MapView.swift`, `VectorMeshMapView.swift`) and 038 (node context menus) — rebase, keep both sides.
- **Category**: direction
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

Windows 1.7.4 shows both legs of a traceroute (#85), can ask any node for its neighbour table, draws the RF backbone between other stations, shows the bearing to a node ("47° NE") with a "Request position" button (PR #111), and can use the connected node's position as "here" (#107). The Mac shows the forward leg only (and drops `snr_back`), has no neighbour-info request, draws only its own links, shows distance without direction, and prefers the hand-set position even while the radio has a GPS fix.

## Repo facts (read once)

- Target repo: `/Volumes/Dock/code/Private/mesh/MeshHessen` — macOS 14+ Swift/SwiftUI; tests in `Tests/MeshHessenTests/` (Swift Testing). Baseline at `6a75d35`: `swift test` → 793 tests in 102 suites pass.
- Reference (READ-ONLY): `/Volumes/Dock/code/Private/mesh/mh_windowsclient` `master` @ `bd288d2` (v1.7.4):
  - Return leg: `MeshhessenClient/Models/TraceroutePath.cs` (1–40, `Forward`/`Back`), tests `MeshhessenClient.Tests/TraceroutePathTests.cs` (1–78), view `TracerouteWindow.xaml.cs` (`BuildHopList` 91–150, `BuildBackHopList` 154–200).
  - Neighbour request: `Services/MeshtasticProtocolService.cs` `InfoRequestType` (2848–2854) and `RequestNodeInfoAsync` case `NeighborInfo` (2911–2935, dummy packet for own node); own-node rule in `MainWindow.xaml.cs` `SendInfoRequest` (~3705–3712: own node only for NeighborInfo); strings `Resources/Strings.en.xaml` 2262–2265 (`StrReqNeighborInfo[Tip]`, `StrNeighborAllLinks[Tip]`).
  - All RF links: `MainWindow.xaml.cs` `DrawNeighborLines` (3433–3520, block at 3483), `MeshRfLinkSegments` (3553–3579), toggle 3581; vector map `MainWindow.Map.cs` 1083–1091.
  - Own position: `MainWindow.Map.cs` `OwnPosition` / `RefreshOwnPositionDependents` (1676–1722), own-node position hook `MainWindow.xaml.cs` ~2958; setting `Services/SettingsService.cs` line 20 (`OwnPositionSource` "client"|"node", default "client"); text `Strings.*.xaml` 1394.
  - Bearing: `NodeInfoWindow.xaml.cs` `ApplyPosition` / `FormatBearing` / `BearingDeg` (66–145); German compass points `Strings.de.xaml` 1452–1459 (N, NO, O, SO, S, SW, W, NW).
- Firmware semantics (from `TraceroutePath.cs`): `snr_towards[i]` belongs to `route[i]`, its last extra entry to the destination; `snr_back[i]` to `route_back[i]`, its last extra entry is **our own** radio's reading of the reply. Raw values are dB × 4; −128 and 0 mean "no RF measurement" (`TracerouteHop.decodedSNR`).
- `Meshtastic_NeighborInfo` / `Meshtastic_Neighbor` (with `lastSentByID`, `nodeBroadcastIntervalSecs`, `lastRxTime`) exist in `MeshHessen/Generated/mesh.pb.swift` (~4897–4946) — no proto update needed.
- UI strings: English in code + German in `MeshHessen/Localizable.xcstrings` (only add keys; other branches append too — expect text conflicts at merge). Xcode groups are folder-synced (new files need no pbxproj change). Files using `serializedData()` need `import SwiftProtobuf` for the Xcode build.

## Current state (excerpts at `6a75d35`)

1. `Services/MeshtasticProtocolService.swift` `handleTraceroutePacket` (2441–2562) builds `hops` from `route.route` + target using `route.snrTowards` only; `route.routeBack`/`snrBack` are read only by `tracerouteLinks` (2570–2594) for `rf_links`. At 2541: `(nodeId: hop.nodeId, snrTowards: hop.snr, snrBack: nil as Float?)`. `TracerouteResult` (`Models/TracerouteResult.swift` 13–86) has only `hops`; the sheet (`Views/TracerouteSheet.swift` `TracerouteResultCard` 436–491) lists them with no source row and no return section.
2. `Models/NodeInfoRequestType.swift` has 9 cases, no neighbour info. `makeNodeInfoRequestData` (MPS 4160–4210) switches over them; every menu uses `NodeInfoRequestType.allCases` (`NodeListView` 66, `NodesTabView` 356, `NodeInfoSheet` 61, `SharedMessageViews` 489, `MapView` 1504, `VectorMeshMapView` 708). `TelemetryPollingService.allowedTypes` (36) restricts polling, so a new case does not become pollable. Replies are already handled: `handleNeighborInfoPacket` (3558–3586) upserts `rf_links` with `source: .neighborInfo`.
3. Map neighbour lines draw only own contacts: raster `MapView.swift` `addNeighborLines` (1382–1410), vector `VectorMeshMapView.swift` `neighborFeatureCollection` (526–560); controls `MapLayerControls` (764–795: "Direct Neighbors", "Keep older contacts", colour picker). Vector snapshots are fingerprint-diffed in `pushSnapshot` (257–300), so extra features need no `map.html` change. `TelemetryDatabaseService.rfLinkSnrRows(since:)` (1425–1445) returns rows without ordering.
4. `Views/NodeInfoSheet.swift` (191–197): `if node.distanceMeters > 0 { … Text("Distance") … km … }`; no bearing; position request only via the generic menu (60–70, hidden for the own node).
5. `AppState.swift` `effectiveOwnCoordinate()` (549–562): `if settings.hasExplicitOwnPosition { return (settings.myLatitude, settings.myLongitude) }` then own node. `recalculateDistance(for:)` (518–547) runs per node; a new own-node position (MPS `handlePosition` 1603) does not refresh other nodes' distances. `SettingsView.swift` "Own Position" (528–537) says "Used for distance calculations when the connected node has no position." (wrong today).
6. Day/night on the Mac (`TelemetryDatabaseService.dayFlag`, ~2574) uses the **sender's** position, not "here" — the #107 day/night part has no Mac equivalent and is left out.

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**: files in the drift check, `MeshHessen/Localizable.xcstrings`, new `Tests/MeshHessenTests/TracerouteNeighbourLocationTests.swift`, `Tests/MeshHessenTests/TracerouteHistoryParityTests.swift`.

**Out of scope**: the `traceroute_hops` table layout (Windows stores return-leg rows differently; nothing on the Mac reads `snr_back`), #85's second half ("every decoded packet counts as contact" — node data, plans 031/040), Windows' traceroute window column widths, day/night (see 6), `map.html`.

## Git workflow

Branch `feat/041-traceroute-neighbours-location`; one conventional commit per step. Do not push.

## Steps

### Step 1: Traceroute return leg
- Add `enum TraceroutePath` (in `TracerouteResult.swift`) porting `Forward`/`Back` as `nonisolated static` functions over `(source, destination, route, snrTowards, routeBack, snrBack)` returning `[(nodeId: UInt32, encodedSnr: Int32?)]`; `back` is empty when `routeBack` and `snrBack` are both empty.
- Add `var returnHops: [TracerouteHop]?` to `TracerouteResult` (optional → old JSON files still decode; add it to `init` with default `nil`). In `handleTraceroutePacket` build it from `TraceroutePath.back(...)` dropping element 0 (the destination, already the last forward hop): relays get `decodedSNR(snrBack[i])`, the last row is our node (`myNodeId`, name `String(localized: "Me (source)")`, own coordinate from `appState?.effectiveOwnCoordinate()`). Keep `hops` exactly as today (hop count, map drawing and `lastTracerouteHopCount` depend on it).
- `TracerouteSheet`: show section headers "→ Towards (request)" and "← Back (reply)", a first forward row "Me (source)" without SNR, then `hops`; when `returnHops` is non-empty, a second block starting with the target row (no SNR) followed by `returnHops`. Relay rows without an SNR in the back block show "?" (Windows pre-2.3 behaviour). Reuse `TracerouteHopRow`; distances via the existing `distance(to:)`.
- Windows import (`decodeWindowsSaveData` 566, `WindowsTracerouteResult` 681): decode optional `SnrBack` (`decodeIfPresent`) and fill `returnHops` the same way.

**Verify**: in `TracerouteNeighbourLocationTests.swift` port the five `TraceroutePathTests` cases (direct, relays, missing SNRs stay nil, no return leg → empty, direct reply carries only our reading 25 → 6.25 dB). Existing `TracerouteHistoryParityTests` ("legacy macOS single-result JSON remains readable") must still pass; add one asserting a stored result without `returnHops` decodes with `nil`.

### Step 2: "Neighbour info" request
- Add `case neighborInfo` to `NodeInfoRequestType` (display "Neighbor info (direct neighbours)", image `point.3.connected.trianglepath.dotted`, plus `var helpText: String?` = Windows' tooltip text, only for this case; attach `.help` where the menus allow).
- `makeNodeInfoRequestData` gains `ownNodeId: UInt32 = 0`; for `.neighborInfo`: `portnum = .neighborinfoApp`, `wantResponse = true`; payload empty for remote nodes; if `destinationId == ownNodeId` the Android dummy: `NeighborInfo(nodeID: own, lastSentByID: own, nodeBroadcastIntervalSecs: 3600, neighbors: [Neighbor(nodeID: 0, snr: 0, lastRxTime: now, nodeBroadcastIntervalSecs: 3600)])`. Pass `myNodeId` from `sendInfoRequest`.
- `NodeInfoSheet` hides the request menu for the own node — show it there with only `.neighborInfo` (Windows allows only this type for the own node).

**Verify**: tests — remote request has port NEIGHBORINFO, `wantResponse`, empty payload; own-node request decodes to one neighbour with id 0 and SNR 0; `TelemetryPollingService.allowedTypes` does not contain `.neighborInfo`.

### Step 3: Map option "All RF links (neighbour info, traceroute)"
- `TelemetryDatabaseService` `// MARK: - RF Links`: add `meshRfLinkRows(since:) async -> [RfLinkSnrRow]` = same SQL as `rfLinkSnrRows` plus `ORDER BY last_seen DESC` (newest wins the pair; Windows relies on an unordered read).
- Pure helper `MeshRfLinkSegments.build(rows:myNodeId:positions: [UInt32: (Double, Double)]) -> [MeshRfLinkSegment]` (start, end, snr): skip rows touching `myNodeId`, self pairs and nodes without position; one segment per unordered pair, first row wins.
- `MapView`: `@State showAllRfLinks` (toggle under "Keep older contacts", only while "Direct Neighbors" is on, `.help` = Windows tip) and `@State meshRfLinkRows`, loaded in a `.task(id:)` keyed on (toggle, permanent) with cutoff 24 h or 30 days when "Keep older contacts" is on, reloaded every 60 s while on and on `.telemetryDatabaseDidClear`. Pass the built segments to both representables. Raster: add them in `addNeighborLines` as `NeighborPolyline` pairs (outline + line, `nodeId = 0`, coloured by SNR regardless of colour mode, as Windows). Vector: append outline + line features in `neighborFeatureCollection` with the SNR gradient.

**Verify**: tests for `build` (own links dropped, pair dedup newest first, missing position skipped) and for `meshRfLinkRows` ordering/cutoff using the existing `RfLinkTests` database setup.

### Step 4: Node info — bearing and "Request position"
- Add `enum GeoMath` (`Models/`) with `bearingDegrees(from:to:)` (Windows `BearingDeg`, normalised 0..<360) and `formattedBearing(_:) -> String` (`"\(rounded % 360)° \(point)"`, 8 sectors; localise points with `String(localized: "compass.ne", defaultValue: "NE")` etc. — German N, NO, O, SO, S, SW, W, NW).
- In `NodeInfoSheet` next to "Distance" add a "Direction" row from `appState.effectiveOwnCoordinate()` to the node; "–" below 1 m. Under "Position" add a "Request position" button (not for the own node) calling `requestNodeInfo(.position, from:)`; show "Position requested…" until `node.latitude/longitude` change or 60 s pass (`.task(id:)`). The sheet observes `NodeInfo` already, so the reply refreshes it.

**Verify**: tests — 0° → "0° N", 47° → "47° NE", 180° → "180° S", 359.6° → "0° N"; Frankfurt→Kassel bearing ≈ 10–20°.

### Step 5: "Use the connected node's position as my position" (#107)
- `SettingsService`: `var ownPositionFromNode: Bool` (key `ownPositionFromNode`, default `false`, same pattern as `mapTerrain3D` 900).
- Extract `nonisolated static func resolveOwnCoordinate(fromNode: Bool, explicit: (Double, Double)?, node: (Double, Double)?)` in `AppState`: with `fromNode` the node position wins (ignore exact 0/0), else the explicit one; without it, today's order (explicit, then node). `effectiveOwnCoordinate()` calls it.
- `recalculateDistance(for:)`: when `nodeId` is the own node and the setting is on, recalculate all nodes (avoid recursion). Toggling the setting calls `appState.recalculateAllDistances()`. Map pin, traceroute source, link profile and Request Echo already use `effectiveOwnCoordinate()`.
- `SettingsView` "Own Position": toggle "Use the connected node's position as my position"; replace the caption with "Used for the map pin, distances and directions. With the option on, the connected node's position is used while it reports one."

**Verify**: tests for `resolveOwnCoordinate` (four combinations + 0/0) and `SettingsService(defaults:)` default `false`.

**Verify (all)**: `swift test` → all pass; xcodebuild Debug build succeeds.

## Done criteria

- [ ] `grep -n "returnHops" MeshHessen/Services/MeshtasticProtocolService.swift MeshHessen/Views/TracerouteSheet.swift` matches in both files
- [ ] `grep -n "case neighborInfo" MeshHessen/Models/NodeInfoRequestType.swift` matches; `grep -n "ownPositionFromNode" MeshHessen/AppState.swift MeshHessen/Services/SettingsService.swift` matches
- [ ] `swift test` exits 0 with the new tests; xcodebuild Debug build succeeds; German strings added
- [ ] Only in-scope files changed; `plans/README.md` row updated

## STOP conditions

- `TracerouteResult` decoding of existing stored JSON breaks (a legacy test fails) — do not change `hops` semantics to fix it.
- A localisation key from Step 4 already exists with another meaning.
- The vector map needs a `map.html` change to show the extra lines (it should not — `setLines('neighbors', …)` takes any features).

## Maintenance notes

- Not verified on hardware: firmware answers neighbour-info requests only with the module enabled and at most every 3 minutes; the own-node dummy is copied from Android/Windows and should produce our node's table without adding a phantom neighbour.
- If plan 040 replaces `directContacts` with its link classification, keep the all-RF-links segments as a separate input to the neighbour layer.
- The "Me (source)" back row uses the current own coordinate, as Windows does (`preferMyPosition`).
