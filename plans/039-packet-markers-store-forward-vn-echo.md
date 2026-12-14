# Plan 039: 🔏 signed and 🤖 bot markers, Store & Forward replays in the chat, Virtual Node echo of our own sends

> **Executor instructions**: Follow this plan step by step. Steps are independent — commit after each. Run every verification command before moving on. If anything in "STOP conditions" occurs, stop and report. When done, update this plan's row in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat 6a75d35..HEAD -- MeshHessen/Services/MeshtasticProtocolService.swift MeshHessen/Services/VirtualNodeService.swift MeshHessen/AppCoordinator.swift MeshHessen/AppState.swift MeshHessen/Models/MessageItem.swift MeshHessen/Models/NodeInfo.swift MeshHessen/Persistence/MeshCoreDataStore.swift MeshHessen/Views/SharedMessageViews.swift MeshHessen/Views/NodesTabView.swift MeshHessen/Views/NodeInfoSheet.swift MeshHessen/MeshHessen.xcdatamodeld MeshHessen/Proto MeshHessen/Generated Tests/MeshHessenTests/TestModelFactory.swift`

## Status

- **Priority**: P2
- **Effort**: M–L (four S–M steps)
- **Risk**: LOW–MED (Core Data model version; a new proto for step 3)
- **Depends on**:
  - Soft: (035). If 035 has merged, steps 1 and 2 add their attributes on top of its model version; if not, this plan creates its own.
  - No dependency on 030:
    - `xeddsaSigned`, `Data.bitfield` and `NodeInfo.hasXeddsaSigned_p` are already in `Generated/mesh.pb.swift` at 2.8.2.
    - `storeforward.proto` with `original_id = 6` exists at the current 2.8.2 pin `ffd5ad4`, as well as at `baf8ce9`. Firmware 2.8.3+ fills the field.
- **Category**: direction
- **Planned at**: commit `6a75d35`, 2026-12-14

## Why this matters

Four Windows 1.7.3.8 / 1.7.4 features are missing. No Swift file outside `Generated/` reads `xeddsaSigned`, `bitfield` bit 2 or `STORE_FORWARD_APP`.

1. **🔏 signed.** Firmware 2.8 verifies XEdDSA signatures; Windows marks the bubble and the node.
2. **🤖 bot.** `Data.bitfield` bit 2 is the sender's own "a bot or script wrote this" flag.
3. **Store & Forward replays.** These history messages arrive on port 65, and the Mac drops them in the `dispatchDecoded` default branch.
4. **Virtual Node echo.** A phone on the Virtual Node never sees what was typed on the Mac, because the firmware only echoes a client's packet when it is addressed to the node itself. `VirtualNodeService` only rebroadcasts device frames.

## Repo facts (read once)

- Target repo `/Volumes/Dock/code/Private/mesh/MeshHessen`. Tests are in `Tests/MeshHessenTests/`. Baseline `swift test` → 793 tests in 102 suites. UI strings: English in code, German in `MeshHessen/Localizable.xcstrings` (only add keys).
- Windows reference (READ-ONLY) `/Volumes/Dock/code/Private/mesh/mh_windowsclient` @ `bd288d2`, `MeshhessenClient/Services/MeshtasticProtocolService.cs`:
  - Signer flag: from a packet at 1487, from the NodeDB at 3086, OR-merged at 3317.
  - Message flags `IsSigned` / `IsAutomated`: 2509–2511. `DataBitfieldAutomation = 1u << 2` is at 3922.
  - `HandleStoreForwardPacket` / `ToReplayedText`: 2347–2391.
  - `NoteTextFirstSeen`: 2393–2412, capacity 2048, keyed by (from, id).
  - `LocalEcho` / `RaiseLocalPacketSent`: 3740–3756. It is raised after the text send (3726) and the reaction send (`SendReactionAsync` ~2810–2835).
  - Elsewhere: `Services/VirtualNodeService.cs` `OnLocalPacketSent` 116–127; `Models/NodeInfo.cs` 76–80 (`PkiKeyIcon`); `NodeInfoWindow.xaml.cs` 52–53.
  - Tests: `MeshhessenClient.Tests/Fw283FeatureTests.cs` 156–200 (signed), `Fw284FollowupTests.cs` 451–570 (automation bit, replays, dedup), `LocalEchoTests.cs`.
  - Strings `StrMsgSignedTooltip`, `StrMsgAutomatedTooltip`, `StrNiSignsPackets` in `Resources/Strings.{en,de}.xaml`.
