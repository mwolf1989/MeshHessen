import Foundation

// MARK: - Routing Error

/// Meshtastic routing error codes — matches official protobuf `Routing.Error` values.
enum RoutingError: Int, CaseIterable {
    case none = 0
    case noRoute = 1
    case gotNak = 2
    case timeout = 3
    case noInterface = 4
    case maxRetransmit = 5
    case noChannel = 6
    case tooLarge = 7
    case noResponse = 8
    case dutyCycleLimit = 9
    case badRequest = 32
    case notAuthorized = 33
    case pkiFailed = 34
    case pkiUnknownPubkey = 35
    case adminBadSessionKey = 36
    case adminPublicKeyUnauthorized = 37
    case rateLimitExceeded = 38
    case pkiSendFailPublicKey = 39
    /// A code this app does not know yet (newer firmware). Never on the wire.
    case unknown = -1

    /// Maps a wire `Routing.Error` code: 0 is success, a known code its case,
    /// anything else `.unknown` — never `.none`, or a NAK would read as delivered.
    static func from(code: Int) -> RoutingError {
        guard code != 0 else { return .none }
        guard code >= 0, let error = RoutingError(rawValue: code) else { return .unknown }
        return error
    }

    /// Protobuf enum name as the firmware log prints it, e.g. `MAX_RETRANSMIT`.
    var wireName: String {
        switch self {
        case .none:                         return "NONE"
        case .noRoute:                      return "NO_ROUTE"
        case .gotNak:                       return "GOT_NAK"
        case .timeout:                      return "TIMEOUT"
        case .noInterface:                  return "NO_INTERFACE"
        case .maxRetransmit:                return "MAX_RETRANSMIT"
        case .noChannel:                    return "NO_CHANNEL"
        case .tooLarge:                     return "TOO_LARGE"
        case .noResponse:                   return "NO_RESPONSE"
        case .dutyCycleLimit:               return "DUTY_CYCLE_LIMIT"
        case .badRequest:                   return "BAD_REQUEST"
        case .notAuthorized:                return "NOT_AUTHORIZED"
        case .pkiFailed:                    return "PKI_FAILED"
        case .pkiUnknownPubkey:             return "PKI_UNKNOWN_PUBKEY"
        case .adminBadSessionKey:           return "ADMIN_BAD_SESSION_KEY"
        case .adminPublicKeyUnauthorized:   return "ADMIN_PUBLIC_KEY_UNAUTHORIZED"
        case .rateLimitExceeded:            return "RATE_LIMIT_EXCEEDED"
        case .pkiSendFailPublicKey:         return "PKI_SEND_FAIL_PUBLIC_KEY"
        case .unknown:                      return "UNKNOWN"
        }
    }

    /// Plain-language reason (Windows `StrNak*`); empty for `.none`.
    var explanation: String {
        switch self {
        case .none:
            return ""
        case .noRoute:
            return String(localized: "No route to the recipient is known.")
        case .gotNak:
            return String(localized: "A node on the way refused the delivery.")
        case .timeout:
            return String(localized: "Timed out – no answer.")
        case .noInterface:
            return String(localized: "The node could not transmit the packet – transmitting is switched off or the region is not set.")
        case .maxRetransmit:
            return String(localized: "No acknowledgement despite all retries – the recipient is unreachable or the link is congested.")
        case .noChannel:
            return String(localized: "The recipient could not decrypt the packet: channel or key do not match. For a direct message it usually still holds an old key of yours (e.g. after a factory reset or reflash) – it has to delete your node and learn it again.")
        case .tooLarge:
            return String(localized: "The packet is too large for the radio link.")
        case .noResponse:
            return String(localized: "The recipient got the request but did not answer it.")
        case .dutyCycleLimit:
            return String(localized: "Duty cycle limit reached – the node may not transmit right now. Try again later.")
        case .badRequest:
            return String(localized: "The node rejected the request as invalid.")
        case .notAuthorized:
            return String(localized: "Not authorized.")
        case .pkiFailed:
            return String(localized: "Encrypting for the recipient failed (PKI).")
        case .pkiUnknownPubkey:
            return String(localized: "The recipient does not know your key yet. Your node has sent it its node info – simply send again.")
        case .adminBadSessionKey:
            return String(localized: "The admin session key has expired or is invalid – repeat the operation.")
        case .adminPublicKeyUnauthorized:
            return String(localized: "Your key is not stored as an admin key on the target node.")
        case .rateLimitExceeded:
            return String(localized: "Too many requests in a short time – the node dropped this one. Wait a moment.")
        case .pkiSendFailPublicKey:
            return String(localized: "The node has no public key of the recipient and sent nothing. Request the recipient's user info first.")
        case .unknown:
            return String(localized: "The node reported an error this app does not know yet.")
        }
    }

