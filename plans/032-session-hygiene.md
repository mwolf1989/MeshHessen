# Plan 032: Session hygiene — ToRadio.disconnect, one BLE reader with safety poll and 3-strike link loss, config-only reconnect with Windows backoff, log header and crash logging

> **Executor instructions**: Follow this plan step by step. Steps are independent unless noted — commit after each. Run every verification command before moving on. If anything in "STOP conditions" occurs, stop and report. When done, update this plan's row in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/Services/MeshtasticProtocolService.swift MeshHessen/Services/BluetoothConnectionService.swift MeshHessen/AppCoordinator.swift MeshHessen/MeshHessenApp.swift MeshHessen/Services/AppLogger.swift MeshHessen/Services/ConnectionService.swift`

## Status

- **Priority**: P1
- **Effort**: L (four independent parts, S–M each)
- **Risk**: MED (touches teardown order, the BLE read path and the reconnect loop)
- **Depends on**: none. Plan 043 builds on the `BleLinkStats` type added here.
- **Category**: bug
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

1. The Mac drops the transport without telling the node. The firmware keeps the API session open until its 15-minute idle timeout; nRF52 firmware < 2.8.0 keeps Bluetooth **off** that long after a serial session. Windows 1.7.3.2 sends `ToRadio.disconnect` on every disconnect (button, quit, firmware update, watchdog), bounded to 1.5 s (1.7.4 moved it to its own thread). There is no quit hook on the Mac at all.
2. BLE: reads happen only on FROMNUM and after writes. If a notification is lost the queue sits until the next write. Failed reads are logged and forgotten, so a dead link is never declared dead. A refused FROMNUM subscription is only logged — no fallback polling.
3. Every reconnect re-downloads the whole NodeDB (random `want_config_id`). On weak BLE links that 40 s download is where the link drops again. Windows asks for config only (`69420`) when the same node answers. The Mac backoff (1/2/4/8/16/30 s, forever) also differs from Windows (5 s initial, 5 × 3 s, then 6/12/24/48/60 s, 15 attempts ≈ 7 min).
4. Bug-report logs carry no app/OS version, and crashes leave no trace in `meshhessen.log`.

## Repo facts (read once)

- Target repo: `/Volumes/Dock/code/Private/mesh/MeshHessen` — macOS 14+ Swift/SwiftUI; tests in `Tests/MeshHessenTests/` (Swift Testing). Baseline: `swift test` → 793 tests in 102 suites pass.
- Windows reference (READ-ONLY) `/Volumes/Dock/code/Private/mesh/mh_windowsclient` @ `bd288d2`:
  - `MeshhessenClient/Services/MeshtasticProtocolService.cs` `Disconnect()` / `SendDisconnectBestEffort()` 5129–5175; tests `MeshhessenClient.Tests/ProtocolDisconnectTests.cs` (once, BLE unframed, never sent without a live link, bounded).
  - `MeshhessenClient/Services/BleReadPump.cs` (151 lines, port 1:1), `BleLinkStats.cs` (enums `BleReadOutcome`, `BleDrainTrigger`, counters, `ToLogLine`), `BluetoothConnectionService.cs` 52–54 (poll 1.5 s with notify, 250 ms without), 255–303 (pump wiring, `LinkLost` → disconnect), 474 (`Signal(.Notify)`), 549 (`Signal(.Write)`); tests `MeshhessenClient.Tests/BleReadPumpTests.cs` (11 tests).
  - `Services/ReconnectBackoff.cs`, `Services/ReconnectCarryOver.cs`; `MeshtasticProtocolService.cs` `InitializeAsync(carry)` 287–470 and `WantConfigOnlyNonce` 3999–4011; `MainWindow.xaml.cs` `TryReconnectAsync` 2470–2630; tests `ReconnectBackoffTests.cs`, `ReconnectCarryOverTests.cs`.
  - `Services/Logger.cs` 39–100 (`DescribeBuild`, `WriteException`), `App.xaml.cs` 10–45.
- Mac facts verified at `6a75d35`: the replay cache of `VirtualNodeService` is **not** cleared on stop/reconnect (`clearReplayCache()` has no caller), so Virtual Node clients keep their node frames across a config-only reconnect. `ToRadio.disconnect` is `Meshtastic_ToRadio.disconnect: Bool` (`Generated/mesh.pb.swift` ~4803). Firmware-update flow: `FirmwareUpdateSession.releaseLink()` (~1050) → `AppCoordinator.disconnectForFirmwareUpdate()` → `disconnect()`; UF2 sends `enter_dfu_mode` first, BLE-DFU releases before the buttonless trigger (see README 025/026 learnings). Windows sends the goodbye in its firmware-update disconnect too (`MainWindow.FirmwareUpdate.cs` 136–160).