- Upstream `storeforward.proto` at `baf8ce9` has `rr` (1), `oneof variant { … bytes text = 5 }` and `uint32 original_id = 6`, and `RequestResponse` has `ROUTER_TEXT_DIRECT = 8` and `ROUTER_TEXT_BROADCAST = 9`. The Mac has no `storeforward.proto` in `MeshHessen/Proto/meshtastic/`. Adding a proto means:
  - delete `option swift_prefix = "";`;
  - regenerate as described in `MeshHessen/Proto/README.md`;
  - add the file to `membershipExceptions` in `MeshHessen.xcodeproj/project.pbxproj` (~21–36).
- **Core Data**: add a new model version (current + 1 at execution time — check `MeshHessen.xcdatamodeld/.xccurrentversion`), never edit an existing version, and update `TestModelFactory`. If plan 035 is not merged yet, this plan still creates its own version. Whoever merges second renumbers to the next free number on top of the merged model.
- Test harness:
  - `MeshtasticProtocolService(telemetryDatabase:)` + `onVirtualFromRadioPayload` (`UnknownTelemetrySenderProtocolTests.swift` ~11–35, ~105).
  - To capture output, use a recording `ConnectionService` assigned to `service.connectionService` (the pattern of `IdleConnection` in `FirmwareWizardLogicTests.swift` ~424, keeping the written data).
  - Decode frames with `MeshtasticStreamFrameCodec.payload(from:)`.

## Current state (excerpts at `6a75d35`)

- `MeshtasticProtocolService.swift`:
  - `dispatchDecoded` (839–856) has no `.storeForwardApp` case.
  - `handleTextMessage` (880–990) builds `MessageItem` (~906–925) without signature or bitfield flags and has no duplicate guard.
  - `handleNodeInfo` (1764) does not read `info.hasXeddsaSigned_p`.
  - `handleMeshPacket` (~692) updates the sender node per packet.
  - `sendTextMessage` (4212) and `sendEmojiReaction` (1359) end with `sendToRadio`.
  - `makeTextMessageData` (1417) never sets `bitfield`.
- `MeshCoreDataStore.swift`: `messageExists(packetId:senderId:context:)` (1329) has **no callers**. `upsertMessage` is at 581, `makeMessage` at 967.
- `VirtualNodeService.swift`: `ingestPhysicalFrame` / `ingestPhysicalPayload` (411–427) feed `replayCache.ingest`, then call `broadcast(frame)` (660).
- `AppCoordinator.swift` ~95–100 wires `protocol_.onFromRadioPayloadReceived` → `virtualNodeService.ingestPhysicalPayload`.
- `NodesTabView.swift` ~519 shows `lock.shield.fill` for `hasPublicKey`. `NodeInfoSheet.swift` ~223 shows the "Public Key" row. `AppState.upsertNode` (425) merges node fields.

## Commands

| Purpose | Command | Expected |
|---|---|---|
| Build | `swift build` | exit 0 |
| All tests | `swift test` | all pass |
| App build | `xcodebuild -project MeshHessen.xcodeproj -scheme MeshHessen -configuration Debug build` | `** BUILD SUCCEEDED **` |

## Scope

**In scope**:
- The files in the drift check, `MeshHessen.xcodeproj/project.pbxproj` (proto exception only) and `MeshHessen/Localizable.xcstrings`.
- New tests `Tests/MeshHessenTests/PacketMarkerTests.swift`, `StoreForwardReplayTests.swift` and `LocalEchoTests.swift`; `PersistenceTests.swift`.