    /// "explanation [WIRE_NAME]" (Windows `RoutingErrorText.Describe`); empty for `.none`.
    var describe: String {
        guard self != .none else { return "" }
        return "\(explanation) [\(wireName)]"
    }

    /// Remediation shown with a rejected remote-admin request (Windows parity),
    /// only where `explanation` does not already say it.
    var adminHint: String? {
        switch self {
        case .pkiFailed, .pkiUnknownPubkey:
            return String(localized: "The remote node's public key is unknown or outdated. Request its node info and try again.")
        case .maxRetransmit, .noRoute:
            return String(localized: "The remote node did not answer. It may be out of range or offline.")
        default:
            return nil
        }
    }
}

// MARK: - Admin write outcome

/// What the target node answered to one admin write (Windows `AckOutcome`).
enum AdminWriteOutcome: Equatable, Sendable {
    /// The target itself acknowledged the write.
    case acknowledged
    /// The target or the route refused it with a routing error.
    case rejected(RoutingError)
    /// No answer from the target within the timeout.
    case unanswered
}

/// The target's answers to the sections of one remote save.
struct AdminWriteReport {
    var acknowledged: [String] = []
    var rejected: [(section: String, error: RoutingError)] = []
    var unanswered: [String] = []
}

// MARK: - Role labels

extension Meshtastic_Config.DeviceConfig.Role {
    /// Short label for node lists (Windows `NodeInfo.RoleDisplay`).
    var displayLabel: String {
        switch self {
        case .client:           return "Client"
        case .clientMute:       return "Client Mute"
        case .router:           return "Router"
        case .routerClient:     return "Router+Client"
        case .repeater:         return "Repeater"
        case .tracker:          return "Tracker"
        case .sensor:           return "Sensor"
        case .tak:              return "TAK"
        case .clientHidden:     return "Hidden"
        case .lostAndFound:     return "Lost & Found"
        case .takTracker:       return "TAK Tracker"
        case .routerLate:       return "Router Late"
        case .clientBase:       return "Client Base"
        case .UNRECOGNIZED(let value): return "Role \(value)"
        }
    }

    /// The role whose `String(describing:)` value is `name` (how `NodeInfo.role` is stored).
    init?(storedName name: String) {
        guard let role = Self.allCases.first(where: { String(describing: $0) == name }) else { return nil }
        self = role
    }
}

// MARK: - Tapback / Emoji Reactions

/// Extended emoji reaction set (32 emojis in 4×8 grid)
enum EmojiReaction {
    /// All available reaction emojis, arranged in a 4×8 grid
    static let allEmojis: [String] = [
        // Row 1
        "👍", "👎", "❤️", "😂", "😮", "😢", "😡", "🔥",
        // Row 2
        "👋", "🎉", "🤔", "👀", "💯", "🙏", "🤝", "💪",
        // Row 3
        "⚡", "✅", "❌", "⚠️", "📍", "🔔", "⭐", "💬",
        // Row 4
        "‼️", "❓", "💩", "🫡", "🤣", "😎", "🥳", "☠️",
    ]

