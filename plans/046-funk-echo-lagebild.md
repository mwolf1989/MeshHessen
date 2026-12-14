# Plan 046: Funk-Echo "Lagebild" (phosphor situation scope) and backlog requests with their real time

> **Executor instructions**: Follow this plan step by step. Commit after each step. Run every verification command before moving on. If anything in "STOP conditions" occurs, stop and report. When done, update this plan's row in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/Services/MeshtasticProtocolService.swift MeshHessen/AppState.swift MeshHessen/Models/RequestEchoModels.swift MeshHessen/Views/RequestEchoView.swift MeshHessen/Views/RequestEchoIndicator.swift MeshHessen/Views/RequestEchoRadarView.swift MeshHessen/Services/CachingTileOverlay.swift MeshHessen/Services/SettingsService.swift MeshHessen/Views/MapView.swift`

## Status

- **Priority**: P3
- **Effort**: L (Part A is S; Part B is the scope)
- **Risk**: LOW–MED (read-only feature; one hook in the packet path; image processing on the main actor must stay cheap)
- **Depends on**: none. Soft: 031 (its Step 4 adds `PacketTime.heardAt(rxTime:now:)` in `MeshHessen/Models/PacketTime.swift`; if it has not landed, add that file exactly as 031 specifies so 031 later finds it); 037/040 (may change how `NodeInfo.role` is stored — Step 5 does not depend on the string)
- **Category**: direction
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

Windows 1.7.3.6/1.7.3.7 added a fourth Funk-Echo tab, "🗺️ Lagebild": a fixed 76 km phosphor-green scope around our position on top of the configured raster map, where every decoded packet makes its sender light up, requests play a sonar ping, overheard exchanges draw rings and traceroutes animate their path. Windows 1.7.4 also stamps Funk-Echo requests with the time our node heard them and only announces requests from the last three minutes. The Mac drops every request that arrives while `isInitializing` is true — which on the Mac spans the whole handshake including channel loading — so the firmware's queued backlog never reaches the journal.

## Repo facts (read once)

- Target repo: `/Volumes/Dock/code/Private/mesh/MeshHessen`; tests `Tests/MeshHessenTests/` (Swift Testing), baseline 793 tests / 102 suites. New Swift files need no `project.pbxproj` change (folder-synced groups). Files using `Meshtastic_*(serializedBytes:)` need `import SwiftProtobuf` (Xcode `MemberImportVisibility`).
- Reference (READ-ONLY) `/Volumes/Dock/code/Private/mesh/mh_windowsclient` @ `bd288d2`:
  - `MeshhessenClient/Models/PacketObservation.cs` (60 lines: record, `IsBroadcast`, `IsReply`, `IsRequestTo` incl. admin port 6, `From(packet)` parses `RouteDiscovery`).
  - `MeshhessenClient/Models/ScopeProjection.cs` (109 lines: Web-Mercator world px, `ChooseZoom(min 6, max 11, maxUpscale)`, `ToScope`, `TileRect`, `TileRange`, haversine `DistanceKm`, `ClampToRim`).
  - `MeshhessenClient.Tests/ScopeTests.cs` (153 lines; observation tests 21–80, projection tests 82–152, helper uses radius 70).
  - `MeshhessenClient/RequestEchoWindow.Scope.cs` (925 lines): constants 24–31 (`ScopeRadiusKm = 76`, rings `{25, 50, 75}`, `ScopeTileUpscale = 2.0`), control bar 100–205 (TTL slider 30–60 step 5, brightness 20–100 step 5, "Router" checkbox, 250 ms age tick, routers redrawn every 60 s, 400 ms relayout debounce), `RelayoutScope` 210–233 (`r = min(w,h)/2 − 18`), `DrawScopeRouters` 259–299, `DrawScopeStatic` 301–371, `BuildScopeMapAsync` 373–431, `MapToPhosphor` 469–532 (luminance histogram inside the circle on every 2nd pixel, 3 %/97 % percentiles, flat-input fallback median ± 60, invert when median > 128, `pow(v, 1.5)`, vignette beyond 0.8 r to −60 %, 6-step ramp `#010503 #062418 #0C442E #146E4B #20A672 #4AE8A8`, brightness multiplies the ramp), `NotifyPacket` 536–583, `PlaceBlip` 585–645, `DrawTraceroutePath` 649–683, `AddPath` 685–792 (duration `clamp(length·3.3 ms, 700, 3000)`, relay dots pop in 220 ms when the stroke reaches them, names on path nodes), `PulseAt` (600 ms to r 16), `PlaySonarPing`/`PlayRingTo`/`ExpandRing` (1000 ms), `BlipAt` (450 ms), `AgeScopeItems` (fade over the last third of the TTL) 889–910.
  - Colours `RequestEchoWindow.cs` 51–54: `PhosBright #53FFB0`, `PhosMid #20C997`, `PhosDim #176B4E`, `PhosGrid #14523C`.
  - Event source: `Services/MeshtasticProtocolService.cs` ~1434 (inside `if (packet.From != 0 && !_isInitializing)`) raises `PacketObserved` at ~1524. Data sources `MainWindow.FunkEcho.cs` 244–251 (router supplier = `IsInfrastructure` = ROUTER, ROUTER_CLIENT, REPEATER, ROUTER_LATE — `Models/NodeInfo.cs` 227). Settings `FunkEchoScopeTtl` 45 (clamp 30–60), `FunkEchoScopeBrightness` 25 (20–100), `FunkEchoScopeRouters` true (`Services/SettingsService.cs` 43–45).
  - Backlog: `MainWindow.FunkEcho.cs` 44–81 (`fresh = TimestampUtc > now − 3 min` gates pulse/flyout/toast; unread still counts), timestamp `PacketHeardAt` (`MeshtasticProtocolService.cs` 5558: rx_time if ≥ 2020 and ≤ now + 5 min, else now).
