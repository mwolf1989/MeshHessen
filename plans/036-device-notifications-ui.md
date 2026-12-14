# Plan 036: Device notifications (ClientNotification) are shown to the user, localized by type

> **Executor instructions**: Follow this plan step by step. Commit after each step. Run every verification command before moving on. If anything in "STOP conditions" occurs, stop and report. When done, update this plan's row in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/AppCoordinator.swift MeshHessen/AppState.swift MeshHessen/Views/MainView.swift MeshHessen/Services/MeshtasticProtocolService.swift MeshHessen/Services/MessageNotificationService.swift MeshHessen/MeshHessenApp.swift`

## Status

- **Priority**: P2
- **Effort**: M
- **Risk**: LOW (display only; the firmware-update consumer must keep working)
- **Depends on**: 030 (needs `Meshtastic_ClientNotification.type`)
- **Category**: direction
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

The firmware sends its own warnings and refusals as `FromRadio.client_notification`: duty-cycle limit, rate-limited traceroute, channel without encryption, duplicated public key, MQTT server unreachable, refused settings. The Mac only writes them to the log. The only consumer is the firmware assistant, which waits for the OTA answer. Windows 1.7.4 shows each notice as follows:
- a coloured banner under the connection status;
- a status-bar line;
- a system notification when the window is inactive.

From firmware 2.8.3 on, every notice carries a `type`, so it can be shown in the UI language. The firmware's wording appears underneath when it names something concrete. Older firmware shows the device's English text. The same notice is shown at most once per 30 s.

## Repo facts (read once)

- Windows (READ-ONLY, `/Volumes/Dock/code/Private/mesh/mh_windowsclient` @ `bd288d2`). Port the behaviour from:
  - `MeshhessenClient/Models/DeviceNotice.cs`, the whole file (82 lines): `InfoTypes` (~19), `DetailTypes` (~29), `Severity` (~45), `IsTyped` (~56), `Describe` (~68), `DedupeKey` (~81).
  - `MeshhessenClient/MainWindow.DeviceNotice.cs`: `OnDeviceNotice` (~56–78) dedupes 30 s and prunes over 64 entries. `ShowDeviceNotice` (~80–109) picks the colours (Error `#E53935`, Warning `#FFC107`, Info `#20C997`), auto-closes after 8 s (info) or 15 s (others), and closes on click.
  - `MeshhessenClient/Services/MeshtasticProtocolService.cs` ~1392–1404: fires the text event, then the notice event. It skips a notice whose type is `UNSET` and whose message is empty.
  - Tests: `MeshhessenClient.Tests/DeviceNoticeTests.cs` (first six tests; the NAK tests belong to plan 033).
- Texts: `MeshhessenClient/Resources/Strings.en.xaml` and `Strings.de.xaml`, lines **784–833**, keys `StrCn<Type>`. That is `StrCnUnset` (generic title only) plus 49 typed entries. Each entry is `Title&#10;Text` (`&#10;` = newline). There are no placeholders. English goes into Swift `String(localized:)` literals, German into `MeshHessen/Localizable.xcstrings`.
- Mac:
  - `MeshtasticProtocolService` and `AppCoordinator` are `@MainActor`.
  - `Localizable.xcstrings` is excluded from SPM (`Package.swift`). Under `swift test`, `String(localized:)` therefore returns English, and a German coverage test must read the JSON file through `#filePath`.
  - `MessageNotificationService` (`Services/MessageNotificationService.swift`) posts with one identifier `mh-messages` (~31) and skips outside an `.app` bundle (~134). `isAuthorized` (~164) is `private`.
  - `NotificationPresentationDelegate` (`MeshHessenApp.swift` ~244–268) activates the app on click when no target is in `userInfo`.
  - Learnings: Xcode enforces `MemberImportVisibility`, so add `import SwiftProtobuf` where needed. Append xcstrings keys at the end (merge conflicts).

## Current state (excerpts at `6a75d35`)

- `MeshtasticProtocolService.swift` ~679: `case .clientNotification(let note): AppLogger.shared.log(…); onClientNotification?(note)`. The callback is declared at ~83: `var onClientNotification: ((Meshtastic_ClientNotification) -> Void)?`.
- `AppCoordinator.swift` ~113:
  ```swift
  protocol_.onClientNotification = { [weak self] note in
      self?.firmwareClientNotificationHandler?(note.message)
  }
  ```
  The firmware session sets and clears `firmwareClientNotificationHandler` (`AppCoordinator.swift` ~69, ~321, ~344; `FirmwareUpdateSession.swift` ~855, ~868, ~908).
- `Views/MainView.swift` ~81–93: a top overlay capsule "Loading mesh data…" sits in the root `ZStack(alignment: .top)`, next to `AlertBellOverlay()` (~79). The connection status is the toolbar `.principal` item (~305–322). The Mac window has **no status bar**.

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**:
- Create: `MeshHessen/Models/DeviceNotice.swift`, `MeshHessen/Services/DeviceNoticeCenter.swift`, `MeshHessen/Views/DeviceNoticeBanner.swift`, `Tests/MeshHessenTests/DeviceNoticeTests.swift`.
- Change: `AppCoordinator.swift`, `Views/MainView.swift`, `Services/MessageNotificationService.swift` (visibility of `isAuthorized` only).
- `MeshHessen/Localizable.xcstrings`: add keys only.
- `AppState.swift`, only if plan 033's `transientNotice` exists (Step 5).
- `MeshtasticProtocolService.swift` and `MeshHessenApp.swift` are in the drift check for awareness only; no step changes them.