    static let columns = 8

    /// True when `text` is exactly one emoji: one grapheme with an emoji-presentation
    /// scalar, or an emoji scalar followed by the emoji selector U+FE0F or joined by
    /// U+200D. Plain digits, `#`, `*` and © count as text.
    static func isSingleEmoji(_ text: String) -> Bool {
        guard text.count == 1, let character = text.first else { return false }
        let scalars = character.unicodeScalars
        if scalars.contains(where: { $0.properties.isEmojiPresentation }) { return true }
        let hasEmoji = scalars.contains { $0.properties.isEmoji }
        let hasEmojiForm = scalars.contains { $0.value == 0xFE0F || $0.value == 0x200D }
        return hasEmoji && hasEmojiForm
    }
}

// MARK: - Alert Bell

/// Outgoing alert-bell text. The firmware's external-notification bell fires only
/// when the payload contains the ASCII BEL control character (0x07); the emoji is display-only.
enum AlertBell {
    static let prefix = "\u{0007}🔔 "

    static func text(_ extra: String) -> String {
        prefix + (extra.isEmpty ? "Alert Bell Character!" : extra)
    }
}

// MARK: - Firmware 2.8 picker labels

extension Meshtastic_Config.LoRaConfig.ModemPreset {
    /// Presets the protobufs mark `deprecated = true` (pinned to `config.proto` by a test).
    var isDeprecated: Bool {
        [.longSlow, .veryLongSlow].contains(self)
    }

    /// Readable label for the modem-preset picker; unknown future cases fall back to the enum name.
    var displayLabel: String {
        switch self {
        case .longFast: return "Long Fast"
        case .longSlow: return String(localized: "Long Slow (deprecated)")
        case .veryLongSlow: return String(localized: "Very Long Slow (deprecated)")
        case .mediumSlow: return "Medium Slow"
        case .mediumFast: return "Medium Fast"
        case .shortSlow: return "Short Slow"
        case .shortFast: return "Short Fast"
        case .longModerate: return "Long Moderate"
        case .shortTurbo: return "Short Turbo"
        case .longTurbo: return "Long Turbo"
        case .liteFast: return "Lite Fast"
        case .liteSlow: return "Lite Slow"
        case .narrowFast: return "Narrow Fast"
        case .narrowSlow: return "Narrow Slow"
        case .tinyFast: return "Tiny Fast"
        case .tinySlow: return "Tiny Slow"
        case .mediumTurbo: return "Medium Turbo"
        default: return String(describing: self)
        }
    }
}

extension Meshtastic_ModuleConfig.SerialConfig.Serial_Mode {
    /// Readable label for the serial-module mode picker; unknown future cases fall back to the enum name.
    var displayLabel: String {
        switch self {
        case .default: return String(localized: "Default")
        case .simple: return "Simple"
        case .proto: return "Proto"
        case .textmsg: return String(localized: "Text message")
        case .nmea: return "NMEA"
        case .caltopo: return "CalTopo"
        case .ws85: return String(localized: "WS85 weather station")
        case .veDirect: return "VE.Direct (Victron)"
        case .msConfig: return "MS config"
        case .log: return "Log"
        case .logtext: return "Log text"
        case .modbus: return "Modbus"
        default: return String(describing: self)
        }
    }
}

extension Meshtastic_Config.SecurityConfig.PacketSignaturePolicy {
    /// Label for the packet-signature-policy picker (firmware 2.8+).
    var displayLabel: String {
        switch self {
        case .compatible: return String(localized: "Compatible – do not sign, accept unsigned packets (default)")
        case .balanced: return String(localized: "Balanced – sign own broadcasts, still accept unsigned")
        case .strict: return String(localized: "Strict – sign and drop unsigned packets (older nodes are ignored!)")
        default: return String(describing: self)
        }
    }
}