## Current state (excerpts at `6a75d35`)

1. `MeshtasticProtocolService.swift` `disconnect()` (4629) sets `isDisconnecting = true` first, then `connectionService?.disconnect()`; `sendRaw` (4890) refuses to send once `isDisconnecting` is set. Callers in `AppCoordinator.swift`: `disconnect()` 288, `handleLinkStale()` 1032 (sync), `teardownActiveConnection()` 1271 — each closes the transport on the next line. `MeshHessenApp.swift` has no `NSApplicationDelegateAdaptor`.
2. `BluetoothConnectionService.swift`: `requestDrain`/`runDrainLoop` (170–215), `startPolling()` 413 (250 ms, only when no FROMNUM characteristic), `drainFromRadio()` 438:
   ```swift
   } catch {
       releaseOperationTurn()
       guard isConnected else { return }
       AppLogger.shared.log("[BLE] Drain read failed: \(error.localizedDescription)", debug: true)
       return
   }
   ...
   guard !data.isEmpty else { return }
   ```
   `didUpdateNotificationStateFor` (687) only logs an error. `bleService` is one instance reused for every BLE connection.
3. `sendWantConfig()` (4701): `toRadio.wantConfigID = UInt32.random(in: 1..<0xFFFFFFFF)`. `initialize()` (265) zeroes `myNodeId`, then waits ≤15 s for `configComplete` (or infers it after 2 s idle), then waits for the node count to be stable 3 s.
4. `AppCoordinator.swift` `backoffDelay` (1244): "1, 2, 4, 8, 16, 30, 30, 30…", `scheduleReconnect()` (1210) never gives up. `performConnect(…, isReconnect:)` 913.
5. `AppLogger.swift` writes through `queue.async` (background QoS), no header line.

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**: the six files in the drift check, new `MeshHessen/Services/BleReadPump.swift`, `MeshHessen/Services/BleLinkStats.swift`, `MeshHessen/Services/ReconnectBackoff.swift`, `MeshHessen/Localizable.xcstrings` (add keys only), new tests `Tests/MeshHessenTests/SessionHygieneTests.swift`, `Tests/MeshHessenTests/BleReadPumpTests.swift`.

**Out of scope (N/A on macOS or owned elsewhere)**: BLE connection-interval requests, "gentle Bluetooth mode", stale-bond classifier and unpair dialog (CoreBluetooth has no API), the drop-storm hint dialog, header 📶/link-stats UI and LOGRADIO (plan 043).

## Git workflow

Branch `fix/032-session-hygiene`; one conventional commit per step. Do not push.

## Steps

