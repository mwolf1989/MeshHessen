# Plan 030: Protobufs are on the 2.8.4 nightly (`baf8ce9`), the same pin as the Windows client

> **Executor instructions**: Follow this plan step by step. Run every verification command and confirm the expected result before moving on. If anything in "STOP conditions" occurs, stop and report. Do not improvise. When done, update this plan's row in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/Proto MeshHessen/Generated MeshHessen.xcodeproj/project.pbxproj`
> Any change under `Proto/` or `Generated/` since `6a75d35` is a STOP condition, because someone may already have updated the protos.

## Status

- **Priority**: P1 (gate for 036 and 045)
- **Effort**: S
- **Risk**: LOW–MED (regenerated code; the change is additive, see "Repo facts")
- **Depends on**: none
- **Category**: direction
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

The Mac protos are at v2.8.2 (`ffd5ad4`). Windows 1.7.4 moved to the 2.8.4 nightly `baf8ce9`. Without the new fields the Mac cannot read the typed device notifications (plan 036) or the nRF52 bootloader version and BLE address that the firmware assistant needs (plan 045). It also shows new hardware such as Meshnology W15 or M5Stack SolarNode as `HW(153)`. `MeshHessen/Proto/README.md` currently claims v2.8.2 is "the same pin the Windows client uses". That is wrong today and becomes true after this plan.

## Repo facts (read once)

- Proto sources: `MeshHessen/Proto/meshtastic/*.proto` (12 files). Generated code: `MeshHessen/Generated/*.pb.swift`. The procedure (delete `option swift_prefix = "";`, regenerate, flatten the folder) is in `MeshHessen/Proto/README.md` and plan `002-protobuf-v2.8.2-and-firmware-capabilities.md`, steps 2–4. Every proto file is listed in `membershipExceptions` in `project.pbxproj` (~lines 23–35).
- Windows pin (READ-ONLY): `git -C /Volumes/Dock/code/Private/mesh/mh_windowsclient ls-tree HEAD protobufs` → `baf8ce972e8d13d7ff39aa0549e2b7c86b1b4f48`. Windows makes no hand changes for the new hardware or sensor names; it only logs `bootloader=0x…` in its metadata line (`MeshhessenClient/Services/MeshtasticProtocolService.cs` ~4459).
- The planner verified these points in a scratch clone:
  - The 12 Mac files equal upstream `ffd5ad4` minus the `swift_prefix` line.
  - At `baf8ce9` the import set is unchanged: still only the 12 files plus `google/protobuf/descriptor.proto`. No new file goes into `Proto/` and `project.pbxproj` does not change.
  - Regenerating with `protoc-gen-swift 1.41.0` gives byte-identical output for the three protos whose generated code does not change (`connection_status`, `portnums`, `xmodem`). So the local plugin matches what produced the current files, and it works with the SwiftProtobuf 1.35.0 runtime.
  - No public declaration disappears. `Meshtastic_Waypoint` and `Meshtastic_DeviceMetadata` move to `_storage`-backed properties, which keeps the same API.
- Generated spellings, verified: `Meshtastic_ClientNotification.type` (`.NotificationType`, 50 values 0–49 from `.unset` to `.unsignedIdentityUpdateIgnored`; value 42 is `.channelNamePresetMistypeClearName`), `Meshtastic_DeviceMetadata.bleAddress` (String), `.bootloaderVersion` (UInt32), `Meshtastic_HardwareModel.meshnologyW15` / `.m5StackSolarNode` / `.virtualNode`, `Meshtastic_TelemetrySensorType.ina228` / `.max31865` / `.sgp40`, `Meshtastic_AdminMessage.OneOf_PayloadVariant.playRingtoneRequest`.

### Every schema change `ffd5ad4` → `baf8ce9` in the copied files

