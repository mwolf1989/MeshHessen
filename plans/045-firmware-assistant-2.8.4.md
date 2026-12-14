# Plan 045: Firmware assistant shows the nRF52 bootloader version and offers ESP32 Bluetooth OTA from a USB/TCP connection

> **Executor instructions**: Follow this plan step by step. Commit after each step. Run every verification command before moving on. If anything in "STOP conditions" occurs, stop and report. **Never flash a device**: unit tests only, and a person runs the hardware checklist. When done, update this plan's row in `plans/README.md`, adding the hardware checklist below to the execution log.
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/Services/Firmware MeshHessen/Views/FirmwareUpdateWizardView.swift Tests/MeshHessenTests/FirmwareWizardLogicTests.swift Tests/MeshHessenTests/FirmwareCatalogTests.swift`

## Status

- **Priority**: P2
- **Effort**: M–L
- **Risk**: **HIGH** (part B changes when and how a radio is flashed over Bluetooth)
- **Depends on**: 030 (`DeviceMetadata.bootloaderVersion` / `.bleAddress`)
- **Category**: direction
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

Firmware 2.8.4 reports two new values in `DeviceMetadata`: the nRF52 bootloader version and the node's own BLE address. Windows 1.7.4 uses them in two ways.

- **Part A**: the device overview shows "Bootloader 2.6.1 · latest release 2.6.3", with an optional upgrade hint and link. The generic warning "this board usually cannot update over Bluetooth" disappears once the device reports a bootloader of 2.6.0 or later.
- **Part B**: an ESP32 on USB or TCP without Wi-Fi can be updated over Bluetooth OTA. Before 1.7.4 that was possible only through the web flasher.

nRF52 Bluetooth DFU stays bound to a Bluetooth connection, because the trigger needs a bonded link. Over USB, UF2 is available. Separately, the Mac's architecture guess still has the first-match bug that Windows fixed in 1.7.3.4: PICOMPUTER is classified as RP2040, and the ThinkNode M3–M9/G3 are missing.

## Repo facts (read once)

**Windows (READ-ONLY, `mh_windowsclient` @ `bd288d2`)**:
- `Services/Firmware/BootloaderStatus.cs` (whole file).
- `FirmwareCatalogService.cs`: ~50–146, which fetches `resource/maintenanceUf2` as a non-fatal call, caches it in `maintenanceUf2.json` and reads `otafixReleaseTag`. `GuessArchitecture` is at ~225–250.
- `FirmwareUpdateWindow.xaml.cs`:
  - ~123–196: `ReadDeviceState`, `Bootloader`, `BleDfuBootloaderWarning`, `OtaBleAddress`, `RenderDeviceInfo`.
  - ~273–300: method gating.
  - ~640–647: run.
- `BleGattLink.cs` ~19–45 (`BleAddress`) and `BleOtaTransport.cs` ~32–37 (loader match: address, address+1, or OTA service).
- Tests: `MeshhessenClient.Tests/Fw284FollowupTests.cs` ~103–242.
- Strings: `Resources/Strings.{en,de}.xaml` ~899–905, ~916–917, ~937.

**ESP32 loader facts (planner read `meshtastic/esp32-unified-ota` `src/ble_ota.cpp`, `src/utils.cpp`, `src/ota_processor.cpp`)**:
- The loader advertises the OTA service UUID `4FAFC201-…` in its advertisement.
- Its name is `Meshtastic_%02X%02X`, built from bytes 4–5 of the Wi-Fi STA (= base) MAC, in uppercase.
- NimBLE may not fit the 17-byte name next to the 128-bit UUID in the primary advertisement. The Mac reads `CBAdvertisementDataLocalNameKey`, else `peripheral.name` (`BleGattLink.swift` ~466–469). The name can therefore be nil on a Mac that never connected to the device.
- `handleOtaStart` (`ota_processor.cpp` ~142–165) **unconditionally** compares the `OTA <size> <sha>` hash with the one `ota_request` stored in NVS. With no stored hash it answers `ERR No Hash`. A different device's loader therefore answers `ERR Hash Rejected (NVS Mismatch)` and writes nothing.
- The official iOS app (`Meshtastic-Apple`, `ESP32BLEOTAViewModel.swift`) finds the loader with CoreBluetooth by service UUID alone.

**macOS**: CoreBluetooth exposes no MAC address, so the reported `ble_address` cannot be matched directly. Part B therefore uses it in three ways:
1. As the gate. Only firmware that reports a BLE radio gets the method, the same as Windows.
2. To derive the loader names to *prefer*.
3. For display.

The safety net is the loader's own hash check. On ESP32 the BLE MAC is normally base + 2 (base + 1 on two-MAC parts), so the preferred names are the suffixes of `ble − 2`, `ble − 1` and `ble`. This is unverified on hardware, so the names are used for ranking only.

**Mac (`MeshHessen/Services/Firmware/`)**:
- `FirmwareUpdateSession.swift`:
  - `FirmwareDeviceFacts` ~68; `availableMethods` ~156 (the BLE OTA gate at ~182–192 requires `isBluetooth`); `needsBootloaderUpgradeWarning` ~217, also used in `preflightItems` ~297; `showsWebFlasherHint` ~229.
  - `firmwareDeviceFacts` ~384, which reads `protocol_.deviceMetadata`. Metadata is accepted only from the own node (`MeshtasticProtocolService.swift` ~2079).
  - `showsBluetoothPairingHint = true` ~836/~840; `bluetoothPeripheralID` ~887; `runBleOta` ~902 with the guard `bluetoothTargetUnknown` ~904.
- `BleGattLink.swift`: `BleScanCriteria` ~11–48 (`best(of:)` = known ID, then RSSI); `waitPoweredOn` ~346 (private); `scanAndConnect` ~421.
- `FirmwareCatalogService.swift`: `FirmwareCatalog` ~86; `loadFromCache` ~190 (also used for a fresh cache without going online); `loadOnline` ~218; `guessArchitecture` ~347 (first match in nrf → rp → esp order).
- `Views/FirmwareUpdateWizardView.swift`: `DeviceStep` ~214 (overview ~222–230, Bluetooth warning ~240–252), `connectionText` ~292, `startConfirmationText` ~195, web flasher hint ~364, pairing hint ~676.

## Current state (excerpts at `6a75d35`)

- `FirmwareUpdateSession.swift` ~182 (gate):
  ```swift
  } else if !isBluetooth {
      bleOta = .unavailable(String(localized: "Only while connected to the device over Bluetooth."))
  ```
- Same file ~902–904 (second gate, missed by the audit):
  ```swift
  private func runBleOta(host: any FirmwareUpdateHost, artifact: FirmwareArtifact) async throws {
      guard facts.isConnected else { throw FirmwareUpdateError.notConnected }
      guard let meshID = bluetoothPeripheralID else { throw FirmwareUpdateError.bluetoothTargetUnknown }
  ```
- `FirmwareUpdateWizardView.swift` ~240:
  ```swift
  if session.hardware?.requiresBootloaderUpgradeForOta == true, session.connectionTarget?.type == .bluetooth {
  ```

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**:
- `Services/Firmware/{FirmwareUpdateSession,FirmwareCatalogService,BleGattLink,Esp32BleOtaUpdater}.swift`
- `Services/Firmware/BootloaderStatus.swift` (create)
- `Views/FirmwareUpdateWizardView.swift`
- `Localizable.xcstrings` (add keys)
- Tests: `FirmwareWizardLogicTests.swift`, `FirmwareCatalogTests.swift`, `BootloaderStatusTests.swift` (create), `BleScanCriteriaTests.swift` (create)

**Out of scope**: nRF52 DFU without a Bluetooth connection (Windows does not do it either), the bootloader update itself, and the transports (`BleOtaTransport`, DFU).

## Git workflow

Branch `feat/045-firmware-assistant-284`; one conventional commit per step. Do not push.

## Steps

### Step 1: Architecture guess parity
Port Windows `GuessArchitecture`:
- Copy the three keyword lists verbatim. They add THINKNODE_M3/M4/M6/M8 (nrf) and M5/M7/M9/G3 (esp).
- Make the **longest** normalised match win across all lists.
- Do not invent an entry for MESHNOLOGY_W15.

**Verify**: extend the parameterised test in `FirmwareCatalogTests.swift` (~140) with `("PICOMPUTER_S3","esp32")`, `("picomputerS3","esp32")`, `("TRACKER_T1000_E","nrf52840")`, `("thinknodeM6","nrf52840")`, `("THINKNODE_G3","esp32")`, `("HELTEC_MESH_NODE_T114","nrf52840")`. Run `swift test --filter FirmwareCatalog`.

### Step 2: `BootloaderStatus` (pure)
Port `BootloaderStatus.cs` to `Services/Firmware/BootloaderStatus.swift`. It uses `FirmwareVersion` from `Models/FirmwareCapabilities.swift` if it compares three parts; otherwise use a small `(major, minor, patch)` `Comparable` struct. It provides:
- `decode(_ packed: UInt32)`: nil for 0 or a major above 0xFF.
- `parsePlain(_:)`: only `^\d{1,5}\.\d{1,5}\.\d{1,5}$` after trimming.
- `from(packed:latestTag:)`.
- The properties `isCurrent`, `upgradeOffered`, `mayPredateFirstNumbered`, `installedText` (nil for the shared 0.9.2).
- `describe()`, built with `String(localized:)`: "older than 2.6.0", "%@ · up to date, latest release %@", "%@ · latest release %@", "%@ · a newer release exists".
- `parseOtafixReleaseTag(_ data: Data?)`.

**Verify**: create `BootloaderStatusTests.swift` from Windows tests ~105–206. The describe test must never contain "0.9.2" for the shared reading.

### Step 3: Latest bootloader release in the catalog
- Add `bootloaderReleaseTag: String?` to `FirmwareCatalog`, defaulting to nil in `.empty`.
- In `loadOnline` fetch `apiBaseURL + "resource/maintenanceUf2"` **separately** after the two required documents. Any failure only logs `[FW] Bootloader release lookup failed`. When a tag parses, write the document to `maintenanceUf2.json` in `cacheDirectory`.
- `loadFromCache` reads the tag from that file. This also covers the fresh-cache path in `load()`.

**Verify**: in `FirmwareCatalogTests.swift`, using the existing stub HTTP client pattern:
- the tag is read online and cached;
- an HTTP 500 on the maintenance document still returns the catalog with a nil tag;
- a cache-only load returns the cached tag.

### Step 4: Overview, warning and offer (part A)
- Add `bootloaderVersion: UInt32 = 0` and `bleAddress: String?` to `FirmwareDeviceFacts`. Fill them in `firmwareDeviceFacts` (~384) from `protocol_.deviceMetadata`. Set `bleAddress` only when `BleAddress.parse` accepts it (Step 5).
- Add the session's computed `bootloaderStatus = BootloaderStatus.from(packed: facts.bootloaderVersion, latestTag: catalog?.bootloaderReleaseTag)`.
- `DeviceStep`:
  - Add `LabeledContent("Bootloader", value: status.describe())` when `bootloaderStatus` is non-nil.
  - Show the existing Bluetooth warning (~240) only when `bootloaderStatus?.mayPredateFirstNumbered ?? true`.
  - Otherwise, when `upgradeOffered`, show an info notice ("A newer bootloader exists for this device. Upgrading is optional and runs separately from the firmware update over USB. The firmware update works without it.") with the existing guide `Link`.
- Change the signature to `needsBootloaderUpgradeWarning(hardware:method:bootloader:)` with the same rule, and pass it through `FirmwarePreflightInput`.
- `connectionText`: when the link is not Bluetooth and `facts.bleAddress` is set, append ` · BLE <address>`.
- Add the German strings from `Strings.de.xaml` 899–904.

**Verify**: in `FirmwareWizardLogicTests.swift` (~128), the warning appears for a flagged board without a status and for 0.9.2, but not for 2.6.0.

### Step 5: Bluetooth OTA gate for USB/TCP (part B)
- Add `enum BleAddress` to `BleGattLink.swift`:
  - `parse(_:) -> UInt64?` accepts `:`, `-` or no separator, in either case. It rejects wrong lengths, non-hex characters, all-zero and all-FF addresses.
  - `format(_:)`.
  - `expectedLoaderNames(bleAddress:) -> [String]` returns `"Meshtastic_%04X"` of `(address − k) & 0xFFFF` for k = 2, 1, 0.
- `availableMethods` (~182): replace `!isBluetooth` with `!isBluetooth && facts.bleAddress == nil`. The reason becomes "Only over Bluetooth, or with firmware 2.8.4 or newer, which reports its Bluetooth address." The bleDfu reason over USB/TCP gets the suffix " Over USB, use UF2."
- `showsWebFlasherHint`: add `&& facts.bleAddress == nil`.

**Verify**:
- An ESP32 over `.serial` or `.tcp` with `bleAddress` gets bleOta available; without it, unavailable.
- An nRF52 over `.serial` with `bleAddress` still has bleDfu unavailable.
- The web flasher hint is false when `bleAddress` is set.
- `BleAddress` tests are ported from Windows ~209–221, plus `expectedLoaderNames("AA:BB:CC:DD:EE:12") == ["Meshtastic_EE10","Meshtastic_EE11","Meshtastic_EE12"]` and a borrow case `…:00:01`.

### Step 6: Find the loader without a former peripheral (part B)
- `BleScanCriteria`: add `preferredNames: [String] = []`.
  - `matches` is unchanged: names never make a device match.
  - `best(of:)` ranks a known ID first, then a case-insensitive exact name match, then RSSI.
  - `esp32Loader(previous:preferredNames:)`.
- Policy for several OTA-service matches with no known ID and no name match: take the strongest RSSI. This is safe because of the loader's NVS hash check. Log every candidate (this already happens), and do not try other candidates automatically after a `Hash Rejected`.
- Make a `static func ensureBluetoothAvailable() async throws` on `BleGattLink` that wraps `waitPoweredOn`. For a USB-only user this creates the app's first `CBCentralManager` and may show the macOS Bluetooth permission prompt (`NSBluetoothAlwaysUsageDescription` exists). Give this call a 30 s timeout, not the 5 s `powerOnTimeout`. On `.unauthorized`, throw a clear error ("Allow Bluetooth for MeshHessen in System Settings › Privacy & Security") before anything is sent.
- `runBleOta` (~902):
  - Drop the `bluetoothTargetUnknown` guard.
  - When the connection is not Bluetooth, call `ensureBluetoothAvailable()` **before** `Esp32BleOtaUpdater.perform`. Nothing may be sent while Bluetooth is off or unauthorised.
  - Pass `.esp32Loader(previous: bluetoothPeripheralID, preferredNames: BleAddress.expectedLoaderNames(…) ?? [])`.
  - Log the reported address and the preferred names.
- Set `showsBluetoothPairingHint` (~836) only when `connectionTarget?.type == .bluetooth`.
- `startConfirmationText` for `.bleOta` without a Bluetooth link: add "The Mac cannot read Bluetooth addresses. It looks for the device's OTA loader by its service and name. Keep other devices in update mode away."
- The `WifiOtaError.hashRejected` text gets " (If another device's OTA loader answered, nothing was written to it.)"

**Verify**: `BleScanCriteriaTests.swift`:
- a preferred name beats a stronger RSSI;
- a known ID beats a preferred name;
- a name alone never matches.

Existing `BleOtaTransportTests` / `WifiOtaSequenceTests` still pass. `swift test` and the xcodebuild Debug build succeed.

## Done criteria

- [ ] `grep -n "bluetoothTargetUnknown" MeshHessen/Services/Firmware/FirmwareUpdateSession.swift` → only the nRF52 DFU path (~936) remains
- [ ] `grep -n "maintenanceUf2" MeshHessen/Services/Firmware/FirmwareCatalogService.swift` matches
- [ ] `swift test` and the xcodebuild Debug build succeed; only in-scope files changed

## STOP conditions

- `Meshtastic_DeviceMetadata` has no `bootloaderVersion` / `bleAddress` (030 not merged).
- `FirmwareUpdateSession.run()` would need a new release point or a changed `canStart` gate for part B. Report this instead of improvising.
- The loader search needs the mesh link's `CBCentralManager`. That is forbidden: `BleGattLink` must keep its own central.

## Hardware checklist (a person, before release; nothing here was tested on a device)

1. nRF52 (RAK4631/T-Echo) on 2.8.4 with a Meshtastic bootloader ≥ 2.6.0: the overview shows the version and the latest release; the Bluetooth warning is gone.
2. nRF52 with Adafruit 0.9.2 / OTAFIX: shows "older than 2.6.0 · latest release x"; offer or warning plus link.
3. ESP32-S3 on 2.8.4 over **USB** without Wi-Fi: Bluetooth OTA is offered and the web flasher hint is gone. The log shows the BLE address and preferred names, the found loader name matches one of them, and the transfer reaches the final OK. Reconnect over USB shows the new version, with no pairing hint.
4. Same over **TCP**.
5. Mac Bluetooth off, or permission not yet granted: a clear error **before** anything is sent, or the permission prompt appears first and the update continues after "Allow". The device stays in mesh mode until then.
6. A second ESP32 in OTA mode nearby: either the right one is chosen, or the foreign loader answers "Hash Rejected" and nothing is written to it. Report which.
7. Note whether the scan sees a loader name at all (the log shows `?` when nil) and whether it is `Meshtastic_` + (BLE − 2). If not, adjust `expectedLoaderNames`; it is used for ranking only.
8. ESP32 on 2.8.2 over USB: Bluetooth OTA stays unavailable with the new reason.
9. Plan 026 checklist items 1–4 still pass over a Bluetooth connection.

## Maintenance notes

- `upgradeOffered` never gates an update (Windows / design#172).
- A UF2 drive's `INFO_UF2.TXT` bootloader string is unrelated to this field.
- If the hash-check fail-safe ever changes in `esp32-unified-ota`, part B must require a unique loader candidate instead of ranking.