- UI strings: English in code, German in `MeshHessen/Localizable.xcstrings` (only add keys). Texts: Windows `Strings.en.xaml` / `Strings.de.xaml` keys `StrFunkEchoScope*` (2254–2288).

## Current state (excerpts at `6a75d35`)

1. `MeshtasticProtocolService.swift` `recordRequestEcho(_:)` (~2405): `guard !isInitializing, SettingsService.shared.funkEchoEnabled, let event = RequestEchoClassifier.classify(myNodeId:packet:)` (timestamp defaults to `Date()`), then `telemetryDatabase.upsertRequestEcho(event, expected:)` and `appState?.registerRequestEcho(event)`. Called from three places in `handleMeshPacket`: `.decoded` (~764), client-side PKI (~793), channel-PSK fallback (~821). `isInitializing` is true from `initialize()` (~270) until after channel loading (~374).
2. `AppState.registerRequestEcho` (~88): `requestEchoUnread += 1; lastRequestEcho = event`. `RequestEchoIndicator.handle` (~100) pulses, shows the popover and posts a system notification for every `lastRequestEcho`; `RequestEchoView` (~40) reloads on it; the radar animates it.
3. `MessageNotificationService.messageDate(rxTime:now:)` (~68): rx_time ≥ 2020 else now (no future clamp) — do not reuse it here; use 031's `PacketTime.heardAt` (adds the 5-minute future clamp).
4. `RequestEchoView.swift`: `RequestEchoTab` (~275) `journal/statistics/radar`; `filterBar` (~89) holds the tab picker **and** range/type/search.
5. Tiles: `MapRuntimeConfiguration(settings:)` (`MapView.swift` ~552) gives `descriptor` and `offlineOnly`; `CachingTileOverlay(configuration:)` (`CachingTileOverlay.swift` ~57) with `loadTile(at:result:)` (~69) serves offline packages → cache → network with XYZ (OSM) `y`. Directories from `OfflineMapManager.refresh()` (`OfflineMapService.swift` ~490). Own position: `appState.effectiveOwnCoordinate()` (`AppState.swift` ~549).
6. `NodeInfo.role` is `String(describing: Meshtastic_Config.DeviceConfig.Role)` (`MeshtasticProtocolService.swift` ~4941, e.g. `"router"`, `"routerClient"`); `isInfrastructure` also includes `.clientBase` — do **not** reuse it for the scope.

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**: drift-check files, `MeshHessen/Models/NodeInfo.swift`, `MeshHessen/Models/PacketTime.swift` (only if 031 has not created it), new `MeshHessen/Models/PacketObservation.swift`, `MeshHessen/Models/ScopeProjection.swift`, `MeshHessen/Services/ScopePhosphor.swift`, `MeshHessen/Views/RequestEchoScopeView.swift`, `MeshHessen/Localizable.xcstrings`, new `Tests/MeshHessenTests/ScopeTests.swift`, `Tests/MeshHessenTests/RequestEchoTests.swift`.