### Step 1: ToRadio.disconnect on every disconnect, and on quit
- In `MeshtasticProtocolService` add `nonisolated static func makeDisconnect() -> Meshtastic_ToRadio` and `func closeSession(timeout: Duration = .milliseconds(1500)) async`. It sends once per session (flag reset in `initialize()`), only when `connectionService?.isConnected == true` and `!isDisconnecting`, bypassing the `isDisconnecting` guard of `sendRaw` by being called **before** `disconnect()`. Bound it with an **unstructured** write `Task` raced against the timer (e.g. a `CheckedContinuation` resumed once by whichever finishes first; the write task is left to finish on its own). Do **not** use `withTaskGroup`: it waits for every child, and the transports' continuation-based writes ignore cancellation (BLE write-with-response runs to its 10 s timeout), so a group would block. Log "Sent ToRadio.disconnect" / "ToRadio.disconnect not confirmed within 1.5 s".
- `AppCoordinator`: `await protocol_.closeSession()` before `protocol_.disconnect()` in `disconnect()` and `teardownActiveConnection()`. `handleLinkStale()` is sync: move its body into `Task { @MainActor in … }` with the `closeSession()` await first and the guards re-checked after it. `disconnectForFirmwareUpdate()` goes through `disconnect()` and therefore sends it too — same as Windows.
- Quit hook: add `final class AppDelegate: NSObject, NSApplicationDelegate` (new file or in `MeshHessenApp.swift`) wired with `@NSApplicationDelegateAdaptor`. `applicationShouldTerminate` returns `.terminateLater` when `AppIntentCoordinatorProvider.shared.coordinator?.appState.connectionState` is connected/connecting, runs `await coordinator.disconnect()` capped at 5 s (Windows' teardown limit), flushes the logger (Step 4), then `NSApp.reply(toApplicationShouldTerminate: true)`. Otherwise `.terminateNow`.

**Verify**: `SessionHygieneTests` with a fake `ConnectionService` recording writes (copy `IdleConnection` from `FirmwareWizardLogicTests.swift` ~424): (a) serial — exactly one framed write `0x94 0xC3 …` that parses to `disconnect == true`; a second `closeSession()` writes nothing; (b) BLE type — the write is the raw protobuf; (c) `isConnected == false` → no write; (d) a fake whose `write` suspends for 10 s and ignores cancellation → `closeSession()` returns in < 2 s.

### Step 2: One BLE reader (port `BleReadPump` + `BleLinkStats`)
- `BleLinkStats.swift`: port the enums and counters (lock-protected), `Snapshot`, `emptyReadPercent`, `toLogLine()`. Drop Windows-only fields (`IntervalMs`, `LinkTimeoutMs`, `Latency`, `ConnParamsRequest`, `Mode`); keep `connectRssiDbm`. Fill it from the last scan RSSI of the target peripheral (`discoveredPeripherals` entry — the usual path is scan in the sheet, pick, connect via the known-peripheral branch, so the `didDiscover` of the connect itself rarely happens), else from a `didDiscover` during connect, else nil.
- `BleReadPump.swift`: CoreBluetooth-free type (actor or lock-protected class) with injected `readOnce: () async -> BleReadResult`, `onData`, `stats`, `pollInterval`, `maxConsecutiveFailures = 3`, injectable `delay`. Same semantics: signals coalesce, strongest trigger wins (write = initial > notify > poll); drain reads until empty; after `.write`/`.initial` retry an empty read 3 × 100 ms; data resets the failure counter and the retry budget; a failure returns and waits for the next trigger; the 3rd consecutive failure calls `onLinkLost` exactly once and the pump stops.
- `BluetoothConnectionService`: replace `requestDrain`/`runDrainLoop`/`startPolling`/`drainFromRadio` with one pump per connection (create in `didDiscoverCharacteristicsFor` after `setConnected(true)`, cancel in `disconnect()` and `didDisconnectPeripheral`; reset stats per connection because the service instance is reused). `readOnce` keeps the existing `waitForOperationTurn`/`readWithResponse`/`releaseOperationTurn` sequence and maps errors to `.failed`. Signals: `.initial` on connect, `.notify` on FROMNUM, `.write` after both write types. The pump starts before the subscription result is known, so its poll interval must be changeable while running (start at 250 ms; switch to 1.5 s when `didUpdateNotificationStateFor` reports success **for the FROMNUM UUID** — plan 043 adds a second subscription to the same delegate method; stay at 250 ms and log the fallback when FROMNUM is missing or the subscription failed). `onLinkLost` → log "[BLE] Link lost: … — disconnecting so the reconnect can take over" → `disconnect()` (its `onConnectionStateChanged(false)` reaches `handleUnexpectedDisconnect`, which reconnects). Log `toLogLine()` every 10 min and on disconnect.

**Verify**: `BleReadPumpTests.swift` ports all 11 Windows tests (drain until empty in order; notify stops at first empty; write retries empty reads; write gives up after the budget; 3 failures → link lost exactly once; success resets the counter; thrown errors count as failures; run loop wakes on signal and polls on its own; signals coalesce to the strongest; log line carries the numbers; empty-percent is 0 before the first read). Use a scripted reader and an immediate `delay`.

### Step 3: Config-only reconnect and Windows backoff
- `MeshtasticProtocolService`: `nonisolated static let wantConfigOnlyNonce: UInt32 = 69420` (reuse `VirtualNodeReplayCache.configOnlyNonce`); random nonces must exclude 69420/69421. `initialize(expectingNode: UInt32? = nil)`: with a value, send 69420; after config is complete (received **or** inferred/forced — both paths) compare `myNodeId` with the expected node. Different node → log "Node changed on reconnect (expected …, got …) — requesting the full config", reset `configComplete`, send a random nonce and wait again (15 s). Same node → skip the node-count stability wait. No firmware gate (older firmware treats 69420 as an ordinary nonce — Windows does the same).
- `AppCoordinator`: capture `appState.myNodeInfo?.nodeId` (`protocol_.myNodeId` is private; `myNodeInfo` is not reset on the reconnect path) into `reconnectExpectedNode` **before** teardown in `handleUnexpectedDisconnect`/`handleLinkStale`; pass it only on `performConnect(isReconnect: true)`. Clear it (full download) when a reconnect follows a NodeDB reset, `resetConfiguration`, `factoryResetDevice` or a backup restore (`pendingLocalNodeDatabaseReset`, `performAdminAction` ~536, `restoreConfigurationBackup`). `connect()` (user or firmware-assistant reconnect) always does a full download.
- `ReconnectBackoff.swift`: port `InitialDelay(recentDrops)`, `RetryDelay(failedAttempt)`, `maxAttempts = 15`, `quickAttempts = 5`. Replace `backoffDelay`: attempt 1 waits `initialDelay(recentDrops:)`, attempt n ≥ 2 waits `retryDelay(n − 1)`. `recentDrops` = unexpected BLE drops in the last 10 min (a small `[Date]` in the coordinator, cleared on user `connect()`); 0 for serial/TCP. The expected-settings-write path keeps `reconnectAttempt = 0` but now waits the 5 s initial delay. **Decision (confirmed by the maintainer on 2026-12-14): give up after 15 attempts like Windows** — set `.error(String(localized: "Reconnect failed after 15 attempts"))` and log "[RECONNECT] All reconnect attempts failed". Report this behaviour change.

**Verify**: port `ReconnectBackoffTests` (both theories and the 6–8 min total) into `SessionHygieneTests`. Add: `sendWantConfig` with config-only writes `wantConfigID == 69420` (fake connection); a pure `static func configOnlyVerdict(expected:answered:)` returns `.keep` / `.fullDownload`; random nonce never equals 69420/69421 (property over 10 000 draws is enough).

### Step 4: Log header and crash logging
- `AppLogger`: `static func describeBuild(bundle: Bundle = .main, processInfo: ProcessInfo = .processInfo) -> String` → `"v1.2.1 (42) | macOS 15.2 (Build 24C101) | arm64"`; write `=== MeshHessen started ===`, `Version: …`, `Log file: …` at init. Add `func logSync(_:)` (writes on the caller's thread under a lock) and `func flush()` (`queue.sync {}`).
- In `MeshHessenApp.init` (or the AppDelegate's `applicationWillFinishLaunching`): `NSSetUncaughtExceptionHandler` → `logSync("[FATAL] Uncaught exception: name, reason, callStackSymbols")`. This catches Objective-C exceptions only; Swift traps (`fatalError`, force-unwrap, array bounds) are signals and are **not** caught — say so in a code comment and write a header line pointing at macOS crash reports (`~/Library/Logs/DiagnosticReports`). Signal handlers are deliberately not part of this plan (hard to keep async-signal-safe in Swift; macOS already writes a crash report).

**Verify**: unit-test `describeBuild` with a test bundle dictionary/process info (contains version and "macOS").

**Verify (all)**: `swift test` → all pass; xcodebuild Debug build succeeds.

## Done criteria

- [ ] `grep -n "UInt32.random(in: 1..<0xFFFFFFFF)" MeshHessen/Services/MeshtasticProtocolService.swift` → no match in `sendWantConfig`
- [ ] `grep -n "func startPolling\|func runDrainLoop" MeshHessen/Services/BluetoothConnectionService.swift` → no matches
- [ ] `grep -n "NSApplicationDelegateAdaptor" MeshHessen/MeshHessenApp.swift` → one match
- [ ] `swift test` exits 0 with the new suites; xcodebuild Debug build succeeds
- [ ] Only in-scope files changed; `plans/README.md` row updated

## STOP conditions

- `closeSession()` cannot be bounded without making `MeshtasticProtocolService.disconnect()` async across more than the three coordinator call sites.
- A firmware-update test (`FirmwareWizardLogicTests`, `DfuUpdaterTests`) fails because of the extra write during `disconnectForFirmwareUpdate()`.
- The pump needs CoreBluetooth types in its interface to be testable.
- `initialize()` turns out to be called from somewhere other than `performConnect`.

## Maintenance notes

- Not verified on hardware. Person to check: (1) nRF52 on firmware < 2.8 — serial session, disconnect, BLE available immediately; (2) quit with BLE connected — log shows "Sent ToRadio.disconnect", app exits within 5 s; (3) ESP32 Wi-Fi OTA and UF2 still work (the goodbye goes to a device that is already rebooting — best effort, must not delay the release noticeably); (4) BLE reconnect after power-cycling the node logs "config only", node list stays visible; (5) swap devices on the same serial port while reconnecting → full download.
- Windows' initial delay grows with recent BLE drops only because Windows also shows a drop-storm hint; the Mac keeps the counter for the delay only.
- `BleLinkStats` is the data source for plan 043's header popover.
