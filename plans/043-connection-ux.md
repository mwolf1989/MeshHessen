# Plan 043: Connection UX — TCP favourites, recent hosts and Bonjour search; auto-connect at launch; own battery and BLE signal in the toolbar; node log over Bluetooth

> **Executor instructions**: Follow this plan step by step. Steps are independent unless noted — commit after each. Run every verification command before moving on. If anything in "STOP conditions" occurs, stop and report. When done, update this plan's row in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/Views/ConnectSheetView.swift MeshHessen/Services/SettingsService.swift MeshHessen/Views/SettingsView.swift MeshHessen/Views/MainView.swift MeshHessen/Services/BluetoothConnectionService.swift MeshHessen/AppCoordinator.swift MeshHessen/Info.plist`

## Status

- **Priority**: P3
- **Effort**: M (four S–M items)
- **Risk**: LOW–MED (Step 2 connects without a click; Step 4 adds a GATT subscription)
- **Depends on**: **032** (hard: `BleLinkStats`, the pump wiring in `BluetoothConnectionService.swift`); **031** (soft: single battery value / 🔌 rule — reuse its helper if it landed)
- **Category**: direction
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

Windows 1.7.3.5 – 1.7.4 made connecting easier: the TCP host field became a list of named favourites (★), recently used addresses with the node's name (🕘) and nodes found on the local network (🔍, mDNS like the phone apps) (#113); an option connects to the last device at start (#99); the header shows the connected node's battery and, on Bluetooth, the signal strength with live link counters; and a debug option mirrors the node's own log over Bluetooth. The Mac has a single `lastTcpHost` field and none of the rest.

## Repo facts (read once)

- Target repo: `/Volumes/Dock/code/Private/mesh/MeshHessen` — macOS 14+ Swift/SwiftUI; tests in `Tests/MeshHessenTests/` (Swift Testing). Baseline: `swift test` → 793 tests in 102 suites pass.
- Windows reference (READ-ONLY) `/Volumes/Dock/code/Private/mesh/mh_windowsclient` @ `bd288d2`:
  - `MeshhessenClient/Models/TcpEndpoint.cs` (125 lines: `TcpEndpoint`, `TryParseAddress` incl. IPv6, `TcpEndpointLists.Remember` (max 8, keeps known name), `SetFavorite` (sorted by name), `BuildChoices` (★ → 🕘 → 🔍, de-duplicated by address)); `MainWindow.TcpHosts.cs` (remember on connect, `NoteTcpNodeName`, ★ dialog `TcpFavoriteDialog.cs`, 🔍 3 s search); `Services/MdnsDiscovery.cs` 8–25 (`DisplayName` = "SHORT (!id)" from TXT `shortname`/`id`). Raw mDNS packet parsing is **not** needed on macOS (`NWBrowser`). Tests: `MeshhessenClient.Tests/IssueFollowupTests.cs` (grep `TcpEndpoint`).
  - `MainWindow.AutoConnect.cs` (64 lines), setting `AutoConnectOnStart` default false (`Services/SettingsService.cs` 78).
  - `Models/BatteryDisplay.cs` (31 lines: >100 = 🔌, `🔋 87 %`, voltage-only `🔋 3.98 V`, amber < 50, red < 20), `MainWindow.OwnBattery.cs` (never blank an already shown value).
  - `MainWindow.Ble.cs` 37–110 (📶 text, tooltip/popup with the stats text and "Copy"; RSSI wording good ≥ −70, fair ≥ −85, weak).
  - `Services/BluetoothConnectionService.cs` 64–70, 107–109 (LOGRADIO `5a3d6e49-06e6-4423-9944-e9de8cdf9547`, legacy `6c6fd238-78fa-436b-aacf-15c5be1ef2e2`), 636–725 (subscribe/unsubscribe, 45 s "no record" hint, `LogRecord` → `[NODE] LEVEL source: message`).
- Mac: `Meshtastic_LogRecord` exists (`Generated/mesh.pb.swift` ~3765). `Info.plist` has `NSLocalNetworkUsageDescription` (plan 025) but **no `NSBonjourServices`** — `NWBrowser` for `_meshtastic._tcp` needs it. Entitlements already include `network.client`. `NodeInfo.batteryLevel` is a non-optional `UInt32` (0 = unknown *or* empty), `voltage: Float`. CoreBluetooth can read a connected peripheral's RSSI (`readRSSI()`), which Windows cannot.

## Current state (excerpts at `6a75d35`)

