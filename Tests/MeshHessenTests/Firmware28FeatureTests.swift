import Foundation
import Testing

@testable import MeshHessen

@Suite("Firmware28 small features")
@MainActor
struct Firmware28FeatureTests {
    // MARK: - AEAD badge

    @Test("A channel with use_aead yields ChannelInfo.useAead")
    func channelInfoCarriesAead() {
        var channel = Meshtastic_Channel()
        channel.index = 1
        channel.role = .secondary
        channel.settings.name = "Secure"
        channel.settings.useAead = true

        let info = MeshtasticProtocolService.channelInfo(from: channel)
        #expect(info.useAead)
        #expect(info.name == "Secure")

        channel.settings.useAead = false
        #expect(!MeshtasticProtocolService.channelInfo(from: channel).useAead)
    }

    // MARK: - Signed ACKs

    @Test("AckProof raw values round-trip 0–3 and match the protobuf enum")
    func ackProofRoundTrip() {
        for raw in 0...3 {
            #expect(AckProof(rawValue: raw)?.rawValue == raw)
        }
        #expect(AckProof(rawValue: 4) == nil)
        #expect(MeshtasticProtocolService.ackProof(from: .ackProofAbsent) == .absent)
        #expect(MeshtasticProtocolService.ackProof(from: .ackProofValid) == .valid)
        #expect(MeshtasticProtocolService.ackProof(from: .ackProofInvalid) == .invalid)
        #expect(MeshtasticProtocolService.ackProof(from: .ackProofNoKey) == .noKey)
    }

    @Test("An acknowledgement records its proof without changing the delivery state")
    func ackProofIsStoredOnAcknowledgement() {
        let state = AppState()
        state.appendMessage(MessageItem(
            packetId: 77,
            time: "12:00",
            from: "Me",
            fromId: 1,
            toId: 0xFFFFFFFF,
            message: "Hello",
            channelIndex: 0,
            channelName: "Primary",
            deliveryState: .pending
        ))

        state.updateDeliveryState(requestId: 77, state: .acknowledged, context: .channel(0), ackProof: .invalid)
        #expect(state.channelMessages[0]?.first?.deliveryState == .acknowledged)
        #expect(state.channelMessages[0]?.first?.ackProof == .invalid)

        // A duplicate ACK without a verdict keeps the recorded one.
        state.updateDeliveryState(requestId: 77, state: .acknowledged, context: .channel(0))
        #expect(state.channelMessages[0]?.first?.ackProof == .invalid)
    }

    // MARK: - Labels

    @Test("Modem preset labels are readable and mark deprecated presets")
    func modemPresetLabels() {
        #expect(Meshtastic_Config.LoRaConfig.ModemPreset.longSlow.displayLabel.contains("deprecated"))
        #expect(Meshtastic_Config.LoRaConfig.ModemPreset.longFast.displayLabel == "Long Fast")
        for preset in Meshtastic_Config.LoRaConfig.ModemPreset.allCases {
            #expect(!preset.displayLabel.isEmpty)
        }
    }

    @Test("Serial mode and signature policy labels are non-empty")
    func serialModeAndPolicyLabels() {
        #expect(Meshtastic_ModuleConfig.SerialConfig.Serial_Mode.veDirect.displayLabel == "VE.Direct (Victron)")
        for mode in Meshtastic_ModuleConfig.SerialConfig.Serial_Mode.allCases {
            #expect(!mode.displayLabel.isEmpty)
        }
        for policy in Meshtastic_Config.SecurityConfig.PacketSignaturePolicy.allCases {
            #expect(!policy.displayLabel.isEmpty)
        }
    }

    @Test("Every deprecated modem preset is labelled as deprecated")
    func deprecatedPresetsAreLabelled() {
        let deprecated = Meshtastic_Config.LoRaConfig.ModemPreset.allCases.filter(\.isDeprecated)
        #expect(!deprecated.isEmpty)
        for preset in deprecated {
            #expect(preset.displayLabel.contains("deprecated"), "\(preset) is not marked")
        }
        for preset in Meshtastic_Config.LoRaConfig.ModemPreset.allCases where !preset.isDeprecated {
            #expect(!preset.displayLabel.contains("deprecated"), "\(preset) is marked")
        }
    }