**Out of scope**:
- Routing-error NAK texts and "request refused" (plan 033).
- The key-verification dialog (plan 038).
- Node renumbering notices (plan 037).
- Settings UI: reuse the existing message-notification toggle.

**Not applicable on macOS**:
- *Status line*: the Mac has no status bar, and the toolbar status stays connection-only. The banner plus the app log, which already records every notice, cover it.
- *Close on window deactivation*: the WPF popup floats over other apps; a SwiftUI overlay does not.

## Git workflow

Branch `feat/036-device-notices`; one conventional commit per step. Do not push.

## Steps

### Step 1: Model (pure)
Create `Models/DeviceNotice.swift`:
- `enum DeviceNoticeSeverity { case info, warning, error }`.
- `struct DeviceNotice: Equatable, Sendable` with `type: Meshtastic_ClientNotification.NotificationType`, `level: Meshtastic_LogRecord.Level`, `message: String`, `replyID: UInt32`.
- `severity`: `level.rawValue >= LogRecord.Level.error.rawValue` → `.error`. Else, a type in `infoTypes`, **or** a level other than unset that is below warning → `.info`. Else `.warning`. Copy `infoTypes` and `detailTypes` verbatim from `DeviceNotice.cs` ~19–43, using the Swift case names.
- `isTyped`: true unless the type is `.unset` or `.UNRECOGNIZED`.
- `dedupeKey`: `"\(type.rawValue)|\(message)"`.
- `describe() -> (title: String, text: String, detail: String)`:
  - If `DeviceNoticeTexts.entry(for: type)` is nil, return `(genericTitle, message.trimmed, "")`.
  - Otherwise return `(entry.title, entry.text, detailTypes.contains(type) ? message.trimmed : "")`.
- `enum DeviceNoticeTexts`: `static let genericTitle = String(localized: "Notice from the device")`, plus `static func entry(for:) -> (title: String, text: String)?`. The latter is one `switch` with a `String(localized:)` title and text per case, copied from `Strings.en.xaml` 785–833. `.unset` and `.UNRECOGNIZED` return nil. Do **not** add a `default:` branch, so a new proto case breaks the build instead of silently falling back to English.

**Verify**: `swift build`.

### Step 2: German texts
The catalogue keys are the English strings, so identical strings collapse into one key, and some may already exist. Dedupe, and **never overwrite** an existing entry. Then append the remaining keys (49 titles, 49 texts, the generic title) to `Localizable.xcstrings` with the German values from `Strings.de.xaml` 784–833. Split each entry at `&#10;` and decode `&amp;` and other entities. Use a uniquely named scratchpad script.
**Verify**: `plutil -lint` style check: `python3 -c "import json;json.load(open('MeshHessen/Localizable.xcstrings'))"` exits 0.

### Step 3: Centre, dedupe, system notification
Create `Services/DeviceNoticeCenter.swift`, a `@MainActor @Observable final class`, owned by `AppCoordinator` as `let deviceNotices = DeviceNoticeCenter()`:
- `private(set) var current: DeviceNoticePresentation?` (severity, title, text, detail, id: UUID).
- `func receive(_ note: Meshtastic_ClientNotification, now: Date = Date())`:
  - Ignore the note when `type == .unset` and the message is blank.
  - If `interceptor?(note) == true`, return (hook for plan 038).
  - Run the dedupe: a pure `struct DeviceNoticeDeduplicator` with a 30 s gap that prunes stale keys above 64 entries.
  - Then `show(…)`, and post a system notification when the app is not active.
- `func show(severity:title:text:detail:)`: the **public entry point** for 033 (request refused) and 037 (node renumbered). It sets `current` and restarts `hideTask` (8 s for info, 15 s otherwise).
- `func dismiss()`.
- `var interceptor: ((Meshtastic_ClientNotification) -> Bool)?`.
- System notification: when `!(NSApp?.isActive ?? false) && SettingsService.shared.messageNotificationsEnabled`, post with identifier `"mh-device-notice-\(dedupeKey.hashValue)"` (**not** `mh-messages`). The title is `title`. The body is `text`, followed on a new line by `detail` when the detail is non-empty. There is no `targetUserInfoKey`, so a click only activates the app. Reuse the bundle guard and authorization: make `MessageNotificationService.isAuthorized` `nonisolated static` internal instead of private.

**Verify**: `swift build`.

