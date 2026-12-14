import Foundation
import zlib

/// Node identity since firmware 2.8: a node's number is derived from its public key
/// (`my_node_num = crc32(public_key)`, firmware `NodeDB::createNewIdentity`). The
/// 2.7 → 2.8 upgrade, a factory reset or a new key therefore gives a node a new
/// number, while this client files everything under the number.
///
/// The rule (Windows `NodeIdentityRules`, Android): the same public key under a
/// different number is a renumbering only when the NEW number is exactly crc32 of
/// that key. A number that merely presents somebody's key is not accepted — any node
/// could otherwise walk off with another node's history by broadcasting its key.
enum NodeIdentityRules {
    nonisolated static let publicKeyLength = 32

    /// CRC-32 as the firmware's `crc32Buffer` computes it (IEEE 802.3 / zlib).
    nonisolated static func crc32(_ data: Data) -> UInt32 {
        guard !data.isEmpty else { return 0 }
        return data.withUnsafeBytes { buffer -> UInt32 in
            guard let base = buffer.bindMemory(to: Bytef.self).baseAddress else { return 0 }
            return UInt32(zlib.crc32(0, base, uInt(buffer.count)))
        }
    }

    /// The number firmware 2.8+ gives the holder of `publicKey`; 0 for an unusable key.
    nonisolated static func canonicalNodeNum(_ publicKey: Data?) -> UInt32 {
        guard let publicKey, isUsableKey(publicKey) else { return 0 }
        return crc32(publicKey)
    }

    /// A real Curve25519 public key: 32 bytes, not all zero (the firmware's "no key" filler).
    nonisolated static func isUsableKey(_ publicKey: Data?) -> Bool {
        guard let publicKey, publicKey.count == publicKeyLength else { return false }
        return publicKey.contains { $0 != 0 }
    }

    /// Whether `nodeNum` is the key-derived number of `publicKey`.
    nonisolated static func isCanonical(_ nodeNum: UInt32, publicKey: Data?) -> Bool {
        nodeNum != 0 && isUsableKey(publicKey) && canonicalNodeNum(publicKey) == nodeNum
    }

    /// Is `presented` the node stored under `stored` with the same key, moved to its
    /// key-derived number?
    nonisolated static func isRenumbering(presented: UInt32, stored: UInt32, publicKey: Data?) -> Bool {
        stored != 0 && stored != presented && isCanonical(presented, publicKey: publicKey)
    }

    /// A factory `MyNodeInfo.device_id` that can tell devices apart: at least 4 bytes
    /// and not a filler pattern (all bytes equal — zeroed by lockdown, 0xFF on boards
    /// without a unique id).
    nonisolated static func isUsableDeviceId(_ deviceId: Data?) -> Bool {
        guard let deviceId, deviceId.count >= 4, let first = deviceId.first else { return false }
        return deviceId.contains { $0 != first }
    }
}

/// A node moved to another number; everything filed under `oldId` now belongs to
/// `newId`. `byKey`: recognised by its unchanged public key (the new number is the
/// key's CRC); otherwise it is our own device, followed by the local link or its
/// factory device id.
struct NodeRenumbered: Equatable, Sendable {
    let oldId: UInt32
    let newId: UInt32
    let name: String
    let isOwnNode: Bool
    let byKey: Bool
    /// The old number was a favourite in the device NodeDB.
    let wasFavorite: Bool
}
