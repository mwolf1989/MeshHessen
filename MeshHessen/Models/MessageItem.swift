import Foundation

import SwiftProtobuf

/// Identifies the conversation bucket in which a message is stored.
/// Meshtastic packet IDs are not globally unique, so the bucket is part of
/// the durable identity used for deduplication.
enum MessageStorageContext: Hashable, Sendable {
    case channel(Int)
    case directMessage(partnerNodeId: UInt32)

    fileprivate var persistenceComponent: String {
        switch self {
        case .channel(let index):
            return "channel:\(index)"
        case .directMessage(let partnerNodeId):
            return "dm:\(partnerNodeId)"
        }
    }
}

/// Retention choices shared by persistence and settings UI.
enum MessageHistoryRetention: Int, CaseIterable, Identifiable, Sendable {
    case thirtyDays = 30
    case ninetyDays = 90
    case oneYear = 365
    case unlimited = 0

    var id: Int { rawValue }

    func cutoffDate(relativeTo referenceDate: Date = Date()) -> Date? {
        guard rawValue > 0 else { return nil }
        return Calendar.current.date(byAdding: .day, value: -rawValue, to: referenceDate)
    }
}

/// User-selectable scope for deleting a channel or direct-message history.
enum MessageHistoryDeletionScope: Equatable, Sendable {
    case all
    case olderThanThirtyDays
    case olderThanNinetyDays
    case olderThanOneYear

    func cutoffDate(relativeTo referenceDate: Date = Date()) -> Date? {
        let days: Int
        switch self {
        case .all:
            return nil
        case .olderThanThirtyDays:
            days = 30
        case .olderThanNinetyDays:
            days = 90
        case .olderThanOneYear:
            days = 365
        }
        return Calendar.current.date(byAdding: .day, value: -days, to: referenceDate)
    }
}

/// Cursor returned by paged message-history queries.
struct MessagePageCursor: Equatable, Sendable {
    let createdAt: Date
    let persistenceKey: String
}

/// A chronologically ordered page plus a cursor for older history.
struct MessagePage: Sendable {
    let messages: [MessageItem]
    let nextCursor: MessagePageCursor?

    var hasMore: Bool { nextCursor != nil }
}

enum MessageDeliveryState: Equatable, Sendable {
    case none
    case pending
    /// A relay passed the message on (implicit ACK from our own node); the
    /// addressee has not confirmed it yet. Persisted as `"forwarded"`.
    case forwarded
    /// The addressee's receipt came with a cryptographic proof the radio found INVALID,
    /// so it may be forged: we do not know whether the message arrived. Persisted as
    /// `"unproven"`.
    case unproven
    case acknowledged
    case failed(String)

    /// Merge potentially duplicated or out-of-order routing responses.
    /// A successful acknowledgement is terminal and must never be replaced by
    /// a later timeout/NACK from another transport path. `.forwarded` only
    /// gives way to `.acknowledged`, `.unproven` or `.failed`, and `.unproven` only to
    /// `.acknowledged` or `.failed`.
    func merging(_ incoming: MessageDeliveryState) -> MessageDeliveryState {
        switch (self, incoming) {
        case (.acknowledged, _):
            return self
        case (_, .acknowledged):
            return incoming
        case (.failed, _):
            return self
        case (.forwarded, .failed), (.forwarded, .unproven), (.unproven, .failed):
            return incoming
        case (.forwarded, _), (.unproven, _):
            return self
        case (.pending, .none):
            return self
        default:
            return incoming
        }
    }
}

/// How a relay's copy of our packet was overheard, from the implicit ACK's
/// `transport_mechanism` (firmware 2.8.3+). Only a LoRa copy ends the radio's retries.
enum RelayBearer: Sendable, Equatable {
    /// Not reported (firmware before 2.8.3, or not an implicit ACK).
    case unknown
    case lora
    case mqtt
    case udp