### Step 4: Fan-out in the coordinator
In `AppCoordinator` add a testable fan-out and keep the single protocol callback:
```swift
/// Firmware consumer first (unchanged behaviour), then the UI.
static func fanOutClientNotification(_ note: Meshtastic_ClientNotification,
                                     firmware: ((String) -> Void)?, notices: DeviceNoticeCenter) {
    firmware?(note.message)
    notices.receive(note)
}
// init (~113):
protocol_.onClientNotification = { [weak self] note in
    guard let self else { return }
    Self.fanOutClientNotification(note, firmware: firmwareClientNotificationHandler, notices: deviceNotices)
}
```
Do not change the `onClientNotification` signature (`LinkWatchdogTests.clientNotificationCallback` uses it). Call `deviceNotices.dismiss()` in `disconnect()` (~280) and in the user-requested branch of `handleUnexpectedDisconnect()` (~1038).
**Verify**: `swift test --filter LinkWatchdog` → pass.

### Step 5: Banner
Create `Views/DeviceNoticeBanner.swift`:
- A rounded card (max width 440) with a 1 pt border in the severity colour from Windows.
- An SF Symbol: `info.circle.fill` for info, `exclamationmark.triangle.fill` for warning, `xmark.octagon.fill` for error.
- The title in `.callout.weight(.semibold)`, the text in `.callout`, and the detail in `.caption.italic()` / `.secondary`.
- Tapping the card calls `dismiss()`. Give it `.accessibilityElement(children: .combine)` and use `.transition(.move(edge: .top).combined(with: .opacity))`.

In `MainView.swift` replace the lone loading capsule (~81–93) with `VStack(spacing: 6) { loadingCapsule; if let notice = coordinator.deviceNotices.current { DeviceNoticeBanner(…) } }`, keeping the same `.padding(.top, 10)`. The banner thus sits directly under the toolbar connection status and below the loading capsule. **Merge hotspot**: plans 033, 043 and 044 may also touch `MainView.swift`.

If plan 033 is already merged, it brings its own minimal capsule, `AppState.transientNotice` plus a capsule in `MainView`. Route its producer through `coordinator.deviceNotices.show(severity: .warning, …)` instead, then remove `transientNotice` and its capsule, so the window has one notice surface. If 033 is not merged yet, leave a note in the README row for its executor.
**Verify**: xcodebuild Debug build succeeds.

### Step 6: Tests
Create `DeviceNoticeTests.swift` (port of the Windows tests):
1. Every `NotificationType.allCases` except `.unset` has a non-empty title and text in `DeviceNoticeTexts.entry`.
2. German coverage: load `Localizable.xcstrings` via `URL(fileURLWithPath: #filePath)` → `../../MeshHessen/Localizable.xcstrings`. For the generic title and every title/text key from test 1, `strings[key].localizations.de.stringUnit.value` is non-empty.
3. Duty-cycle notice: the detail contains `"12 mins"` from the message. A `.tracerouteRateLimited` notice has an empty detail.
4. An untyped notice and `NotificationType(rawValue: 4242)` both fall back to `("Notice from the device", message, "")`.
5. Severity: error level → `.error`. `.otaRebooting` at `.critical` → `.error`, at `.warning` → `.info`. `.channelBlankPsk` at `.info` → `.info`, at `.warning` → `.warning`.
6. Deduplicator: the same key inside 30 s is rejected, accepted again after 30 s, and a different message is accepted.
7. Through the frame harness from `LinkWatchdogTests`: a coordinator-free centre fed by `onClientNotification` sets `current` with the expected title. An `.unset` notice with an empty message sets nothing.
8. `AppCoordinator.fanOutClientNotification` with a recording firmware closure and a fresh centre: the firmware closure gets `note.message` **before** `current` is set (record order in one array), and with a nil firmware closure the centre is still fed.

**Verify**: `swift test` → all pass; the xcodebuild Debug build succeeds.

## Done criteria

- [ ] `grep -n "deviceNotices.receive" MeshHessen/AppCoordinator.swift` matches, next to the unchanged firmware handler call
- [ ] `DeviceNoticeTexts.entry(for:)` has no `default:` branch (read it)
- [ ] `swift test` passes with the new suite; the xcodebuild Debug build succeeds
- [ ] Manual (if a device on firmware ≥ 2.8.3 is at hand): a traceroute sent twice within 30 s shows the yellow banner in German with a German UI

## STOP conditions

- `Meshtastic_ClientNotification` has no `type` property (plan 030 not merged).
- The Windows string block is not 50 entries at lines 784–833 (re-locate it with `grep -n StrCn`; STOP only if the counts differ from the proto enum).
- Wiring the centre requires changing `onClientNotification`'s signature.

## Maintenance notes

- Hooks for other plans:
  - 033: `coordinator.deviceNotices.show(severity: .warning, …)` for refused requests. Windows suppresses the banner for a rate-limited traceroute because the typed notice already shows it.
  - 037: `show(.info, …)` on renumbering.
  - 038: set `deviceNotices.interceptor` to swallow the four `keyVerification*` types while its dialog owns the handshake.
- 045 could classify the OTA answer by `type` (`.otaRebooting`, `.ota*`) instead of by text. Windows still uses text, so this plan does not change it.
- A future proto enum case without a text breaks the build on purpose (exhaustive switch).