1. `Views/ConnectSheetView.swift` `tcpFields` (~188): two `TextField`s bound to `tcpHost`/`tcpPort`; `loadDefaults()` (~208) reads `settings.lastTcpHost`/`lastTcpPort`; `connect()` (~216) writes them before connecting.
2. `Services/SettingsService.swift` `lastTcpHost` (217), `lastTcpPort` (233), `lastConnectionType` (251), `lastComPort` (201), `lastBluetoothDeviceIdentifier`/`Name`; no list-valued settings (per-node values use one key per node, ~1041).
3. `Views/MainView.swift` toolbar `.principal` (~306): status dot, `statusText`, node id. No battery, no BLE signal.
4. `Services/BluetoothConnectionService.swift` `didDiscoverCharacteristicsFor` (596) discovers exactly `[toRadio, fromRadio, fromNum]`.
5. `Views/SettingsView.swift` "Last Used Connection" (250), `DebugSettingsPane` "Debug Logging" (805).

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**: the seven files in the drift check, new `MeshHessen/Models/TcpEndpoint.swift`, `MeshHessen/Services/MeshtasticServiceBrowser.swift`, `MeshHessen/Models/BatteryDisplay.swift` (unless 031 created an equivalent), `MeshHessen/Views/ConnectionHeaderIndicators.swift`, `MeshHessen/Localizable.xcstrings` (add keys only), new `Tests/MeshHessenTests/ConnectionUXTests.swift`.

**Out of scope**: Windows' raw mDNS socket code, BLE connection-interval/gentle mode, pairing management (N/A on macOS), the drop-storm hint.

## Git workflow

Branch `feat/043-connection-ux`; one conventional commit per step. Do not push.

## Steps