    init(_ transport: Meshtastic_MeshPacket.TransportMechanism) {
        switch transport {
        case .transportLora, .transportLoraAlt1, .transportLoraAlt2, .transportLoraAlt3:
            self = .lora
        case .transportMqtt:
            self = .mqtt
        case .transportMulticastUdp, .transportUnicastUdp:
            self = .udp
        default:
            self = .unknown
        }
    }
}

/// A routing ACK/NAK for one of our packets. `fromId` is who answered: the
/// addressee (a receipt) or our own node (implicit relay ACK, own NAKs).
/// `relayNode` is the relayer's last id byte. Windows `DeliveryUpdate`.
struct DeliveryEvent: Sendable {
    var fromId: UInt32
    var error: RoutingError
    var relayNode: UInt32 = 0
    var bearer: RelayBearer = .unknown
    var ackProof: AckProof = .absent

    var isAck: Bool { error == .none }
}

/// Size budget of a text message (Windows `TextMessageBudget`). The firmware refuses a
/// packet whose encoded `Data` exceeds DATA_PAYLOAD_LEN (233 bytes) with TOO_LARGE; Android
/// checks exactly that bound. Characters are not bytes: umlauts, Hebrew and Cyrillic take
/// 2 bytes, most emoji 4.
enum TextMessageBudget {
    /// `DATA_PAYLOAD_LEN`: the encoded `Data` proto must fit this.
    static let maxPayloadBytes = 233
    /// Bound for messages that carry an authentication tag (PKI direct messages and AEAD
    /// channels): 255-byte LoRa frame − 16-byte header − 12-byte tag − the 2-byte `bitfield`
    /// the firmware adds. A longer one passes DATA_PAYLOAD_LEN but fails with TOO_LARGE.
    static let maxAuthPayloadBytes = 225
    /// Portnum (tag + value) + payload tag + two-byte length varint (text ≥ 128 bytes).
    private static let portAndLengthBytes = 5
    /// `reply_id` is fixed32: tag + 4 bytes.
    private static let replyIdBytes = 5

    /// UTF-8 bytes of the text itself.
    static func bytes(of text: String) -> Int {
        text.utf8.count
    }

    private static func payloadLimit(authTag: Bool) -> Int {
        authTag ? maxAuthPayloadBytes : maxPayloadBytes
    }

    /// Text bytes that fit one packet: 228, or 223 for a reply; with an authentication
    /// tag 220 and 215.
    static func maxTextBytes(replyId: UInt32 = 0, authTag: Bool = false) -> Int {
        payloadLimit(authTag: authTag) - portAndLengthBytes - (replyId != 0 ? replyIdBytes : 0)
    }

    /// The `Data` payload of a text message, optionally replying to another packet. No emoji
    /// marker is set, so replies stay distinct from reactions.
    static func textMessageData(text: String, replyToPacketId: UInt32? = nil) -> Meshtastic_Data {
        var data = Meshtastic_Data()
        data.portnum = .textMessageApp
        data.payload = Data(text.utf8)
        if let replyToPacketId, replyToPacketId != 0 {
            data.replyID = replyToPacketId
        }
        return data
    }

    /// Exact size of the encoded `Data` the client would send.
    static func encodedSize(text: String, replyId: UInt32 = 0) -> Int {
        (try? textMessageData(text: text, replyToPacketId: replyId).serializedData().count) ?? Int.max
    }

    static func fits(text: String, replyId: UInt32 = 0, authTag: Bool = false) -> Bool {
        encodedSize(text: text, replyId: replyId) <= payloadLimit(authTag: authTag)
    }

    /// Cuts generated text (SOS / alert bell) to the budget at a Character boundary, so an
    /// emoji or composed grapheme is never split into invalid UTF-8. Never used on user input.
    static func truncating(_ text: String, replyId: UInt32 = 0, authTag: Bool = false) -> String {
        let limit = maxTextBytes(replyId: replyId, authTag: authTag)
        guard bytes(of: text) > limit else { return text }

        var result = ""
        var byteCount = 0
        for character in text {
            let characterBytes = String(character).utf8.count
            guard byteCount + characterBytes <= limit else { break }
            result.append(character)
            byteCount += characterBytes
        }
        return result
    }
}