    @Test("The deprecated presets match the deprecated = true values in config.proto")
    func deprecatedPresetsMatchProto() throws {
        let protoURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("MeshHessen/Proto/meshtastic/config.proto")
        let proto = try String(contentsOf: protoURL, encoding: .utf8)
        let numbers = try Self.deprecatedEnumNumbers(enumName: "ModemPreset", in: proto)
        #expect(!numbers.isEmpty)
        let fromProto = Set(numbers.compactMap { Meshtastic_Config.LoRaConfig.ModemPreset(rawValue: $0) })
        #expect(fromProto.count == numbers.count, "config.proto has a deprecated preset the Swift enum lacks")
        let fromSwift = Set(Meshtastic_Config.LoRaConfig.ModemPreset.allCases.filter(\.isDeprecated))
        #expect(fromProto == fromSwift)
    }

    /// Numbers of the values of `enum <enumName>` whose option block has `deprecated = true`.
    private static func deprecatedEnumNumbers(enumName: String, in proto: String) throws -> [Int] {
        // Strip comments so "=" or "deprecated" inside them cannot match.
        let withoutComments = proto
            .replacingOccurrences(of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"//[^\n]*"#, with: "", options: .regularExpression)
        let header = try #require(withoutComments.range(of: "enum \(enumName) {"))
        var depth = 1
        var index = header.upperBound
        while depth > 0, index < withoutComments.endIndex {
            switch withoutComments[index] {
            case "{": depth += 1
            case "}": depth -= 1
            default: break
            }
            index = withoutComments.index(after: index)
        }
        let body = String(withoutComments[header.upperBound..<index])
        let entry = try NSRegularExpression(pattern: #"([A-Z][A-Z0-9_]*)\s*=\s*(\d+)\s*(\[[^;]*\])?\s*;"#)
        let deprecated = try NSRegularExpression(pattern: #"\bdeprecated\s*=\s*true\b"#)
        let range = NSRange(body.startIndex..., in: body)
        return entry.matches(in: body, range: range).compactMap { match in
            guard let optionsRange = Range(match.range(at: 3), in: body),
                  let numberRange = Range(match.range(at: 2), in: body) else { return nil }
            let options = String(body[optionsRange])
            let hit = deprecated.firstMatch(in: options, range: NSRange(options.startIndex..., in: options))
            return hit == nil ? nil : Int(body[numberRange])
        }
    }

    @Test("Signature policy labels describe signing as well as accepting")
    func signaturePolicyLabelsDescribeSigning() {
        typealias Policy = Meshtastic_Config.SecurityConfig.PacketSignaturePolicy
        for policy in [Policy.compatible, .balanced, .strict] {
            #expect(!policy.displayLabel.isEmpty)
        }
        #expect(Policy.compatible.displayLabel.contains("do not sign"))
        #expect(Policy.balanced.displayLabel.contains("sign own broadcasts"))
        #expect(Policy.strict.displayLabel.contains("drop unsigned"))
    }

    // MARK: - Heard on current LoRa

    @Test("heardOnCurrentLora only changes through NodeDB snapshots")
    func heardOnCurrentLoraNeedsSnapshot() throws {
        let state = AppState()
        let snapshot = NodeInfo(id: 0x2001, nodeId: "!00002001", shortName: "A", longName: "Alpha")
        snapshot.heardOnCurrentLora = true
        state.upsertNode(snapshot, refreshNodeDatabaseFlags: true)

        let live = NodeInfo(id: 0x2001, nodeId: "!00002001", shortName: "A", longName: "Alpha")
        state.upsertNode(live)
        #expect(try #require(state.node(forId: 0x2001)).heardOnCurrentLora == true)

        let refreshed = NodeInfo(id: 0x2001, nodeId: "!00002001", shortName: "A", longName: "Alpha")
        refreshed.heardOnCurrentLora = false
        state.upsertNode(refreshed, refreshNodeDatabaseFlags: true)
        #expect(try #require(state.node(forId: 0x2001)).heardOnCurrentLora == false)
    }
}