**Out of scope**: storing observations (Windows stores nothing), vector-map rendering of the scope, zoom/pan, Windows' render probe, window placement (plan 047).

## Git workflow

Branch `feat/046-funk-echo-lagebild`; one conventional commit per step. Do not push.

## Steps

### Part A — backlog requests

#### Step 1: Journal backlog requests with their real time
- Add `nonisolated static func isFreshRequest(_ timestamp: Date, now: Date) -> Bool` (`now − timestamp ≤ 180 s`) to `RequestEchoClassifier`.
- In `recordRequestEcho`: classify immediately with `timestamp: PacketTime.heardAt(rxTime: packet.rxTime, now: Date())` (see Depends on). While `isInitializing`, do **not** compute the expectation yet — own position and channels are still pending during the handshake — but append the event (with `packet.channel`) to a private `pendingRequestEchoes` array (cap 200). Clear it in `initialize()` and `disconnect()`.
- Split the rest into `private func commitRequestEcho(_ event:)` (expectation → `upsertRequestEcho` → `appState?.registerRequestEcho(event, announce: RequestEchoClassifier.isFreshRequest(event.timestamp, now: Date()))`). Live events commit at once; right after `isInitializing = false` (~374) flush `pendingRequestEchoes` in order through `commitRequestEcho`. Freshness alone decides the announcement (a request heard one minute before connecting is still announced — Windows' 3-minute rule).
- `AppState.registerRequestEcho(_:announce:)`: always `requestEchoUnread += 1` and bump a new `requestEchoJournalRevision` (Int); set `lastRequestEcho = event` only when `announce`. `RequestEchoView` reloads (and clears unread) on `requestEchoJournalRevision` instead of `lastRequestEcho`; the indicator and radar keep reacting to `lastRequestEcho`, so backlog causes no pulse, popover, notification or ping.
- Note for the report: the Windows code still wraps the classifier in `if (!_isInitializing)` (`RouteDecodedData` ~2177); its 1.7.4 change is the rx_time stamp plus the 3-minute gate. Journaling the Mac's init-time backlog is a deliberate adaptation because the Mac's `isInitializing` window covers channel loading, where the firmware backlog arrives.

**Verify**: tests in `RequestEchoTests.swift`: `isFreshRequest` at 0 s / 179 s / 181 s; `classify(…, timestamp:)` keeps the passed time; if the buffer/flush decision is extracted as a pure helper, test that init-time events are buffered and flushed in order. `swift test`.

### Part B — the scope

#### Step 2: `PacketObservation` + hook
Port `PacketObservation.cs` as a `struct PacketObservation: Equatable, Sendable` (fromId, toId, portnum, hops via `RequestEchoClassifier.hops(of:)`, viaMqtt, timestamp, packetId, wantResponse, requestId, route, routeBack) with `isBroadcast` (`to == 0xFFFFFFFF || to == 0`), `isTraceroute`, `isReply`, `isAddressed(to:)`, `isRequest(to:)` (admin always counts) and `static func from(_ packet:, now:) -> PacketObservation?`. In `MeshtasticProtocolService` add `var onPacketObserved: ((PacketObservation) -> Void)?` (single owner, like `onDisplayFrame`) and call it next to each of the three `recordRequestEcho` calls, skipping `isInitializing` and own packets. A callback, not an observable "last observation" property — bursts must not coalesce.

**Verify**: port the six observation tests from `ScopeTests.cs` (21–80).

#### Step 3: `ScopeProjection`
Line-for-line port as a `struct` with `nonisolated static` helpers; `ChooseZoom(minZoom: 6, maxZoom: 11, maxUpscale:)`.

**Verify**: port the six projection tests (82–152) with the same numbers (Frankfurt 50.11/8.68, radius 70 km, 250 px).

#### Step 4: Phosphor mapping (pure)
`ScopePhosphor.map(rgba: [UInt8], width:, height:, centerX:, centerY:, radius:, brightnessPercent:) -> [UInt8]` porting `MapToPhosphor` (constants above; pixels outside the circle transparent). Channel order: Windows works on premultiplied **BGRA** (`px[i+2]` = R, `px[i]` = B; luminance `(299 R + 587 G + 114 B) / 1000`); the Mac buffer is **RGBA** (byte 0 = R) from a `CGContext` with `premultipliedLast` — map the indices accordingly and write ramp colours as R, G, B, 255. Keep the raw composite cached so the brightness slider only re-maps.

**Verify**: tests — a white image with black lines is inverted (lines bright, land dark); a black image keeps polarity; outside-circle pixels have alpha 0; brightness 50 halves the top ramp colour.

#### Step 5: Scope view
New `RequestEchoScopeView` (add `case scope` "🗺️ Lagebild" to `RequestEchoTab`):
- Header bar: "Show \(ttl) s" slider 30…60 step 5, "Map \(brightness) %" slider 20…100 step 5, "Routers" toggle; persist via new `SettingsService` keys `funkEchoScopeTtl` (45), `funkEchoScopeBrightness` (25), `funkEchoScopeRouters` (true), clamped on read. In `RequestEchoView.filterBar` hide range/type/search when `tab == .scope` (keep the tab picker).
- Layout on size change (debounce 400 ms): centre = `appState.effectiveOwnCoordinate()` (none → "No own position known…" status); radius 76 km, `r = min(w, h)/2 − 18`, `maxUpscale 2`. Fetch the tile range once per size via a `CachingTileOverlay` built like `MapView.applyBaseMap` (~1105) from `MapRuntimeConfiguration(settings:)` and an `OfflineMapManager` refreshed once; wrap `loadTile(at: MKTileOverlayPath(x:y:z:contentScaleFactor: 1))` in `withCheckedContinuation`, off the main actor, cancel on relayout. Composite with `CGContext` (interpolation `.none`), run `ScopePhosphor.map` off the main actor, show as `Image(decorative:)` `.interpolation(.none)`. No tiles → "No map tiles for this area…" but keep drawing nodes.
- Static layer (`Canvas`): rim, dashed rings 25/50 km + solid 75 km with "\(km) km" labels, crosshair, "N" mark, mast at the centre.
- Routers (toggle on): add `var isScopeRouter = false` to `NodeInfo`, set next to `isInfrastructure` (~4942) from the enum (`.router, .routerClient, .repeater, .routerLate` — not `.clientBase`) via a `nonisolated static func isScopeRouterRole(_:)` with a test; nodes with that flag and a position inside the rim → diamonds + short name; redraw every 60 s; blips/path dots at such nodes show only the hop suffix.
- Live layer (`TimelineView(.animation)` + `Canvas`), items keyed by start time: blip per observation at the sender's position (dot + short name + `↪n`; outside the rim → hollow dot at the rim with "\(name) · \(km) km (outside)"); heard again → extend TTL. Request to us or text DM → sonar ping (ring out, ring back, blip); other unicast to us → one ring in; overheard unicast between two located nodes → ring sender → receiver; broadcast → short pulse. Traceroutes (also from senders without position) → animated path through located stations (we are always the centre), dashed return leg after the forward leg. Fade over the last third of the TTL; 250 ms age tick. Footer "\(n) nodes on the map · last packet … · \(k) packets without position". Context menu on blips reuses `RequestEchoNodeMenu`.
- Register `coordinator.protocol_.onPacketObserved` in `.task` while the tab is shown; set nil on disappear.

**Verify**: `swift build`; xcodebuild Debug build; `swift test`.

## Done criteria

- [ ] `grep -n "guard !isInitializing" MeshHessen/Services/MeshtasticProtocolService.swift` no longer matches inside `recordRequestEcho`
- [ ] `onPacketObserved` is reached from all three decoded paths in `handleMeshPacket` (`.decoded`, client PKI, channel PSK) — directly or through one shared helper
- [ ] `swift test` exits 0 with the new tests; xcodebuild Debug build succeeds
- [ ] Only in-scope files changed; `plans/README.md` row updated

## STOP conditions

- `CachingTileOverlay.loadTile` cannot be called outside `MKMapView` (crash or never completes) — report; do not write a second tile fetcher that bypasses the cache.
- Rendering one live frame with ~100 items takes > 16 ms in a debug build — report before optimising.

## Maintenance notes

- Nothing is persisted except the three settings. The scope is not verified against a live mesh; a person should check a traceroute reply from a node without position, an overheard request/answer pair, and the backlog after a reconnect (journal rows with old times, no popover/notification).
- Windows' legend string still says "radius 70 km"; use 76 km in the Mac text.
