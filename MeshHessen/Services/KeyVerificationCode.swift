import CryptoKit
import Foundation

/// The arithmetic of the firmware's KeyVerificationModule, mirrored so a headless initiating node
/// can be verified from the client: the device then only announces "final confirmation", without
/// the code. hash1 = SHA256(securityNumber, nonce, initiatorNum, responderNum, initiatorKey,
/// responderKey), every integer little-endian as the firmware hashes it from memory;
/// hash2 = SHA256(nonce, hash1). Port of Windows `KeyVerificationCode`.
enum KeyVerificationCode {
    static let maxSecurityNumber: UInt32 = 999_999

    static func hash1(
        securityNumber: UInt32,
        nonce: UInt64,
        initiatorNum: UInt32,
        responderNum: UInt32,
        initiatorKey: Data,
        responderKey: Data
    ) -> Data {
        var sha = SHA256()
        sha.update(data: littleEndianBytes(securityNumber))
        sha.update(data: littleEndianBytes(nonce))
        sha.update(data: littleEndianBytes(initiatorNum))
        sha.update(data: littleEndianBytes(responderNum))
        sha.update(data: initiatorKey)
        sha.update(data: responderKey)
        return Data(sha.finalize())
    }

    static func hash2(nonce: UInt64, hash1: Data) -> Data {
        var sha = SHA256()
        sha.update(data: littleEndianBytes(nonce))
        sha.update(data: hash1)
        return Data(sha.finalize())
    }

    /// The code both devices show: 6 bits of bytes 0–3 and 5–8 of hash1 (the firmware skips
    /// byte 4), each as the character 48 + value, in two groups of four. Nil when too short.
    static func fromHash1(_ hash1: Data) -> String? {
        let bytes = [UInt8](hash1)
        guard bytes.count >= 9 else { return nil }
        let character: (UInt8) -> Character = { Character(Unicode.Scalar(($0 >> 2) + 48)) }
        let first = String(bytes[0..<4].map(character))
        let second = String(bytes[5..<9].map(character))
        return first + " " + second
    }

    /// The code for a verification we started, or nil when a key is missing (the firmware then
    /// works with a key it learned during the handshake, which the client never sees).
    static func forInitiator(
        securityNumber: UInt32,
        nonce: UInt64,
        ownNum: UInt32,
        remoteNum: UInt32,
        ownKey: Data?,
        remoteKey: Data?
    ) -> String? {
        guard let ownKey, ownKey.count == 32,
              let remoteKey, remoteKey.count == 32,
              ownNum != 0, remoteNum != 0
        else { return nil }
        return fromHash1(hash1(
            securityNumber: securityNumber,
            nonce: nonce,
            initiatorNum: ownNum,
            responderNum: remoteNum,
            initiatorKey: ownKey,
            responderKey: remoteKey
        ))
    }

    /// True for "XXXX XXXX" made of the characters the firmware can produce ('0' … 'o').
    static func isCode(_ text: String?) -> Bool {
        guard let text else { return false }
        let scalars = Array(text.unicodeScalars)
        guard scalars.count == 9, scalars[4] == " " else { return false }
        for (index, scalar) in scalars.enumerated() where index != 4 {
            guard scalar.value >= 48, scalar.value <= 111 else { return false }
        }
        return true
    }

    /// Reads the code from the firmware's English notice text ("… Verification: \nXXXX XXXX"),
    /// the only place the responding side delivers it. Nil when the text carries none.
    static func fromNoticeText(_ message: String?) -> String? {
        let marker = "Verification:"
        guard let message, let range = message.range(of: marker, options: .backwards) else { return nil }
        let skipped: Set<Unicode.Scalar> = [" ", "\r", "\n", "\t"]
        let rest = message[range.upperBound...].unicodeScalars.drop { skipped.contains($0) }
        guard rest.count >= 9 else { return nil }
        let code = String(String.UnicodeScalarView(rest.prefix(9)))
        return isCode(code) ? code : nil
    }

    /// "123 456", the way the device shows the security number.
    static func formatNumber(_ number: UInt32) -> String {
        String(format: "%03u %03u", number / 1000, number % 1000)
    }

    /// Accepts the number with or without the gap (space, no-break space or dash); 1 … 999999.
    static func parseNumber(_ text: String?) -> UInt32? {
        guard let text else { return nil }
        let digits = text.unicodeScalars.filter { $0 != " " && $0 != "\u{00A0}" && $0 != "-" }
        guard (1...6).contains(digits.count),
              digits.allSatisfy({ ("0"..."9").contains($0) }),
              let number = UInt32(String(String.UnicodeScalarView(digits))),
              (1...maxSecurityNumber).contains(number)
        else { return nil }
        return number
    }

    private static func littleEndianBytes<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
}
