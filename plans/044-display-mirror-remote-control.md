# Plan 044: Display mirror gets a toolbar button, confirmed requests and a remote control

> **Executor instructions**: Follow this plan step by step. Commit after each step. Run every verification command before moving on. If anything in "STOP conditions" occurs, stop and report. When done, update this plan's row in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/Services/MeshtasticProtocolService.swift MeshHessen/Views/DisplayMirrorView.swift MeshHessen/Services/DisplayMirrorAssembler.swift MeshHessen/Views/ToolsView.swift MeshHessen/Views/MainView.swift MeshHessen/MeshHessenApp.swift Tests/MeshHessenTests/DisplayMirrorTests.swift`

## Status

- **Priority**: P3
- **Effort**: M
- **Risk**: LOW–MED (sends input events to the connected device; nothing is written to its config)
- **Depends on**: none. Soft: 033 (if it has landed, reuse its confirmed-write outcome type instead of adding one)
- **Category**: direction
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

Windows 1.7.4 turned the view-only display mirror (Mac plan 014) into a remote control: a header button opens it whenever the connected device reports a display, keys/text/clicks are forwarded to the device UI, and the mirror request is sent with `want_ack` so a refusal (locked device, all mirror slots busy) or silence is shown instead of an endless "waiting for the first frame". On the Mac the mirror is reachable only from the Tools sheet and both requests are fire-and-forget.

Already done on the Mac (not in this plan): only one mirror window can exist, because it is a single-instance `Window(id: "display-mirror")` scene (`MeshHessenApp.swift` ~131). All needed protos are already in the 2.8.2 generated code: `Meshtastic_AdminMessage.sendInputEvent` / `.InputEvent` (`Generated/admin.pb.swift` ~357, ~1243) and `Meshtastic_DisplayInfo.hasTouch_p` (`Generated/mesh.pb.swift` ~5101), so there is **no dependency on 030**.

## Repo facts (read once)

- Target repo: `/Volumes/Dock/code/Private/mesh/MeshHessen`; tests in `Tests/MeshHessenTests/` (Swift Testing), baseline `swift test` → 793 tests / 102 suites.
- Reference (READ-ONLY): `/Volumes/Dock/code/Private/mesh/mh_windowsclient` @ `bd288d2` (v1.7.4):
  - `MeshhessenClient/Services/DisplayMirrorInput.cs` (all 63 lines: key → event, control chars, code points, click → panel coords).
  - `MeshhessenClient/DisplayMirrorWindow.cs` (toolbar 69–122, `TouchCapable` 172, `ShowOutcome` 184–209, key/text/click handlers 225–270, frame handler sets `_lastFrameRgb` 291–320).
  - `MeshhessenClient/Services/MeshtasticProtocolService.cs` 4640–4685: `SetDisplayMirrorAsync` / `RequestDisplayFrameAsync` via `SendLocalAdminConfirmedAsync` (4 s timeout), input codes `InputSelect = 10, InputSelectLong = 11, InputUp = 17, InputDown = 18, InputLeft = 19, InputRight = 20, InputBack = 27, InputUserPress = 28, InputAnyKey = 0xFF`, `BuildInputEvent`, `SendInputEventAsync` (no ack).
  - `MeshhessenClient/MainWindow.xaml.cs` 3186–3224 (button visibility from `GetDisplayInfo() != null`, single window).
  - Tests: `MeshhessenClient.Tests/Fw283FeatureTests.cs` 195–268.
- NAK semantics (Windows doc comment): PhoneAPI answers `set_display_mirror` / `get_display_frame_request` with a routing ACK, or NAK `BAD_REQUEST` (handshake not finished), `NOT_AUTHORIZED` (locked device), `NO_RESPONSE` (= every mirror slot taken). Older firmware and locked builds stay silent → timeout.
- UI strings: English in code + German in `MeshHessen/Localizable.xcstrings` (only add keys). Take the texts from Windows `Resources/Strings.en.xaml` / `Strings.de.xaml` keys `StrMirrorRemote`, `StrMirrorRemoteTip`, `StrMirrorSelect`, `StrMirrorBack`, `StrMirrorRefresh`, `StrMirrorHintOff/On/OnTouch`, `StrMirrorRefused`, `StrMirrorBusy`, `StrMirrorNoAnswer` (lines 842–852).

## Current state (excerpts at `6a75d35`)

