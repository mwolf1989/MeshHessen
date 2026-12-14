# Plan 034: DMs push the recipient's key first, "forwarded" delivery state with transport, 228/223-byte text budget

> **Executor instructions**: Follow this plan step by step. Steps are independent — commit after each. Run every verification command before moving on. If anything in "STOP conditions" occurs, stop and report. When done, update this plan's row in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/Services/MeshtasticProtocolService.swift MeshHessen/Services/NodeKeyService.swift MeshHessen/Models/MessageItem.swift MeshHessen/Models/FirmwareCapabilities.swift MeshHessen/AppState.swift MeshHessen/Persistence/MeshCoreDataStore.swift MeshHessen/Services/MeshExport.swift MeshHessen/Views/SharedMessageViews.swift MeshHessen/Views/ChannelChatView.swift MeshHessen/Views/DMWindowView.swift MeshHessen/Views/AllChannelsChatView.swift MeshHessen/Views/MessageFormatToolbar.swift`

## Status

- **Priority**: P1
- **Effort**: M (three S–M steps)
- **Risk**: MED (changes what goes to the radio before every DM; changes the delivery verdict)
- **Depends on**: none. Soft: 033 (adds `RoutingError.describe` = "plain sentence [WIRE_NAME]" and `RoutingError.from(code:)`; until it lands use `RoutingError.display`)
- **Category**: bug
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

