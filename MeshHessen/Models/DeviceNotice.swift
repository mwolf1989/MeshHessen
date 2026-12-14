import Foundation

import SwiftProtobuf

/// How loud a device notice is shown.
enum DeviceNoticeSeverity: Equatable, Sendable {
    case info, warning, error
}

/// A `FromRadio.client_notification`: the firmware's own warnings and refusals (duty cycle, rate limits,
/// channel key problems, refused settings, key trouble …). Since firmware 2.8.3 every one carries a `type`,
/// so the text can be shown in the UI language; `message` is the firmware's English wording and still
/// carries the variable parts (channel number, minutes, node name).
struct DeviceNotice: Equatable, Sendable {
    typealias NoticeType = Meshtastic_ClientNotification.NotificationType

    let type: NoticeType
    let level: Meshtastic_LogRecord.Level
    let message: String
    let replyID: UInt32

    init(type: NoticeType, level: Meshtastic_LogRecord.Level, message: String, replyID: UInt32 = 0) {
        self.type = type
        self.level = level
        self.message = message
        self.replyID = replyID
    }

    init(_ note: Meshtastic_ClientNotification) {
        self.init(type: note.type, level: note.level, message: note.message, replyID: note.replyID)
    }

    // MARK: - Classification

    /// Notices that report progress, not a problem — shown calm even though most arrive as WARNING
    /// (`PhoneAPI::sendNotification` only honours the level since 2.8.3).
    static let infoTypes: Set<NoticeType> = [
        .positionSentSleeping, .telemetrySentSleeping, .otaRebooting,
        .loraPresetRegionSwap, .keyVerificationNumberInform,
        .keyVerificationNumberRequest, .keyVerificationFinalIncoming,
        .keyVerificationFinalOutgoing,
    ]

    /// Notices whose firmware text names something the localized sentence cannot (which channel, how many
    /// minutes, which node, which mode): the original wording is shown below the translation.
    static let detailTypes: Set<NoticeType> = [
        .dutyCycleLimitExceeded, .positionSentSleeping, .telemetrySentSleeping,
        .keyVerificationNumberInform, .keyVerificationFinalIncoming,
        .keyVerificationFinalOutgoing, .duplicatedPublicKey,
        .protectedNodeLimitReached, .channelBlankPsk, .channelNamePresetMistype,
        .channelNamePresetMistypeClearName, .channelPresetNonDefaultKey,
        .channelNameMatchesOldPreset, .channelNameWontAutoResolve,
        .channelNameIssues, .channelPskIssues, .channelNameAndPskIssues,
        .loraRegionUnrecognized, .loraRegionRequiresLicense,
        .loraRegionUnsupportedByRadio, .loraPresetRegionSwap,
        .loraPresetInvalidForRegion, .loraBandwidthExceedsRegion,
        .loraChannelNumInvalid, .otaModeUnsupported, .otaRebooting,
        .unsignedIdentityUpdateIgnored,
    ]

    var severity: DeviceNoticeSeverity {
        if level.rawValue >= Meshtastic_LogRecord.Level.error.rawValue { return .error }
        if Self.infoTypes.contains(type)
            || (level != .unset && level.rawValue < Meshtastic_LogRecord.Level.warning.rawValue) {
            return .info
        }
        return .warning
    }

    /// True when the type can have a localized text (everything but UNSET and values newer firmware added).
    var isTyped: Bool {
        switch type {
        case .unset, .UNRECOGNIZED: return false
        default: return true
        }
    }

    /// Same notice again (a tracker reports "sleeping" on every interval, a save can raise the same channel
    /// warning for each channel write) — used to keep the banner from flapping.
    var dedupeKey: String { "\(type.rawValue)|\(message)" }

    /// What to show: a localized title and sentence when the type is known, with the firmware's wording as
    /// detail where it carries the specifics; otherwise the firmware text as is under a generic title.
    func describe() -> (title: String, text: String, detail: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let entry = DeviceNoticeTexts.entry(for: type) else {
            return (DeviceNoticeTexts.genericTitle, trimmed, "")
        }
        return (entry.title, entry.text, Self.detailTypes.contains(type) ? trimmed : "")
    }
}

// MARK: - Texts

/// Localized title and sentence per notification type (ported from the Windows client's `StrCn…` entries).
enum DeviceNoticeTexts {
    static var genericTitle: String { String(localized: "Notice from the device") }

