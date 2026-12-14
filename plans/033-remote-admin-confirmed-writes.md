# Plan 033: Remote admin waits for the target's answer; plain-language routing errors; refused own requests (RATE_LIMIT_EXCEEDED) shown with the target's name

> **Executor instructions**: Follow this plan step by step. Steps are independent unless noted — commit after each. Run every verification command before moving on. If anything in "STOP conditions" occurs, stop and report. When done, update this plan's row in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/Services/MeshtasticProtocolService.swift MeshHessen/Models/MeshEnums.swift MeshHessen/AppCoordinator.swift MeshHessen/Views/DeviceConfigView.swift MeshHessen/Views/MainView.swift MeshHessen/AppState.swift`

## Status

- **Priority**: P1
- **Effort**: M
- **Risk**: MED (changes when a remote save counts as failed; local saves keep today's behaviour)
- **Depends on**: none. Plan 034 reuses `RoutingError.explanation` / `describe` from Step 1 for message tooltips; plan 036 may add a richer notice surface (see Step 4).
- **Category**: bug
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

`waitForAdminRoutingOutcome` waits 1 s and then treats silence as success. A remote ACK over the mesh takes several seconds, so remote reboot / shutdown / NodeDB reset / favourite always report "sent" whatever the node did. A remote save aborts at the first NAK without saying which sections went through. The session key is refreshed proactively at 240 s, but a key the node already dropped (it keeps one 300 s) is never renewed and retried. Firmware ≥ 2.8.3 NAKs refused admin writes with a reason, older firmware ACKs them like accepted ones (Windows 1.7.4 "bestätigte Schreibvorgänge"). Routing errors show only short labels (Windows 1.7.4: a sentence plus `[WIRE_NAME]`), routing error 39 is missing, and **any unknown error code is mapped to `.none` — a NAK becomes "Delivered"**. Firmware 2.8.3 answers a too-early position/telemetry/traceroute request with `RATE_LIMIT_EXCEEDED`; the Mac ignores it.

## Repo facts (read once)

- Target repo: `/Volumes/Dock/code/Private/mesh/MeshHessen` — macOS 14+ Swift/SwiftUI; tests in `Tests/MeshHessenTests/` (Swift Testing). Baseline: `swift test` → 793 tests in 102 suites pass. Feed packets in tests with `service.onVirtualFromRadioPayload(try fromRadio.serializedData())` (pattern in `NodeStatusTests.swift` ~168).
- Windows reference (READ-ONLY) `/Volumes/Dock/code/Private/mesh/mh_windowsclient` @ `bd288d2`:
  - `MeshhessenClient/RemoteAdminWindow.xaml.cs`: `SaveButton_Click` 752–990 (begin awaited, 300 ms, paced `QueueWriteAsync` 200 ms, commit, `ReportBatchAsync`), 1010–1135 (`WriteAckTimeout = max(timeout, 20 s)`, `BeginEditConfirmedAsync` with one session-key renewal on `ADMIN_BAD_SESSION_KEY`, `RefusalText`, `ReportBatchAsync`, `ConfirmSingleWriteAsync`), 1139–1160 (reboot/shutdown/NodeDB reset use it).
  - `Services/MeshtasticProtocolService.cs` 5031–5110: `SendRemoteAdminWriteTrackedAsync`, `WaitForAckOutcomeAsync` (only the target's ACK counts; `MAX_RETRANSMIT` after a relay's implicit ACK is ignored); 2225–2250 + 3929–3955 (`TrackRequest`/`TakeTrackedRequest`, 5-min lifetime, `RequestRefused` for traceroute and every info request).
  - `Models/RoutingErrorText.cs` (`Describe` = "hint [WIRE_NAME]"); texts `Resources/Strings.en.xaml` / `Strings.de.xaml` lines 757–773 (`StrNak*`), 2271–2281 (`StrRa*`), 1969 (`StrRemoteAdminNakPkiHint`); `MainWindow.DeviceNotice.cs` 40–56 (`OnRequestRefused`); `Services/FirmwareCaps.cs` 28 (`NaksRefusedAdminWrites` = ≥ 2.8.3).
  - Tests: `MeshhessenClient.Tests/Fw283FeatureTests.cs` 280–323, `RemoteAdminAckTests.cs` 47–66, `DeviceNoticeTests.cs` 170–200, `DeliveryStateTests.cs` ~123.
- Mac: `FirmwareCapabilities.atLeast(_:_:_:_:)` in `Models/FirmwareCapabilities.swift` 52. The remote node's firmware is `snapshot.metadata?.firmwareVersion` of the loaded configuration in `DeviceConfigView`.

## Current state (excerpts at `6a75d35`)

1. `MeshtasticProtocolService.swift` `waitForAdminRoutingOutcome` (4866): loop until `timeout = .seconds(1)`, then `try throwIfAdminRoutingFailed` and return — silence = success. `sendAdminPacket` (4784) registers the ID and auto-finishes it after **60 s** (~4831). `AdminRoutingFailureTracker` (183) records any error from any source; ACK counts only from the destination (implicit relay ACKs from our node are already ignored).
2. `saveCompleteConfiguration` (3124): `write()` per section → first NAK throws `routingFailed`; commit; clears the session. Serves **local and remote**. Callers: `AppCoordinator.saveCompleteConfiguration` (475, then `verifyCompleteConfiguration` read-back ~1172), `restoreConfigurationBackup` (3265), `applyMeshHessenQuickConfiguration` (3345), `setOwnNodeStatus`.
3. `ensureAdminSession` (~3434): reuses a remote key younger than 240 s; no retry on `adminBadSessionKey`.
4. `performAdminAction` (3283) and remote `setFavorite(_:nodeId:on:timeout:)` (~4335) call `waitForAdminRoutingOutcome` (1 s). `DeviceConfigView.run` (836) shows "\(name) sent".
5. `handleRoutingPacket` (1434): `let routingError = RoutingError(rawValue: errorCode) ?? .none` (1441). `Models/MeshEnums.swift` `RoutingError` (7–80): cases 0–38, `display` short labels, `adminHint` (plan 009, tested in `AdminConfigurationParityTests.swift` 180–196).
6. Own requests: `requestNodeInfo`/`sendInfoRequest` (~4104, `wantAck = false`), `sendTraceroute` (2621, `pendingTraceroutes[packetId]`). No packet-ID tracking for refusals; no transient notice UI (`MainView` only has the init capsule ~81).

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**: the six files in the drift check, `MeshHessen/Localizable.xcstrings` (add keys only), `Tests/MeshHessenTests/AdminConfigurationParityTests.swift`, new `Tests/MeshHessenTests/RemoteAdminConfirmedWriteTests.swift`.

**Out of scope**: message delivery tooltips (plan 034 switches them to `describe`); remote favourite `add_contact` sequencing (Windows 1.7.3.7: add_contact with public key → wait for ACK → set_favorite) — no Mac plan owns it yet, see Maintenance notes; local saves' ACK semantics.

## Git workflow

Branch `fix/033-remote-admin-confirmed-writes`; one conventional commit per step. Do not push.

## Steps

### Step 1: Routing errors in plain language
In `RoutingError`: add `case pkiSendFailPublicKey = 39` and `case unknown = -1` (never on the wire). Add `static func from(code: Int) -> RoutingError` (`0` → `.none`, known → case, else `.unknown`) and use it at 1441 (log the raw code for `.unknown`). Add `var wireName: String` ("MAX_RETRANSMIT", "PKI_SEND_FAIL_PUBLIC_KEY", "UNKNOWN"), `var explanation: String` with the English sentences from `Strings.en.xaml` 757–773 verbatim (German from `Strings.de.xaml` 757–773 into the catalog; `.unknown`: "The node reported an error this app does not know yet."), and `var describe: String` = `"\(explanation) [\(wireName)]"` (empty for `.none`). Keep `display` (short labels, used in compact places). `adminHint` stays but returns only the remediation that `explanation` does not already say: keep the PKI hint (Windows `StrRemoteAdminNakPkiHint`), keep "did not answer" for `noRoute/maxRetransmit`, return nil for `adminPublicKeyUnauthorized` (its explanation now says it) — update the plan-009 test accordingly and say so in the commit. `DeviceConfigError.routingFailed` text becomes "The node refused: \(error.describe)" + optional hint.

**Verify**: tests — every case except `.none` has a non-empty `explanation` and `describe` ending in `]`; `from(code: 39) == .pkiSendFailPublicKey`; `from(code: 99) == .unknown`; `from(code: 0) == .none`; a routing packet with error 99 fed through `onVirtualFromRadioPayload` does **not** mark a pending message acknowledged.

### Step 2: Tracked admin writes (protocol level)
- `AdminRoutingFailureTracker` → keep the name, add `enum AdminWriteOutcome: Equatable { case acknowledged, rejected(RoutingError), unanswered }` and per-request state: `relayed` set when an ACK arrives from a non-destination source; a later `maxRetransmit` for a relayed request is ignored (Windows `WaitForAckOutcomeAsync`); any other error from any source is a rejection.
- `sendAdminPacket(…, autoFinishAfter:)`: the auto-finish must outlive the wait — use `max(60 s, timeout + 10 s)`.
- New `private func awaitAdminOutcome(requestID:timeout:) async throws -> AdminWriteOutcome` (polls the tracker like today, returns `.unanswered` on timeout). `waitForAdminRoutingOutcome` stays for local targets (1 s, silence tolerated — a local commit often reboots before answering).
- `static let remoteWriteAckTimeout` = `max(remoteAdminTimeoutSeconds, 20 s)`; begin-edit uses `min(15 s, that)`.

**Verify**: `RemoteAdminConfirmedWriteTests`: tracker — relay ACK then target ACK → `.acknowledged`; relay ACK then `maxRetransmit` → still pending → `.unanswered` at timeout; target `adminBadSessionKey` → `.rejected(.adminBadSessionKey)`; ACK for another ID changes nothing (port Fw283 280–311 and RemoteAdminAck 47–66).

### Step 3: Remote save and single actions report the target's answer
- `saveCompleteConfiguration` for **remote** targets: send begin-edit and await it. `.rejected(.adminBadSessionKey)` → `clearRemoteAdminSession`, `ensureAdminSession` again, retry begin once. Other rejection → throw `DeviceConfigError.writeRefused(section:error:)` ("The node refused: \(section)\n\n\(error.describe)"); nothing else is sent. `.unanswered` begin → continue (Windows does). Then send each section paced 200 ms **without** awaiting, then commit, then await all outcomes. Build `AdminWriteReport { acknowledged: [String], rejected: [(String, RoutingError)], unanswered: [String] }`. Any rejection → throw `.writesRefused([(String, RoutingError)])` listing every refused section ("The node refused parts of the configuration: … The remaining parts may have been applied — reload and check."). Otherwise return the diff and store the report in a new `lastRemoteWriteReport` property (do **not** change the return type — four callers). Local targets: unchanged.
- `AppCoordinator.saveCompleteConfiguration` keeps the read-back `verifyCompleteConfiguration`; it is the authority on values. `DeviceConfigView` save status: "Saved and verified: …" plus, when the report has unanswered sections, " (no acknowledgement for: …)".
- `performAdminAction` and remote `setFavorite` for remote targets: one confirmed write with the same one-time session-key renewal; return `AdminWriteOutcome` (change `performAdminAction`'s `Bool` to the outcome; update the coordinator and the two view call sites). `DeviceConfigView.run` for remote targets: "\(name) – acknowledged by the node" / "\(name) – no answer"; rejection → `errorMessage` with `describe`. **Local targets keep "\(name) sent"** — a local reboot/reset usually restarts before answering, so `.unanswered` must not be shown there (local path returns `.acknowledged` after the existing 1 s wait unless a NAK came). For remote targets on firmware < 2.8.3 (`FirmwareCapabilities.atLeast(fw, 2, 8, 3) == false`) append the Windows legacy note ("firmware older than 2.8.3 also acknowledges changes it refuses …") to acknowledged single actions; saves need it not, the read-back catches it.

**Verify**: tests with a fake connection (`ConnectionService` stub recording writes) and `onVirtualFromRadioPayload` routing replies: the harness must answer the session-key request first (`ensureAdminSession` sends `getConfigRequest = .sessionkeyConfig`; reply with an admin response carrying `sessionPasskey` from the target). Then: begin refused with `adminPublicKeyUnauthorized` → after the session-key request exactly one further admin packet (begin) is written and `writeRefused` thrown; begin `adminBadSessionKey` → a second session-key request and a second begin are written; two sections, one ACKed, one rejected → `writesRefused` names only the rejected one. Use short timeouts via the `timeout:` parameter.

### Step 4: Refused own requests
- `MeshtasticProtocolService`: `private var trackedRequests: [UInt32: (dest: UInt32, kind: String, at: Date)]` (5-min lifetime, pruned on insert). Track in the public `requestNodeInfo` (~4104, kind = `type.displayName`; used by the UI and by telemetry polling — Windows tracks polling requests too, `TelemetryPollingService.cs` 167 → `RequestNodeInfoAsync(id, type)` → `TrackRequest` 2979) and `sendTraceroute` (kind "Traceroute"). Do **not** track in the private `sendInfoRequest`: the automatic NodeInfo requests (`requestNodeInfoIfAllowed` ~1088) go through it, and Windows does not track those either. In `handleRoutingPacket`, for a non-`.none` error, `take` the entry once; drop `pendingTraceroutes[requestID]`; call `onRequestRefused?(dest, kind, error)`.
- Minimal notice surface: `AppState.transientNotice: TransientNotice?` (`title`, `text`, `id`) shown as a capsule like the init capsule in `MainView` (~81), auto-cleared after 8 s. `AppCoordinator` sets it: title "Request to \(name) refused", text `error.explanation`, detail "\(kind) [\(error.wireName)]". **Overlap**: plan 036 adds device notifications; if it landed first (`grep -rn "DeviceNotice\|ClientNotification" MeshHessen/Views`), route through its surface instead and skip the traceroute + `rateLimitExceeded` case when 036 already shows the firmware's own typed notice (Windows does that).

**Verify**: port `DeviceNoticeTests` 170–200: a traceroute, its NAK twice, a NAK for another ID → exactly one callback with (dest, "Traceroute", `.rateLimitExceeded`) and the pending traceroute removed.

**Verify (all)**: `swift test` → all pass; xcodebuild Debug build succeeds.

## Done criteria

- [ ] `grep -n "rawValue: errorCode) ?? .none" MeshHessen/Services/MeshtasticProtocolService.swift` → no match
- [ ] `grep -n "pkiSendFailPublicKey" MeshHessen/Models/MeshEnums.swift` → match
- [ ] `swift test` exits 0 with the new tests; xcodebuild Debug build succeeds
- [ ] Only in-scope files changed; `plans/README.md` row updated

## STOP conditions

- Local saves start failing or timing out in existing tests (the local path must not change).
- `verifyCompleteConfiguration` cannot coexist with the report (e.g. it throws before the report is readable).
- A routing reply cannot be injected in tests without a real transport.

## Maintenance notes

- API for plan 034: `RoutingError.explanation`, `RoutingError.wireName`, `RoutingError.describe`, `RoutingError.from(code:)`.
- Not verified on hardware. Person to check against a 2.8.3 node without our admin key (expect "refused: Starting the change") and against a 2.7 node (expect ACKs plus the legacy note on single actions).
- Follow-up gap (not planned anywhere yet): remote favourites should send `add_contact` with the contact's public key first, wait for the target's ACK, then `set_favorite_node` (Windows `RemoteAdminWindow.xaml.cs` 1178–1206, `MeshtasticProtocolService.cs` 4924–4960). Plan 034 adds `MeshtasticProtocolService.sharedContact(nodeId:node:storedNames:publicKey:)` for DMs that this can reuse.