1. **Privacy.** The radio keeps fewer public keys than the app. A DM to a node the radio has evicted goes out encrypted with the channel key, so anyone on the primary channel can read it, or it fails with `PKI_SEND_FAIL`. Android and Windows 1.7.3.7 push the recipient's contact to their own node before every DM. The Mac never does: `AppCoordinator.sendDirectMessage` (~380) calls `sendTextMessage` directly, and no Swift file outside `Generated/` uses `addContact`.
2. **Wrong ✓✓ verdicts.** For DMs the Mac ignores every ACK from its own node (the firmware's implicit "a relay repeated it" ACK), so a later `MAX_RETRANSMIT` from our node marks a relayed DM as failed. Any ACK from another node counts as "delivered", even if that node is not the addressee.
3. Firmware 2.8.3 tells whether the relay's copy was heard over the radio or only via MQTT. That field (`transportMechanism`) is already in `Generated/mesh.pb.swift` (~3094) at 2.8.2, so this does not depend on 030.
4. **Silent truncation.** The Mac cuts text at 200 raw bytes while the user types. The firmware limit is 233 bytes of encoded `Data`, which leaves 228 bytes of text, or 223 with a reply id.

## Repo facts (read once)

- Target repo: `/Volumes/Dock/code/Private/mesh/MeshHessen`. Tests are in `Tests/MeshHessenTests/` (Swift Testing). Baseline `swift test` → 793 tests in 102 suites. UI strings: English in code, German added to `MeshHessen/Localizable.xcstrings` (only add keys).
- Windows reference (READ-ONLY): `/Volumes/Dock/code/Private/mesh/mh_windowsclient` @ `bd288d2`:
  - `MeshhessenClient/Services/MeshtasticProtocolService.cs`: `SendTextMessageAsync` 3692–3735; `BuildSharedContact` 4942–4977; `EnsureLocalContactForDmAsync` 4980–5032 (10-min guard, fw ≥ 2.7.12 → `add_contact`, older → `AddFavoriteNodeAsync`, 100 ms pause); routing case 2207–2266.
  - `MeshhessenClient/Models/MessageItem.cs`: `ApplyDelivery` 230–268, `StatusGlyph` 270, `StatusTooltip` 293. `Models/DeliveryUpdate.cs` holds the `RelayBearer` mapping.
  - `MeshhessenClient/Models/TextMessageBudget.cs`.
  - Tests: `MeshhessenClient.Tests/DmContactPushTests.cs`, `DeliveryStateTests.cs`, `TextMessageBudgetTests.cs`.
  - Strings in `Resources/Strings.{en,de}.xaml`: `StrMsgRelayed`, `StrMsgRelayViaLora/Mqtt/Udp`, `StrMsgTooLong`, `StrMsgByteCounterTip`.
- Test harness: `MeshtasticProtocolService(telemetryDatabase:)` plus `service.onVirtualFromRadioPayload(FromRadio bytes)` drives incoming frames (see `UnknownTelemetrySenderProtocolTests.swift` ~11–35, ~105). Feeding `myInfo` sets `myNodeId` (MPS ~654). Feeding `metadata` with an `AppState` attached sets the firmware version (MPS ~2126). To capture output, set `service.connectionService` to a recording `ConnectionService` that appends each `write(_:)` (as `IdleConnection` in `FirmwareWizardLogicTests.swift` ~424 does, but storing the data). Decode with `MeshtasticStreamFrameCodec.payload(from:)` → `Meshtastic_ToRadio`.
- `NodeKeyService` is a singleton backed by the user's real `node_keys.csv`. Tests must inject `NodeKeyService(csvURL: <temp>, policyProvider:)`.
- There is **no** delivery timeout on the Mac, and "resend" creates a new bubble with a new packet id (`retryHandler`, `ChannelChatView.swift` ~355, `DMWindowView.swift` ~371). Windows' "late receipt restores a timed-out message" is already covered: `merging` lets `.acknowledged` replace `.failed`. Windows' "ignore events for superseded ids" has no Mac equivalent. Both are out of scope.

## Current state (excerpts at `6a75d35`)

- `MeshtasticProtocolService.swift` `handleRoutingPacket` (1434–1520):
  ```swift
  let storageContext = { if packet.from != 0 && packet.from != myNodeId { return .directMessage(partnerNodeId: packet.from) } … }()
  if isFromSelf && routingError == .none { if isDirect { /* "ignoring — waiting for destination ACK" */ return } }
  deliveryState = routingError == .none ? .acknowledged : .failed(routingError.display)
  ```
- `Models/MessageItem.swift` (72–96): `enum MessageDeliveryState { none, pending, acknowledged, failed(String) }`, with `merging` treating `.acknowledged` as terminal. Line 109: `static let maximumPayloadBytes = 200`. Lines 246–266: `payloadByteCount` and `truncatingToPayloadLimit`.
- `sendTextMessage` (MPS 4212–4280) builds the packet, appends the optimistic bubble, then `sendToRadio`. `makeTextMessageData` (1417) sets portnum, payload and `replyID`.
- Composers truncate silently and show `x/200 Bytes`: `ChannelChatView.swift` 33/163/185/294, `DMWindowView.swift` 108/220/242/315, `AllChannelsChatView.swift` 123/141, `MessageFormatToolbar.swift` 105. SOS/alert text is truncated at `ChannelChatView.swift` 312, `AllChannelsChatView.swift` 235 and MPS `sendSOSAlert` 4307.
- Local admin goes through `sendAdminMessage` (MPS 4737). Local `setFavorite(_:nodeId:)` (4314) waits up to 4 s for a session key (`ensureSessionKey` 4716).

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**: the files in the drift check, `MeshHessen/Localizable.xcstrings`, and new tests `Tests/MeshHessenTests/DmContactPushTests.swift`, `DeliveryStateTests.swift` and `TextMessageBudgetTests.swift`. Existing tests may be updated where named.

**Out of scope**:
- Adding a delivery timeout.
- In-place resend.
- Remote-admin ACK waiting (plan 033).
- The plain-language error texts themselves (033).
- The Core Data schema: no model version is needed. The new state persists as the string `"forwarded"`.
- DMs a Virtual Node client sends.

## Git workflow

Branch `fix/034-dm-delivery-privacy`; one conventional commit per step. Do not push.

## Steps

### Step 1: Push the recipient's contact to our node before each DM

1. Add `FirmwareCapabilities.supportsAddContact(_:)`, which is `atLeast(fw, 2, 7, 12)`.
2. Add `NodeKeyService.names(for:) -> (shortName: String, longName: String)?`.
3. Add an internal `var nodeKeyService: NodeKeyService = .shared` on `MeshtasticProtocolService`. Use it only in the new code.
4. Port `BuildSharedContact` as `nonisolated static func sharedContact(nodeId:node:storedNames:publicKey:) -> Meshtastic_SharedContact?`.
   - Names: live node (skip placeholder names via `NodeInfo.isPlaceholderName`), then key-store names, then `NodeInfo.placeholderName(for:)` and the short hex.
   - Key: key store first, then `node.publicKey`.
   - Return `nil` unless the key is exactly 32 bytes.
   - Skip `hwModel`.
5. Port `EnsureLocalContactForDmAsync` as `private func ensureLocalContactForDM(_ dest: UInt32) async`:
   - Return early for broadcast/0, for `dest == myNodeId` and for `myNodeId == 0`.
   - Guard with `[UInt32: Date]`: at most once per node per 600 s, and stamp before sending.
   - Firmware version: `appState?.myNodeInfo?.firmwareVersion`, else `lastDeviceMetadata?.firmwareVersion`.
   - Firmware ≥ 2.7.12: if a contact exists, build an `AdminMessage` with `addContact = contact` and send it with `sendAdminPacket(admin, toNodeID: myNodeId, wantResponse: false)`. Attach `sessionPasskey` only if one is already held. Do **not** call `ensureSessionKey` (Windows `SendAdminMessageAsync` sends without waiting). Then `try? await Task.sleep(for: .milliseconds(100))`. Without a key, only log.
   - Older firmware: if the node is not already a favourite, call `setFavorite(true, nodeId:)`. As in the C#, this path does not check for a key. The first call waits up to 4 s in `ensureSessionKey` (Windows also fetches a key first) and sends nothing if no key arrives. The DM still goes out after that wait. Say so in the commit message.
   - Log every branch with `AppLogger`. Never throw and never block the DM on failure.
6. Call it in `sendTextMessage`, just before `sendToRadio(packet:)`, for unicast only. This also covers retry and App-Intent sends.

**Verify**: add `DmContactPushTests.swift`, mirroring the Windows tests. Count ToRadio frames from a baseline taken just before each send, as Windows `SentSince` does.
- **fw 2.7.14 + key known**: the first ToRadio is an admin packet to `myNodeId` with `addContact.nodeNum == dest`, a 32-byte key and the long name from the key store. The second ToRadio is the text. A second DM right after sends only the text.
- **No key**: only the text goes out.
- **fw 2.6.11 + key**: a `setFavoriteNode == dest` admin packet goes out before the text. First feed an ADMIN_APP packet from `myNodeId` that carries a `sessionPasskey` (stored by `handleAdminPacket`, MPS ~2044–2048), so `ensureSessionKey` returns at once.
- **Broadcast**: only the text goes out.
- A unit test of `sharedContact` for name fallback and the 32-byte rule.

### Step 2: Delivery rules as in Windows `ApplyDelivery` (+ forwarded + transport)

1. In `MessageItem.swift`:
   - Add `enum RelayBearer: Sendable { unknown, lora, mqtt, udp }` with `init(_ t: Meshtastic_MeshPacket.TransportMechanism)`: LoRa and LoRa alt1–3 → `.lora`, MQTT → `.mqtt`, multicast/unicast UDP → `.udp`, everything else → `.unknown`. This needs `import SwiftProtobuf` only if the compiler asks.
   - Add `struct DeliveryEvent: Sendable { fromId: UInt32; error: RoutingError; relayNode: UInt32; bearer: RelayBearer }`.
   - Add `case forwarded` to `MessageDeliveryState`.
   - On `MessageItem` add in-memory `relayNode: UInt32 = 0` and `relayBearer: RelayBearer = .unknown`, like `ackProof`.
   - Add `mutating func applyDelivery(_ e: DeliveryEvent, myNodeId: UInt32) -> Bool`, a port of C# 230–268:
     - `broadcast = !isDirect`, and `receipt = e.isAck && (broadcast || e.fromId == toId)`.
     - Once `.acknowledged`, nothing changes.
     - On an ACK, record the relay byte when it is not a receipt. For broadcasts and non-receipts, record the bearer only if it is known; once it is LoRa it stays LoRa. Set `.acknowledged` for a receipt, otherwise `.forwarded`.
     - On a NAK: `MAX_RETRANSMIT` while `.forwarded` is ignored. Every other NAK sets `.failed(<reason>)`, where the reason is `error.describe` if 033 has landed, else `error.display`.
2. Keep `merging` for the existing callers (not-connected failure, upsert).
   - Extend it: `.forwarded` is replaced by `.acknowledged` or `.failed`.
   - Map `"forwarded"` in `MeshCoreDataStore.deliveryStateString` (778) and `deliveryState(from:)` (1011), and in `MeshExport.swift` ~125.
3. Rewrite `handleRoutingPacket` (keep the admin tracker, the `markAckReceived` call and the logging):
   - Find our own message: `findMessageByPacketId(requestID)`, accepted only if `fromId == myNodeId`. Take its storage context from the message, not from `packet.from`. If it is not in memory, still run the Core Data update with a nil context.
   - Build a `DeliveryEvent(fromId: packet.from, error:, relayNode: packet.relayNode, bearer: RelayBearer(packet.transportMechanism))`.
   - Add an `AppState.applyDelivery(requestId:event:context:ackProof:)` that runs `applyDelivery` on `allMessages`, `channelMessages` and the DM conversation, and keeps the existing `mergedAckProof` rule.
   - Add a Core Data `updateDeliveryState(requestId:event:storageContext:)` that applies the same function to the stored row. It must handle `MAX_RETRANSMIT` after `"forwarded"` and the receipt test using the row's `toId`; rebuild the item with `makeMessage`.
   - Remove the "ignore self ACK for DMs" branch.
4. `DeliveryStateLabel` (`SharedMessageViews.swift` 41): `.forwarded` shows a grey "✓✓ Forwarded". The help text is "Relayed – another node has passed the message on, the recipient has not confirmed yet". Then add " (…ab)" when the relay byte is non-zero, plus " · heard on the air" or " · only heard via MQTT, the radio keeps retrying" or " · only heard via the local network (UDP), the radio keeps retrying". Add the German texts from `Strings.de.xaml`.

**Verify**: add `DeliveryStateTests.swift`, porting the Windows cases:
- Relay ACK → forwarded; receipt → delivered; nothing flips a receipt back.
- A non-MAX NAK after a relay ACK fails.
- `MAX_RETRANSMIT` after forwarded is ignored.
- `MAX_RETRANSMIT` without any ACK fails.
- A broadcast is delivered by any ACK.
- A DM receipt does not record a bearer.
- LoRa wins over MQTT.
- Transport → bearer mapping.
- Incoming messages ignore updates.
- A late receipt recovers `.failed`.
- Protocol level: feed a routing packet from `myNodeId` with `relayNode = 0x5a` for a sent DM and expect `.forwarded`; then feed one from the addressee and expect `.acknowledged`.
- `"forwarded"` survives Core Data.

Update `ModelTests.swift` ~374–391 and `PersistenceTests.swift` ~261–312 only if their expectations change.

### Step 3: Text budget 228/223 bytes, block instead of truncate

1. Port `TextMessageBudget` as `enum TextMessageBudget` in `Models/MessageItem.swift`:
   - `maxPayloadBytes = 233`.
   - `maxTextBytes(replyId:)` returns 228, or 223 when the reply id is non-zero.
   - `encodedSize(text:replyId:)` is `makeTextMessageData(...).serializedData().count`. Move the builder or call the `nonisolated static` one.
   - `fits(text:replyId:)`.
2. Remove `maximumPayloadBytes` and `truncatingToPayloadLimit` from user input. In the three composers, stop truncating in `onChange` and in `MessageFormatToolbar.apply`. Show `"\(bytes)/\(max) Bytes"` with max from `maxTextBytes(replyId: replyingTo?.packetId ?? 0)`, coloured red when over. Its help is the `StrMsgByteCounterTip` text. Disable Send when it does not fit, and show "Message too long: %lld of %lld bytes – umlauts, Hebrew and Cyrillic take 2 bytes per character, emoji 4" under the field.
3. Keep a character-safe truncation only for generated texts (SOS/alert bell) as `TextMessageBudget.truncating(_:replyId:)`, and use it at the three SOS sites.

**Verify**: add `TextMessageBudgetTests.swift` (228 ASCII fits and encodes to 233, 229 does not; reply → 223/224; "ä" = 2, 😀 = 4; 115 × "ש" does not fit, 114 does; empty fits). Change `MessagePersistenceParityTests.swift` 64–66 (it asserts 200) to the new truncation helper.

**Verify (all)**: `swift test` → all pass; xcodebuild Debug build succeeds.

## Done criteria

- [ ] `grep -rn "maximumPayloadBytes" MeshHessen` → no matches
- [ ] `grep -n "ignoring — waiting for destination ACK" MeshHessen/Services/MeshtasticProtocolService.swift` → no matches
- [ ] `grep -rn "addContact" MeshHessen --include='*.swift' | grep -v Generated/` → matches in MPS
- [ ] New tests pass; `swift test` exits 0; xcodebuild Debug build succeeds; `plans/README.md` row updated

## STOP conditions

- `Meshtastic_SharedContact` or `AdminMessage.addContact` is missing from `Generated/admin.pb.swift` (protos changed under you).
- Sending `add_contact` would need a session key in a way that blocks the DM for more than about 0.5 s on firmware ≥ 2.7.12.
- A test shows the firmware's own routing ACK for the local `add_contact` packet changing a chat bubble.

## Maintenance notes

- None of this was checked on hardware. Before release, on a 2.7.12+ radio:
  - Remove a node from the radio's NodeDB, DM it, and confirm the log shows `add_contact` and the DM arrives as PKI (🔒 once plan 035 lands).
  - DM a node two hops away and watch grey ✓✓ turn into green ✓✓.
- The relay byte and bearer are in memory only. After a restart a forwarded message shows "Forwarded" without them.
- `hwModel` is not sent in the contact. The Mac stores the model as a display string.
