import CoreData
import Foundation
import SwiftProtobuf
import Testing

@testable import MeshHessen

/// Firmware 2.8 derives the node number from the public key: a node gets a new number
/// with the 2.7 → 2.8 upgrade, a factory reset or a new key. Ports Windows
/// `NodeRenumberTests` (16 facts).
@Suite("Node renumbering")
@MainActor
struct NodeRenumberTests {
    static let me: UInt32 = 0x11
    static let oldA: UInt32 = 0x1234_ABCD
    static let stranger: UInt32 = 0x0BAD_F00D
    static let keyA = Data((1...32).map { UInt8($0) })
    static let keyB = Data((60..<92).map { UInt8($0) })
    static var newA: UInt32 { NodeIdentityRules.canonicalNodeNum(keyA) }

    // MARK: - Rules

    @Test("CRC-32 is the firmware's crc32Buffer")
    func crc32IsTheFirmwaresCrc() {
        #expect(NodeIdentityRules.crc32(Data("123456789".utf8)) == 0xCBF4_3926)
        #expect(NodeIdentityRules.crc32(Data()) == 0)
    }

    @Test("A move needs the same key and the key-derived number")
    func moveNeedsKeyAndCanonicalNumber() {
        let keyA = Self.keyA, oldA = Self.oldA, newA = Self.newA
        #expect(NodeIdentityRules.isCanonical(newA, publicKey: keyA))
        #expect(!NodeIdentityRules.isCanonical(oldA, publicKey: keyA))
        #expect(NodeIdentityRules.isRenumbering(presented: newA, stored: oldA, publicKey: keyA))
        #expect(!NodeIdentityRules.isRenumbering(presented: Self.stranger, stored: oldA, publicKey: keyA))
        #expect(!NodeIdentityRules.isRenumbering(presented: newA, stored: newA, publicKey: keyA))
        #expect(!NodeIdentityRules.isRenumbering(presented: newA, stored: 0, publicKey: keyA))
        let zeroKey = Data(count: 32)
        #expect(!NodeIdentityRules.isCanonical(NodeIdentityRules.crc32(zeroKey), publicKey: zeroKey))
        #expect(NodeIdentityRules.canonicalNodeNum(Data(count: 16)) == 0)
    }

    @Test("Device ids that cannot tell devices apart are not used")
    func unusableDeviceIds() {
        #expect(NodeIdentityRules.isUsableDeviceId(Data([1, 2, 3, 4, 5, 6, 7, 8])))
        #expect(!NodeIdentityRules.isUsableDeviceId(nil))
        #expect(!NodeIdentityRules.isUsableDeviceId(Data(count: 16)))
        #expect(!NodeIdentityRules.isUsableDeviceId(Data(repeating: 0xFF, count: 16)))
        #expect(!NodeIdentityRules.isUsableDeviceId(Data([1, 2])))
    }
}