**Out of scope**:
- Requesting S&F history (sending "SF").
- Signing our own packets.
- Persisting the node signer flag (plan 037 owns node persistence).
- Echoing Virtual Node clients' own sends.
- Key verification 🔐 (038).

## Git workflow

Branch `feat/039-packet-markers`; one conventional commit per step. Do not push.

## Steps

### Step 1: 🔏 verified signature on messages and nodes

1. Message:
   - Add `var isSigned = false` to `MessageItem` and set it from `packet.xeddsaSigned` in `handleTextMessage`. `mergeMessage` ORs it.
   - Persist it as `isSigned` (Boolean, default NO) in the new model version, with `bool("isSigned", defaultValue: false)` in `TestModelFactory`. Handle it in `upsertMessage` and `makeMessage`.
   - In the bubble header, show "🔏" with help "Signed – your radio verified the signature (XEdDSA) against the sender's public key. The message comes from the node that holds this key." (German: `StrMsgSignedTooltip`).
2. Node:
   - Add `var signsPackets = false` to `NodeInfo` (in memory). Set it from `info.hasXeddsaSigned_p` in `handleNodeInfo`.
   - Set it to true in `handleMeshPacket` when `packet.xeddsaSigned`.
   - In `AppState.upsertNode`, only ever OR it in (`if info.signsPackets { existing.signsPackets = true }`), as Windows 3317 does.
   - Show a "🔏" status icon next to the key icon in `NodesTabView` (~519), with help "Signs its packets". Add "🔏 signs its packets" after the public key row in `NodeInfoSheet` (~223).

**Verify**: in `PacketMarkerTests.swift`, port `A_verified_signature_marks_the_message_and_the_node` and `The_device_flag_marks_a_signer_and_a_later_row_does_not_unmark_it`. In `PersistenceTests.swift`, `isSigned` survives upsert → `makeMessage`.

### Step 2: 🤖 automation flag (bitfield bit 2)

1. Add `static let dataBitfieldAutomation: UInt32 = 1 << 2`.
2. Add `MessageItem.isAutomated`, set to `data.hasBitfield && data.bitfield & dataBitfieldAutomation != 0`.
3. Persist it as `isAutomated` (Boolean, default NO) in the same new model version as step 1. If step 1 is already committed on this branch, add it to that version, never to a merged one.
4. In the bubble, show "🤖" with help "Sent automatically – the sender's program states that a bot or script wrote this message, not a person. The statement comes from the sender itself and cannot be verified." (German: `StrMsgAutomatedTooltip`).

**Verify**:
- Port `Automation_bit_marks_the_message_and_survives_the_database`: bitfield `4 | 1` → true, `1` → false, absent → false.
- A test that `makeTextMessageData` never sets bit 2.

### Step 3: Store & Forward replays as normal messages

1. Make sure `Generated/storeforward.pb.swift` exists and has `originalID`. Plan 030 as written does **not** add this file. If it is missing, copy `meshtastic/storeforward.proto` from the protobufs commit named in `MeshHessen/Proto/README.md` into `MeshHessen/Proto/meshtastic/`, then apply the patch, regenerate and add the exception as described in Repo facts. Also add the file to that README's list.
2. Port `ToReplayedText` as `nonisolated static func replayedText(packet:data:storeForward:) -> Meshtastic_MeshPacket?`:
   - It applies only to the `text` variant with `rr` `.routerTextBroadcast` or `.routerTextDirect`.
   - Copy the packet and set `decoded.portnum = .textMessageApp` and `decoded.payload = text`.
   - For a broadcast, set `to = 0xFFFFFFFF`.
   - When `originalID != 0`, set `id = originalID`.
3. Add `case .storeForwardApp:` to `dispatchDecoded`:
   - Decode with `import SwiftProtobuf`, as `MemberImportVisibility` requires.
   - Feed replays into `handleTextMessage(data:packet:isStoreForwardReplay: true)`. Only log the other variants (heartbeat, stats, history).