| File | Change | Handling here |
|---|---|---|
| mesh.proto | `HardwareModel` + `MESHNOLOGY_W15 = 153`, `M5STACK_SOLAR_NODE = 154`, `VIRTUAL_NODE = 254` | Names appear automatically (see Step 4). |
| mesh.proto | `ClientNotification.NotificationType` enum (0–49) + field `type = 5` | Log only; UI is plan 036. |
| mesh.proto | `DeviceMetadata.ble_address = 17` (string), `bootloader_version = 19` (packed `major<<16\|minor<<8\|patch`) | Log only; UI is plan 045. |
| mesh.proto | `Waypoint.local_only = 14`, `optional inside_position_precision = 15` | None (available, unused). |
| mesh.proto | `Data.bitfield` comment: bit 2 = `is_automation` (no schema change) | None; plan 039 owns the 🤖 marker. |
| telemetry.proto | `TelemetrySensorType` + `INA228 = 58`, `MAX31865 = 59`, `SGP40 = 61` | None: the Mac shows no sensor-type names. |
| admin.proto | Oneof case `play_ringtone_request = 105`; `LockdownAuth.passphrase` gets `sensitive` | `switch admin.payloadVariant` (~2056) already has `default:` (~2086). Nothing to do. |
| config.proto | `PowerConfig.ocv` (repeated uint32 = 10), `DisplayConfig.bearings_view_radar = 15` / `radar_favorites_only = 16`, `LoRaConfig.FEM_LNA_Mode.AUTO = 3`, `LoRaConfig.transparent_mode = 108`; only comment/metadata changes to `PacketSignaturePolicy` labels, region ANZ label, and `deprecated_since` metadata | None. Plan 047 owns signature-policy texts and deprecated presets. |
| device_ui.proto | `DeviceUIConfig.keyboard_backlight = 20` + enum `KeyboardBacklightMode` | None. |
| atak.proto | New `TAKDetection` (+6 enums), `TAKPacketV2.detection = 47`, oneof cases `voice_profile = 44`, `voice_profile_request = 45`, `taktalk_room_request = 46`, messages `VoiceProfile*` / `TakTalkRoomRequest`, `TakTalkMessage.voice_profile_id = 5` | None. The Mac does not use TAK v2. |
| channel, connection_status, module_config, field_metadata | `import field_metadata.proto` plus the `sensitive` option (`FieldMetadata.sensitive = 13`), labels and comments | None (options do not change generated Swift). |
| portnums, xmodem | unchanged | — |

FromRadio, ToRadio, Config and ModuleConfig oneofs gain **no** cases, so the logging switch in `handleFromRadio` (~625) stays exhaustive.

## Current state (excerpts at `6a75d35`)

- `MeshHessen/Services/MeshtasticProtocolService.swift` `handleFromRadio` (~679): `case .clientNotification(let note): AppLogger.shared.log("[Protocol] ClientNotification: \(note.message)"); onClientNotification?(note)`
- Same file `handleDeviceMetadata` (~2093–2117) logs `FW=…, HW=…, wifi=…, bt=…`. `hardwareModelName(_:)` (~5036) returns `String(describing: model)`, or `HW(n)` for `.UNRECOGNIZED`. There is no hand-written name table.

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass (baseline 793 tests in 102 suites) |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**: `MeshHessen/Proto/meshtastic/*.proto` (replace), `MeshHessen/Proto/README.md`, `MeshHessen/Generated/*.pb.swift` (regenerate only), the two log lines in `MeshtasticProtocolService.swift`, `Tests/MeshHessenTests/Protobuf284Tests.swift` (create).

**Out of scope**: any UI for the new fields (036, 045, 039, 047), new proto files, editing `Generated/` by hand.

## Git workflow

Branch `chore/030-protobuf-2.8.4`. Commit 1 `chore: update protobufs to the 2.8.4 nightly (baf8ce9)` (proto files, README, generated code). Commit 2 `chore(protocol): log notification type and new metadata fields`. Commit 3 `test: protobuf 2.8.4 fields`. Do not push.

## Steps

### Step 1: Baseline
Run `swift build` and `swift test`, and note the test count. **Verify**: both exit 0.

### Step 2: Fetch and copy
Clone `https://github.com/meshtastic/protobufs` into a scratch directory outside the repo and check out `baf8ce972e8d13d7ff39aa0549e2b7c86b1b4f48`. Copy upstream `meshtastic/<name>.proto` over each of the 12 existing files, then run the `sed` patch from `Proto/README.md`. Check that the set of `import` lines across the 12 files is unchanged (`grep -h '^import' MeshHessen/Proto/meshtastic/*.proto | sort -u`). It must still be the 11 meshtastic imports plus `google/protobuf/descriptor.proto`.
**Verify**: `grep -c 'swift_prefix' MeshHessen/Proto/meshtastic/*.proto` → all 0. `grep -c bootloader_version MeshHessen/Proto/meshtastic/mesh.proto` → 1.