### Step 1: TCP favourites, recents and Bonjour search
- `Models/TcpEndpoint.swift`: port `TcpEndpoint` (`host`, `port`, `name`, `address`, `sameAddress`, `Codable`), `tryParseAddress` (host, host:port, [v6], [v6]:port, bare v6; default 4403), `TcpEndpointLists.remember` (max 8), `setFavorite`, `removeFavorite`, `buildChoices(favorites:recent:discovered:) -> [TcpHostChoice]` with kind ★/🕘/🔍 and label "name · address".
- `SettingsService`: `tcpFavoriteHosts` and `tcpRecentHosts` as JSON-encoded `[TcpEndpoint]` under one key each (follow the `access`/`withMutation` pattern of `lastTcpHost`). Migration: when `tcpRecentHosts` is empty and `lastTcpHost` is set, seed it with that address.
- `MeshtasticServiceBrowser` (`@MainActor @Observable`): `NWBrowser(for: .bonjourWithTXTRecord(type: "_meshtastic._tcp", domain: nil), using: .tcp)`, runs 3 s; for each result read TXT `shortname`/`id` (name "SHORT (!id)", Windows `MdnsService.DisplayName`) and resolve host:port **without opening the API port** — an `NWConnection` to the service would start an API session on every node found and might displace a client already connected there. Use `NetService(domain:type:name:).resolve(withTimeout: 3)` (or dns_sd `DNSServiceResolve`) and take `hostName` (the node's `.local` name, stable across DHCP) and `port`; fall back to the first IPv4 of `addresses`. Add `NSBonjourServices = ["_meshtastic._tcp"]` to `Info.plist`.
- `ConnectSheetView.tcpFields`: host `TextField` plus a `Menu` (or combo `Picker`) listing the choices; picking one fills host and port. Buttons ★ (sheet: name field, Save / Rename / Remove — port `TcpFavoriteDialog`) and 🔍 ("Searching the local network…", "Found N nodes", "No Meshtastic node answered"). After `.connected` over TCP, `remember` the address; when `appState.myNodeInfo` becomes known, store its long name on the recent entry (`NoteTcpNodeName`). Replace the single host/port row in `SettingsView` "Last Used Connection" with a read-only count + "Clear recent hosts" button.

**Verify**: `ConnectionUXTests` port the `TcpEndpoint` tests of `MeshhessenClient.Tests/IssueFollowupTests.cs` 20–95: `Address_parses_with_and_without_port` (theory incl. `[fe80::1]:4500` and bare IPv6), `Address_rejects_what_is_no_address`, `Endpoint_line_keeps_any_name` (adapt to the Codable round-trip), `Recent_addresses_are_newest_first_without_doubles` (case-insensitive host, other port = other node, cap 8, keeps known name), `Host_list_shows_favourites_then_recent_then_found_each_address_once` (rename, sort, de-dup, remove twice); settings round-trip with `SettingsService(defaults:)` on a UUID suite; TXT → display name.

### Step 2: Auto-connect at launch (default off)
- `SettingsService.autoConnectOnStart: Bool` (default false) + toggle "Connect to the last used device at launch" in "Last Used Connection".
- `AppCoordinator.autoConnectIfEnabled()` called once from `MainView`'s `.task` (guard with a coordinator flag so a second window does not repeat it): not connected; by `lastConnectionType` — serial: `lastComPort` must be in `SerialConnectionService.availablePorts`, else log "[AutoConnect] last serial port not present"; Bluetooth: `lastBluetoothDeviceIdentifier` must be set, **wait until the central is `.poweredOn`** (expose a small `await bleService.waitUntilPoweredOn(timeout: 5 s)`; a scan before that silently does nothing), run `startBLEScanning()` for up to 8 s and connect only when the stored identifier appears in `discoveredBLEDevices` (Windows scans first and pre-selects); if it does not appear, log "[AutoConnect] last Bluetooth device not found — not connecting" and stay `.disconnected` without an error (the plain `connect` path would scan 20 s and end in `.error`); TCP: the last used address `lastTcpHost`/`lastTcpPort` (not the name-sorted favourites), skip when empty. Show "Connecting automatically to \(target)…" via `protocolStatusMessage`. Kiosk mode does not block it (it locks features, not connecting).

**Verify**: unit-test a pure `static func autoConnectTarget(settings:availablePorts:) -> (ConnectionType, ConnectionParameters)?` (serial port missing → nil; BLE without identifier → nil; TCP returns `lastTcpHost:lastTcpPort` even when favourites exist; empty host → nil; setting off → nil).

### Step 3: Own battery and BLE signal in the toolbar
- `BatteryDisplay` (plan 031 adds `NodeInfo.isExternallyPowered` and a computed `battery` string — if it landed, build on those instead of re-deriving the >100 rule; grep `isExternallyPowered`): `headerText(level:voltage:)` (>100 → "🔌", level → "🔋 87 %", voltage only → "🔋 3.98 V", else ""), `warnColor(level:)` (amber < 50, red < 20, none for > 100), `tooltip`. Treat `batteryLevel == 0 && voltage == 0` as "not reported" (non-optional `UInt32`); keep the last shown value when an update carries no metrics (Windows `UpdateOwnBatteryIndicator`).
- `ConnectionHeaderIndicators` in the `.principal` toolbar item after the node id: battery of `appState.myNodeInfo.flatMap { appState.node(forId: $0.nodeId) }` (`protocol_.myNodeId` is private); on BLE "📶 −87 dBm" from `BleLinkStats.connectRssiDbm`. Optional, beyond Windows: refresh every 10 s with `peripheral.readRSSI()` while connected (macOS allows it; store as `liveRssiDbm`) — skip if it complicates the operation-turn serialisation. `.help` shows the stats text; a click opens a `.popover` with the `BleLinkStats` snapshot as text (reads, empty %, failures, notifies, drains by trigger, writes, poll interval, uptime) refreshed every 2 s, plus a "Copy" button (`NSPasteboard`). RSSI wording: good ≥ −70, fair ≥ −85, weak.

**Verify**: tests for `BatteryDisplay` (101 → 🔌 and no warn colour; 45 → amber; 15 → red; 0/0 → ""; voltage only) and for the RSSI wording thresholds.

### Step 4: Debug option "Read node log over Bluetooth" (default off)
- `SettingsService.bleNodeLogEnabled` (default false) + toggle in `DebugSettingsPane` with the caption "The node must have 'Debug log over API' enabled in its Security settings. Every line costs Bluetooth airtime."
- `BluetoothConnectionService`: add both LOGRADIO UUIDs to the `discoverCharacteristics` list and keep the found one; `setNodeLog(enabled:)` → `setNotifyValue(true/false, for:)` (also on connect when the setting is on; react to the setting while connected). In `didUpdateValueFor` route LOGRADIO values to `NodeLogFormatter.line(from: Data) -> String?` (decode `Meshtastic_LogRecord`, "[NODE] WARN source: message", trailing newlines trimmed; undecodable → nil, logged at debug). Write lines with `AppLogger.shared.log(…, debug: true)`. After 45 s without a record log the Windows hint. Missing characteristic → "[NODE] Node log requested, but the device has no LOGRADIO characteristic".
- These records must never reach `onDataReceived`.

**Verify**: `NodeLogFormatter` tests (each level, empty source, garbage bytes → nil). `import SwiftProtobuf` in the formatter file (MemberImportVisibility, see README learnings).

**Verify (all)**: `swift test` → all pass; xcodebuild Debug build succeeds.

## Done criteria

- [ ] `plutil -p MeshHessen/Info.plist | grep -A2 NSBonjourServices` → `_meshtastic._tcp`
- [ ] `grep -n "5a3d6e49-06e6-4423-9944-e9de8cdf9547" MeshHessen/Services/BluetoothConnectionService.swift` → match
- [ ] `swift test` exits 0 with the new tests; xcodebuild Debug build succeeds
- [ ] Only in-scope files changed; `plans/README.md` row updated

## STOP conditions

- Plan 032 is not merged (`BleLinkStats` missing) — do Steps 1, 2 and the battery half of 3 only, and report.
- `NWBrowser` returns no TXT records or cannot resolve host:port inside the sandbox — keep favourites/recents, drop 🔍, report.
- Adding LOGRADIO to characteristic discovery breaks connecting to firmware without it (it must be optional).

## Maintenance notes

- Not verified on hardware. Person to check: Bonjour search finds an ESP32 node on the same Wi-Fi (macOS shows the local-network prompt once); auto-connect for each transport, including Bluetooth switched off at launch; battery 🔌 on USB power; RSSI refresh; node log with `debug_log_api_enabled` on.
- The legacy LOGRADIO characteristic (firmware < 2.5) may carry plain text instead of `LogRecord`; Windows parses both as `LogRecord`. If records come back nil on old firmware, fall back to UTF-8 text.