/// Firmware 2.8 verdict on the cryptographic proof carried by a routing ACK
/// (`MeshPacket.ack_proof_status`). An invalid proof keeps a receipt from counting as
/// delivered (`MessageDeliveryState.unproven`); the other verdicts only flag it.
enum AckProof: Int, Sendable {
    case absent = 0
    case valid = 1
    case invalid = 2
    case noKey = 3
}

/// A single message in a channel or DM conversation
struct MessageItem: Identifiable, Sendable {
    static let unknownChannelIndex = -1

    /// Stable local identity. Messages without a usable mesh packet ID use
    /// this UUID as their durable storage identity.
    var id: UUID = UUID()
    var createdAt: Date = Date()
    var packetId: UInt32? = nil
    /// Packet ID of the message this text message replies to.
    /// Emoji reactions use the same Meshtastic field but are handled separately.
    var replyToPacketId: UInt32? = nil
    var time: String
    var from: String
    var fromId: UInt32
    var toId: UInt32        // 0xFFFFFFFF = broadcast
    var message: String
    var channelIndex: Int
    var channelName: String
    var isEncrypted: Bool = false
    var isViaMqtt: Bool = false
    var senderShortName: String = ""
    var senderColorHex: String = ""
    var senderNote: String = ""
    var hasAlertBell: Bool = false
    var deliveryState: MessageDeliveryState = .none
    /// Signed-ACK verdict for the acknowledgement. In memory only (not persisted).
    var ackProof: AckProof = .absent
    /// Last id byte of the node that relayed our message (0 = unknown). In memory only.
    var relayNode: UInt32 = 0
    /// How the relay's copy was overheard. In memory only.
    var relayBearer: RelayBearer = .unknown

    /// RF metadata captured with the packet. `nil` means unavailable (for
    /// example for MQTT traffic or imported legacy history).
    var hopCount: Int? = nil
    var receivedSnr: Float? = nil
    var receivedRssi: Int? = nil

    /// Emoji reactions: emoji string → list of sender node IDs
    var reactionsByEmoji: [String: [UInt32]] = [:]

    /// On-wire PKC blob of an encrypted direct message addressed to us, kept so it
    /// can be decrypted once the sender's public key is known. `nil` otherwise.
    var cipher: Data? = nil

    /// How a direct message was encrypted: `true` end-to-end (PKI, 🔒), `false` with the
    /// channel key (🔓, readable by anyone on the channel), `nil` unknown — channel
    /// messages, placeholders and rows stored before the flag existed.
    var isPki: Bool? = nil

    /// 🔏 The radio verified the sender's XEdDSA signature (firmware 2.8, `xeddsa_signed`).
    var isSigned: Bool = false

    /// 🤖 The sender's program says a bot or script wrote this (`Data.bitfield` bit 2).
    /// Self-reported and unverifiable.
    var isAutomated: Bool = false

    /// Whether the 🔑 action can do something: an encrypted placeholder with ciphertext.
    var canRetryDecrypt: Bool { isEncrypted && cipher?.isEmpty == false }

    /// true if this is a direct message (not broadcast)
    var isDirect: Bool { toId != 0xFFFFFFFF && toId != 0 }

    /// Whether this message belongs to a locally configured channel slot.
    /// Unknown encrypted broadcasts remain visible in the combined feed, but
    /// cannot be used as a destination for replies, reactions or retries.
    var hasKnownChannel: Bool { channelIndex >= 0 }

    var isUnknownChannel: Bool { channelIndex == Self.unknownChannelIndex }