4. Dedup at the top of `handleTextMessage`, **before** logging, the bell, `MessageLogger` and notifications:
   - Add a session set keyed by `(from << 32) | id` with FIFO capacity 2048 (port of `NoteTextFirstSeen`), applied to every text. Never dedup packet id 0.
   - For replays, also drop the message when `coreDataStore?.messageExists(packetId:senderId:context:)` is true for its DM or channel context.
   - The message time is the receipt of the replay: `rx_time` via `messageDate` once 035 is merged, else now.

**Verify**: add `StoreForwardReplayTests.swift`:
- `replayedText`: a broadcast replay gets `to = broadcast` and `id = originalID`; a direct replay with `originalID = 0` keeps its header id; a heartbeat → nil.
- Port `Replay_of_a_message_heard_live_is_not_shown_twice`: a live text, then a replay with the same original id, gives one message; a replay asked for twice shows once.
- A replay whose key is already in Core Data (in-memory store) is not appended.

### Step 4: Virtual Node clients see what we send

1. Add `nonisolated static func localEcho(of sent: Meshtastic_MeshPacket, myNodeId: UInt32, pki: Bool, now: Date) -> Meshtastic_MeshPacket`. It returns a copy with `from = myNodeId`, `rxTime = now` and `pkiEncrypted = pki`, and keeps the same `id`.
2. Add `var onLocalPacketSent: ((Meshtastic_MeshPacket) -> Void)?`. Call it after a **successful** `sendToRadio` in `sendTextMessage` and `sendEmojiReaction`. `pki` is true when the packet is unicast and a 32-byte key for `to` is known (`NodeKeyService.shared.publicKey(for:)`).
3. In `VirtualNodeService`, add `func broadcastLocalEcho(_ packet: Meshtastic_MeshPacket) async`:
   - Wrap the packet in a `FromRadio`, frame it with `MeshtasticStreamFrameCodec.frame` and `await broadcast(frame)`.
   - It must **not** call `replayCache.ingest` or the local packet handler.
   - It is a no-op when not running.
4. Wire `protocol_.onLocalPacketSent` to it in `AppCoordinator` next to `onFromRadioPayloadReceived` (~95).

**Verify**: add `LocalEchoTests.swift`, porting the three Windows tests. Count frames from a baseline taken just before the send:
- The echo is a stamped copy and the original is unchanged.
- Sending a text raises the echo after the frame was written to the recording connection, with the same id and channel; a broadcast has `pki` false.
- Reactions are echoed (`emoji == 1`, `replyID` set).
- Also: `cacheSnapshot()` is unchanged after `broadcastLocalEcho`.

**Verify (all)**: `swift test` → all pass; xcodebuild Debug build succeeds.

## Done criteria

- [ ] `grep -n "xeddsaSigned\|storeForwardApp\|onLocalPacketSent" MeshHessen/Services/MeshtasticProtocolService.swift` → all three found
- [ ] `grep -rn "messageExists(packetId:" MeshHessen --include='*.swift' | grep -v "func messageExists"` → a caller in MPS
- [ ] New model version contains `isSigned` and `isAutomated`; existing versions untouched; `TestModelFactory` updated
- [ ] `swift test` exits 0; xcodebuild Debug build succeeds; `plans/README.md` row updated

## STOP conditions

- Step 3: the pinned `storeforward.proto` has no `original_id`. It is present at `ffd5ad4` and `baf8ce9`, so this means the pin moved unexpectedly. Do steps 1, 2 and 4, mark step 3 BLOCKED and report.
- A Core Data model version from another plan is merged while you work and its attributes conflict with `isSigned` or `isAutomated`.
- The echo reaches the physical radio (check that the recording connection sees exactly one ToRadio per send).

## Maintenance notes

- None of this was checked on hardware. Before release:
  - Sign on a 2.8 node with policy Balanced → 🔏 on the Mac.
  - Send "SF" to a S&F router on 2.8.3+ → replayed lines appear once.
  - Connect the Android app through the Virtual Node, send from the Mac → the phone shows the message and its ticks.
- The 🔏 node flag is in memory and is rebuilt from the NodeDB at each connect. The 🤖 flag is self-reported and cannot be verified; the Mac never sets it.
- S&F replays carry no original send time. The shown time is the replay's receipt, as on Windows.