1. `Services/MeshtasticProtocolService.swift` `setDisplayMirror(_:)` (~2218) and `requestDisplayFrame()` (~2230): `ensureSessionKey()` → build admin → `await sendAdminMessage(admin)` → log "sent". No outcome.
2. `sendAdminMessage` (~4737) → `sendAdminPacket(_:toNodeID:wantResponse:)` (~4784) returns the packet id and registers it in `adminRoutingTracker` (`AdminRoutingFailureTracker`, ~183; local requests accept source 0). `waitForAdminRoutingOutcome(requestID:timeout:)` (~4866) throws on NAK but returns **silently on timeout** — not enough to tell "ack" from "no answer".
3. `Views/DisplayMirrorView.swift`: `DisplayMirrorModel` (image, pixel size; no format flag), `startMirror()` sets `onDisplayFrame`/`onDisplayPalette`, awaits `setDisplayMirror(true)` then `requestDisplayFrame()`. Waiting text "Waiting for the first frame from the device…" forever.
4. `Services/DisplayMirrorAssembler.swift` ~33: `Frame.isRGB565` exists internally; `ingest(frame:)` (~96) returns only `DisplayMirrorImage(width,height,rgba)`.
5. `Views/ToolsView.swift` ~23 shows the mirror section only when `coordinator.protocol_.displayInfo != nil`; `MainView.swift` ~388 has the dashboard toolbar button (gated by `kioskState.isFeatureLocked(.dashboard)`; kiosk masks in `Models/SystemSettings.swift` ~147).

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**: the files in the drift check, new `MeshHessen/Services/DisplayMirrorInput.swift`, `MeshHessen/Localizable.xcstrings`, new `Tests/MeshHessenTests/DisplayMirrorRemoteTests.swift`.

**Out of scope**: frame reassembly/rendering (plan 014), remote (non-local) mirroring, any persisted setting, the Tools sheet section (keep it).

## Git workflow

Branch `feat/044-display-mirror-remote`; one conventional commit per step. Do not push.

## Steps

### Step 1: Confirmed local admin requests
- If plan 033 has landed and provides an ack/NAK/timeout outcome for admin writes (grep `AckOutcome\|AdminWriteOutcome` in `MeshHessen/`), reuse it. Otherwise add `enum LocalAdminOutcome: Equatable { case acknowledged, refused(RoutingError), timedOut, notSent }` next to `AdminRoutingFailureTracker` (`notSent` = no link or no session key — must **not** show the "needs firmware 2.8.3" text) and a private `sendLocalAdminConfirmed(_ admin:, timeout: Duration = .seconds(4)) async -> LocalAdminOutcome` that calls `sendAdminPacket(admin, toNodeID: myNodeId, wantResponse: true)` (same as today; Windows `SendAdminMessageAsync` ~3890 also keeps `want_response = true` and adds `want_ack`, which the Mac already sets in `makeAdminMeshPacket`) and polls the tracker like `waitForAdminRoutingOutcome`, returning `.timedOut` instead of falling through. Return `.notSent` when no packet id came back (not connected).
- Change `setDisplayMirror(_:)` and `requestDisplayFrame()` to `@discardableResult … async -> LocalAdminOutcome`. Keep the "no session key" early return (as `.notSent`, logged). Split each into a send part that returns the packet id and an await part, so a caller can put both packets on the wire before waiting (Step 4).
- Add `nonisolated static func makeInputEventAdmin(eventCode:kbChar:touchX:touchY:sessionPasskey:) -> Meshtastic_AdminMessage?` (nil for empty passkey, mirror of `makeEnterDfuModeAdmin` ~2210) and `func sendInputEvent(eventCode: UInt32, kbChar: UInt32 = 0, touchX: UInt32 = 0, touchY: UInt32 = 0) async` (no ack wait — fire and forget like Windows). Add the input codes as `static let` constants in a `DisplayMirrorInput` enum (Step 2) and use them here.

**Verify**: `swift build`; tests in `DisplayMirrorRemoteTests.swift`: `makeInputEventAdmin` sets `sendInputEvent` fields (28, 0, 35, 105) and `.anyKey` + `"x"`; returns nil without passkey. If the tracker logic is extracted as a pure function (`LocalAdminOutcome.resolve(failure:acknowledged:)`), test ack / NAK `.noResponse` / timeout.

### Step 2: Input mapping (port of `DisplayMirrorInput.cs`)
New `Services/DisplayMirrorInput.swift`, pure and `nonisolated`:
- constants `select = 10, selectLong = 11, up = 17, down = 18, left = 19, right = 20, back = 27, userPress = 28, anyKey = 0xFF`, `charBackspace = 8`, `charTab = 9`;
- `navigationEvent(for key: KeyEquivalent) -> UInt32?` (arrows, return → select, escape → back), `controlChar(for key: KeyEquivalent) -> UInt32?` (delete → 8, tab → 9);
- `codePoints(_ text: String) -> [UInt32]` (unicode scalars, drop `< 32`, 127 and the AppKit function-key range U+F700–U+F8FF);
- `toPanel(x:y:renderWidth:renderHeight:panelWidth:panelHeight:) -> (x: UInt32, y: UInt32)?` with the Windows clamping.

**Verify**: port the Windows tests `Keys_map_to_the_firmwares_input_events` and `A_click_on_the_scaled_image_becomes_panel_coordinates` (Fw283FeatureTests 239–262) as Swift Testing cases, including `codePoints("Aä\r\u{8}😀") == [0x41, 0xE4, 0x1F600]`, `codePoints("@€")` kept, and `codePoints("\u{F700}")` empty.