    /// Packet ID that can be referenced by another mesh packet.
    /// Legacy log imports use synthetic IDs for local persistence and have no
    /// recoverable sender node ID, so they must not be used for replies/reactions.
    var routablePacketId: UInt32? {
        guard fromId != 0, let packetId, packetId != 0 else { return nil }
        return packetId
    }

    /// Add a reaction from a sender
    mutating func addReaction(emoji: String, from senderId: UInt32) {
        var senders = reactionsByEmoji[emoji, default: []]
        if !senders.contains(senderId) {
            senders.append(senderId)
            reactionsByEmoji[emoji] = senders
        }
    }

    /// Remove a reaction from a sender
    mutating func removeReaction(emoji: String, from senderId: UInt32) {
        reactionsByEmoji[emoji]?.removeAll { $0 == senderId }
        if reactionsByEmoji[emoji]?.isEmpty == true {
            reactionsByEmoji.removeValue(forKey: emoji)
        }
    }

    /// Whether this message has any reactions
    var hasReactions: Bool { !reactionsByEmoji.isEmpty }

    // MARK: - Time

    /// Bubble label derived from `createdAt` (Windows `FormatTime`): `HH:mm` today,
    /// "Yesterday HH:mm", else the numeric day and month plus `HH:mm`. Rows without
    /// a stored date keep their stored `time` text.
    func timeLabel(now: Date = Date(), calendar: Calendar = .current) -> String {
        guard createdAt != .distantPast else { return time }

        let clockFormatter = DateFormatter()
        clockFormatter.locale = Locale(identifier: "en_US_POSIX")
        clockFormatter.calendar = calendar
        clockFormatter.timeZone = calendar.timeZone
        clockFormatter.dateFormat = "HH:mm"
        let clock = clockFormatter.string(from: createdAt)

        if calendar.isDate(createdAt, inSameDayAs: now) {
            return clock
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(createdAt, inSameDayAs: yesterday) {
            return String(localized: "Yesterday \(clock)")
        }

        let dayFormatter = DateFormatter()
        dayFormatter.locale = calendar.locale ?? .current
        dayFormatter.calendar = calendar
        dayFormatter.timeZone = calendar.timeZone
        dayFormatter.setLocalizedDateFormatFromTemplate("ddMM")
        return "\(dayFormatter.string(from: createdAt)) \(clock)"
    }

    /// Position that keeps `list` sorted by `createdAt` (Windows `InsertByTime`).
    /// Scans from the end, so the newest message is appended in O(1); equal times
    /// keep arrival order.
    static func insertionIndex(for message: MessageItem, in list: [MessageItem]) -> Int {
        var index = list.endIndex
        while index > list.startIndex, list[index - 1].createdAt > message.createdAt {
            index -= 1
        }
        return index
    }

    /// Adds stored messages to a list sorted by time. They are usually older than all of it, but may
    /// also belong into a gap behind a message that arrived late.
    static func merge(stored: [MessageItem], into list: [MessageItem]) -> [MessageItem] {
        let merged = stored + list
        guard let lastStored = stored.last, let first = list.first, lastStored.createdAt > first.createdAt else {
            return merged
        }
        return merged.sorted { $0.createdAt < $1.createdAt }
    }

    /// Applies a routing ACK/NAK to one of our own messages, with the Android rules
    /// (Windows `MessageItem.ApplyDelivery`): only an ACK from the addressed node is a
    /// receipt; any other ACK (the firmware's implicit ACK once a relay repeated the
    /// packet) means forwarded; a broadcast is delivered by any ACK. MAX_RETRANSMIT
    /// after a relay ACK is ignored, every other NAK fails the message. A receipt is
    /// final; a late receipt recovers a failed message. A receipt whose proof is INVALID
    /// is no receipt: it leaves the message unproven until one with a valid proof arrives,
    /// and it never hides a failure. Returns true when applied.
    @discardableResult
    mutating func applyDelivery(_ event: DeliveryEvent, myNodeId: UInt32) -> Bool {
        guard fromId == myNodeId else { return false }
        let broadcast = !isDirect
        let receipt = event.isAck && (broadcast || event.fromId == toId)
        guard deliveryState != .acknowledged else { return false }

        if receipt, event.ackProof == .invalid {
            if deliveryState == .unproven { return false }
            if case .failed = deliveryState { return false }
            deliveryState = .unproven
            return true
        }
        // After a possible forgery an unsigned ACK proves nothing.
        if event.isAck, deliveryState == .unproven, !(receipt && event.ackProof == .valid) {
            return false
        }

        if event.isAck {
            if !receipt, event.relayNode != 0 { relayNode = event.relayNode }
            // A DM's receipt comes from the peer and says nothing about a relay.
            // Once heard on LoRa the retries are over, so LoRa wins over MQTT/UDP.
            if broadcast || !receipt, event.bearer != .unknown, relayBearer != .lora {
                relayBearer = event.bearer
            }
            deliveryState = receipt ? .acknowledged : .forwarded
            return true
        }
        if event.error == .maxRetransmit, deliveryState == .forwarded || deliveryState == .unproven {
            return false
        }
        deliveryState = .failed(event.error.describe)
        return true
    }

    /// The placeholder turned into the decrypted text message. Identity, timestamps
    /// and RF metadata are kept so the bubble is updated in place, not duplicated.
    func applyingLateDecryption(
        text: String,
        hasAlertBell: Bool,
        replyToPacketId: UInt32?
    ) -> MessageItem {
        var decrypted = self
        decrypted.message = text
        decrypted.isEncrypted = false
        decrypted.cipher = nil
        decrypted.hasAlertBell = hasAlertBell
        // Only our private key could open it: the sender used PKI.
        decrypted.isPki = true
        if let replyToPacketId { decrypted.replyToPacketId = replyToPacketId }
        return decrypted
    }

    /// Stable key used by CoreData and in-memory deduplication.
    /// Network messages use sender + packet ID + conversation context;
    /// messages without a valid packet ID fall back to their persisted UUID.
    func persistenceKey(in context: MessageStorageContext) -> String {
        if fromId != 0, let packetId, packetId != 0 {
            var contextComponent = context.persistenceComponent
            if case .channel(Self.unknownChannelIndex) = context,
               let hash = Self.persistedUnknownChannelHash(in: channelName) {
                contextComponent += ":hash:\(hash & 0xFF)"
            }
            return "packet:\(fromId):\(packetId):\(contextComponent)"
        }
        return "local:\(id.uuidString.lowercased())"
    }

    /// Localized display name for a channel hash that cannot be mapped to one
    /// of the configured channel slots.
    static func unknownChannelName(hash: Int) -> String {
        String(localized: "Other Channel (\(hash & 0xFF))")
    }

    /// Moves an encrypted channel-feed message into the explicit unknown
    /// bucket. Callers decide whether the message is a broadcast before using
    /// this helper so encrypted direct messages keep their DM context.
    func normalizingUnknownChannel() -> MessageItem {
        guard isEncrypted else { return self }

        var normalized = self
        let previousIndex = channelIndex
        normalized.channelIndex = Self.unknownChannelIndex

        if previousIndex >= 0 {
            let hash = Self.persistedUnknownChannelHash(in: channelName) ?? previousIndex
            normalized.channelName = Self.unknownChannelName(hash: hash)
        }
        return normalized
    }

    private static func persistedUnknownChannelHash(in name: String) -> Int? {
        let prefixes = ["Other Channel (", "Anderer Kanal ("]
        guard let prefix = prefixes.first(where: { name.hasPrefix($0) }),
              name.hasSuffix(")")
        else {
            return nil
        }

        let start = name.index(name.startIndex, offsetBy: prefix.count)
        let end = name.index(before: name.endIndex)
        return Int(name[start..<end])
    }
}
