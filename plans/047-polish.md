# Plan 047: Polish — signature-policy texts, air-quality map layers, detachable map window, deprecated presets

> **Executor instructions**: Follow this plan step by step. Steps are independent — commit after each. **Before each step, run its "Check first" command; if the item is already done, skip the step and say so in your report.** Run every verification command before moving on. If anything in "STOP conditions" occurs, stop and report. When done, update this plan's row in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/Views/DeviceConfigView.swift MeshHessen/Models/MeshEnums.swift MeshHessen/Services/Environment/EnvironmentMetricInfo.swift MeshHessen/MeshHessenApp.swift MeshHessen/Views/MainView.swift MeshHessen/Views/MapView.swift MeshHessen/Services/SettingsService.swift MeshHessen/AppState.swift MeshHessen/Views/RequestEchoView.swift MeshHessen/Proto/meshtastic/config.proto`

## Status

- **Priority**: P3
- **Effort**: S–M (four small items; step 3 is the largest)
- **Risk**: LOW
- **Depends on**: none. Soft: 030 (if it has landed, step 4's proto test reads the updated `config.proto`); 046 (if it added `funkEchoScope*` settings, put the new window flags next to them)
- **Category**: direction
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

Small Windows 1.7.4 changes the Mac lacks: the packet-signature policy is described as an accept-only setting although it also decides whether the device signs; air-quality telemetry is stored but cannot be shown as a map layer; the map cannot be moved into its own window (PR #112), and windows that were open are not reopened; one modem-preset picker shows deprecated presets unmarked.

Checked and **not** planned: the deprecated-preset marker is already localized on the Mac (`String(localized: "Long Slow (deprecated)")`, `MeshEnums.swift` ~558), so Windows' "hard-coded German" bug does not exist here. The Mac has no T-Deck/quick-config preset picker (the quick configuration sets `.shortSlow` in code) and no MeshStick assistant.

## Repo facts (read once)

- Target repo `/Volumes/Dock/code/Private/mesh/MeshHessen`; Swift Testing in `Tests/MeshHessenTests/`, baseline 793 tests / 102 suites. UI strings: English in code + German in `MeshHessen/Localizable.xcstrings` (only add keys; old keys may stay stale). Bundle id `dev.marcelwolf.MeshHessen` (sandboxed: prefs in `~/Library/Containers/dev.marcelwolf.MeshHessen/Data/Library/Preferences/`).
- Reference (READ-ONLY) `/Volumes/Dock/code/Private/mesh/mh_windowsclient` @ `bd288d2`:
  - Signature texts: `MeshhessenClient/Resources/Strings.en.xaml` / `Strings.de.xaml` keys `StrSecSigPolicyCompatible`, `StrSecSigPolicyBalanced`, `StrSecSigPolicyStrict`, `StrNcDescSecSignaturePolicy` (lines 712–715 in both).
  - Air quality: `MeshhessenClient/Services/EnvironmentMetricInfo.cs` 88–113 — overlay metrics (no `Overlay: false`): `pm10_standard` (PM1.0, 0–50 step 10), `pm25_standard` (0–75 step 15), `pm100_standard` (PM10, 0–150 step 25), `co2` (400–2000 step 200, ppm), `voc_idx` (0–500 step 100), `nox_idx` (0–500 step 100), `formaldehyde` (0–200 step 40, 1 decimal). `pm40_standard` (PM4) is `Overlay: false` — not a map layer.
  - Map window: `MeshhessenClient/MainWindow.Map.cs` 755–900 (`MapOwnWindow_Click`, `MapBringBack_Click`, `OpenMapWindow`, placeholder "The map is in its own window." + "Bring back", `MapWindowOpen` kept when the app closes), reopen at start `MainWindow.xaml.cs` 636–665; strings `StrMapOwnWindow`, `StrMapInOwnWindow`, `StrMapBringBack` (lines 20–22). Echo window: `EchoWindowOpen` (`Services/SettingsService.cs` ~118).
  - Presets: changelog 1.7.4 ("(veraltet)" from language files and protobufs).

## Current state (excerpts at `6a75d35`)

1. `Views/DeviceConfigView.swift` ~1598: `Section("Packet signatures") { Picker("Signature policy", …) { Text(value.displayLabel) } ; Text("Strict hides nodes running older firmware. Enforcement is done by the device (firmware 2.8+).") }`; labels in `Models/MeshEnums.swift` ~596 (`Compatible` / `Balanced` / `Strict`).
2. `Services/Environment/EnvironmentMetricInfo.swift` ~82: `static let all` has `iaq` but no PM/CO₂/VOC/NOx/formaldehyde. Storage exists: `MeshtasticProtocolService.swift` ~3781 stores `.pm10Standard`, `.pm25Standard`, `.pm100Standard`, `.co2`, `.pmVocIndex` (`"pm_voc_index"`), `.pmNoxIndex` (`"pm_nox_index"`), `.formaldehyde` via `insertAirQualityTelemetry` → `insertVariant` → `telemetry_samples` (`TelemetryDatabaseService.swift` ~1076); `latestEnvironmentPerNode` (~1571) reads any registry column. Note `pm10Standard` = PM1.0 and `pm100Standard` = PM10 (`TelemetryPersistenceModels.swift` ~58, 197–199).
3. Map: only a tab (`MainView.swift` ~243 `MapView().tag(MainTab.map)`); `MapView` keeps per-instance `@State` (`offlineManager`, region …). "Show on map" callers set `appState.selectedTab = .map` (+ `mapFocusNodeId`): `AlertBellOverlay.swift` ~142, `TriangulationSheet.swift` ~169, `RequestEchoView.swift` ~211, `Services/Router.swift` ~35/87/156 → `MainView.consume` ~540. Scenes in `MeshHessenApp.swift`: main `WindowGroup` (with `WindowConstrainer` ~273 that only clamps to the screen), `Window` ids `dm`, `dashboard`, `display-mirror`, `request-echo`. No explicit frame autosave or restoration code (`grep -rn "frameAutosave\|restoration" MeshHessen` → nothing).
4. `MeshEnums.swift` ~554 `ModemPreset.displayLabel` hard-codes `longSlow`/`veryLongSlow` as deprecated; the generated Swift has only a doc comment (`Generated/config.pb.swift` ~1837 "marked as deprecated"), SwiftProtobuf has no runtime enum-option reflection. `DeviceConfigView.swift` ~2125 (Mesh Beacon "Offered modem preset") uses `protobufValueLabel(value)` → unmarked.

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**: drift-check files, `MeshHessen/AppState.swift` (`mapDetached`), `MeshHessen/Views/RequestEchoView.swift` (reopen flag), `MeshHessen/Localizable.xcstrings`, `Tests/MeshHessenTests/EnvironmentTests.swift`, `Tests/MeshHessenTests/Firmware28FeatureTests.swift`, new `Tests/MeshHessenTests/WindowStateTests.swift`.

**Out of scope**: new telemetry storage, dashboard metric lists, Windows' per-window position settings (AppKit handles frames), PM4/particle counts as layers.

## Git workflow

Branch `feat/047-polish`; one conventional commit per step. Do not push.

## Steps

### Step 1: Signature policy describes signing
**Check first**: `grep -n "Strict hides nodes" MeshHessen/Views/DeviceConfigView.swift` (match → not done).
Picker labels in `PacketSignaturePolicy.displayLabel`: "Compatible – do not sign, accept unsigned packets (default)", "Balanced – sign own broadcasts, still accept unsigned", "Strict – sign and drop unsigned packets (older nodes are ignored!)". Replace the caption with the English `StrNcDescSecSignaturePolicy` text. German from `Strings.de.xaml` 712–715.
**Verify**: `swift build`; extend `Firmware28FeatureTests.swift`: each label is non-empty and `.compatible` contains "do not sign".

### Step 2: Air-quality map layers
**Check first**: `grep -n "\"co2\"" MeshHessen/Services/Environment/EnvironmentMetricInfo.swift` (no match → not done).
Append an "Air quality" block to `EnvironmentMetricInfo.all` (before the virtual metrics) with Windows keys and scales: `pm10_standard`/`.pm10Standard` (0, 0–50, 10), `pm25_standard`/`.pm25Standard` (0, 0–75, 15), `pm100_standard`/`.pm100Standard` (0, 0–150, 25), `co2`/`.co2` (0, 400–2000, 200), `voc_idx`/`.pmVocIndex` (0, 0–500, 100), `nox_idx`/`.pmNoxIndex` (0, 0–500, 100), `formaldehyde`/`.formaldehyde` (1, 0–200, 40). Display names/units come from `TelemetrySeriesMetric` (check PM labels read "PM1.0", "PM2.5", "PM10"). Check that the metric selector in `Views/EnvironmentMapControls.swift` (~12) lists them without change.
**Verify**: `EnvironmentTests.swift`: the seven keys resolve, `metric(forColumn: "pm_voc_index")?.key == "voc_idx"`, `pm40_standard` is **not** in the registry, `columns` has no duplicates. `swift test`.

### Step 3: Map in its own window, reopen windows at start
**Check first** (behavioural; the planner could not read the sandboxed prefs): build and run the app, (a) move/resize the main window, quit with ⌘Q, relaunch — same frame? (b) open the Funk-Echo window, quit, relaunch — does it reopen by itself? Repeat once with System Settings → Desktop & Dock → "Close windows when quitting an application" on and once off. Add only what is missing and record the results in the report:
- Frames not kept → a tiny `NSViewRepresentable` that calls `window.setFrameAutosaveName("MainWindow")` once (before `WindowConstrainer`'s clamp ~273).
- Funk-Echo not reopened → the launch-time reopen below also covers it.

Implementation:
- New `Window("Map", id: "map")` scene in `MeshHessenApp.swift` hosting `MapView()` with the **main `WindowGroup`'s** environment modifiers (incl. `managedObjectContext`, `persistenceController`, `coordinator`, `appState`, locale, colour scheme, font, dynamic type — grep `MapView.swift` and the sheets it presents for `@Environment` first), `.defaultSize(width: 1100, height: 720)`.
- Two separate states: runtime `appState.mapDetached` (Bool, in memory — "is the map window on screen now") and persisted `SettingsService.reopenMapWindow` / `reopenFunkEchoWindow` (Bool, default false — read **only** at launch). Map window `onAppear` → `mapDetached = true`, `reopenMapWindow = true`; `onDisappear` → `mapDetached = false`, and `reopenMapWindow = false` **unless the app is terminating** (observe `NSApplication.willTerminateNotification` into a static flag). Same reopen flag for `RequestEchoView`.
- `MainView` map tab: when `appState.mapDetached`, show a placeholder (`ContentUnavailableView` "The map is in its own window." + "Bring back" → `dismissWindow(id: "map")` **and** `appState.mapDetached = false`, so the tab can never get stuck) instead of `MapView()` — never two live `MapView`s. Add "Open Map in Its Own Window" to the toolbar "Tools" menu (and a View-menu command) → `openWindow(id: "map")`.
- At launch (`MainView` `.task`, once): if `reopenMapWindow` → `openWindow(id: "map")`; if `reopenFunkEchoWindow` and Funk-Echo is not kiosk-locked → `openWindow(id: "request-echo")` (skip whatever the check showed macOS already does).
- "Show on map": in `MainView`, `.onChange(of: appState.selectedTab)` (becomes `.map`) and `.onChange(of: appState.mapFocusNodeId)` (non-nil) — when `mapDetached`, call `openWindow(id: "map")` to front the window; `mapFocusNodeId` is consumed by the window's `MapView` (the tab has none).
**Verify**: `swift build`; xcodebuild Debug build; `WindowStateTests.swift` for the termination-aware flag decision extracted as a pure function (`closing while terminating → keep`, `manual close → clear`). Manual: open map window → tab shows placeholder; "Show on map" from a node fronts the window; quit with it open → reopens on launch; close it → stays closed; "Bring back" always restores the tab.

### Step 4: Deprecated presets marked everywhere, pinned to the protos
**Check first**: `grep -n "protobufValueLabel(value)" MeshHessen/Views/DeviceConfigView.swift` near the "Offered modem preset" picker.
- `ModemPreset`: add `var isDeprecated: Bool { [.longSlow, .veryLongSlow].contains(self) }` as the single list; keep the two existing localized labels (`"Long Slow (deprecated)"`, `"Very Long Slow (deprecated)"`) unchanged so no new catalogue key is needed, and add a test that every `isDeprecated` case's label contains "deprecated".
- Mesh Beacon offer picker (~2125): use `value.displayLabel`.
- Test (`Firmware28FeatureTests.swift`): read `MeshHessen/Proto/meshtastic/config.proto` via `#filePath`, collect `ModemPreset` values whose option block contains `deprecated = true`, map names to cases (`LONG_SLOW` → `.longSlow` via raw value), and `#expect` the set equals `ModemPreset.allCases.filter(\.isDeprecated)`. A future proto update then fails the test instead of silently showing an unmarked preset.
**Verify (all)**: `swift test` → all pass; xcodebuild Debug build succeeds.

## Done criteria

- [ ] `grep -n "Strict hides nodes" MeshHessen/Views/DeviceConfigView.swift` → no match
- [ ] `grep -c "voc_idx\|nox_idx\|formaldehyde\|co2\"" MeshHessen/Services/Environment/EnvironmentMetricInfo.swift` ≥ 4
- [ ] `grep -n "id: \"map\"" MeshHessen/MeshHessenApp.swift` → match
- [ ] `swift test` exits 0 with the new tests; xcodebuild Debug build succeeds; only in-scope files changed; `plans/README.md` row updated

## STOP conditions

- Two `MapView` instances would be alive at once (e.g. the tab cannot drop its `MapView` while detached) — report; MapKit/WebView memory and the single-owner hooks are not designed for that.
- The proto test cannot locate `config.proto` from the test bundle — skip the test, keep the rest, report.

## Maintenance notes

- Step 3 is UI-only and was not run by the planner; the reopen flag must survive ⌘Q but not a manual close.
- If a later plan adds more `Window` scenes that should reopen, reuse the same termination-aware flag pattern.