### Step 3: Regenerate and document
Run the three regenerate commands from `Proto/README.md`. In the README, replace the commit and version line with `baf8ce972e8d13d7ff39aa0549e2b7c86b1b4f48` (2.8.4 nightly, the pin of the Windows client's `protobufs` submodule).
**Verify**: `ls MeshHessen/Generated | wc -l` → 12. `git diff --stat -- MeshHessen/Generated` shows no change for `connection_status`, `portnums` or `xmodem`. `grep -c "bootloaderVersion" MeshHessen/Generated/mesh.pb.swift` ≥ 1. `swift build` exits 0 with **no** source edits outside `Proto/` and `Generated/`. If a switch over a generated enum or oneof does become non-exhaustive, add the new case to that switch's existing neutral or log branch (or add a `default:` that keeps the current behaviour), as in plan 002 step 5. Do not add feature logic.

### Step 4: Log the new fields
- `handleFromRadio` (~680): log `"[Protocol] ClientNotification \(note.level) \(note.type): \(note.message)"`. Leave the callback unchanged.
- `handleDeviceMetadata` (~2112): append `bootloader=0x%06X` when `bootloaderVersion != 0`, and `ble=<address>` when `bleAddress` is non-empty.

### Step 5: Tests
Create `Protobuf284Tests.swift`, reusing the frame harness pattern from `LinkWatchdogTests.swift` (`makeHarness`, `receiveFromDevice`, ~171–190):
- A `ClientNotification` with `type = .dutyCycleLimitExceeded` round-trips through `serializedData()` and keeps `type` and `level`. A frame with it still reaches `onClientNotification`.
- `DeviceMetadata` with `bootloaderVersion = 0x020601` and `bleAddress = "E1:22:33:44:55:66"` round-trips.
- Feed `myInfo`, then metadata with `hwModel = .meshnologyW15`. Expect `appState.myNodeInfo?.hardwareModel == "meshnologyW15"`, not `HW(153)`. Same for `.m5StackSolarNode`.
- `Meshtastic_TelemetrySensorType.sgp40.rawValue == 61` and `Meshtastic_HardwareModel(rawValue: 254) == .virtualNode`.
**Verify**: `swift test --filter Protobuf284` → pass. Then `swift test` and the xcodebuild Debug build → all pass.

## Done criteria

- [ ] `grep -c "meshnologyW15" MeshHessen/Generated/mesh.pb.swift` ≥ 1, and `grep -n baf8ce9 MeshHessen/Proto/README.md` matches
- [ ] `git diff 6a75d35 --stat -- MeshHessen.xcodeproj` is empty
- [ ] `swift build`, `swift test` and the xcodebuild Debug build succeed
- [ ] Diff outside `Proto/`, `Generated/` and the new test file is limited to the two log lines

## STOP conditions

- The drift check shows changes under `Proto/` or `Generated/`.
- The import set changed (a new file would need a `membershipExceptions` entry; report it instead).
- `swift build` fails after Step 3 for any reason other than a non-exhaustive switch over a new enum or oneof case. Removed or renamed fields are not expected.
- `protoc-gen-swift --version` is not 1.41.x and the output of the three unchanged protos is no longer byte-identical.

## Maintenance notes

- Consumers: 036 → `note.type`, `note.level`. 045 → `deviceMetadata?.bootloaderVersion`, `.bleAddress`. 039 → `Data.bitfield` bit 2 (no regeneration needed). 047 → modem preset deprecation labels (these come from `enum_value_metadata`, which protoc-gen-swift does **not** emit, so 047 needs its own list).
- Hardware display names come from `String(describing:)` (`meshnologyW15`). There is nothing to hand-map, the same as Windows' `ToString()`.
- `transparent_mode` on a LoRa config switches the device into a raw modem. The Mac has no editor for it, and none should be added casually.