### Step 3: Format flag and outcome in the model
- `DisplayMirrorAssembler`: expose whether the last completed frame was RGB565 (e.g. `private(set) var lastFrameWasRGB565` set in `ingest(frame:)`). Add a test in `DisplayMirrorTests.swift` (one RGB565 rect → true; a mono frame → false).
- `DisplayMirrorModel`: add `lastFrameWasRGB565`, `problem: String?`, and `func apply(_ outcome: LocalAdminOutcome, quietOnTimeout: Bool)` implementing Windows `ShowOutcome`: `.refused(.noResponse)` → busy text; other refusal → "The device refused mirroring: \(error.display)" (reuse 033's plain-language text if it exists); `.timedOut` only when `!quietOnTimeout` and no frame yet → no-answer text; `.notSent` → "Not connected" style text (or nothing if the view already shows "Not Connected"). A refusal means the stream is not armed (`mirrorStarted = false`); any received frame arms it.

**Verify**: unit-test `apply` (model is `@MainActor` — use `@MainActor` test functions).

### Step 4: Remote control UI
In `DisplayMirrorView`:
- Bottom bar: `Toggle("🎮 Remote control", isOn:)` (`.toggleStyle(.button)`), buttons ◀ ▲ ▼ ▶ (`left/up/down/right`), "OK" (`select`), "↩ Back" (`back`) — disabled unless remote is on — and "⟳ Request frame" (calls `requestDisplayFrame()` and applies the outcome with `quietOnTimeout: true`). Hint line below: off / on / on-with-touch texts.
- Keys: make the content `.focusable()` and use `.onKeyPress(phases: .down)` (macOS 14) while remote is on: navigation keys and control chars as above (only without modifiers); other presses with characters and without ⌘/⌃ → `sendInputEvent(anyKey, kbChar:)` per code point. **Do not** filter ⌥ — on German layouts `@ € [ ] { } | \ ~` need it (Windows filters modifiers only on the navigation path). Drop AppKit function-key scalars U+F700–U+F8FF in `codePoints`. Return `.ignored` when remote is off or ⌘/⌃ is held, so ⌘W etc. keep working.
- Clicks: touch-capable = `coordinator.protocol_.displayInfo?.hasTouch_p == true || model.lastFrameWasRGB565`. Overlay the image with a small `NSViewRepresentable` that reports left- and right-mouse-up locations in view coordinates (flip y); left → `userPress`, right → `select` with panel coordinates (Windows uses SELECT + coordinates as long press, not `selectLong`). Ignore clicks when remote is off, not touch-capable or no frame yet.
- Start: `startMirror()` first **sends** both packets (`set_display_mirror(true)`, then `get_display_frame_request`) using the split send parts from Step 1, and only then awaits the mirror outcome — firmware before 2.8.3 never acks, and today's first frame must not be delayed by the 4 s wait. Apply the mirror outcome with `quietOnTimeout: false` and the frame-request outcome with `quietOnTimeout: true`; show `model.problem` in place of the waiting text (or in the hint line, orange, once frames exist). Keep the existing "window closed while waiting → send `setDisplayMirror(false)`" path (`Task.isCancelled` check) after the await.

**Verify**: `swift build`; xcodebuild Debug build.

### Step 5: Toolbar button
In `MainView.mainToolbar` next to the dashboard item: a `ToolbarItem` "Device Display" (`systemImage: "display"`, help "Mirror and remote-control the device display") shown only when `appState.connectionState.isConnected && coordinator.protocol_.displayInfo != nil` and `!kioskState.isFeatureLocked(.tools)`; action `openWindow(id: "display-mirror")`.

**Verify (all)**: `swift test` → all pass; xcodebuild Debug build succeeds; German translations added for every new key.

## Done criteria

- [ ] `grep -n "sendInputEvent" MeshHessen/Services/MeshtasticProtocolService.swift` → matches
- [ ] `grep -rn "Waiting for the first frame" MeshHessen/Views` still matches, and a refusal/timeout text replaces it at runtime (code path present)
- [ ] `swift test` exits 0 with the new tests; xcodebuild Debug build succeeds
- [ ] Only in-scope files changed; `plans/README.md` row updated

## STOP conditions

- `.onKeyPress` cannot receive keys in the mirror window even with `.focusable()`/`.focused` — report; do not add an `NSEvent` global monitor.
- The routing ACK for a local admin packet never reaches `adminRoutingTracker` in a unit test of the pure pieces (source 0 / own node handling unclear) — report rather than guessing.

## Maintenance notes

- Not verified on hardware. Checklist for a person: OLED (BaseUI) device: arrows/Enter/Esc navigate, typed text in a text field; T-Deck/colour UI (MUI): clicks tap, right-click long-presses; a second app mirroring → busy text; locked device → no-answer text; pre-2.8.3 firmware still shows frames.
- `onDisplayFrame` / `onDisplayPalette` keep a single owner (plan 014); the toolbar button opens the same window scene.