    /// No `default:` branch on purpose: a new proto case must break the build instead of falling back
    /// to the device's English text unnoticed.
    static func entry(for type: Meshtastic_ClientNotification.NotificationType) -> (title: String, text: String)? {
        switch type {
        case .unset, .UNRECOGNIZED:
            return nil
        case .positionSharingDisabled:
            return (String(localized: "Location sharing disabled"),
                    String(localized: "The position was not sent: location sharing is disabled on this channel."))
        case .tracerouteRateLimited:
            return (String(localized: "Traceroute rate limited"),
                    String(localized: "The device allows only one traceroute every 30 seconds."))
        case .tracerouteBroadcastRejected:
            return (String(localized: "Broadcast traceroute rejected"),
                    String(localized: "A multi-hop traceroute to all nodes is not allowed."))
        case .dutyCycleLimitExceeded:
            return (String(localized: "Duty cycle limit reached"),
                    String(localized: "The duty cycle limit is exceeded. The device sends again once airtime is available."))
        case .positionSentSleeping:
            return (String(localized: "Position sent, device sleeping"),
                    String(localized: "The tracker sent its position and sleeps until the next broadcast."))
        case .telemetrySentSleeping:
            return (String(localized: "Telemetry sent, device sleeping"),
                    String(localized: "The sensor sent its telemetry and sleeps until the next interval."))
        case .keyVerificationNumberInform:
            return (String(localized: "Key verification: security number"),
                    String(localized: "Give this security number to the person verifying your key."))
        case .keyVerificationNumberRequest:
            return (String(localized: "Key verification: enter the number"),
                    String(localized: "The other node shows a security number that has to be entered now."))
        case .keyVerificationFinalIncoming:
            return (String(localized: "Confirm key verification (incoming)"),
                    String(localized: "Compare the verification code with the other node's to finish the key verification."))
        case .keyVerificationFinalOutgoing:
            return (String(localized: "Confirm key verification (outgoing)"),
                    String(localized: "Compare the verification code with the other node's to finish the key verification."))
        case .keyVerificationLicensedUnavailable:
            return (String(localized: "Key verification unavailable"),
                    String(localized: "There is no key verification in licensed (ham) mode."))
        case .duplicatedPublicKey:
            return (String(localized: "Public key duplicated"),
                    String(localized: "Another device is transmitting with your public key. Your key may be compromised – consider generating a new one."))
        case .lowEntropyKeyRegenerated:
            return (String(localized: "Compromised keys replaced"),
                    String(localized: "Compromised keys were detected at boot and regenerated."))
        case .lowEntropyKeyRestoreRejected:
            return (String(localized: "Low-entropy key rejected"),
                    String(localized: "That key is known to be insecure and was not restored. The device generated a new key, which changed the node number."))
        case .licensedModeActivated:
            return (String(localized: "Licensed mode active"),
                    String(localized: "The admin channel and the encryption of all channels were removed."))
        case .licensedIdentityWillChange:
            return (String(localized: "Node identity will change"),
                    String(localized: "Signed transmission in licensed mode needs an identity key. Once it is generated, this node's identity (node number) changes."))
        case .licensedIdentityChanged:
            return (String(localized: "Node identity changed"),
                    String(localized: "A new identity key was generated for signed transmission. This node's identity (node number) has changed."))
        case .protectedNodeLimitReached:
            return (String(localized: "Protected node limit reached"),
                    String(localized: "The node could not be marked as favourite or ignored: the device has no protected slots left."))
        case .routerRebroadcastNoneRejected:
            return (String(localized: "Rebroadcast mode changed"),
                    String(localized: "Rebroadcast mode NONE is not allowed for a router role – it was set to ALL."))
        case .packetSignaturePolicyUnavailable:
            return (String(localized: "Signature policy unavailable"),
                    String(localized: "This firmware build cannot apply the chosen signature policy; it was set to Compatible."))
        case .managedModeRequiresAdminKey:
            return (String(localized: "Admin key required"),
                    String(localized: "Managed mode needs at least one admin key, so it was left disabled."))
        case .publicChannelPositionPrecisionReduced:
            return (String(localized: "Position precision reduced"),
                    String(localized: "A precise position is not allowed on a public channel – the precision was reduced."))
        case .channelBlankPsk:
            return (String(localized: "Channel has no encryption"),
                    String(localized: "A channel has a blank key (no encryption) instead of the default key."))
        case .channelNamePresetMistype:
            return (String(localized: "Channel name looks mistyped"),
                    String(localized: "A channel name resembles the name of a modem preset. Type the preset name exactly."))
        case .channelNamePresetMistypeClearName:
            return (String(localized: "Clear the mistyped channel name"),
                    String(localized: "A channel name resembles the name of a modem preset. Clear the name and the preset name applies automatically."))
        case .channelPresetNonDefaultKey:
            return (String(localized: "Preset channel with its own key"),
                    String(localized: "A channel matches a modem preset but does not use the default key. Nodes with the default key cannot read it."))
        case .channelNameMatchesOldPreset:
            return (String(localized: "Channel name matches the old preset"),
                    String(localized: "A channel name matches the previous modem preset. Rename it if it should follow the new preset."))
        case .channelNameWontAutoResolve:
            return (String(localized: "Channel name does not follow the preset"),
                    String(localized: "A channel name matches the new modem preset but is not updated automatically. Clear the name to fix it."))
        case .channelNameIssues:
            return (String(localized: "Channel name issues"),
                    String(localized: "There may be name issues on one or more channels."))
        case .channelPskIssues:
            return (String(localized: "Channel key issues"),
                    String(localized: "There may be key issues on one or more channels."))
        case .channelNameAndPskIssues:
            return (String(localized: "Channel name and key issues"),
                    String(localized: "There may be name and key issues on one or more channels."))
        case .loraRegionUnrecognized:
            return (String(localized: "Region not recognized"),
                    String(localized: "The LoRa region code is unknown."))
        case .loraRegionRequiresLicense:
            return (String(localized: "Region requires a licence"),
                    String(localized: "This LoRa region requires licensed mode."))
        case .loraRegionUnsupportedByRadio:
            return (String(localized: "Region not supported by the radio"),
                    String(localized: "This LoRa region needs a frequency band the radio module does not support."))
        case .loraPresetRegionSwap:
            return (String(localized: "Region changed for the preset"),
                    String(localized: "The selected modem preset moved the node to a compatible sibling region."))
        case .loraPresetInvalidForRegion:
            return (String(localized: "Preset invalid for the region"),
                    String(localized: "The modem preset is not allowed in this region."))
        case .loraBandwidthExceedsRegion:
            return (String(localized: "Bandwidth too wide for the region"),
                    String(localized: "The requested bandwidth is wider than the region allows."))
        case .loraChannelNumInvalid:
            return (String(localized: "Frequency slot invalid"),
                    String(localized: "The frequency slot is out of range for this region."))
        case .serialConsoleOverrideInvalid:
            return (String(localized: "Serial setting rejected"),
                    String(localized: "The console port can only be taken over in the output modes NMEA, CalTopo or MS Config."))
        case .mqttServerUnreachable:
            return (String(localized: "MQTT server unreachable"),
                    String(localized: "The MQTT server could not be reached. The settings were saved anyway – check address and credentials."))
        case .mqttProxyToClientRequired:
            return (String(localized: "MQTT proxy required"),
                    String(localized: "A node without its own network connection needs \"MQTT proxy to client\"."))
        case .mqttDefaultServerPortInvalid:
            return (String(localized: "Invalid MQTT port"),
                    String(localized: "The address of the default MQTT server must not contain a port."))
        case .otaInvalidHash:
            return (String(localized: "OTA refused: invalid hash"),
                    String(localized: "The update cannot start because the firmware hash that was passed is invalid."))
        case .otaLoaderPartitionMissing:
            return (String(localized: "OTA refused: loader partition missing"),
                    String(localized: "No OTA loader partition was found on the device."))
        case .otaLoaderInvalid:
            return (String(localized: "OTA refused: invalid loader"),
                    String(localized: "The device has no valid OTA loader."))
        case .otaModeUnsupported:
            return (String(localized: "OTA method not supported"),
                    String(localized: "The OTA loader does not support the requested transfer method."))
        case .otaRebooting:
            return (String(localized: "Rebooting into the OTA loader"),
                    String(localized: "The device restarts and waits for the update."))
        case .otaPartitionSwitchFailed:
            return (String(localized: "OTA: partition switch failed"),
                    String(localized: "The device could not switch to the OTA partition."))
        case .unsignedIdentityUpdateIgnored:
            return (String(localized: "Unsigned name change ignored"),
                    String(localized: "An unsigned packet tried to change the name or role of a known node and was ignored because of your signature policy. Remove the node to accept its unsigned details again."))
        }
    }
}
